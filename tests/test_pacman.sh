#!/usr/bin/env bash
# pacman / yay / paru 式的用法：pac -S、-Syu、-Ss……
source "$(dirname "$0")/lib.sh"
start_server
use_stubs
PAC="$REPO_DIR/bin/pac"
run() { python3 "$TESTS_DIR/pty_run.py" -t 40 "$@" 2>&1 | plain; return "${PIPESTATUS[0]}"; }
built() { grep -oE 'in sptest-[a-z0-9]+' "$STUB_LOG" | cut -d' ' -f2 | sort | xargs; }
sudo_log() { grep '^sudo' "$STUB_LOG" | head -n 1; }
reset() { : > "$STUB_LOG"; }

# 查询用真的 pacman，只在「本机装了哪些 AUR 包」上作假
mkdir "$WORK/bin"
cat > "$WORK/bin/pacman" <<'SH'
#!/usr/bin/env bash
case "$*" in
    -Qm) printf '%s\n' "sptest-clean 0.5-1" "sptest-lib 1.0-1" "sptest-gone 1.0-1" "sptest-gone-debug 1.0-1" ;;
    "-Q -- sptest-lib") echo "sptest-lib 1.0-1" ;;
    -Qu*) echo "bash 1-1 -> 2-1" ;;
    *) exec /usr/bin/pacman "$@" ;;
esac
SH
chmod +x "$WORK/bin/pacman"
export PATH="$WORK/bin:$PATH"

# --- 交给 pacman 的 ---
reset; "$PAC" -Rns foo > /dev/null 2>&1
is "-Rns 交给 pacman" "$(cat "$STUB_LOG")" "sudo pacman -Rns -- foo"
reset; "$PAC" -U ./a.pkg.tar.zst --overwrite '*' > /dev/null 2>&1
is "带值的长选项不会当成包名" "$(cat "$STUB_LOG")" "sudo pacman -U --overwrite * -- ./a.pkg.tar.zst"
reset; out=$("$PAC" -Qq bash 2> /dev/null)
is "-Q 不需要 sudo" "$out:$(cat "$STUB_LOG")" "bash:"
"$PAC" -Q sptest-no-such > /dev/null 2>&1; is "退出码和 pacman 一样" "$?" 1
"$PAC" -Rns foo --aur > /dev/null 2>&1; is "--aur 用错地方时报错" "$?" 1

# --- 搜索、查询 ---
out=$("$PAC" -Ss sptest BINARY 2>&1); is "-Ss 找到了" "$?" 0
is "-Ss 多个词要同时满足" "$(grep -c '^aur/' <<< "$out")" 1
has "-Ss 的格式" "$out" "aur/sptest-binary 1.0-1 (得票 100)"
is "-Ssq 只打包名" "$("$PAC" -Ssq --aur sptest-binary)" sptest-binary
"$PAC" -Ss --aur sptest-no-such > /dev/null 2>&1; is "-Ss 没找到" "$?" 1
out=$("$PAC" -Si sptest-clean bash 2>&1); is "-Si 官方源和 AUR 的包一起查" "$?" 0
has "-Si 显示 AUR 的包" "$out" "shorin-pac test package"
out=$("$PAC" -Si sptest-no-such 2>&1); is "-Si 查不到" "$?" 1
has "用镜像时说明可能是镜像没有收录" "$out" "此软件包可能未被收录"
hasnt "-Si 查不到时没有多余的报错" "$out" "aur.sh"
is "-Qu 官方源和 AUR 都列" "$("$PAC" -Qu)" $'bash 1-1 -> 2-1\nsptest-clean 0.5-1 -> 1.0-1'
is "-Quqa 只列 AUR 的包名" "$("$PAC" -Quqa)" sptest-clean
"$PAC" -Qua --ignore sptest-clean > /dev/null 2>&1; is "--ignore 对 AUR 也有效" "$?" 1

# --- 安装、升级 ---
reset
out=$(run -a '[Y/n/m]' y -a '[Y/n]' y -- "$PAC" -S bash sptest-clean)
is "-S 官方源的交给 pacman" "$(sudo_log)" "sudo pacman -S -- bash"
is "-S 其余的从 AUR 构建" "$(built)" sptest-clean

reset
out=$("$PAC" -S --noconfirm sptest-clean sptest-evil sptest-misquote < /dev/null 2>&1)
is "--noconfirm 照样审查，中、高风险的不装" "$(built)" sptest-clean

reset; yes 2> /dev/null | "$PAC" -S sptest-evil > "$WORK/yes" 2>&1
has "yes | pac 会审查" "$(cat "$WORK/yes")" "高风险"
is "yes | pac 不算同意安装高风险的包" "$(built)" ""

reset; "$PAC" -S --needed --noconfirm sptest-lib sptest-clean > "$WORK/needed" 2>&1 < /dev/null
is "--needed 跳过已经是最新版本的" "$(built)" sptest-clean

reset; echo "sptest-clean" | "$PAC" -S --noconfirm - > /dev/null 2>&1
is "-S - 从标准输入读包名" "$(built)" sptest-clean

reset; "$PAC" -Syu --noconfirm > /dev/null 2>&1 < /dev/null
is "-Syu 先升级官方源" "$(sudo_log)" "sudo pacman -Syu --noconfirm"
is "-Syu 再升级 AUR" "$(built)" sptest-clean
reset; FAKE_SUDO_RC=1 "$PAC" -Syu --noconfirm > /dev/null 2>&1 < /dev/null
is "官方源没有升级成功时不动 AUR" "$?:$(built)" "1:"
reset; "$PAC" -Sua --noconfirm > /dev/null 2>&1 < /dev/null
hasnt "-Sua 不升级官方源" "$(cat "$STUB_LOG")" "-Su"
is "-Sua 升级 AUR" "$(built)" sptest-clean
is "升级时列出 AUR 中没有的软件包" "$("$PAC" -Sua --noconfirm 2>&1 < /dev/null | plain | grep '^警告')" "警告：不在 AUR 中的软件包：sptest-gone"
hasnt "--ignore 的软件包不提示" "$("$PAC" -Sua --noconfirm --ignore sptest-gone 2>&1 < /dev/null)" "不在 AUR 中"
hasnt "-Qu 不提示" "$("$PAC" -Qua 2>&1)" "不在 AUR 中"
