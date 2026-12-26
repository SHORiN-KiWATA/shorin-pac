#!/usr/bin/env bash
# pacr 的列表：标出 VAUR 判定为不安全的软件包
source "$(dirname "$0")/lib.sh"
start_server
use_stubs
fake_sources
unset SHORIN_PAC_AUR_URL
PACR="$REPO_DIR/bin/pacr"
CACHE="$XDG_CACHE_HOME/shorin-pac"

mkdir "$WORK/bin"
cat > "$WORK/bin/pacman" <<'SH'
#!/usr/bin/env bash
case "$*" in
    "--color=never -Sl") echo "core sptest-riskylib 1.0-1" ;;
    "--color=never -Q") printf '%s 1.0-1\n' sptest-clean sptest-evil sptest-new sptest-riskylib ;;
    "-Qi sptest-"*) echo "Description : test" ;;
    *) exec /usr/bin/pacman "$@" ;;
esac
SH
chmod +x "$WORK/bin/pacman"
export PATH="$WORK/bin:$PATH"

rows() { grep -oE '(aur|core) +sptest.*' "$STUB_LOG.fzf" | sed 's/  */ /g; s/ $//' | paste -sd,; }
opened() {
    # opened：打开 pacr 再退出，输出读到的列表；FAKE_FZF_LIVE 另外模拟后台更新
    : > "$STUB_LOG.fzf"; rm -f "$STUB_LOG.step"
    FAKE_FZF_STEPS='^不选$' "$PACR" > /dev/null 2>&1 < /dev/null
}
plain_rows="aur sptest-clean 1.0-1,aur sptest-evil 1.0-1,aur sptest-new 1.0-1,core sptest-riskylib 1.0-1"
marked_rows="${plain_rows/sptest-evil 1.0-1/sptest-evil 1.0-1 [危险等级 9]}"

opened; is "还没有名单时照常列出" "$(rows)" "$plain_rows"
FAKE_FZF_LIVE=load opened
is "取到名单之后换成有标记的列表" "$(sed -n '/^换成新的列表/,$p' "$STUB_LOG.fzf" | grep -oE '^换成.*|sptest-evil +1.*' | sed 's/  */ /g' | paste -sd,)" "换成新的列表：reload-sync,sptest-evil 1.0-1 [危险等级 9]"
opened; is "只标不属于软件库的、不安全的软件包" "$(rows)" "$marked_rows"
FAKE_FZF_LIVE=load opened; hasnt "标记没有变化时不换列表" "$(cat "$STUB_LOG.fzf")" "换成新的列表"
echo "sptest-clean 3" > "$CACHE/aur_unsafe.txt"; touch -d '10 minutes ago' "$CACHE/aur_unsafe.txt"
FAKE_FZF_LIVE=load opened; hasnt "名单在一小时内不重新获取" "$(cat "$STUB_LOG.fzf")" "换成新的列表"
FAKE_FZF_LIVE=ctrl-r FZF_POS=3 opened; has "Ctrl+R 重新获取名单，光标跟着原来的包" "$(cat "$STUB_LOG.fzf")" "换成新的列表：track-current+reload-sync"
LC_ALL=en_US.UTF-8 opened; has "英文界面的标记" "$(rows)" "sptest-evil 1.0-1 [Danger level 9]"
SHORIN_PAC_AUR_URL=https://aur.archlinux.org opened; is "使用官方 AUR 时不标记" "$(rows)" "$plain_rows"

# --- 预览 ---
preview() { PACR_VAUR_UNSAFE='等级 %s' PACR_TMP="$WORK" "$PACR" --generate-data why "$1" | plain | paste -sd'|'; }
is "问不到原因时仍然显示等级" "$(FAKE_STATUS_DOWN=1 preview sptest-evil)" "等级 9|"
is "显示等级和原因" "$(preview sptest-evil)" "等级 9|- 安装时会运行远程脚本。|- 第二个原因|"
is "问过的不再问" "$(FAKE_STATUS_DOWN=1 preview sptest-evil)" "等级 9|- 安装时会运行远程脚本。|- 第二个原因|"

# --- 卸载 ---
rm -f "$STUB_LOG.step"; : > "$STUB_LOG"
FAKE_FZF_STEPS='sptest-evil' "$PACR" --no-clean > /dev/null 2>&1 < /dev/null
is "选中有标记的软件包时，卸载的名称正确" "$(cat "$STUB_LOG")" "sudo pacman -Rns sptest-evil"

# --- 残留检测 ---
for i in {1..300}; do mkdir -p "$XDG_CONFIG_HOME/sptest-evil-leftover-$i"; done
rm -f "$STUB_LOG.step"; : > "$STUB_LOG.fzf"
out=$(FAKE_FZF_STEPS='sptest-evil' "$PACR" --scan --no-ai 2>&1 < /dev/null); rc=$?
is "候选很多时不会中途退出" "$rc" 0
has "候选很多时只保留前 80 项" "$(plain <<< "$out")" "候选：80 项"
