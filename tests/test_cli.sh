#!/usr/bin/env bash
# 选项、装不装的决定、某一步失败时其余的继续、pacr
source "$(dirname "$0")/lib.sh"
start_server
use_stubs
run() { python3 "$TESTS_DIR/pty_run.py" -t 40 "$@" 2>&1 | plain; return "${PIPESTATUS[0]}"; }
built() { grep -oE 'in sptest-[a-z0-9]+' "$STUB_LOG" | cut -d' ' -f2 | tr '\n' ' '; }

out=$("$REPO_DIR/bin/pac" -x 2>&1); is "不认识的选项报错" "$?" 1
out=$("$REPO_DIR/bin/pacr" -Rns foo 2>&1); is "pacr -Rns 报错" "$?" 1
out=$("$REPO_DIR/bin/pac" --help 2>&1); is "pac --help 正常" "$?" 0
has "帮助是中文" "$out" "搜索并安装软件包"
out=$(LC_ALL=en_US.UTF-8 "$REPO_DIR/bin/pac" --help 2>&1); hasnt "英文帮助里没有中文" "$(LC_ALL=C.UTF-8 grep -P "[\x{4e00}-\x{9fff}]" <<< "$out")" "，"
has "英文帮助是英文" "$out" "Search and install packages"

# 官方源那一步失败，后面的 Flatpak 和 AUR 照样处理，最后退出码是 1
export FAKE_FZF=$'PKG: extra foo 1\nFLTK: flathub App org.example.App\nPKG: aur sptest-clean -'
: > "$STUB_LOG"
out=$(FAKE_SUDO_RC=1 run -a '[Y/n/m]' y -a '[Y/n] ' y -- "$REPO_DIR/bin/pac"); is "官方源失败后最终退出码是 1" "$?" 1
has "官方源失败后说明会继续" "$out" "此步骤未完成，继续安装其余软件包"
has "官方源失败后仍然安装 Flatpak" "$(cat "$STUB_LOG")" "flatpak install org.example.App"
has "官方源失败后仍然构建 AUR 包" "$(built)" "sptest-clean"

# 多个包只问一次要不要审查；低风险的一起问，中、高风险的逐个问
select_aur sptest-clean sptest-binary sptest-evil
: > "$STUB_LOG"
out=$(run -a '[Y/n/m]' y -a '[y/N]' '' -a '[Y/n/s]' '' -- "$REPO_DIR/bin/pac")
is "只问一次要不要审查" "$(grep -cF '[Y/n/m]' <<< "$out")" 1
is "回车：低风险的装，高风险的不装" "$(built | tr ' ' '\n' | sort | xargs)" "sptest-binary sptest-clean"

: > "$STUB_LOG"
out=$(run -a '[Y/n/m]' y -a '[y/N]' y -a '[Y/n/s]' n -- "$REPO_DIR/bin/pac")
is "高风险输入 y、低风险输入 n" "$(built | xargs)" "sptest-evil"

: > "$STUB_LOG"
out=$(run -a '[Y/n/m]' y -a '[y/N]' n -a '[Y/n/s]' s -a '是否安装 sptest-binary？[Y/n]' n -a '是否安装 sptest-clean？[Y/n]' y -- "$REPO_DIR/bin/pac")
is "s：逐个选择" "$(built | xargs)" "sptest-clean"

# 有风险的依赖不装时，需要它的包和它带来的其他依赖都不装，也不再问
select_aur sptest-riskyapp
: > "$STUB_LOG"
out=$(run -a '[Y/n/m]' y -a '[y/N]' n -- "$REPO_DIR/bin/pac")
is "依赖不装，需要它的包也不构建" "$(built | xargs)" ""
has "说明为什么跳过" "$out" "已跳过 sptest-riskyapp：依赖 sptest-riskylib 未安装"

# 没有终端可以回答时一个都不能装
select_aur sptest-clean
: > "$STUB_LOG"
"$REPO_DIR/bin/pac" < /dev/null > /dev/null 2>&1
is "读不到输入时不会不经审查就构建" "$(built)" ""

# 关掉 AI：逐个问，v 可以看构建文件
: > "$STUB_LOG"
out=$(PAGER="cat" run -a '[Y/n/v]' v -a "pkgname=sptest-clean" '' -- "$REPO_DIR/bin/pac" --no-ai)
has "--no-ai 时 v 能看到 PKGBUILD" "$out" "pkgdesc='shorin-pac test package'"
is "--no-ai 时回车就构建" "$(built | xargs)" "sptest-clean"

# pacr 扫描时按 Ctrl+C：立刻退出，不重试、不报找不到临时文件
export FAKE_FZF='PKG: core bash 1'
out=$(run -t 20 -a 'Mock · m' ^C -- "$REPO_DIR/bin/pacr" --scan); is "pacr 扫描时按 Ctrl+C 立刻退出，不留进程" "$?" 130
hasnt "pacr 按 Ctrl+C 后不再重试" "$out" "正在重试"
hasnt "pacr 按 Ctrl+C 后不报错" "$out" "没有那个文件或目录"
is "pacr 按 Ctrl+C 后不留临时目录" "$(ls "$TMPDIR")" ""

# 残留文件：高置信度的默认选中
mkdir -p "$HOME/.config/bash" "$HOME/.cache/bash"
: > "$STUB_LOG.fzf"
out=$(FAKE_FZF='PKG: core bash 1' run -a '[Y/n]' n -- "$REPO_DIR/bin/pacr" --scan)
high=$(grep -oE 'load:[^ ]*' "$STUB_LOG.fzf")
has "--scan 的列表不提卸载" "$(cat "$STUB_LOG.fzf")" "Enter:检测残留"
hasnt "--scan 结束后不说要清理" "$out" "卸载后"
is "只默认选中高置信度的残留文件" "$(grep -oE 'pos\([0-9]+\)' <<< "$high" | wc -l)" 1
