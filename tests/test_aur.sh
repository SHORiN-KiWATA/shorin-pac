#!/usr/bin/env bash
# lib/aur.sh：依赖串、版本、.SRCINFO、RPC、依赖解析
source "$(dirname "$0")/lib.sh"
start_server
use_stubs
declare -A MSG
while IFS= read -r line; do eval "$line"; done < <(sed -n '/IS_CHINESE_LOCALE" == true/,/^else$/p' "$REPO_DIR/bin/pac" | grep -E '^ +MSG\[(AUR|UPG)_')
CACHE_DIR="$XDG_CACHE_HOME/shorin-pac" ORIGINAL_LANG=zh_CN.UTF-8
source "$REPO_DIR/lib/aur.sh"

yes_no() { if "$@"; then echo yes; else echo no; fi; }
is "同名且版本够" "$(yes_no aur_satisfies 'foo>=1.0' foo 1.2-1 '')" yes
is "同名但版本不够" "$(yes_no aur_satisfies 'foo>=2.0' foo 1.2-1 '')" no
is "provides 带版本" "$(yes_no aur_satisfies 'foo>=1.0' foo-git 0-1 'foo=1.5')" yes
is "不带版本的 provides 满足不了带版本的依赖" "$(yes_no aur_satisfies 'foo>=1.0' foo-git 0-1 foo)" no

cat > "$WORK/srcinfo" <<'SRC'
pkgbase = split
	pkgver = 1
	depends = common
	provides = base-provides

pkgname = split-a
	depends = only-a

pkgname = split-b
	depends =
SRC
is "拆分包自己的 depends 替换公共的" "$(aur_srcinfo "$WORK/srcinfo" split-a depends)" only-a
is "拆分包写了空 depends 就是没有依赖" "$(aur_srcinfo "$WORK/srcinfo" split-b depends)" ""
is "拆分包没写的键沿用公共的" "$(aur_srcinfo "$WORK/srcinfo" split-a provides)" base-provides

mapfile -t many < <(seq -f 'sptest-bulk%g' 1 450)
is "一次查 450 个包（结果远超 128 KB）" "$(aur_rpc_info "${many[@]}" 2>&1 | jq length 2>&1)" 450
is "查不到的包返回空列表" "$(aur_rpc_info sptest-does-not-exist)" "[]"

aur_resolve sptest-app > "$WORK/out" 2>&1
is "AUR 依赖排在前面构建" "${AUR_BASE_ORDER[*]}" "sptest-lib sptest-app"

aur_resolve sptest-clean sptest-nodep sptest-app > "$WORK/out" 2>&1
is "一个包解析失败，其他包继续" "$?:${AUR_BASE_ORDER[*]}" "0:sptest-clean sptest-lib sptest-app"
is "记下跳过了哪个" "${AUR_UNRESOLVED[*]}" sptest-nodep
has "说明跳过的原因" "$(plain < "$WORK/out")" "已跳过 sptest-nodep"

aur_resolve sptest-clean sptest-no-such-package > "$WORK/out" 2>&1
is "AUR 里没有的包也只跳过它" "$?:${AUR_BASE_ORDER[*]}:${AUR_UNRESOLVED[*]}" "0:sptest-clean:sptest-no-such-package"

aur_resolve sptest-cycle1 sptest-clean > "$WORK/out" 2>&1
is "循环依赖只跳过循环里的包" "$?:${AUR_BASE_ORDER[*]}:${AUR_UNRESOLVED[*]}" "0:sptest-clean:sptest-cycle1"

aur_resolve sptest-nodep > "$WORK/out" 2>&1
is "一个都装不了时返回失败" "$?" 1

aur_resolve sptest-riskyapp > "$WORK/out" 2>&1
AUR_DECISION=([sptest-riskyapp]=reviewed [sptest-riskylib]=skip [sptest-lib2]=reviewed)
aur_propagate_skips > /dev/null
aur_drop_unneeded
is "依赖没装上的包和它带来的其他依赖都不构建" "${AUR_DECISION[sptest-riskyapp]} ${AUR_DECISION[sptest-lib2]}" "skip skip"
