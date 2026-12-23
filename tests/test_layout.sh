#!/usr/bin/env bash
# 各个流程输出的版面：每一段（>> 标题、框、说明、提问、结果）前面空一行，只空一行；框的标题之后、框底之前各空一行；结尾没有空行；全角冒号后面没有空格。
# 想看每个流程的完整输出：LAYOUT_DUMP=目录 tests/test_layout.sh
source "$(dirname "$0")/lib.sh"
start_server
use_stubs
PAC="$REPO_DIR/bin/pac" PACR="$REPO_DIR/bin/pacr"
DUMP="${LAYOUT_DUMP:-$WORK/layout}"
mkdir -p "$DUMP" "$WORK/bin"

# 本机装了哪些 AUR 包是假的，其余查询用真的 pacman
cat > "$WORK/bin/pacman" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
    -Qm) printf '%s 0.5-1\n' sptest-clean sptest-lib ${EXTRA_AUR:-} ;;
    -Qmq) printf '%s\n' sptest-clean sptest-lib ${EXTRA_AUR:-} ;;
    *) exec /usr/bin/pacman "$@" ;;
esac
FAKE
chmod +x "$WORK/bin/pacman"
export PATH="$WORK/bin:$PATH"
fake_sources

SCENES=()
scene() {
    # scene 名称 [pty_run 的参数]... -- 命令：每个流程用自己的主目录，同时运行
    local name="$1"; shift
    (
        export HOME="$WORK/s/$name" TMPDIR="$WORK/s/$name/tmp" STUB_LOG="$WORK/s/$name.log"
        export XDG_CONFIG_HOME="$HOME/.config" XDG_CACHE_HOME="$HOME/.cache" XDG_DATA_HOME="$HOME/.local/share"
        mkdir -p "$TMPDIR" "$XDG_CONFIG_HOME/bash" "$XDG_CACHE_HOME/bash" "$XDG_DATA_HOME"
        cp -R "$WORK/home/.config/shorin-pac" "$XDG_CONFIG_HOME/"
        case "$name" in
            guide*) jq 'del(.selected, .providers)' "$WORK/home/.config/shorin-pac/config.json" > "$XDG_CONFIG_HOME/shorin-pac/config.json" ;;
        esac
        PAGER=true python3 "$TESTS_DIR/pty_run.py" -t 60 "$@" 2>&1 | plain | grep -v 'setlocale: LC_ALL' > "$DUMP/$name"   # 本机没有中文 locale 时的警告
    ) &
    SCENES+=("$!")
}
vaur() { SHORIN_PAC_AUR_URL='' scene "$@"; }
BASH_PKG='PKG: core bash 1'

vaur vaur-one -a '是否构建并安装' v -a '是否构建并安装' v -a '是否构建并安装' n -- "$PAC" -S sptest-clean
vaur vaur-many -a '是否构建并安装' y -- "$PAC" -S sptest-app sptest-clean
vaur vaur-unsafe -a '是否仍要安装 sptest-evil' n -- "$PAC" -S sptest-evil
vaur vaur-mixed -a '是否仍要安装 sptest-evil' n -a '是否审查？' y -a '是否安装' y -a '是否构建并安装' n -- "$PAC" -S sptest-evil sptest-lib2 sptest-clean
vaur vaur-dep -a '是否仍要安装 sptest-riskylib' n -- "$PAC" -S sptest-riskyapp
EXTRA_AUR="sptest-evil sptest-new sptest-gone" vaur vaur-upgrade -a '是否全部升级？' n -- "$PAC" -Sua
FAKE_VAUR_DOWN=1 vaur vaur-down -a '是否审查？' n -a '是否构建并安装' n -- "$PAC" -S sptest-clean
scene ai-off -a '是否构建并安装' y -- "$PAC" -S --no-ai sptest-clean sptest-binary
scene review-low -a '是否审查？' y -a '是否安装' y -- "$PAC" -S sptest-clean
scene review-many -a '是否审查？' y -a '是否仍要安装' n -a '是否安装' s -a '是否安装' y -- "$PAC" -S sptest-clean sptest-binary sptest-evil sptest-badreply
scene review-no -a '是否审查？' n -a '是否构建并安装' n -- "$PAC" -S sptest-clean
FAKE_FZF=$'PKG: aur sptest-clean -\nPKG: aur sptest-evil -' scene check-many -- "$PAC" --check
scene not-found -- "$PAC" -S --aur sptest-no-such
scene part-found -a '是否审查？' y -a '是否安装' y -- "$PAC" -S --aur sptest-no-such sptest-clean
scene upgrade -a '是否全部升级？' y -a '是否审查？' y -a '是否安装' y -- "$PAC" -Syu
scene upgrade-none -- "$PAC" -Sua --ignore sptest-clean,sptest-lib
FAKE_FZF=$'PKG: core bash 1\nPKG: aur sptest-clean -' scene tui-mixed -a '是否审查？' y -a '是否安装' y -- "$PAC"
FAKE_FZF="$BASH_PKG" scene tui-repo -- "$PAC"
FAKE_FZF="$BASH_PKG" scene remove -a '是否检测残留文件？' n -- "$PACR"
FAKE_FZF="$BASH_PKG" scene remove-clean -a '是否继续卸载？' n -- "$PACR" --clean
FAKE_FZF="$BASH_PKG" scene remove-scan -- "$PACR" --scan
FAKE_FZF='PKG: core sed 1' scene remove-nothing -a '是否继续卸载？' y -- "$PACR" --clean --no-ai
scene guide-no -a '是否启用 AI 功能？' n -a '是否构建并安装' n -- "$PAC" -S sptest-clean
scene clean -a '是否删除以上缓存' y -- "$PAC" -Scc --aur
scene config-show -- "$PAC" config show
wait "${SCENES[@]}"   # 不能等假服务器

for f in "$DUMP"/*; do
    out=$(cat "$f"; echo x); out="${out%$'\n'x}"
    name=$(basename "$f") bad=""
    [[ -n "$out" ]] || bad+="没有输出；"
    # 按 v 看完构建文件后在原来那一行重新提问，不算
    lines=$(awk '/^(>> |╭─|是否|软件包来自 VAUR|以下软件包来自 VAUR|AUR 软件包默认|AI 功能已关闭|已跳过：|已取消)/ && (NR == 1 || prev != "") && prev !~ /\[Y\/n\/v\] v$/ { print } { prev = $0 }' "$f")
    [[ -z "$lines" ]] || bad+="前面没有空行：$(sort -u <<< "$lines" | paste -sd '|')；"
    lines=$(awk '(prev ~ /^╭─/ && $0 != "│") || (/^╰─/ && prev != "│") || ($0 == "│" && prev == "│") { print } { prev = $0 }' "$f")
    [[ -z "$lines" ]] || bad+="框里的空行不对：$(sort -u <<< "$lines" | paste -sd '|')；"
    [[ "$out" != *$'\n' ]] || bad+="结尾有空行；"
    [[ "$out" != *$'\n\n\n'* ]] || bad+="连续两个空行；"
    [[ "$out" != *"： "* ]] || bad+="全角冒号后面有空格；"
    [[ "$out" != *超时* && "$out" != *留下的进程* ]] || bad+="没有正常结束；"
    if [[ -z "$bad" ]]; then ok "$name"; else bad "$name：$bad" "$out"; fi
done
