# shellcheck shell=bash
# lib/aur.sh — pac 自带的 AUR 安装：解析依赖、克隆、构建、安装，不依赖 paru / yay。
#
# 由 bin/pac source，用到 pac 里的 MSG、CACHE_DIR、ORIGINAL_LANG。
# 依赖解析只读 .SRCINFO（静态文本），审查通过之前绝不 source PKGBUILD；
# 第一次执行 PKGBUILD 里的代码是用户点头之后的 makepkg。
#
# 解析一个依赖串的顺序：
#   本机已满足（pacman -T）→ 已经规划要装的 AUR 包能满足 → 官方源能满足（pacman -Sddp）
#   → AUR 里同名的包 → AUR 里 provides 它的包（多个时让用户选）。
# 规划以 pkgbase 为单位（一个 pkgbase 克隆、审查、构建一次），按依赖拓扑序构建，
# 每构建完一个就装上，后面的包构建时就能找到它。

# AUR 地址：环境变量 SHORIN_PAC_AUR_URL > pac config aur 里存的 aur_url > 官方。
# 包列表（packages.gz）、RPC（/rpc/v5）、git 克隆（/<pkgbase>.git）都从这一个地址派生，
# 所以只接受实现了 aurweb 这三样接口的镜像。
AUR_OFFICIAL_URL="https://aur.archlinux.org"
aur_configured_url() {
    jq -r '.aur_url // empty' "${XDG_CONFIG_HOME:-$HOME/.config}/shorin-pac/config.json" 2>/dev/null || true
}
AUR_URL="${SHORIN_PAC_AUR_URL:-$(aur_configured_url)}"
AUR_URL="${AUR_URL:-$AUR_OFFICIAL_URL}"
AUR_URL="${AUR_URL%/}"

aur_is_vaur() {
    # VAUR 在发布前审查软件包，所以不再用 AI 审查。只认这一个地址，必须是 https
    [[ "$AUR_URL" == "https://vaur.butterfly.so" ]]
}
AUR_ARCH="$(uname -m)"
AUR_BUILD_ROOT="${CACHE_DIR}/build"
AUR_SRC_ROOT="${CACHE_DIR}/sources"

declare -A AUR_PKG_BASE=()       # 规划要装的 AUR 包名 → pkgbase
declare -A AUR_PKG_PROVIDES=()   # 包名 → .SRCINFO 里的 provides（换行分隔）
declare -A AUR_IS_TARGET=()      # 用户点名要装的包名 → 1
declare -A AUR_BASE_DIR=()       # pkgbase → 克隆目录
declare -A AUR_BASE_NAMES=()     # pkgbase → 要装的包名（空格分隔）
declare -A AUR_BASE_EDGES=()     # pkgbase → 它依赖的其他 pkgbase（空格分隔）
declare -A AUR_BASE_REQBY=()     # pkgbase → 最先需要它的包名；目标包为空
declare -A AUR_BASE_VERSION=()   # pkgbase → epoch:pkgver-pkgrel
declare -A AUR_BASE_REPO_DEPS=() # pkgbase → 要从官方源装的依赖串（换行分隔）
declare -A AUR_DECISION=()       # pkgbase → reviewed | unreviewed | skip
AUR_BASE_LIST=()                 # pkgbase，按规划先后
AUR_BASE_ORDER=()                # 构建顺序：被依赖的在前
AUR_QUEUE=()
declare -A AUR_BAD=()            # 装不了的 pkgbase → 1（依赖找不到、下载失败、循环依赖）
AUR_UNRESOLVED=()                # 因此跳过的目标包名

aur_gray() { printf '\033[90m%s\033[0m\n' "$*"; }

aur_pacman() {
    # 需要 root 的 pacman 操作；本身就是 root 时不套 sudo
    [[ "${NOCONFIRM:-false}" != true ]] || set -- "$1" --noconfirm "${@:2}"
    if (( EUID == 0 )); then
        LC_ALL="$ORIGINAL_LANG" pacman "$@"
    else
        LC_ALL="$ORIGINAL_LANG" sudo pacman "$@"
    fi
}

pac_read() {
    # pac_read 变量名：读一个回答。--noconfirm 时不等输入，给空回答，由调用方按默认选项处理
    if [[ "${NOCONFIRM:-false}" == true ]]; then
        echo
        printf -v "$1" '%s' ""
        return 0
    fi
    read -r "${1?}"
}

pac_read_risky() {
    # 默认是「不」的问题（中高风险、没有审查过）：必须有人在终端里回答，yes | pac 不算同意
    if [[ "${NOCONFIRM:-false}" != true && ! -t 0 ]]; then
        echo
        printf -v "$1" '%s' ""
        return 0
    fi
    pac_read "$1"
}

aur_valid_name() {
    # AUR 包名只会是这些字符；拼进 URL 和目录名之前先挡一道
    [[ "$1" =~ ^[A-Za-z0-9@_+][A-Za-z0-9@._+-]*$ ]]
}

# --- AUR RPC ---

aur_curl() {
    curl --silent --show-error --fail --connect-timeout 10 --max-time 30 "$@"
}

aur_rpc_info() {
    # aur_rpc_info NAME... → stdout：所有结果合成的一个 JSON 数组。
    # 各批结果从标准输入交给 jq，不放进命令行参数：单个参数最长 128 KB，两百来个包就会超。
    local -a names=("$@") args=()
    local out="" res name i
    for ((i = 0; i < ${#names[@]}; i += 100)); do
        args=()
        for name in "${names[@]:i:100}"; do
            args+=(--data-urlencode "arg[]=$name")
        done
        res=$(aur_curl --get "${args[@]}" "$AUR_URL/rpc/v5/info") || return 1
        out+=$(jq -ce 'if .type == "error" then error(.error) else (.results // []) end' <<< "$res")$'\n' || return 1
    done
    jq -sc 'add // []' <<< "$out"
}

aur_rpc_provides() {
    # aur_rpc_provides NAME → stdout：provides 里有 NAME 的 AUR 包（info 的完整字段）
    local name="$1" res
    local -a names=()
    aur_valid_name "$name" || { printf '[]\n'; return 0; }
    res=$(aur_curl --get --data-urlencode "by=provides" "$AUR_URL/rpc/v5/search/$name") || return 1
    mapfile -t names < <(jq -r 'if .type == "error" then empty else .results[].Name end' <<< "$res")
    if (( ${#names[@]} == 0 )); then
        printf '[]\n'
        return 0
    fi
    aur_rpc_info "${names[@]}"
}

# --- 依赖串与版本 ---

aur_dep_split() {
    # 依赖串 "name>=1.0" → DEP_NAME DEP_OP DEP_VER（全局，调用后立刻取走）
    if [[ "$1" =~ ^([^\<\>=]+)(\<=|\>=|=|\<|\>)(.+)$ ]]; then
        DEP_NAME="${BASH_REMATCH[1]}"
        DEP_OP="${BASH_REMATCH[2]}"
        DEP_VER="${BASH_REMATCH[3]}"
    else
        DEP_NAME="$1"
        DEP_OP=""
        DEP_VER=""
    fi
}

aur_ver_ok() {
    # aur_ver_ok OP WANT HAVE：HAVE 是否满足 "OP WANT"；OP 为空时总是满足
    local op="$1" want="$2" have="$3" c
    [[ -n "$op" ]] || return 0
    c=$(vercmp "$have" "$want")
    case "$op" in
        '>=') (( c >= 0 )) ;;
        '<=') (( c <= 0 )) ;;
        '=')  (( c == 0 )) ;;
        '>')  (( c > 0 )) ;;
        '<')  (( c < 0 )) ;;
        *) return 1 ;;
    esac
}

aur_satisfies() {
    # aur_satisfies DEP NAME VERSION PROVIDES：包 NAME（版本 VERSION，provides 换行分隔）能否满足 DEP。
    # 和 pacman 一样：不带版本的 provides 满足不了带版本约束的依赖。
    local dep="$1" name="$2" ver="$3" provides="$4" dn dop dv p
    aur_dep_split "$dep"
    dn="$DEP_NAME" dop="$DEP_OP" dv="$DEP_VER"
    if [[ "$name" == "$dn" ]] && aur_ver_ok "$dop" "$dv" "$ver"; then
        return 0
    fi
    while IFS= read -r p; do
        [[ "${p%%=*}" == "$dn" ]] || continue
        [[ -n "$dop" ]] || return 0
        [[ "$p" == *=* ]] || continue
        aur_ver_ok "$dop" "$dv" "${p#*=}" && return 0
    done <<< "$provides"
    return 1
}

# --- .SRCINFO ---

aur_srcinfo() {
    # aur_srcinfo FILE PKGNAME KEY... → 每行一个值。
    # 包名段里只要写了某个 key（哪怕是空值），就整体替换 pkgbase 段里的同名 key，
    # 和 makepkg 的规则一致；PKGNAME 为空时只取 pkgbase 段。
    awk -v want="$2" -v keys="${*:3}" '
        BEGIN { n = split(keys, ks, " "); for (i = 1; i <= n; i++) wanted[ks[i]] = 1 }
        {
            line = $0
            sub(/^[ \t]+/, "", line)
            sub(/[ \t\r]+$/, "", line)
            if (line == "" || line ~ /^#/) next
            eq = index(line, " = ")
            if (eq) { k = substr(line, 1, eq - 1); v = substr(line, eq + 3) }
            else { k = line; sub(/[ \t]*=.*$/, "", k); v = "" }
            if (k == "pkgbase") { sec = "base"; next }
            if (k == "pkgname") { sec = (v == want) ? "pkg" : "other"; next }
            if (!(k in wanted)) next
            if (sec == "base") base[k] = base[k] v "\n"
            else if (sec == "pkg") { pkg[k] = pkg[k] v "\n"; over[k] = 1 }
        }
        END {
            for (i = 1; i <= n; i++) {
                k = ks[i]
                printf "%s", (k in over) ? pkg[k] : base[k]
            }
        }
    ' "$1" | { grep -v '^$' || true; }
}

aur_srcinfo_has_pkg() {
    awk -v n="$2" '$1 == "pkgname" && $3 == n { f = 1 } END { exit !f }' "$1"
}

# --- 规划 ---

aur_reset_plan() {
    AUR_PKG_BASE=() AUR_PKG_PROVIDES=() AUR_IS_TARGET=()
    AUR_BASE_DIR=() AUR_BASE_NAMES=() AUR_BASE_EDGES=() AUR_BASE_REQBY=()
    AUR_BASE_VERSION=() AUR_BASE_REPO_DEPS=() AUR_DECISION=()
    AUR_BASE_LIST=() AUR_BASE_ORDER=() AUR_QUEUE=()
    AUR_BAD=() AUR_UNRESOLVED=()
}

aur_clone() {
    # 每次都重新完整克隆：审查要看完整的 Git 历史，目录里也不能有上次构建留下的文件
    local base="$1" dir="${AUR_BUILD_ROOT}/$1"
    aur_valid_name "$base" || return 1
    rm -rf -- "$dir"
    mkdir -p -- "$AUR_BUILD_ROOT"
    aur_gray "   \$ git clone $AUR_URL/$base.git"
    GIT_TERMINAL_PROMPT=0 git clone --quiet -- "$AUR_URL/$base.git" "$dir" >&2 || return 1
    [[ -f "$dir/.SRCINFO" && -f "$dir/PKGBUILD" ]] || return 1
    AUR_BASE_DIR[$base]="$dir"
}

aur_plan() {
    # aur_plan NAME PKGBASE REQUIRED_BY：把一个 AUR 包排进计划，没克隆过的 pkgbase 先克隆
    local name="$1" base="$2" reqby="$3" srcinfo epoch
    [[ -z "${AUR_PKG_BASE[$name]:-}" ]] || return 0
    if [[ -z "${AUR_BASE_DIR[$base]:-}" ]]; then
        if ! aur_clone "$base"; then
            printf "${MSG[AUR_ERR_CLONE]}\n" "$base" >&2
            return 1
        fi
        AUR_BASE_LIST+=("$base")
        # shellcheck disable=SC2034  # bin/pac 的审查提示里用
        AUR_BASE_REQBY[$base]="$reqby"
        AUR_BASE_NAMES[$base]=""
        AUR_BASE_EDGES[$base]=""
        AUR_BASE_REPO_DEPS[$base]=""
        srcinfo="${AUR_BASE_DIR[$base]}/.SRCINFO"
        epoch=$(aur_srcinfo "$srcinfo" "" epoch)
        AUR_BASE_VERSION[$base]="${epoch:+$epoch:}$(aur_srcinfo "$srcinfo" "" pkgver)-$(aur_srcinfo "$srcinfo" "" pkgrel)"
    fi
    srcinfo="${AUR_BASE_DIR[$base]}/.SRCINFO"
    if ! aur_srcinfo_has_pkg "$srcinfo" "$name"; then
        printf "${MSG[AUR_ERR_NOT_IN_SRCINFO]}\n" "$base" "$name" >&2
        return 1
    fi
    AUR_PKG_BASE[$name]="$base"
    AUR_BASE_NAMES[$base]+="${AUR_BASE_NAMES[$base]:+ }$name"
    AUR_PKG_PROVIDES[$name]=$(aur_srcinfo "$srcinfo" "$name" provides "provides_$AUR_ARCH")
    AUR_QUEUE+=("$name")
}

aur_planned_satisfier() {
    # 已经在计划里的 AUR 包能满足 DEP 时打印那个包名
    local dep="$1" n
    for n in "${!AUR_PKG_BASE[@]}"; do
        if aur_satisfies "$dep" "$n" "${AUR_BASE_VERSION[${AUR_PKG_BASE[$n]}]}" "${AUR_PKG_PROVIDES[$n]}"; then
            printf '%s' "$n"
            return 0
        fi
    done
    return 1
}

aur_add_edge() {
    local from="${AUR_PKG_BASE[$1]}" to="${AUR_PKG_BASE[$2]}"
    [[ "$from" != "$to" ]] || return 0
    [[ " ${AUR_BASE_EDGES[$from]} " == *" $to "* ]] && return 0
    AUR_BASE_EDGES[$from]+="${AUR_BASE_EDGES[$from]:+ }$to"
}

aur_pick_provider() {
    # aur_pick_provider DEP REQUIRED_BY INFO_JSON → AUR_PICK_NAME AUR_PICK_BASE
    # 先找同名的包，没有再找 provides 它的；版本对不上的不算。多个候选时让用户选。
    local dep="$1" reqby="$2" info="$3" dn cands="" name ver base votes provides answer
    local -a ok=()
    aur_dep_split "$dep"
    dn="$DEP_NAME"
    while IFS=$'\t' read -r name ver base provides; do
        [[ -n "$name" ]] || continue
        if aur_satisfies "$dep" "$name" "$ver" "${provides//$'\x1f'/$'\n'}"; then
            AUR_PICK_NAME="$name" AUR_PICK_BASE="$base"
            return 0
        fi
    done < <(jq -r --arg n "$dn" '.[] | select(.Name == $n) |
        [.Name, .Version, .PackageBase, ((.Provides // []) | join("\u001f"))] | @tsv' <<< "$info")

    if ! cands=$(aur_rpc_provides "$dn"); then
        printf "${MSG[AUR_ERR_RPC]}\n" "$AUR_URL" >&2
        return 1
    fi
    while IFS=$'\t' read -r name ver base votes provides; do
        [[ -n "$name" ]] || continue
        if aur_satisfies "$dep" "$name" "$ver" "${provides//$'\x1f'/$'\n'}"; then
            ok+=("$name"$'\t'"$ver"$'\t'"$base"$'\t'"$votes")
        fi
    done < <(jq -r 'sort_by(-.NumVotes) | .[] |
        [.Name, .Version, .PackageBase, (.NumVotes | tostring), ((.Provides // []) | join("\u001f"))] | @tsv' <<< "$cands")

    if (( ${#ok[@]} == 0 )); then
        printf "${MSG[AUR_ERR_DEP_NOT_FOUND]}\n" "$dep" "$reqby" >&2
        return 1
    fi
    answer=1
    if (( ${#ok[@]} > 1 )); then
        echo
        printf "\033[35m${MSG[AUR_PROVIDER_ASK]}\033[0m\n" "$dep" "$reqby"
        local i
        for i in "${!ok[@]}"; do
            IFS=$'\t' read -r name ver base votes <<< "${ok[i]}"
            printf "  %d) %s %s \033[90m(%s %s)\033[0m\n" "$((i + 1))" "$name" "$ver" "${MSG[AUR_VOTES]}" "$votes"
        done
        printf '%s' "${MSG[AUR_PROVIDER_PROMPT]}"
        pac_read answer || answer=1
        [[ "$answer" =~ ^[0-9]+$ ]] && (( answer >= 1 && answer <= ${#ok[@]} )) || answer=1
    fi
    IFS=$'\t' read -r AUR_PICK_NAME ver AUR_PICK_BASE votes <<< "${ok[answer - 1]}"
}

aur_expand() {
    # 展开一个已规划的包：查它的依赖，排进计划或记成官方源依赖
    local name="$1" base="${AUR_PKG_BASE[$1]}" srcinfo dep sat info=""
    local -a deps=() missing=() need=() dnames=()
    srcinfo="${AUR_BASE_DIR[$base]}/.SRCINFO"
    mapfile -t deps < <(aur_srcinfo "$srcinfo" "$name" \
        depends "depends_$AUR_ARCH" makedepends "makedepends_$AUR_ARCH" \
        checkdepends "checkdepends_$AUR_ARCH" | awk '!seen[$0]++')
    (( ${#deps[@]} )) || return 0
    # pacman -T 打印本机满足不了的依赖，全满足时什么也不打
    mapfile -t missing < <(pacman -T -- "${deps[@]}" || true)

    for dep in "${missing[@]}"; do
        [[ -n "$dep" ]] || continue
        if sat=$(aur_planned_satisfier "$dep"); then
            aur_add_edge "$name" "$sat"
        elif pacman -Sddp --print-format '%n' -- "$dep" >/dev/null 2>&1; then
            if ! grep -qxF -- "$dep" <<< "${AUR_BASE_REPO_DEPS[$base]}"; then
                AUR_BASE_REPO_DEPS[$base]+="$dep"$'\n'
            fi
        else
            need+=("$dep")
            aur_dep_split "$dep"
            dnames+=("$DEP_NAME")
        fi
    done
    (( ${#need[@]} )) || return 0

    if ! info=$(aur_rpc_info "${dnames[@]}"); then
        printf "${MSG[AUR_ERR_RPC]}\n" "$AUR_URL" >&2
        return 1
    fi
    for dep in "${need[@]}"; do
        # 同一批里前面的依赖可能已经把它带进来了
        if sat=$(aur_planned_satisfier "$dep"); then
            aur_add_edge "$name" "$sat"
            continue
        fi
        aur_pick_provider "$dep" "$name" "$info" || return 1
        aur_plan "$AUR_PICK_NAME" "$AUR_PICK_BASE" "$name" || return 1
        aur_add_edge "$name" "$AUR_PICK_NAME"
    done
    return 0
}

aur_toposort() {
    # 排出构建顺序 AUR_BASE_ORDER；遇到循环依赖时把其中一个记进 AUR_BAD，返回 1
    AUR_BASE_ORDER=()
    local -A state=()
    local b
    _aur_visit() {
        local v="$1" e
        state[$v]=1
        for e in ${AUR_BASE_EDGES[$v]}; do
            case "${state[$e]:-0}" in
                1) printf "${MSG[AUR_ERR_CYCLE]}\n" "$v" "$e" >&2; AUR_BAD[$v]=1; return 1 ;;
                0) _aur_visit "$e" || return 1 ;;
            esac
        done
        state[$v]=2
        AUR_BASE_ORDER+=("$v")
    }
    for b in "${AUR_BASE_LIST[@]}"; do
        if [[ "${state[$b]:-0}" == 0 ]]; then
            _aur_visit "$b" || return 1
        fi
    done
    return 0
}

aur_prune_plan() {
    # 从计划里去掉装不了的 pkgbase：AUR_BAD 里的、依赖它们的，以及只有它们才需要的依赖
    local b e changed=true
    local -a keep=() stack=()
    local -A seen=()
    while [[ "$changed" == true ]]; do
        changed=false
        for b in "${AUR_BASE_LIST[@]}"; do
            [[ -z "${AUR_BAD[$b]:-}" ]] || continue
            for e in ${AUR_BASE_EDGES[$b]}; do
                if [[ -n "${AUR_BAD[$e]:-}" ]]; then
                    AUR_BAD[$b]=1
                    changed=true
                    break
                fi
            done
        done
    done
    # 从还能装的目标包出发，走得到的才留下
    for b in "${AUR_BASE_LIST[@]}"; do
        if [[ -z "${AUR_BAD[$b]:-}" ]] && aur_base_is_target "$b"; then stack+=("$b"); fi
    done
    while (( ${#stack[@]} )); do
        b="${stack[-1]}"
        unset 'stack[-1]'
        [[ -z "${seen[$b]:-}" ]] || continue
        seen[$b]=1
        for e in ${AUR_BASE_EDGES[$b]}; do stack+=("$e"); done
    done
    for b in "${AUR_BASE_LIST[@]}"; do
        if [[ -n "${seen[$b]:-}" ]]; then keep+=("$b"); fi
    done
    AUR_BASE_LIST=("${keep[@]}")
}

aur_source_name() { if aur_is_vaur; then printf VAUR; else printf AUR; fi; }

aur_not_found() {
    # 用镜像时补一句：查不到不等于不存在，VAUR 会移除它判为不安全的包
    printf "${MSG[AUR_ERR_NOT_FOUND]}\n" "$1" >&2
    [[ "$AUR_URL" == "$AUR_OFFICIAL_URL" ]] || printf "\033[33m${MSG[AUR_NOT_ON_MIRROR]}\033[0m\n" "$AUR_URL" >&2
}

aur_resolve() {
    # aur_resolve TARGET...：规划要装的所有 AUR 包（含 AUR 依赖），结果在 AUR_BASE_* 里。
    # 某个包解析不了时只跳过它和依赖它的包（记进 AUR_UNRESOLVED），一个都装不了才返回 1。
    local info name base qi=0
    aur_reset_plan
    echo
    echo -e "\033[35m${MSG[AUR_RESOLVING]}\033[0m$*"
    if ! info=$(aur_rpc_info "$@"); then
        printf "${MSG[AUR_ERR_RPC]}\n" "$AUR_URL" >&2
        return 1
    fi
    for name in "$@"; do
        base=$(jq -r --arg n "$name" 'first(.[] | select(.Name == $n) | .PackageBase) // empty' <<< "$info")
        if [[ -z "$base" ]]; then
            aur_not_found "$name"
            continue
        fi
        AUR_IS_TARGET[$name]=1
        aur_plan "$name" "$base" "" || true
    done
    while (( qi < ${#AUR_QUEUE[@]} )); do
        name="${AUR_QUEUE[qi]}"
        aur_expand "$name" || AUR_BAD[${AUR_PKG_BASE[$name]}]=1
        qi=$((qi + 1))
    done
    aur_prune_plan
    until aur_toposort; do aur_prune_plan; done

    for name in "$@"; do
        base="${AUR_PKG_BASE[$name]:-}"
        if [[ -z "$base" || -n "${AUR_BAD[$base]:-}" ]]; then AUR_UNRESOLVED+=("$name"); fi
    done
    (( ${#AUR_BASE_LIST[@]} )) || return 1
    if (( ${#AUR_UNRESOLVED[@]} )); then
        printf "\033[33m${MSG[AUR_SKIP_UNRESOLVED]}\033[0m\n" "${AUR_UNRESOLVED[*]}"
    fi
    return 0
}

aur_base_is_target() {
    local n
    for n in ${AUR_BASE_NAMES[$1]}; do
        [[ -n "${AUR_IS_TARGET[$n]:-}" ]] && return 0
    done
    return 1
}

aur_base_label() {
    # 审查、报告里代表这个 pkgbase 的包名：优先用用户点名的那个
    local n
    for n in ${AUR_BASE_NAMES[$1]}; do
        [[ -n "${AUR_IS_TARGET[$n]:-}" ]] && { printf '%s' "$n"; return 0; }
    done
    n="${AUR_BASE_NAMES[$1]%% *}"
    printf '%s' "$n"
}

aur_print_plan() {
    # 构建计划画成依赖树：根是你选的包，下面是它要的 AUR 依赖；同一个包第二次出现时灰显。
    # 最后列出要从官方源装的依赖。
    local b row depth prefix base repeat label width=0 cols repo_deps=""
    local -a rows=() deps=()
    local -A shown=()
    # 行内用 \x1f 分隔：它不是空白字符，根节点的空前缀不会被 read 合并掉
    _aur_plan_walk() {
        # _aur_plan_walk PKGBASE DEPTH 本行前缀 子行前缀
        local v="$1" d="$2" pre="$3" kid_pre="$4" i n
        local -a kids=()
        if [[ -n "${shown[$v]:-}" ]]; then
            rows+=("$d"$'\x1f'"$pre"$'\x1f'"$v"$'\x1f'1)
            return 0
        fi
        shown[$v]=1
        rows+=("$d"$'\x1f'"$pre"$'\x1f'"$v"$'\x1f'0)
        read -r -a kids <<< "${AUR_BASE_EDGES[$v]}"
        n=${#kids[@]}
        for (( i = 0; i < n; i++ )); do
            if (( i == n - 1 )); then
                _aur_plan_walk "${kids[i]}" $((d + 1)) "${kid_pre}└─ " "${kid_pre}   "
            else
                _aur_plan_walk "${kids[i]}" $((d + 1)) "${kid_pre}├─ " "${kid_pre}│  "
            fi
        done
    }
    for b in "${AUR_BASE_LIST[@]}"; do
        aur_base_is_target "$b" && _aur_plan_walk "$b" 0 "" ""
    done

    _aur_plan_label() {
        # 要装的包名，和 pkgbase 不同名时（拆分包）后面带上 [pkgbase]
        local joined="${AUR_BASE_NAMES[$1]// /, }"
        if [[ "$joined" == "$1" ]]; then
            printf '%s' "$joined"
        else
            printf '%s [%s]' "$joined" "$1"
        fi
    }
    for row in "${rows[@]}"; do
        IFS=$'\x1f' read -r depth prefix base repeat <<< "$row"
        label=$(_aur_plan_label "$base")
        (( depth * 3 + ${#label} > width )) && width=$(( depth * 3 + ${#label} ))
    done

    echo

    printf "\033[35m%s (%d)\033[0m\n" "${MSG[AUR_PLAN_TITLE]}" "${#AUR_BASE_ORDER[@]}"
    for row in "${rows[@]}"; do
        IFS=$'\x1f' read -r depth prefix base repeat <<< "$row"
        label=$(_aur_plan_label "$base")
        if [[ "$repeat" == 1 ]]; then
            printf "   \033[90m%s%s\033[0m\n" "$prefix" "$label"
            continue
        fi
        # 包名加粗；拆分包的 [pkgbase] 灰显；版本号绿色并按列对齐
        local shown_names="${AUR_BASE_NAMES[$base]// /, }" tail=""
        [[ "$shown_names" == "$base" ]] || tail=" [$base]"
        printf "   \033[90m%s\033[0m\033[1m%s\033[0m\033[90m%s\033[0m%*s  \033[32m%s\033[0m\n" \
            "$prefix" "$shown_names" "$tail" $(( width - depth * 3 - ${#label} )) "" "${AUR_BASE_VERSION[$base]}"
    done

    for b in "${AUR_BASE_ORDER[@]}"; do
        repo_deps+="${AUR_BASE_REPO_DEPS[$b]:-}"
    done
    mapfile -t deps < <(printf '%s' "$repo_deps" | awk 'NF && !seen[$0]++')
    if (( ${#deps[@]} )); then
        cols=$(tput cols 2>/dev/null || echo 80)
        (( cols > 20 )) || cols=80
        echo
        printf "\033[35m%s (%d)\033[0m\n" "${MSG[AUR_PLAN_REPO]}" "${#deps[@]}"
        printf '%s  ' "${deps[@]}" | fold -s -w $(( cols - 4 )) | sed 's/^/   /; s/ *$//'
        printf '\n'
    fi
    return 0
}

aur_base_still_needed() {
    # 按「被依赖的在后」的顺序逐个决定时用：目标包，或者某个已决定要装的包依赖它
    local base="$1" b
    aur_base_is_target "$base" && return 0
    for b in "${AUR_BASE_LIST[@]}"; do
        case "${AUR_DECISION[$b]:-}" in
            reviewed|unreviewed)
                [[ " ${AUR_BASE_EDGES[$b]} " == *" $base "* ]] && return 0 ;;
        esac
    done
    return 1
}

aur_propagate_skips() {
    # 依赖没装上的包也装不了：按构建顺序往后传
    local b e
    for b in "${AUR_BASE_ORDER[@]}"; do
        case "${AUR_DECISION[$b]:-}" in reviewed|unreviewed) ;; *) continue ;; esac
        for e in ${AUR_BASE_EDGES[$b]}; do
            case "${AUR_DECISION[$e]:-}" in
                reviewed|unreviewed) ;;
                *)
                    AUR_DECISION[$b]=skip
                    printf "\033[33m${MSG[AUR_SKIP_DEP]}\033[0m\n" "$(aur_base_label "$b")" "$(aur_base_label "$e")"
                    break
                    ;;
            esac
        done
    done
    return 0
}

aur_drop_unneeded() {
    # 已经没有要装的包需要它的依赖，就不构建了。按构建顺序倒着看：先定依赖它的包，再定它自己
    local i b
    for (( i = ${#AUR_BASE_ORDER[@]} - 1; i >= 0; i-- )); do
        b="${AUR_BASE_ORDER[i]}"
        case "${AUR_DECISION[$b]:-}" in
            reviewed|unreviewed) aur_base_still_needed "$b" || AUR_DECISION[$b]=skip ;;
        esac
    done
    return 0
}

# --- 构建与安装 ---

aur_preflight() {
    # 构建前的环境检查：不能是 root、要有 git，没装 base-devel 时问一句
    local answer=""
    if (( EUID == 0 )); then
        echo -e "\033[31m${MSG[AUR_ERR_ROOT]}\033[0m" >&2
        return 1
    fi
    if ! command -v git >/dev/null 2>&1; then
        echo -e "\033[31m${MSG[AUR_ERR_NO_GIT]}\033[0m" >&2
        return 1
    fi
    if ! pacman -T base-devel >/dev/null 2>&1; then
        printf "\033[33m%s\033[0m" "${MSG[AUR_ASK_BASE_DEVEL]}"
        pac_read answer || answer=n
        case "${answer:-Y}" in
            y|Y|yes|YES) aur_pacman -S --needed base-devel || return 1 ;;
            *) return 1 ;;
        esac
    fi
    return 0
}

aur_pgp_keys() {
    # .SRCINFO 里 validpgpkeys 列出的公钥本机没有时，makepkg 校验签名会失败；问用户要不要导入
    local base="$1" k answer=""
    local -a missing=()
    while IFS= read -r k; do
        [[ -n "$k" ]] || continue
        gpg --list-keys -- "$k" >/dev/null 2>&1 || missing+=("$k")
    done < <(aur_srcinfo "${AUR_BASE_DIR[$base]}/.SRCINFO" "" validpgpkeys)
    (( ${#missing[@]} )) || return 0
    printf "\033[33m${MSG[AUR_PGP_ASK]}\033[0m\n" "$base"
    printf '   %s\n' "${missing[@]}"
    printf '%s' "${MSG[AUR_PGP_PROMPT]}"
    pac_read answer || answer=n
    case "${answer:-Y}" in
        y|Y|yes|YES) ;;
        *) return 1 ;;
    esac
    aur_gray "\$ gpg --recv-keys ${missing[*]}"
    if LC_ALL="$ORIGINAL_LANG" gpg --recv-keys -- "${missing[@]}"; then
        return 0
    fi
    # gpg 默认的 keys.openpgp.org 不发布没验证过邮箱的用户 ID，很多 AUR 上游的公钥在那里取不到
    aur_gray "\$ gpg --keyserver hkps://keyserver.ubuntu.com --recv-keys ${missing[*]}"
    if LC_ALL="$ORIGINAL_LANG" gpg --keyserver hkps://keyserver.ubuntu.com --recv-keys -- "${missing[@]}"; then
        return 0
    fi
    echo -e "\033[31m${MSG[AUR_PGP_FAIL]}\033[0m" >&2
    return 1
}

aur_srcdest_configured() {
    # 用户自己在 makepkg.conf 或环境里设了 SRCDEST 就尊重它
    [[ -n "${SRCDEST:-}" ]] && return 0
    local f
    for f in /etc/makepkg.conf /etc/makepkg.conf.d/*.conf \
        "${XDG_CONFIG_HOME:-$HOME/.config}/pacman/makepkg.conf" "$HOME/.makepkg.conf"; do
        [[ -r "$f" ]] && grep -qE '^[[:space:]]*SRCDEST=' "$f" && return 0
    done
    return 1
}

aur_build_one() {
    # 构建一个 pkgbase 并装上需要的包；失败返回 1
    local base="$1" dir="${AUR_BASE_DIR[$1]}" f n
    local -a files=() picked=() asdeps=() wanted=()
    read -r -a wanted <<< "${AUR_BASE_NAMES[$base]}"

    echo

    printf "\033[32m${MSG[AUR_BUILDING]}\033[0m\n" "$base"
    echo "----------------------------------------"
    aur_pgp_keys "$base" || return 1

    aur_gray "\$ cd $dir && makepkg -sf"
    if ! (
        cd "$dir" || exit 1
        # 源码按 pkgbase 分开缓存，下次构建（升级、-git 包）不用重新下载
        if ! aur_srcdest_configured; then
            export SRCDEST="${AUR_SRC_ROOT}/$base"
            mkdir -p -- "$SRCDEST"
        fi
        LC_ALL="$ORIGINAL_LANG" makepkg -sf
    ); then
        printf "\033[31m${MSG[AUR_BUILD_FAIL]}\033[0m\n" "$base" >&2
        return 1
    fi

    mapfile -t files < <(cd "$dir" && makepkg --packagelist 2>/dev/null)
    for f in "${files[@]}"; do
        [[ -f "$f" ]] || continue
        n=$(pacman -Qqp -- "$f" 2>/dev/null) || continue
        if [[ " ${wanted[*]} " == *" $n "* ]]; then
            picked+=("$f")
            # 新装的依赖记成「作为依赖安装」；已经装着的包保持原来的安装原因
            if [[ -z "${AUR_IS_TARGET[$n]:-}" || "${AUR_ASDEPS:-false}" == true ]] && ! pacman -Qq -- "$n" >/dev/null 2>&1; then
                asdeps+=("$n")
            fi
        fi
    done
    if (( ${#picked[@]} != ${#wanted[@]} )); then
        printf "\033[31m${MSG[AUR_PKG_MISSING]}\033[0m\n" "${AUR_BASE_NAMES[$base]}" >&2
        return 1
    fi

    aur_gray "\$ sudo pacman -U ${picked[*]}"
    if ! aur_pacman -U -- "${picked[@]}"; then
        printf "\033[31m${MSG[AUR_INSTALL_FAIL]}\033[0m\n" "${AUR_BASE_NAMES[$base]}" >&2
        return 1
    fi
    if (( ${#asdeps[@]} )); then
        aur_pacman -D --asdeps -- "${asdeps[@]}" >/dev/null || true
    fi
    return 0
}

aur_build_all() {
    # 按构建顺序构建 AUR_DECISION 为 reviewed / unreviewed 的 pkgbase。
    # 先一次装好所有官方源依赖，最后把只在构建时用到、现在没人需要的包列出来问要不要卸。
    local b e before after repo_deps
    local -a todo=() deps=() done_pkgs=() failed=("${AUR_UNRESOLVED[@]}") orphans=()
    local -A failed_set=()
    for b in "${AUR_BASE_ORDER[@]}"; do
        case "${AUR_DECISION[$b]:-}" in reviewed|unreviewed) todo+=("$b") ;; esac
    done
    (( ${#todo[@]} )) || return $(( ${#failed[@]} > 0 ))

    before=$(pacman -Qq | sort)

    repo_deps=""
    for b in "${todo[@]}"; do repo_deps+="${AUR_BASE_REPO_DEPS[$b]}"; done
    mapfile -t deps < <(printf '%s' "$repo_deps" | awk 'NF && !seen[$0]++')
    if (( ${#deps[@]} )); then
        echo
        echo -e "\033[32m${MSG[AUR_INSTALL_REPO_DEPS]}\033[0m${deps[*]}"
        echo "----------------------------------------"
        aur_gray "\$ sudo pacman -S --needed --asdeps ${deps[*]}"
        if ! aur_pacman -S --needed --asdeps -- "${deps[@]}"; then
            echo -e "\033[31m${MSG[AUR_REPO_DEPS_FAIL]}\033[0m" >&2
            return 1
        fi
    fi

    for b in "${todo[@]}"; do
        for e in ${AUR_BASE_EDGES[$b]}; do
            if [[ -n "${failed_set[$e]:-}" ]]; then
                printf "\033[33m${MSG[AUR_SKIP_DEP]}\033[0m\n" "$(aur_base_label "$b")" "$(aur_base_label "$e")"
                failed_set[$b]=1
                failed+=("${AUR_BASE_NAMES[$b]}")
                continue 2
            fi
        done
        if aur_build_one "$b"; then
            done_pkgs+=("${AUR_BASE_NAMES[$b]}")
        else
            failed_set[$b]=1
            failed+=("${AUR_BASE_NAMES[$b]}")
        fi
    done

    echo
    (( ${#done_pkgs[@]} )) && echo -e "\033[32m${MSG[AUR_DONE]}\033[0m${done_pkgs[*]}"
    (( ${#failed[@]} )) && echo -e "\033[31m${MSG[AUR_FAILED]}\033[0m${failed[*]}"

    after=$(pacman -Qq | sort)
    mapfile -t orphans < <(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after") |
        grep -vxF -e '' | comm -12 - <(pacman -Qdtq 2>/dev/null | sort) || true)
    if (( ${#orphans[@]} )); then
        echo
        echo -e "\033[36m${MSG[AUR_CLEANUP]}\033[0m${orphans[*]}"
        aur_gray "\$ sudo pacman -Rns ${orphans[*]}"
        aur_pacman -Rns -- "${orphans[@]}" || true
    fi
    (( ${#failed[@]} == 0 ))
}

# --- 升级 ---

aur_outdated() {
    # stdout：每行 "包名 本机版本 AUR版本"，只列 AUR 上有新版本的外来包；IgnorePkg 里的跳过。
    # AUR 上查不到的只有 "包名 本机版本" 两项；-debug 是构建时附带的，AUR 上本来就没有，不列
    local info name local_ver remote pat skip
    local -a names=() ignore=()
    local -A have=()
    while read -r name local_ver; do
        [[ -n "$name" ]] || continue
        have[$name]="$local_ver"
        names+=("$name")
    done < <(pacman -Qm)
    (( ${#names[@]} )) || return 0
    mapfile -t ignore < <(pacman-conf IgnorePkg 2>/dev/null || true)
    ignore+=("${AUR_IGNORE[@]:-}")   # 命令行上的 --ignore
    info=$(aur_rpc_info "${names[@]}") || return 1
    while IFS=$'\t' read -r name remote; do
        [[ -n "${have[$name]:-}" ]] || continue
        skip=false
        for pat in "${ignore[@]}"; do
            # shellcheck disable=SC2053
            [[ -n "$pat" && "$name" == $pat ]] && skip=true
        done
        [[ "$skip" == false ]] || continue
        if [[ -z "$remote" ]]; then
            [[ "$name" == *-debug ]] || printf '%s %s\n' "$name" "${have[$name]}"
        elif (( $(vercmp "$remote" "${have[$name]}") > 0 )); then
            printf '%s %s %s\n' "$name" "${have[$name]}" "$remote"
        fi
    done < <(jq -r '(.[] | [.Name, .Version]), (($ARGS.positional - map(.Name))[] | [., ""]) | @tsv' --args -- "${names[@]}" <<< "$info")
}

# --- pac -S / -Ss / -Sc 用到的查询和清理 ---

aur_in_repos() {
    # 官方源能不能提供这个目标：包名、软件组、provides、repo/包名 都算
    pacman -Sddp --noconfirm --print-format '%n' -- "$1" >/dev/null 2>&1 </dev/null
}

aur_search() {
    # aur_search QUIET TERM...：搜 AUR 的包名和描述，多个词要同时满足，按票数从高到低。没有结果返回 1
    local quiet="$1" term longest="" res err installed c_repo="" c_name="" c_ver="" c_tag="" c_off=""
    shift
    # RPC 一次只能搜一个词：用最长的去搜，其余的在本地筛
    for term in "$@"; do (( ${#term} > ${#longest} )) && longest="$term"; done
    if ! res=$(aur_curl --get --data-urlencode "by=name-desc" "$AUR_URL/rpc/v5/search/$(jq -rn --arg t "$longest" '$t | @uri')"); then
        printf "${MSG[AUR_ERR_RPC]}\n" "$AUR_URL" >&2
        return 1
    fi
    err=$(jq -r 'select(.type == "error") | .error' <<< "$res")
    if [[ -n "$err" ]]; then
        printf "${MSG[AUR_SEARCH_FAIL]}\n" "$err" >&2
        return 1
    fi
    if [[ -t 1 ]]; then
        c_repo=$'\033[1;35m' c_name=$'\033[0;1m' c_ver=$'\033[1;32m' c_tag=$'\033[1;36m' c_off=$'\033[0m'
    fi
    installed=$(pacman -Q)
    jq -r --arg quiet "$quiet" --rawfile inst <(printf '%s' "$installed") --arg label "${MSG[INSTALLED]}" --arg votes "${MSG[AUR_VOTES]}" \
        --arg cr "$c_repo" --arg cn "$c_name" --arg cv "$c_ver" --arg ct "$c_tag" --arg c0 "$c_off" '
        def clean: gsub("\\p{Cc}+"; " ");
        ($inst | split("\n") | map(split(" ") | {(.[0]): .[1]}) | add // {}) as $have
        | ($ARGS.positional | map(ascii_downcase)) as $terms
        | [ .results[] | ((.Name + " " + (.Description // "")) | ascii_downcase) as $text
            | select(all($terms[]; . as $t | $text | contains($t))) ]
        | if length == 0 then halt_error(1) else sort_by(-.NumVotes)[] end
        | if $quiet == "true" then .Name else
            "\($cr)aur/\($cn)\(.Name | clean) \($cv)\(.Version | clean)\($c0) (\($votes) \(.NumVotes))"
            + (if $have[.Name] then " \($ct)\($label)\($c0)" else "" end)
            + "\n    \((.Description // "") | clean)" end
    ' --args -- "$@" <<< "$res" 2>/dev/null
}

aur_clean_cache() {
    # aur_clean_cache ALL：问过以后清掉构建目录；ALL=true（-Scc）时连同下载的源码和包列表
    local all="$1" answer="" size p
    local -a paths=("$AUR_BUILD_ROOT") found=()
    [[ "$all" != true ]] || paths+=("$AUR_SRC_ROOT" "$CACHE_DIR"/aur_packages*.gz.txt)
    for p in "${paths[@]}"; do [[ -e "$p" ]] && found+=("$p"); done
    if (( ${#found[@]} == 0 )); then
        echo "${MSG[AUR_CLEAN_EMPTY]}"
        return 0
    fi
    size=$(du -shc -- "${found[@]}" 2>/dev/null | tail -n 1 | cut -f1)
    echo
    printf '%s\n' "${MSG[AUR_CLEAN_LIST]}"
    printf '   %s\n' "${found[@]}"
    # shellcheck disable=SC2059
    printf "\n${MSG[AUR_CLEAN_ASK]}" "$size"
    pac_read answer || answer=n
    case "${answer:-Y}" in y|Y|yes|YES) ;; *) return 0 ;; esac
    # Go 的模块缓存是只读目录，不先加上写权限删不掉
    chmod -R u+w -- "${found[@]}" 2>/dev/null || true
    rm -rf -- "${found[@]}"
}

# --- fzf 预览 ---

aur_preview() {
    # aur_preview PKG CACHE_DIR：fzf 预览里显示 AUR 包信息，同一次 pac 里查过的直接用缓存
    local pkg="$1" cache="$2/aur-info-$1.json" info
    aur_valid_name "$pkg" || return 0
    if [[ ! -s "$cache" ]]; then
        info=$(aur_rpc_info "$pkg") || { printf "${MSG[AUR_ERR_RPC]}\n" "$AUR_URL"; return 0; }
        { printf '%s' "$info" > "$cache"; } 2>/dev/null || true
    else
        info=$(< "$cache")
    fi
    jq -r --arg pkg "$pkg" --arg aur "$AUR_URL" --argjson L "${MSG[AUR_PREVIEW_LABELS]}" '
        def j: if . == null or . == [] then "-" elif type == "array" then join("  ") else tostring end;
        def d: if . == null then "-" else todate end;
        first(.[] | select(.Name == $pkg)) // empty
        | [ [$L.repo, "aur"], [$L.name, .Name], [$L.base, .PackageBase], [$L.version, .Version],
            [$L.desc, .Description], [$L.url, .URL], [$L.aur_url, "\($aur)/packages/\(.Name)"],
            [$L.license, (.License | j)], [$L.provides, (.Provides | j)], [$L.depends, (.Depends | j)],
            [$L.makedepends, (.MakeDepends | j)], [$L.optdepends, (.OptDepends | j)],
            [$L.conflicts, (.Conflicts | j)], [$L.maintainer, (.Maintainer // $L.orphan)],
            [$L.votes, (.NumVotes | tostring)], [$L.popularity, (.Popularity | tostring)],
            [$L.first, (.FirstSubmitted | d)], [$L.modified, (.LastModified | d)],
            [$L.outofdate, (.OutOfDate | d)] ]
        # 按显示宽度补齐标签（中日韩字符占两格），和 pacman -Si 的排版一致
        | (map(.[0] | explode | map(if . >= 11904 then 2 else 1 end) | add) | max) as $w
        | .[] | (.[0] | explode | map(if . >= 11904 then 2 else 1 end) | add) as $lw
        | "\(.[0])\(" " * ($w - $lw + 1)): \(.[1] // "-")"
    ' <<< "$info"
}
