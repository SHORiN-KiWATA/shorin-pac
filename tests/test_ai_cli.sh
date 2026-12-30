#!/usr/bin/env bash
# 命令行的 AI 后端：说到一半失败、超时、什么都没说时都算失败，不能把半截回答当成完整的
source "$(dirname "$0")/lib.sh"
source "$REPO_DIR/lib/shorin-pac.sh"

# 假的 AI 命令：FAKE_SAY 是回答，FAKE_RC 是退出码，FAKE_SLEEP 是说完以后再等几秒
cat > "$WORK/fake" <<'FAKE'
#!/usr/bin/env bash
if [[ "$*" == "ask --help" ]]; then echo "${FAKE_HELP:-}"; exit 0; fi
[[ -z "${FAKE_ARGS:-}" ]] || printf '%s\n' "$*" > "$FAKE_ARGS"
cat > /dev/null
out=""
while (( $# )); do
    case "$1" in
        -o) out="$2"; shift ;;
        --input-format) agy=yes ;;
    esac
    shift
done
if [[ -n "$out" ]]; then printf '%s' "$FAKE_SAY" > "$out"
elif [[ -n "${agy:-}" ]]; then jq -nc --arg s "$FAKE_SAY" '{event: "result", result: {response: $s, error: "假的出错原因"}}'
else printf '%s' "$FAKE_SAY"; fi
echo "假的出错原因" >&2
(( FAKE_SLEEP == 0 )) || exec sleep "$FAKE_SLEEP"
exit "$FAKE_RC"
FAKE
chmod +x "$WORK/fake"
printf '规则' > "$WORK/sys"
printf '正文，结尾是中文😀' > "$WORK/user"
AI_MODEL=m AI_ALLOW_TOOLS=false

complete() { # complete <协议> <回答> <退出码> [说完以后等几秒]
    AI_PROVIDER_JSON=$(jq -nc --arg p "$1" --arg b "$WORK/fake" '{id: "fake", protocol: $p, binary: $b}')
    # 不用 $(…) 接：显示进度的后台进程还拿着它的那一头，要多等好几秒
    FAKE_SAY="$2" FAKE_RC="$3" FAKE_SLEEP="${4:-0}" ai_complete "$WORK/sys" "$WORK/user" "$WORK/out" "$WORK" 2> "$WORK/err"; rc=$?
    err=$(cat "$WORK/err"); said=$(cat "$WORK/out")
}

for proto in claude-code codex antigravity opencode litemiyu miyu; do
    AI_CLI_TIMEOUT=20
    complete "$proto" '完整的回答😀' 0
    is "$proto：说完了，成功" "$rc $said" "0 完整的回答😀"
    complete "$proto" '半截' 3
    is "$proto：说到一半失败，算失败" "$rc" 1
    is "$proto：失败的原因只显示一次" "$(grep -c '假的出错原因' <<< "$err")" "$(if [[ "$proto" == antigravity ]]; then echo 2; else echo 1; fi)"
    complete "$proto" '' 0
    is "$proto：什么都没说，算失败" "$rc" 1
    AI_CLI_TIMEOUT=1
    complete "$proto" '半截' 0 3
    is "$proto：说到一半超时，算失败" "$rc" 1
done
# LiteMiyu 认得 --ephemeral 就加上，审查不留下会话；旧版不认得，不能加
export FAKE_ARGS="$WORK/args"
AI_CLI_TIMEOUT=20
for tools in false true; do
    AI_ALLOW_TOOLS=$tools
    FAKE_HELP='  --ephemeral                 不保存会话' complete litemiyu '好' 0
    is "litemiyu：不保存会话（工具 $tools）" "$rc $(grep -c -- '--ephemeral' "$FAKE_ARGS")" "0 1"
    FAKE_HELP='  --bare' complete litemiyu '好' 0
    is "litemiyu：旧版不加这个选项（工具 $tools）" "$rc $(grep -c -- '--ephemeral' "$FAKE_ARGS")" "0 0"
done
AI_ALLOW_TOOLS=false; unset FAKE_ARGS
is "不留下中间文件" "$(cd "$WORK" && ls out.payload out.stream 2>/dev/null)" ""

# --- 各家供应商特有的要求：用假的 curl 记下地址和请求头 ---
mkdir -p "$WORK/curl"
cat > "$WORK/curl/curl" <<'FAKE'
#!/usr/bin/env bash
out=/dev/stdout url="" code="${FAKE_CODE:-200}" write=no
while (( $# )); do
    case "$1" in
        -o) out="$2"; shift ;;
        -w) write=yes; shift ;;
        http*) url="$1" ;;
    esac
    shift
done
{ echo "url $url"; cat; } >> "$FAKE_CURL_LOG"
[[ "$url" != */models* ]] || { code=200; printf '%s\n' "$FAKE_MODELS"; }
[[ "$url" == */models* ]] || printf '%s' '{"choices":[{"message":{"content":"{}"}}],"content":[{"type":"text","text":"{}"}]}' > "$out"
[[ "$write" == no ]] || printf '%s' "$code"
FAKE
chmod +x "$WORK/curl/curl"
export FAKE_CURL_LOG="$WORK/curl.log"
ask() { # ask <地址> <模型>：审查一次，结果在 log
    : > "$FAKE_CURL_LOG"
    AI_PROVIDER_JSON=$(jq -nc --arg u "$1" '{id: "x", protocol: "openai-chat", base_url: $u, api_key: "k"}') AI_MODEL="$2"
    PATH="$WORK/curl:$PATH" ai_json_complete "$WORK/sys" "$WORK/user" "$WORK/out" "$WORK" "${3:-true}" 2> /dev/null
    log=$(cat "$FAKE_CURL_LOG")
}
ask https://opencode.ai/inference/go/openai/v1 qwen4-max
is "OpenCode Go：带会话编号" "$(grep -cE '^x-opencode-session: ses_[0-9a-f]{26}$' <<< "$log")" 1
ask https://opencode.ai/inference/go/openai/v1 qwen4-max false
is "OpenCode Go：重试时会话编号不变" "$(grep -c x-opencode-session <<< "$log"):$(grep x-opencode-session <<< "$log" | sort -u | wc -l)" 2:1
ask https://api.commandcode.ai/provider/v1 deepseek/deepseek-v4.1-flash
is "Command Code：带会话编号" "$(grep -cE '^CommandCode-Session-Id: ses_[0-9a-f]{26}$' <<< "$log")" 1
has "Command Code：一般模型用 Chat Completions" "$log" "url https://api.commandcode.ai/provider/v1/chat/completions"
ask https://api.commandcode.ai/provider/v1 claude-sonnet-5-6
has "Command Code：Claude 模型用 Anthropic 接口" "$log" "url https://api.commandcode.ai/provider/v1/messages"
ask https://api.deepseek.com/v1 deepseek-flash
hasnt "其他供应商不带会话编号" "${log,,}" "session"

models() { # models <地址>：获取一次模型列表
    AI_FETCHED=""; PATH="$WORK/curl:$PATH" ai_fetch_models "$1" openai-chat k > /dev/null; rc=$?
}
export FAKE_MODELS='{"data":[{"id":"a","type":"chat"},{"id":"b-free","type":"chat"},{"id":"c-1","type":"decision"}]}'
models https://opencode.ai/inference/go/openai/v1
is "OpenCode Go：不列免费模型和不能对话的模型" "$AI_FETCHED" a
FAKE_CODE=401 models https://api.commandcode.ai/provider/v1
is "Command Code：模型列表不验证密钥，另外检查" "$rc:$AI_FETCH_CODE" 1:401
FAKE_CODE=400 models https://api.commandcode.ai/provider/v1
is "Command Code：密钥有效" "$rc" 0
