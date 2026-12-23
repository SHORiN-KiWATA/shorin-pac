#!/usr/bin/env bash
# 换 AUR 源、清缓存，以及首次使用 AI 时的引导
source "$(dirname "$0")/lib.sh"
start_server
use_stubs
PAC="$REPO_DIR/bin/pac"
CONFIG="$XDG_CONFIG_HOME/shorin-pac/config.json"
run() { python3 "$TESTS_DIR/pty_run.py" -t 40 "$@" 2>&1 | plain; return "${PIPESTATUS[0]}"; }
built() { grep -oE 'in sptest-[a-z0-9]+' "$STUB_LOG" | cut -d' ' -f2 | sort | xargs; }
reset() { : > "$STUB_LOG"; }

# --- 换源、清缓存：yay 的命令能直接照搬 ---
url="$SHORIN_PAC_AUR_URL"
unset SHORIN_PAC_AUR_URL
cache="$XDG_CACHE_HOME/shorin-pac"
mkdir -p "$cache/sources/x/ro" "$cache/build"
touch "$cache/sources/x/ro/f" "$cache/keep"
chmod 555 "$cache/sources/x/ro"
reset; out=$(yes 2> /dev/null | "$PAC" -Scc --aur --save --aururl "$url" --aurrpcurl "$url/rpc" 2>&1)
is "--save 保存 AUR 地址" "$(jq -r .aur_url "$CONFIG")" "$url"
is "-Scc --aur 只清 AUR 的缓存" "$(ls "$cache"):$(cat "$STUB_LOG")" "keep:"
is "之后就用保存的地址" "$("$PAC" -Ssq --aur sptest-binary)" sptest-binary
"$PAC" --save --aururl "$url/nothing" > /dev/null 2>&1; is "地址不能用时报错" "$?" 1
is "地址不能用时不保存" "$(jq -r .aur_url "$CONFIG")" "$url"
"$PAC" -Ss x --aururl "$url" --aurrpcurl https://other.example/rpc > /dev/null 2>&1; is "RPC 和 AUR 地址不一致时报错" "$?" 1
"$PAC" config aur official > /dev/null 2>&1; is "选了官方 AUR 也保存下来，不会变回默认" "$(jq -r .aur_url "$CONFIG"):$("$PAC" config aur < /dev/null)" "https://aur.archlinux.org:https://aur.archlinux.org"
is "--aurrpcurl 和正在使用的地址比较" "$("$PAC" -Ssq zz-none --aurrpcurl https://aur.archlinux.org/rpc 2>&1 | grep -c aurrpcurl)" 0
jq 'del(.aur_url)' "$CONFIG" > "$CONFIG.new" && mv "$CONFIG.new" "$CONFIG"
is "默认使用 VAUR" "$("$PAC" config aur < /dev/null)" "https://vaur.butterfly.so"
export SHORIN_PAC_AUR_URL="$url"

# --- 首次使用 AI 时的引导 ---
# 用假的 claude，不去碰本机装的 AI 命令行
mkdir "$WORK/bin"
printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/claude"; chmod +x "$WORK/bin/claude"
# 本机没有任何 AI 命令行：PATH 里只留测试要用的命令
mkdir "$WORK/noai"
ln -s /usr/bin/* "$WORK/noai/"
(cd "$WORK/noai" && rm -f opencode claude codex agy litemiyu miyu)
NOAI_PATH="$TESTS_DIR/stubs:$WORK/noai"
AI_PATH="$WORK/bin:$NOAI_PATH"
fresh() { jq -n --arg p "${1:-}" '{version: 1, selected: {provider: $p, model: ""}, ai_enabled: true, import_miyu: false, providers: []}' > "$CONFIG"; }
state() { jq -c '[.ai_enabled, .ai_setup_done]' "$CONFIG"; }
SYS_PATH="$PATH"
export PATH="$AI_PATH"

fresh; reset
out=$(run -a '是否启用 AI 功能？' n -a '[Y/n/v]' y -- "$PAC" -S sptest-clean)
has "首次使用时询问是否启用" "$out" "是否启用 AI 功能？"
has "提问前写明风险" "$out" "AUR 软件包由用户上传，可能存在安全风险。"
has "提问前写明选 n 的后果" "$out" "选择 n 将关闭 AI 功能"
is "n：关闭 AI" "$(state)" "[false,true]"
is "关闭后由用户确认构建" "$(built)" sptest-clean
out=$(run -a '[Y/n/v]' n -- "$PAC" -S sptest-clean)
hasnt "只询问一次" "$out" "是否启用 AI 功能？"

fresh; reset
out=$(run -a '是否启用 AI 功能？' ^C -- "$PAC" -S sptest-clean)
is "Ctrl+C：什么都不保存" "$(state)" "[true,null]"

fresh public; reset
out=$(run -a '是否启用 AI 功能？' n -a '[Y/n/v]' n -- "$PAC" -S sptest-clean)
has "旧配置里的 public 当作没有选过" "$out" "是否启用 AI 功能？"

fresh; reset
out=$(run -a '是否启用 AI 功能？' x -a '是否启用 AI 功能？' '' -a '是否启用 AI 功能？' ^C -- "$PAC" -S sptest-clean)
is "输入有误，或按 Esc 取消配置：重新询问，不会关闭 AI" "$(grep -c '是否启用 AI 功能？' <<< "$out"):$(state)" "3:[true,null]"

fresh; reset
out=$(PATH="$NOAI_PATH" run -a '是否启用 AI 功能？' n -a '[Y/n/v]' y -- "$PAC" -S sptest-clean)
is "没有可用的供应商时选 n：关闭 AI" "$(state):$(built)" "[false,true]:sptest-clean"

# 配置供应商和模型：选供应商 → 密钥 → 选模型
steps() { : > "$STUB_LOG.fzf"; rm -f "$STUB_LOG.step"; FAKE_FZF_STEPS=$(printf '%s\n' "$@"); export FAKE_FZF_STEPS; }
picked() { jq -c '[.selected.provider, .selected.model]' "$CONFIG"; }

fresh; reset; steps 自定义 'OpenAI Chat' '^m2'
# 密钥不能出现在任何进程的命令行里
( while [[ ! -e "$WORK/scan.stop" ]]; do
    [[ "$(cat /proc/[0-9]*/cmdline 2>/dev/null | tr '\0' ' ')" != *"$TEST_KEY"* ]] || echo yes > "$WORK/leaked"
    sleep 0.02
done ) &
out=$(export TEST_KEY; PATH="$NOAI_PATH" run -a '是否启用 AI 功能？' '' -a 'API 地址' "$SERVER_URL/ai" -a 'API 密钥（' wrong -a 'API 密钥（' "\$env:TEST_KEY" -a '是否安装' y -- "$PAC" -S sptest-clean)
touch "$WORK/scan.stop"; wait $!
is "配置时密钥没有出现在进程列表里" "$(cat "$WORK/leaked" 2>/dev/null || echo no)" no
id="127.0.0.1-${SERVER_URL##*:}"
is "回车：配置后直接启用" "$(picked):$(state)" "[\"$id\",\"m2\"]:[true,true]"
is "配置后不再询问是否启用" "$(grep -c '是否启用 AI 功能？' <<< "$out")" 1
has "自定义 API 的密钥提示显示域名" "$out" "127.0.0.1:${SERVER_URL##*:} API 密钥（"
has "密钥无效时说明并重新询问" "$out" "API 密钥无效"
is "配置后直接审查并安装" "$(built)" sptest-clean
list=$(cat "$STUB_LOG.fzf")
for name in "OpenCode Go" DeepSeek "Command Code" "Meta Muse" "智谱 GLM（国内）" "Z.AI GLM（海外）" "阿里云百炼（新加坡）" "MiniMax（国内）"; do
    has "列出 $name" "$list" "$name"
done
hasnt "不列出未安装的命令行工具" "$list" "Codex"
hasnt "不列出不能对话的模型" "$list" "text-embedding-3"

fresh; steps 'Claude Code' '^opus'
out=$(run -a '是否启用 AI 功能？' '' -a '是否仍要安装' n -- "$PAC" -S sptest-clean)
is "选择本机命令行工具和模型" "$(picked):$(state)" '["claude-code","opus"]:[true,true]'
hasnt "启用后不再重复询问是否审查" "$out" "是否审查？"
has "启用后直接审查" "$out" "正在审查"
steps 'Claude Code' '^haiku'; "$PAC" config select > /dev/null 2>&1
is "pac config select 用同一个界面" "$(picked)" '["claude-code","haiku"]'
is "当前的供应商和模型排在第一行" "$(grep -A1 -E '选择(供应商|模型) ' "$STUB_LOG.fzf" | grep -oE '● (Claude Code|opus)' | paste -sd,)" "● Claude Code,● opus"
unset FAKE_FZF_STEPS

fresh; "$PAC" -S --noconfirm sptest-no-such > "$WORK/nc" 2>&1 < /dev/null
hasnt "--noconfirm 时不询问" "$(cat "$WORK/nc")" "是否启用 AI 功能？"
is "没有询问过就不记录" "$(jq -c .ai_setup_done "$CONFIG")" null
"$PAC" config ai on; is "改过总开关后不再询问" "$(jq -c .ai_setup_done "$CONFIG")" true

fresh
out=$(FAKE_FZF='PKG: core bash 1' run -a '是否启用 AI 功能？' n -- "$REPO_DIR/bin/pacr")
has "pacr 首次使用时也询问" "$out" "是否启用 AI 功能？"
hasnt "关闭后不再询问是否检测残留" "$out" "是否检测残留文件？"

fresh
out=$(LC_ALL=en_US.UTF-8 run -a 'Enable AI features?' n -a '[Y/n/v]' n -- "$PAC" -S sptest-clean)
has "英文引导" "$out" "may pose security risks"
export PATH="$SYS_PATH"
