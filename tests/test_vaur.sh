#!/usr/bin/env bash
# 默认使用 VAUR：软件包列表，安装 VAUR 有的软件包
source "$(dirname "$0")/lib.sh"
start_server
use_stubs
fake_sources
unset SHORIN_PAC_AUR_URL
PAC="$REPO_DIR/bin/pac"
CONFIG="$XDG_CONFIG_HOME/shorin-pac/config.json"
CACHE="$XDG_CACHE_HOME/shorin-pac"
AI_LOG="$WORK/server/ai.log"; touch "$AI_LOG"
run() { python3 "$TESTS_DIR/pty_run.py" -t 40 "$@" 2>&1 | plain; return "${PIPESTATUS[0]}"; }
built() { grep -oE 'in sptest-[a-z0-9]+' "$STUB_LOG" | cut -d' ' -f2 | sort | xargs; }
asked() { wc -l < "$AI_LOG"; }
reset() { : > "$STUB_LOG"; before=$(asked); }

until_true() { local i; for (( i = 0; i < 200; i++ )); do "$@" && return 0; sleep 0.1; done; return 1; }
idle() { flock -n "$CACHE/list.lock" true; }   # 后台没有在更新

# --- 软件包列表 ---
listed() {
    # listed 参数...：打开列表，列出几个 AUR 软件包的来源和标记
    : > "$STUB_LOG.fzf"; rm -f "$STUB_LOG.step"
    FAKE_FZF_STEPS='^不选$' "$PAC" "$@" > /dev/null 2>&1 < /dev/null
    grep -E ' sptest-(clean|evil|new|lib2) ' "$STUB_LOG.fzf" | awk '{ line = $2 " " $3; for (i = 4; i <= NF; i++) if ($i != "-") line = line " " $i; print line }' | sort | paste -sd,
}
all="aur sptest-evil [危险等级 9],aur sptest-lib2 [未审查],aur sptest-new [未审查],vaur sptest-clean"
is "列表合并两个源，标出危险等级和未审查" "$(listed)" "$all"
is "标记和版本号从同一列开始" "$(grep -E ' sptest-(clean|evil|new) ' "$STUB_LOG.fzf" | plain | LC_ALL=C awk '{ sub(/ (-|\[).*/, ""); sub(/.*sptest/, "sptest"); print length($0) }' | sort -u | wc -l)" 1
is "名单按页取全" "$(cat "$CACHE/aur_unsafe.txt" | xargs)" "sptest-evil 9 sptest-riskylib 2"
official="aur sptest-clean,aur sptest-evil,aur sptest-lib2,aur sptest-new"
is "使用官方 AUR 时没有标记" "$(listed --aururl https://aur.archlinux.org)" "$official"
rm -rf "$CACHE"
is "从未连上 VAUR 时只列官方 AUR 的" "$(FAKE_VAUR_DOWN=1 listed)" "$official"
listed > /dev/null; until_true idle
is "恢复之后又能标记" "$(listed)" "$all"
is "-Ss 也标出来源" "$("$PAC" -Ss --aur sptest-evil | head -n 1)" "aur/sptest-evil 1.0-1 (得票 100) [危险等级 9]"
out=$("$PAC" -Si sptest-evil)
has "-Si 说明不安全的原因" "$out" "- 安装时会运行远程脚本。"
hasnt "VAUR 有的不说明" "$("$PAC" -Si sptest-clean)" "VAUR 判定"

# --- 做好的列表存下来，下次直接用 ---
export FAKE_CURL_LOG="$WORK/curl.log"
requests() { grep -cE 'packages' "$FAKE_CURL_LOG"; }
saved() { [[ -s "$CACHE/list.all.txt" ]]; }
listed_live() { FAKE_FZF_LIVE="${1:-load}" listed > /dev/null; sed -n '/^换成新的列表/,$p' "$STUB_LOG.fzf" | grep -oE '^换成.*| sptest-clean ' | xargs; }
rm -rf "$CACHE"; : > "$FAKE_CURL_LOG"
FAKE_FZF_QUIT=1 "$PAC" > /dev/null 2>&1 < /dev/null
until_true saved; is "没等列表读完就关掉，仍然会做完存下来" "$?:$(requests)" "0:4"
: > "$FAKE_CURL_LOG"
is "再打开时直接用，不重新获取" "$(listed):$(requests)" "$all:0"
is "没有变化时不换列表" "$(listed_live):$(requests)" ":0"
is "换了语言会重新生成，但不重新获取" "$(LC_ALL=en_US.UTF-8 listed):$(requests)" "aur sptest-evil [Danger level 9],aur sptest-lib2 [Not reviewed],aur sptest-new [Not reviewed],vaur sptest-clean:0"
# 假装上次的列表里还没有 sptest-clean
old_list() {
    until_true idle
    sed -i '/^sptest-clean$/d' "$CACHE"/aur_packages*.txt; rm -f "$CACHE/list.all.txt"
    listed > /dev/null; until_true saved
    touch -d '2 hours ago' "$CACHE"/aur_*.txt
}
old_list
is "超过一小时先显示已有的列表" "$(listed)" "${all%,*}"
until_true idle; is "同时在后台更新，下次打开就是新的" "$(listed)" "$all"
old_list
is "更新好了就换成新的列表" "$(listed_live)" "换成新的列表：reload-sync sptest-clean"
old_list
is "光标移开过第一行时跟着原来的包" "$(FZF_POS=5 listed_live)" "换成新的列表：track-current+reload-sync sptest-clean"
old_list
is "Ctrl+R 在后台重新获取，做好了再换" "$(listed_live ctrl-r)" "换成新的列表：reload-sync sptest-clean"
until_true idle; : > "$FAKE_CURL_LOG"
is "Ctrl+R 没有变化时不换列表，但一定重新获取" "$(listed_live ctrl-r):$(requests)" ":4"
has "Ctrl+R 做完后可以再按" "$(grep 后台做完 "$STUB_LOG.fzf")" "rebind(ctrl-r)+change-border-label()"
until_true idle; truncate -s -5 "$CACHE/list.all.txt"
is "存下来的列表不完整时重新生成" "$(listed)" "$all"
: > "$FAKE_CURL_LOG"; listed --refresh > /dev/null; is "--refresh 重新获取" "$(requests)" 4
until_true idle; "$PAC" --aururl https://aur.archlinux.org > /dev/null 2>&1 < /dev/null; rm -f "$CACHE/aur_unsafe.txt"
is "不换成别的地址的列表" "$(FAKE_STATUS_DOWN=1 listed_live)" ""
# 有 remote、实时查询失败，但有缓存
cat > "$WORK/sources/flatpak" <<'SH'
#!/usr/bin/env bash
case "$*" in
    remotes*) echo flathub ;;
    *remote-ls*--cached*) printf 'flathub\torg.example.App\tExample App\n' ;;
    *remote-ls*) exit 1 ;;
esac
SH
chmod +x "$WORK/sources/flatpak"
old_list
is "Flatpak 刷新失败时，Ctrl+R 仍然换成新的 AUR 列表" "$(listed_live ctrl-r)" "换成新的列表：reload-sync sptest-clean"
has "并保留缓存里的 Flatpak" "$(plain < "$CACHE/list.all.txt")" "org.example.App"
rm -f "$WORK/sources/flatpak"
unset FAKE_CURL_LOG

# --- 预览 ---
eval "$(sed -n '/^AWK_PREVIEW=/,/^}'"'"'$/p' "$PAC")"
is "pacman 的属性名仍然染色" "$(printf '\033[0;1m名字 :\033[0m bash\n' | awk -v c=C -v r=R "$AWK_PREVIEW")" "C名字 :R"$'\033[0m bash'
is "VAUR 的判定不当成属性名" "$(printf '\033[31mVAUR：不安全\033[0m\n' | awk -v c=C -v r=R "$AWK_PREVIEW")" $'\033[31mVAUR：不安全\033[0m'

# --- VAUR 有的 ---
reset; out=$(run -a '是否构建并安装' y -- "$PAC" -S sptest-clean)
has "第一次说明默认使用 VAUR" "$out" "pac config aur official"
has "VAUR：说明已经过审查" "$out" "已经过 AI 审查"
is "VAUR：不请求 AI，确认后安装" "$(asked):$(built)" "$before:sptest-clean"
has "VAUR 有的从 VAUR 下载" "$out" "git clone https://vaur.butterfly.so/sptest-clean.git"
reset; out=$(run -a '个 AUR 软件包？' y -- "$PAC" -S sptest-clean sptest-binary)
is "多个软件包只确认一次" "$(grep -c '是否构建并安装' <<< "$out"):$(asked):$(built)" "1:$before:sptest-binary sptest-clean"
hasnt "只说明一次" "$out" "pac config aur official"
reset; out=$(run -a '个 AUR 软件包？' n -- "$PAC" -S sptest-clean sptest-binary); is "选 n 时都不安装" "$(built)" ""
out=$(PAGER="cat" run -a '个 AUR 软件包？' v -a '个 AUR 软件包？' n -- "$PAC" -S sptest-clean sptest-binary)
is "输入 v 显示每个软件包的构建文件" "$(grep -cE '^pkgname=.?sptest-(clean|binary)' <<< "$out")" 2
reset; out=$(run -a '是否审查？' '' -a '是否安装' n -- "$PAC" -S --ai mock sptest-clean)
is "使用 --ai 时仍然审查" "$(( $(asked) > before ))" 1
