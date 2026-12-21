#!/usr/bin/env bash
# AUR 审查：用 pac --check 走完克隆、取证、AI、定级、报告；AI 的回答是假服务器写好的
source "$(dirname "$0")/lib.sh"
start_server
use_stubs
pac() { "$REPO_DIR/bin/pac" "$@" < /dev/null 2>&1 | plain; }
result() { grep -E "风险 $1 |^│ $1  " <<< "$out"; }

select_aur sptest-clean sptest-evil sptest-misquote sptest-new sptest-binary sptest-bigfile sptest-hiddenhost sptest-truncated
out=$(pac --check)
is "低风险的合成一框" "$(sed -n '/╭─ 🟢低风险 3 个包/,/╰─/p' <<< "$out" | grep -oE '^│ sptest-[a-z]+' | sort | xargs)" "│ sptest-binary │ sptest-clean │ sptest-truncated"
has "curl | sh：高风险" "$(result sptest-evil)" "高风险"
has "引用对不上原文的恶意发现降为一处可疑：中风险" "$(result sptest-misquote)" "中风险"
has "新包重新打包二进制：中风险" "$(result sptest-new)" "中风险"
has ".SRCINFO 里没有的下载地址由 pac 查出来" "$out" "hidden.example 没有出现在 AUR 网页展示的信息"
has "附带文件太大：中风险" "$(result sptest-bigfile)" "中风险"
has "附带文件太大：报告里写明是哪个文件" "$out" "config.x86_64 (317KB) 文件太大，只审查了开头和结尾"
has "git 历史被截断时报告里写明" "$out" "git 历史不完整"
is "报告按高、中、低风险排列" "$(grep -oE '╭─ .*风险' <<< "$out" | uniq | sed 's/^╭─ //' | xargs)" "🔴高风险 🟡中风险 🟢低风险"
widest=$(python3 -c 'import sys, unicodedata as u
print(max(sum(2 if u.east_asian_width(c) in "WF" else 1 for c in line.rstrip("\n")) for line in sys.stdin if line[0] in "╭│╰"))' <<< "$out")
is "框里的长句子会换行，每行不超过 90 列" "$(( widest > 60 && widest <= 90 ))" 1
has "--check 不安装" "$out" "审查完成，未执行安装"
is "--check 没有调用 sudo" "$(cat "$STUB_LOG")" ""

big=$(jq -c 'select(.package == "sptest-bigfile") | .evidence.files[] | select(.path == "config.x86_64")' "$WORK/server/ai.log")
is "大文件送审的是开头和结尾" "$(jq -r '[.truncated, (.content | startswith("CONFIG_BEGIN")), (.content_end | endswith("CONFIG_END=y\n"))] | join(" ")' <<< "$big")" "true true true"
is "API key 正确送到" "$(jq -r .auth "$WORK/server/ai.log" | sort -u)" "Bearer $TEST_KEY"

select_aur sptest-bigpkgbuild sptest-badreply sptest-clean
out=$(pac --check)
has "PKGBUILD 太大时算审查失败，不会只看一部分" "$out" "PKGBUILD ("
has "AI 回答不是 JSON 时算审查失败" "$out" "AI 返回的内容不是有效的 JSON"
has "同一批里其他包照常审查" "$(result sptest-clean)" "低风险"
has "有失败项时说明" "$out" "AUR 审查存在失败项"

# 并行：四个包各要 2 秒，一个一个来至少 8 秒
: > "$WORK/server/ai.log"
select_aur sptest-slow1 sptest-slow2 sptest-slow3 sptest-slow4
"$REPO_DIR/bin/pac" --check < /dev/null > "$WORK/slow" 2>&1 &
leaked=no
while kill -0 $! 2>/dev/null; do
    # 用 bash 自己比较：交给 grep 的话，key 会出现在 grep 的命令行里
    [[ "$(cat /proc/[0-9]*/cmdline 2>/dev/null | tr '\0' ' ')" == *"$TEST_KEY"* ]] && leaked=yes
    sleep 0.1
done
is "同时审查四个包" "$(jq -s 'map(.concurrent) | max' "$WORK/server/ai.log")" 4
is "API key 没有出现在进程列表里" "$leaked" no

# 中断：审查到一半按 Ctrl+C，后台任务和临时目录都不能留下
python3 "$TESTS_DIR/pty_run.py" -t 20 -a 正在审查 ^C -- "$REPO_DIR/bin/pac" --check > "$WORK/int" 2>&1
is "审查时按 Ctrl+C 立刻退出，不留进程" "$?" 130
is "审查时按 Ctrl+C 不留临时目录" "$(ls "$TMPDIR")" ""
