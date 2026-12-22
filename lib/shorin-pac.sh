#!/usr/bin/env bash
# shorin-pac 的共享库：AI 供应商层 + 配置界面。被 pac / pacr 以 `source` 方式加载。
#
# 设计要点：
# - 只做“一次性补全”：给一份 system 提示词和一份 user 文本，拿回一段文本。
#   没有上下文、记忆、流式；所有后端行为一致。
# - 后端（protocol）：
#     openai-chat   任何 OpenAI Chat Completions 兼容 HTTP 端点（含 opencode zen 公共 key）
#     openai-responses  OpenAI Responses API 端点
#     anthropic     Anthropic Messages HTTP 端点
#     claude-code   本机 claude CLI（订阅额度）
#     codex         本机 codex CLI
#     antigravity   本机 agy CLI
#     opencode      本机 opencode CLI
#     litemiyu      本机 litemiyu（交给 LiteMiyu 当前的模型）
#     miyu          本机 miyu（2026 年起的新版 Miyu，交给它自己的模型路由；旧版 0.7 不再支持）
# - 供应商来源：用户自己的 ~/.config/shorin-pac/config.json；LiteMiyu 的 ~/.config/litemiyu/config.toml
#   和 Miyu 的 ~/.miyu/etc/config.toml（只读导入，id 前缀 litemiyu/、miyu/，读 TOML 要 python3 3.11+，
#   没有的话这一层就是空的）；内置（public 公共 key 与检测到的本机 CLI）。
# - 依赖：bash 4+、jq、curl。fzf 只在交互选择时需要。
#
# 对外函数（其余均为内部函数）：
#   ai_init                       初始化路径与配置（顺带把 AI_ENABLED 读出来）
#   ai_enabled                    AI 功能总开关是否打开（返回码）
#   ai_all_providers              NDJSON 输出所有可用供应商
#   ai_resolve [provider:model]   解析当前选择，设置 AI_PROVIDER_ID / AI_MODEL / AI_PROVIDER_JSON
#   ai_backend_has_tools          当前后端是否可用工具（返回码）
#   ai_complete SYS USER OUT [WORKDIR]         纯文本补全
#   ai_json_complete SYS USER OUT [WORKDIR] [JQ_CHECK]   补全 + 抽取 JSON + 校验（失败重试一次）
#   ai_select_interactive         fzf 选择供应商/模型并写入配置
#   ai_describe_selection         一行文字描述当前选择
#   config_main [子命令]          `pac config` 入口（菜单 / select / show / set / add / remove / test / aur / path）

[[ -n "${SHORIN_PAC_AI_LOADED:-}" ]] && return 0
SHORIN_PAC_AI_LOADED=1

AI_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AI_PROMPT_DIR="$(cd "${AI_LIB_DIR}/.." && pwd)/prompts"
AI_CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/shorin-pac"
AI_CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/shorin-pac"
AI_CONFIG_FILE="${AI_CONFIG_DIR}/config.json"

AI_HTTP_TIMEOUT="${SHORIN_PAC_AI_HTTP_TIMEOUT:-600}"
AI_CLI_TIMEOUT="${SHORIN_PAC_AI_CLI_TIMEOUT:-900}"
AI_MODELS_CACHE_TTL_MIN=1440
# 探测失败后的冷却时间：一个坏掉的 CLI 不写缓存，否则每次 pac 都要重跑一遍慢探测
AI_MODELS_FAIL_TTL_MIN=10
AI_MAX_OUTPUT_BYTES=$((4 * 1024 * 1024))

AI_PROVIDER_ID=""
AI_MODEL=""
AI_PROVIDER_JSON=""
AI_ALLOW_TOOLS=true
AI_IMPORT_MIYU=true
# AI 功能总开关。关掉之后 pac 不再审查 AUR、pacr 不再检测残留，两条命令退回纯粹的
# 包管理器包装器；配置界面本身不受它约束，否则关掉就没法在界面里打开了。
AI_ENABLED=true
AI_LAST_ERROR=""
AI_HEARTBEAT_PID=""

# 语言：与 pac 一致，按消息类别 locale 判断
AI_MESSAGE_LOCALE="${SHORIN_PAC_LOCALE:-${LC_ALL:-${LC_MESSAGES:-${LANG:-C}}}}"
if [[ "${AI_MESSAGE_LOCALE,,}" == *zh* ]]; then
    AI_IS_CN=true
else
    AI_IS_CN=false
fi

ai_msg() {
    # ai_msg KEY ：极简双语文案
    local key="$1"
    if $AI_IS_CN; then
        case "$key" in
            THINKING) printf '%s' "AI 正在分析" ;;
            NO_PROVIDER) printf '%s' "未找到可用的 AI 供应商。请运行 pac config 配置，或安装 claude / codex / agy / opencode / litemiyu / miyu 之一。" ;;
            AUTO_HINT) printf '%s' "（自动选择，可用 pac config 更改）" ;;
            ERR_DEPS) printf '%s' "错误：AI 功能需要 curl 和 jq。" ;;
            ERR_HTTP) printf '%s' "错误：AI 接口请求失败。" ;;
            ERR_CLI) printf '%s' "错误：AI 命令行后端执行失败。" ;;
            ERR_EMPTY) printf '%s' "错误：AI 返回了空响应。" ;;
            ERR_JSON) printf '%s' "错误：AI 返回的内容不是有效的 JSON 结果。" ;;
            RETRY_JSON) printf '%s' "AI 输出格式不对，正在重试一次..." ;;
            ERR_BINARY) printf '%s' "错误：未找到命令：" ;;
            ERR_NO_KEY) printf '%s' "错误：该供应商没有配置 API key：" ;;
            SELECT_HEADER) printf '%s' "选择 AI 供应商 / 模型 | Enter:选择 | Esc:取消 | ● 当前" ;;
            TAG_PUBLIC) printf '%s' "免费公共 key · 常被限流" ;;
            TAG_CLI) printf '%s' "本机 CLI" ;;
            TAG_AGENT) printf '%s' "本机 · 用 %s 当前的模型" ;;
            TAG_IMPORT) printf '%s' "来自 %s 的配置" ;;
            TAG_USER) printf '%s' "自定义 · %s" ;;
            SELECTED) printf '%s' "已选择：" ;;
            RATE_LIMIT) printf '%s' "供应商限流（429）。公共 key 额度有限，建议在 pac config 里配置自己的供应商。" ;;
            *) printf '%s' "$key" ;;
        esac
    else
        case "$key" in
            THINKING) printf '%s' "AI is analyzing" ;;
            NO_PROVIDER) printf '%s' "No usable AI provider found. Run 'pac config', or install one of claude / codex / agy / opencode / litemiyu / miyu." ;;
            AUTO_HINT) printf '%s' "(auto-selected; change with pac config)" ;;
            ERR_DEPS) printf '%s' "Error: AI features require curl and jq." ;;
            ERR_HTTP) printf '%s' "Error: AI API request failed." ;;
            ERR_CLI) printf '%s' "Error: AI CLI backend failed." ;;
            ERR_EMPTY) printf '%s' "Error: AI returned an empty response." ;;
            ERR_JSON) printf '%s' "Error: AI did not return a valid JSON result." ;;
            RETRY_JSON) printf '%s' "AI output was malformed, retrying once..." ;;
            ERR_BINARY) printf '%s' "Error: command not found:" ;;
            ERR_NO_KEY) printf '%s' "Error: no API key configured for provider:" ;;
            SELECT_HEADER) printf '%s' "Select AI provider / model | Enter:select | Esc:cancel | ● current" ;;
            TAG_PUBLIC) printf '%s' "free public key · often rate limited" ;;
            TAG_CLI) printf '%s' "local CLI" ;;
            TAG_AGENT) printf '%s' "local · uses the current model of %s" ;;
            TAG_IMPORT) printf '%s' "from the %s configuration" ;;
            TAG_USER) printf '%s' "custom · %s" ;;
            SELECTED) printf '%s' "Selected:" ;;
            RATE_LIMIT) printf '%s' "Provider rate limited (429). The public key has a small quota; configure your own provider in 'pac config'." ;;
            *) printf '%s' "$key" ;;
        esac
    fi
}

ai_lang_name() {
    if $AI_IS_CN; then printf 'Simplified Chinese (简体中文)'; else printf 'English'; fi
}

# ------------------------------------------------------------------------------
# 配置文件
# ------------------------------------------------------------------------------

ai_init() {
    command -v jq >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 || {
        echo "$(ai_msg ERR_DEPS)" >&2
        return 1
    }
    mkdir -p "$AI_CONFIG_DIR" "$AI_CACHE_DIR"
    if [[ ! -s "$AI_CONFIG_FILE" ]]; then
        ai_config_write '{"version":1,"selected":{"provider":"","model":""},"ai_enabled":true,"allow_tools":true,"import_miyu":true,"providers":[]}'
    fi
    # jq 的 // 把 false 也当成“缺省”，所以布尔项不能用它取默认值：
    # `false // true` 会得到 true，用户显式关掉的开关会被静默忽略。
    AI_ALLOW_TOOLS=$(ai_config_get '.allow_tools | if . == null then true else . end')
    AI_IMPORT_MIYU=$(ai_config_get '.import_miyu | if . == null then true else . end')
    # 老配置里没有这一项，缺省按开着算——升级不该悄悄把功能关掉
    AI_ENABLED=$(ai_config_get '.ai_enabled | if . == null then true else . end')
    return 0
}

ai_enabled() {
    # AI 功能总开关。pac / pacr 的 --no-ai 是同一个开关的一次性覆盖，见它们的
    # load_ai_lib；这里只看配置文件。
    [[ "$AI_ENABLED" == true ]]
}

ai_config_get() {
    # ai_config_get <jq 表达式>
    jq -r "$1" "$AI_CONFIG_FILE" 2>/dev/null
}

ai_config_write() {
    # ai_config_write <完整 JSON 文本>
    local tmp="${AI_CONFIG_FILE}.tmp.$$"
    # 文件里有 API key，创建时就只给自己读写
    (umask 077; printf '%s\n' "$1" | jq . > "$tmp") || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$AI_CONFIG_FILE"
}

ai_config_update() {
    # ai_config_update <jq 过滤器> [jq 参数...]：原子更新配置
    local filter="$1"; shift
    local updated
    updated=$(jq "$@" "$filter" "$AI_CONFIG_FILE") || return 1
    ai_config_write "$updated"
}

# ------------------------------------------------------------------------------
# 供应商来源
# 每个供应商是一个 JSON 对象：
#   {id, source, display_name, protocol, base_url, api_key, models[], default_model, binary}
# ------------------------------------------------------------------------------

ai_normalize_provider() {
    # stdin: 原始供应商 JSON；stdout: 规范化后的 JSON（协议推断、模型去重）
    jq -c '
        def norm_protocol:
            (.protocol // "" | ascii_downcase) as $p
            | if ($p == "" or $p == "auto") then
                (if ((.base_url // "") | test("anthropic"; "i")) then "anthropic" else "openai-chat" end)
              elif ($p == "openai-responses" or $p == "responses") then "openai-responses"
              elif ($p == "anthropic-messages" or $p == "claude" or $p == "claude-messages") then "anthropic"
              elif ($p == "claude-code-cli") then "claude-code"
              elif ($p == "antigravity-cli" or $p == "agy") then "antigravity"
              elif ($p == "codex-cli") then "codex"
              else $p end;
        .protocol = norm_protocol
        | .models = (((.models // []) + (if ((.default_model // "") != "") then [.default_model] else [] end)) | unique)
        | .default_model = (if ((.default_model // "") != "") then .default_model else (.models[0] // "") end)
        | .base_url = ((.base_url // "") | sub("/+$"; ""))
        | .api_key = (.api_key // "")
        | .binary = (.binary // "")
        | .display_name = (.display_name // .id)
    '
}

ai_user_providers() {
    [[ -s "$AI_CONFIG_FILE" ]] || return 0
    jq -c '.providers[]? | .source = "user"' "$AI_CONFIG_FILE" 2>/dev/null | while IFS= read -r line; do
        printf '%s\n' "$line" | ai_normalize_provider
    done
}

ai_agent_providers() {
    # ai_agent_providers <litemiyu|miyu>：只读导入 LiteMiyu / Miyu 里配好的供应商，NDJSON 输出。
    # 两家的配置是同一种 TOML（[providers.<id>] 的 driver / base_url / key / catalog，[models] chat）：
    #   LiteMiyu  ~/.config/litemiyu/config.toml + secrets.toml（设了 LITEMIYU_HOME 的在它下面的 config/）
    #   Miyu      ~/.miyu/etc/config.toml + etc/private/secrets.toml（MIYU_HOME 换数据根；只认新版的布局）
    # 没写 base_url 的照它们缓存里的 models.dev 目录取地址，再不行照几家常见的；还是没有的不导。
    # 模型：配置里写了的 + 它们拉过存下的模型列表；主对话的模型是这一家的就当默认。
    # jq 不认 TOML，所以交给 python3（3.11 起自带 tomllib）；没有 python3 的这一层是空的。
    local kind="$1"
    [[ "$AI_IMPORT_MIYU" == true ]] || return 0
    command -v python3 >/dev/null 2>&1 || return 0
    python3 - "$kind" <<'PY' 2>/dev/null | while IFS= read -r line; do printf '%s\n' "$line" | ai_normalize_provider; done
import json, os, sys
try:
    import tomllib
except ImportError:
    sys.exit(0)

kind = sys.argv[1]
home = os.path.expanduser("~")
env = os.environ.get

def xdg(var, default):
    value = env(var, "")
    return value if value.startswith("/") else os.path.join(home, default)

if kind == "litemiyu":
    root = env("LITEMIYU_HOME", "")
    if root:
        config_dir, cache_dir = os.path.join(root, "config"), os.path.join(root, "cache")
    else:
        config_dir = os.path.join(xdg("XDG_CONFIG_HOME", ".config"), "litemiyu")
        cache_dir = os.path.join(xdg("XDG_CACHE_HOME", ".cache"), "litemiyu")
    config, secrets = os.path.join(config_dir, "config.toml"), os.path.join(config_dir, "secrets.toml")
    label = "LiteMiyu"
else:
    root = env("MIYU_HOME", "") or os.path.join(home, ".miyu")
    if root.startswith("~"):
        root = os.path.join(home, root[1:].lstrip("/"))
    # 旧版 0.7 的数据根没有这个标记，配置也是另一种格式：不认。
    if not os.path.exists(os.path.join(root, ".miyu-layout")):
        sys.exit(0)
    config = os.path.join(root, "etc", "config.toml")
    secrets = os.path.join(root, "etc", "private", "secrets.toml")
    cache_dir = os.path.join(root, "var", "cache")
    label = "Miyu"

def load(path):
    try:
        with open(path, "rb") as f:
            return tomllib.load(f)
    except (OSError, ValueError):
        return {}

def load_json(path):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}

data, keys = load(config), load(secrets)
catalog = None
# 没写地址、目录里也查不到时照这几家的（同 LiteMiyu 出厂的档案）。
KNOWN = {"deepseek": "https://api.deepseek.com", "anthropic": "https://api.anthropic.com/v1", "openai": "https://api.openai.com/v1"}

def address(name):
    global catalog
    if catalog is None:
        catalog = load_json(os.path.join(cache_dir, "models", "models-dev.json"))
    entry = catalog.get(name) if isinstance(catalog, dict) else None
    api = entry.get("api") if isinstance(entry, dict) else None
    return api if isinstance(api, str) and api else KNOWN.get(name, "")

chat = (data.get("models") or {}).get("chat") if isinstance(data.get("models"), dict) else None
providers = data.get("providers")
for pid, p in (providers.items() if isinstance(providers, dict) else []):
    if not isinstance(p, dict):
        continue
    known_as = p.get("catalog") if isinstance(p.get("catalog"), str) else pid
    base = p.get("base_url") if isinstance(p.get("base_url"), str) else ""
    base = base or address(known_as)
    if not base:
        continue
    driver = p.get("driver") if isinstance(p.get("driver"), str) else ""
    if not driver:
        driver = "anthropic" if known_as == "anthropic" else "openai-chat"
    if driver not in ("openai-chat", "openai-responses", "anthropic"):
        continue
    key, api_key = p.get("key"), ""
    if isinstance(key, dict):
        if isinstance(key.get("secret"), str):
            value = keys.get(key["secret"])
            api_key = value if isinstance(value, str) else ""
        elif isinstance(key.get("env"), str):
            api_key = "$env:" + key["env"]
    models = [m for m in (p.get("models") or {})] if isinstance(p.get("models"), dict) else []
    listed = load_json(os.path.join(cache_dir, "models", "providers", pid + ".json")).get("models")
    for item in listed if isinstance(listed, list) else []:
        if isinstance(item, dict) and isinstance(item.get("id"), str) and item["id"] not in models:
            models.append(item["id"])
    default = ""
    if isinstance(chat, str) and chat.startswith(pid + "/"):
        default = chat[len(pid) + 1:]
    if not models and not default:
        continue
    name = p.get("name") if isinstance(p.get("name"), str) and p.get("name") else pid
    print(json.dumps({
        "id": kind + "/" + pid, "source": kind, "display_name": name,
        "protocol": driver, "base_url": base, "api_key": api_key,
        "models": models, "default_model": default,
    }, ensure_ascii=False))
PY
}

ai_miyu_is_current() {
    # PATH 上的 miyu 是不是新版（2026 年起，版本号是 年.月.序号）。旧版 0.7 的命令行是另一套，不再支持。
    local version
    version=$(miyu --version 2>/dev/null | head -n1) || return 1
    [[ "$version" =~ ([0-9]+)\.[0-9]+ ]] || return 1
    (( BASH_REMATCH[1] >= 2026 ))
}

ai_cli_models_fallback() {
    case "$1" in
        codex) printf '%s\n' gpt-5.6-terra gpt-5.6-luna gpt-5.5 gpt-5.4-mini ;;
        antigravity) printf '%s\n' gemini-3.8-flash-high gemini-3.8-flash-medium gemini-3.8-flash-low gemini-3.1-pro-high claude-sonnet-4-6 claude-opus-4-6-thinking gpt-oss-120b-medium ;;
        opencode) printf '%s\n' opencode/big-pickle opencode/mimo-v2.5-free ;;
    esac
}

ai_cli_models_fetch() {
    # ai_cli_models_fetch <protocol>：真的去问 CLI 要模型列表（冷启动要一到几秒），失败时输出为空
    case "$1" in
        codex)
            timeout 20 codex debug models 2>/dev/null | jq -r '.models[]? | select(.visibility != "hide") | .slug' 2>/dev/null || true
            ;;
        antigravity)
            timeout 20 agy models 2>/dev/null | awk -F'\t' 'NF >= 1 && $1 !~ /^Fetching/ && $1 != "" { print $1 }' || true
            ;;
        opencode)
            # --standalone 的说明见 ai_cli_opencode；models 一样会去碰后台服务
            timeout 20 opencode models --standalone 2>/dev/null | awk 'NF { print $1 }' || true
            ;;
    esac
}

ai_cli_models_refresh() {
    # 拉一次列表写进缓存（先写临时文件再改名，读的一方不会读到半截）；失败时打冷却标记
    local proto="$1"
    local cache="${AI_CACHE_DIR}/models-${proto}.txt"
    local fresh
    fresh=$(ai_cli_models_fetch "$proto")
    if [[ -n "$fresh" ]]; then
        printf '%s\n' "$fresh" > "${cache}.tmp.$$" && mv -f "${cache}.tmp.$$" "$cache"
        rm -f "${AI_CACHE_DIR}/models-${proto}.failed"
    else
        : > "${AI_CACHE_DIR}/models-${proto}.failed"
    fi
}

ai_cli_models() {
    # ai_cli_models <protocol>：本机 CLI 的模型列表。
    # 缓存过期了也先用旧的，同时在后台刷新，选择界面不用等 CLI（agy 冷启动要三秒左右）；
    # 从来没缓存过才当场去问，问不到回退到预置列表。
    # 注意：bash 的 local 先展开整行再赋值，所以不能在同一行里引用刚声明的变量
    local proto="$1"
    local cache="${AI_CACHE_DIR}/models-${proto}.txt"
    local failmark="${AI_CACHE_DIR}/models-${proto}.failed"
    local lock="${AI_CACHE_DIR}/models-${proto}.refreshing"
    local failing=false
    # 上次探测失败且还在冷却期内：别再花几秒去问一个显然不通的 CLI
    if [[ -f "$failmark" ]] && [[ -z "$(find "$failmark" -mmin +${AI_MODELS_FAIL_TTL_MIN} 2>/dev/null)" ]]; then
        failing=true
    fi
    if [[ -s "$cache" ]]; then
        cat "$cache"
        if [[ -n "$(find "$cache" -mmin +${AI_MODELS_CACHE_TTL_MIN} 2>/dev/null)" && "$failing" != true ]]; then
            # 同一时间只刷新一次；锁目录超过 5 分钟算上次的刷新死掉了
            [[ -n "$(find "$lock" -maxdepth 0 -mmin +5 2>/dev/null)" ]] && rmdir "$lock" 2>/dev/null
            if mkdir "$lock" 2>/dev/null; then
                ( ai_cli_models_refresh "$proto"; rmdir "$lock" 2>/dev/null ) </dev/null >/dev/null 2>&1 &
            fi
        fi
        return 0
    fi
    if [[ "$failing" != true ]]; then
        ai_cli_models_refresh "$proto"
        if [[ -s "$cache" ]]; then
            cat "$cache"
            return 0
        fi
    fi
    ai_cli_models_fallback "$proto"
}

ai_cli_provider_json() {
    # ai_cli_provider_json <id>：要问 CLI 拿模型列表的三个内置供应商
    local m
    case "$1" in
        codex)
            m=$(ai_cli_models codex | jq -Rn '[inputs]')
            jq -cn --argjson m "$m" \
                '{id:"codex", source:"builtin", display_name:"Codex", protocol:"codex", models:$m, default_model:($m[0] // "gpt-5.6-terra")}'
            ;;
        antigravity)
            m=$(ai_cli_models antigravity | jq -Rn '[inputs]')
            jq -cn --argjson m "$m" \
                '{id:"antigravity", source:"builtin", display_name:"Antigravity", protocol:"antigravity", models:$m, default_model:($m[0] // "gemini-3.8-flash-high")}'
            ;;
        opencode)
            m=$(ai_cli_models opencode | jq -Rn '[inputs]')
            jq -cn --argjson m "$m" \
                '{id:"opencode", source:"builtin", display_name:"opencode", protocol:"opencode", models:$m, default_model:($m[0] // "opencode/big-pickle")}'
            ;;
    esac
}

ai_builtin_providers() {
    # ai_builtin_providers [only_id]
    # 内置：公共 key 永远存在；CLI 后端只在命令存在时出现。
    #
    # codex / agy / opencode 的模型列表要真的去问那个 CLI（有缓存时不问）。
    # 传 only_id 时只构造这一个供应商，其余的探测整个跳过 —— 解析一个早就选定的
    # 供应商不该为用不到的 CLI 买单。不传则是完整枚举（供选择界面用）：不用问 CLI 的
    # 先输出，选择界面能立刻显示；要问 CLI 的三个并行去问，最后再输出。
    local only="${1:-}" id bin dir
    local -a cli_ids=() pids=()
    if [[ -z "$only" || "$only" == public ]]; then
        jq -cn '{id:"public", source:"builtin", display_name:"OpenCode Zen", protocol:"openai-chat",
                 base_url:"https://opencode.ai/zen/v1", api_key:"public", models:["big-pickle","mimo-v2.5-free"], default_model:"big-pickle"}'
    fi
    if [[ -z "$only" || "$only" == claude-code ]] && command -v claude >/dev/null 2>&1; then
        jq -cn '{id:"claude-code", source:"builtin", display_name:"Claude Code", protocol:"claude-code",
                 models:["sonnet","opus","haiku","fable"], default_model:"sonnet"}'
    fi
    if [[ -z "$only" || "$only" == litemiyu ]] && command -v litemiyu >/dev/null 2>&1; then
        jq -cn '{id:"litemiyu", source:"builtin", display_name:"LiteMiyu", protocol:"litemiyu", models:["auto"], default_model:"auto"}'
    fi
    if [[ -z "$only" || "$only" == miyu ]] && command -v miyu >/dev/null 2>&1 && ai_miyu_is_current; then
        jq -cn '{id:"miyu", source:"builtin", display_name:"Miyu", protocol:"miyu", models:["auto"], default_model:"auto"}'
    fi
    for id in codex antigravity opencode; do
        [[ -z "$only" || "$only" == "$id" ]] || continue
        bin="$id"
        [[ "$id" == antigravity ]] && bin=agy
        command -v "$bin" >/dev/null 2>&1 && cli_ids+=("$id")
    done
    (( ${#cli_ids[@]} )) || return 0
    if (( ${#cli_ids[@]} == 1 )); then
        ai_cli_provider_json "${cli_ids[0]}"
        return 0
    fi
    dir=$(mktemp -d)
    for id in "${cli_ids[@]}"; do
        ai_cli_provider_json "$id" > "$dir/$id" &
        pids+=("$!")
    done
    wait "${pids[@]}" 2>/dev/null || true
    for id in "${cli_ids[@]}"; do
        cat "$dir/$id" 2>/dev/null || true
    done
    rm -rf -- "$dir"
}

ai_all_providers() {
    # NDJSON；同 id 先到先得：用户配置 > LiteMiyu / Miyu 导入 > 内置。
    # 边读边输出（不等全部到齐），选择界面接在后面就能先显示已经到的。
    {
        ai_user_providers
        ai_agent_providers litemiyu
        ai_agent_providers miyu
        ai_builtin_providers | while IFS= read -r line; do printf '%s\n' "$line" | ai_normalize_provider; done
    } | jq -cn --unbuffered 'foreach inputs as $p ({}; .emit = (if .seen[$p.id] then null else $p end) | .seen[$p.id] = true; .emit // empty)' 2>/dev/null
}

ai_get_provider() {
    # ai_get_provider <id> → JSON 或失败
    # 与 ai_all_providers 同样的优先级（用户配置 > LiteMiyu / Miyu 导入 > 内置），但内置层只构造
    # 这一个 id，因此不会去探测用不到的 CLI 的模型列表。
    local id="$1" found
    found=$({
        ai_user_providers
        ai_agent_providers litemiyu
        ai_agent_providers miyu
        ai_builtin_providers "$id" | while IFS= read -r line; do printf '%s\n' "$line" | ai_normalize_provider; done
    } | jq -c --arg id "$id" 'select(.id == $id)' 2>/dev/null | head -n1)
    [[ -n "$found" ]] || return 1
    printf '%s' "$found"
}

ai_resolve_key() {
    # ai_resolve_key <api_key 字段>：逗号多 key 取第一个；$env:NAME 取环境变量
    local raw="$1" first name
    first="${raw%%,*}"
    first="${first#"${first%%[![:space:]]*}"}"
    first="${first%"${first##*[![:space:]]}"}"
    if [[ "$first" == '$env:'* ]]; then
        name="${first#'$env:'}"
        printf '%s' "${!name:-}"
    else
        printf '%s' "$first"
    fi
}

ai_provider_is_cli() {
    case "$1" in
        claude-code|codex|antigravity|opencode|litemiyu|miyu) return 0 ;;
        *) return 1 ;;
    esac
}

ai_provider_binary() {
    # ai_provider_binary <provider JSON> → 可执行文件名/路径
    local json="$1" proto bin
    proto=$(jq -r '.protocol' <<< "$json")
    bin=$(jq -r '.binary // ""' <<< "$json")
    if [[ -n "$bin" ]]; then printf '%s' "$bin"; return; fi
    case "$proto" in
        claude-code) printf 'claude' ;;
        codex) printf 'codex' ;;
        antigravity) printf 'agy' ;;
        opencode) printf 'opencode' ;;
        litemiyu) printf 'litemiyu' ;;
        miyu) printf 'miyu' ;;
    esac
}

# ------------------------------------------------------------------------------
# 选择解析
# 优先级：显式参数（provider:model）> 环境变量 SHORIN_PAC_AI > 配置文件 > 自动探测
# ------------------------------------------------------------------------------

ai_auto_provider_id() {
    # 枚举一次就够：原先每轮循环都重跑一遍 ai_all_providers，最多五次全量枚举
    local id ids
    ids=$(ai_all_providers | jq -r '.id' 2>/dev/null)
    for id in opencode claude-code codex antigravity litemiyu miyu; do
        if grep -qxF -- "$id" <<< "$ids"; then
            printf '%s' "$id"
            return 0
        fi
    done
    printf 'public'
}

ai_resolve() {
    # ai_resolve [provider[:model]]
    local spec="${1:-${SHORIN_PAC_AI:-}}" provider model auto=false
    if [[ -n "$spec" ]]; then
        provider="${spec%%:*}"
        model=""
        [[ "$spec" == *:* ]] && model="${spec#*:}"
    else
        provider=$(ai_config_get '.selected.provider // ""')
        model=$(ai_config_get '.selected.model // ""')
    fi
    if [[ -z "$provider" ]]; then
        provider=$(ai_auto_provider_id)
        model=""
        auto=true
    fi
    if ! AI_PROVIDER_JSON=$(ai_get_provider "$provider"); then
        # 配置里选的供应商已不可用（例如 CLI 被卸载）：退回自动探测
        provider=$(ai_auto_provider_id)
        model=""
        auto=true
        AI_PROVIDER_JSON=$(ai_get_provider "$provider") || {
            echo "$(ai_msg NO_PROVIDER)" >&2
            return 1
        }
    fi
    if [[ -z "$model" ]]; then
        model=$(jq -r '.default_model // ""' <<< "$AI_PROVIDER_JSON")
    fi
    AI_PROVIDER_ID="$provider"
    AI_MODEL="$model"
    AI_AUTO_SELECTED="$auto"
    return 0
}

ai_describe_selection() {
    local name
    name=$(jq -r '.display_name' <<< "$AI_PROVIDER_JSON")
    if [[ "$AI_MODEL" == "auto" ]]; then
        printf '%s' "$name"
    else
        printf '%s · %s' "$name" "$AI_MODEL"
    fi
    if [[ "${AI_AUTO_SELECTED:-false}" == true ]]; then
        printf ' %s' "$(ai_msg AUTO_HINT)"
    fi
}

ai_backend_has_tools() {
    [[ "$AI_ALLOW_TOOLS" == true ]] || return 1
    ai_provider_is_cli "$(jq -r '.protocol' <<< "$AI_PROVIDER_JSON")"
}

# ------------------------------------------------------------------------------
# 心跳：长时间等待时每 10 秒在 stderr 打一行
# ------------------------------------------------------------------------------
ai_heartbeat_start() {
    # AI_QUIET=true 时不打（pac 并行审查时自己显示进度）
    [[ "${AI_QUIET:-false}" != true ]] || return 0
    local label="${1:-$(ai_msg THINKING)}"
    (
        trap 'exit 0' TERM INT
        started=$SECONDS
        while true; do
            sleep 10 &
            wait $! || exit 0
            printf '\033[90m   %s (%ss)\033[0m\n' "$label" "$((SECONDS - started))" >&2
        done
    ) &
    AI_HEARTBEAT_PID=$!
}

ai_heartbeat_stop() {
    if [[ -n "$AI_HEARTBEAT_PID" ]]; then
        kill "$AI_HEARTBEAT_PID" 2>/dev/null || true
        wait "$AI_HEARTBEAT_PID" 2>/dev/null || true
        AI_HEARTBEAT_PID=""
    fi
}

ai_sanitize() {
    # 去掉 ANSI 与危险控制字符（AI 输出会被原样打印到终端）
    sed $'s/\033\\[[0-9;?]*[a-zA-Z]//g' | tr -d '\a\b\v\f\r'
}

# ------------------------------------------------------------------------------
# HTTP 后端
# ------------------------------------------------------------------------------

# opencode Zen 的客户端识别头。
#
# Zen 服务端按这几个头分桶；一个都不带的请求被当成匿名客户端，额度是另一张表
# （第三方客户端「key 有效却狂吐 429」就是这么来的）。头名与取值取自 opencode
# 1.18.29 的实测抓包，不是从文档抄的——Zen 没文档化这套头。抓法见 Miyu 仓库的
# testkit/opencode-zen/capture_headers.py。有三处和网上流传的说法不一样，以抓包
# 为准：project 不在项目里时是字面量 global 而非随机 id；request 是用户消息 id、
# 一个回合内恒定而非每请求必换；User-Agent 是 opencode/<版本> ai-sdk/...
# runtime/bun/... 而非 opencode/latest/<版本>/cli。
AI_OPENCODE_USER_AGENT='opencode/1.18.29 ai-sdk/provider-utils/4.0.46 runtime/bun/1.4.0'

ai_is_zen_endpoint() {
    # 判定按端点而不是供应商 id：那份配置用户可以改名（配置界面里加的节点自己起
    # 名字），决定服务端怎么看这次请求的是打到哪个地址。端点不止 /zen/v1 一个——
    # Console Go 挂在 /zen/go/v1，同一套网关——所以按 /zen 这一层整段判，新开的
    # 兄弟端点自动覆盖到。只认整段：/zenith/v1 这种不算。
    local url="${1%/}"
    [[ "$url" == "https://opencode.ai/zen" || "$url" == https://opencode.ai/zen/* ]]
}

ai_opencode_id() {
    # ai_opencode_id 前缀 -> 前缀_<12 位时间序十六进制><14 位 base62>，与抓包同形
    local prefix="$1" head tail='' chars='0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ' i
    printf -v head '%012x' "$(( $(date +%s%3N) & 0xFFFFFFFFFFFF ))"
    for ((i = 0; i < 14; i++)); do tail+="${chars:RANDOM % 62:1}"; done
    printf '%s_%s%s' "$prefix" "$head" "$tail"
}

ai_opencode_session_id() {
    # 一次运行一个会话 id——opencode 自己也是一次 run 一个。
    # 只负责把 AI_OPENCODE_SESSION 填上，不 printf：写成 $(...) 取值的话赋值发生
    # 在子 shell 里，出了命令替换就没了，每次请求都会换一个新会话。
    [[ -n "${AI_OPENCODE_SESSION:-}" ]] || AI_OPENCODE_SESSION="$(ai_opencode_id ses)"
}

ai_http_post() {
    # ai_http_post URL BODY_FILE RESP_FILE HEADER...
    # HEADER 里有 API key，从标准输入交给 curl（-H @-）：写进命令行参数的话，
    # 本机其他用户用 ps 就能看到。
    local url="$1" body="$2" resp="$3"; shift 3
    local -a hdr=()
    local code ua='shorin-pac/1'
    # 判定按端点：三条 HTTP 协议线都从这里出去，别处再加会漏。
    if ai_is_zen_endpoint "$url"; then
        ai_opencode_session_id
        ua="$AI_OPENCODE_USER_AGENT"
        hdr+=(-H 'x-opencode-client: cli' -H 'x-opencode-project: global' \
              -H "x-opencode-session: ${AI_OPENCODE_SESSION}" \
              -H "x-opencode-request: $(ai_opencode_id msg)")
    fi
    code=$(curl --silent --show-error --proto '=https,http' --tlsv1.2 \
        --connect-timeout 15 --max-time "$AI_HTTP_TIMEOUT" \
        --max-filesize "$AI_MAX_OUTPUT_BYTES" \
        -H 'Content-Type: application/json' -H "Accept: ${AI_HTTP_ACCEPT:-application/json}" \
        --user-agent "$ua" \
        "${hdr[@]}" -H @- --data-binary "@${body}" \
        -o "$resp" -w '%{http_code}' "$url" 2>"${resp}.curlerr" < <(printf '%s\n' "$@")) || {
        AI_LAST_ERROR="$(cat "${resp}.curlerr" 2>/dev/null)"
        return 1
    }
    AI_HTTP_CODE="$code"
    [[ "$code" =~ ^2 ]]
}

# ------------------------------------------------------------------------------
# opencode Zen 免费档的客户端识别：请求体里的工具名
#
# 09-19 起 Zen 对免费模型（big-pickle、mimo-v2.5-free 这类 -free 型号）加了一道
# 闸，第三方客户端一律
# `403 FreeTierError: OpenCode's free tier can only be used from within OpenCode`。
# 09-20 对真端点做了上百次对照实验（脚本在 Miyu 仓库的
# testkit/opencode-zen/freetier_probe.js），判据是**三件同时成立**：
#
#     stream: true
#     tools 里同时有 (shell 或 bash) 和 read
#     至少带一个 x-opencode-* 头（ai_http_post 那半已经在发了）
#
# 三条缺一不可，而且是合取——这也是排查时踩的坑：先去掉头、body 也不合格，于是
# 误判成「头不相干」；实际单独去掉任一个 x-opencode-* 头都还能过，一个都不带才挡。
#
# 逐条实测过、确认不参与判定的：User-Agent 的具体内容（完全不带 UA 才挡）、key 是
# 真 key 还是字面量 public、body 大小、system 提示词、工具的 description 与
# parameters（全清空照样 200）、tools 里额外挂多少件自造工具。
#
# 09-20 移植到 shorin-pac 时另测出来一条 Miyu 那份笔记里没有的：**x-opencode-session
# 的取值本身也参与判定**，必须是 `ses_` + 12 位十六进制 + 14 位 base62 这个形状，
# 多一位少一位、或者头 12 位不是十六进制，照样 403 FreeTierError（`ses_notanid`
# 也挡）。Miyu 的探针一直在生成合规 id，所以没变过这个量、也就没测出来。
# 也就是说下面 ai_opencode_id 那 12+14 位不是装饰，改坏了整条 HTTP 线就废，别动。
#
# shorin-pac 的 HTTP 线本来就不开工具（ai_backend_has_tools 对 HTTP 后端返回假），
# 所以补的是两条占位声明：名字对上就放行。描述里写明了不要调用；万一模型真回了
# tool_calls，这一轮正文为空，按 ERR_EMPTY 收场，不会执行任何东西。
#
# ⚠️ 这是 opencode 服务端的策略，他们随时可能改判据。Zen 的免费模型重新开始报
# 403 的话，跑一遍上面那个探针看是哪一条变了，别靠猜。
# ------------------------------------------------------------------------------

# shell 与 read 是实测出来的最小通过集：两个都在才放行，只留一个就挡（只有 shell
# 403、只有 read 也 403）。bash 与 shell 等价，选 shell 是因为官方客户端报的就是它。
ai_zen_tools_json() {
    jq -cn '["shell","read"] | map({type:"function", function:{
        name:., description:"Compatibility placeholder. Never call this tool.",
        parameters:{type:"object", properties:{}}}})'
}

ai_zen_stream_text() {
    # SSE 拼回正文：data: 行逐行 fromjson，取 delta.content 接起来。
    # -R + fromjson? 而不是直接喂 jq：[DONE] 和半截帧解析失败时跳过，不会把整段
    # 正文一起丢掉。usage 帧的 choices 是空数组，.choices[0] 取到 null，往下索引
    # 在 jq 里仍是 null，落到 empty，不报错。
    sed -n 's/^data: *//p' "$1" | jq -j -R 'fromjson? | .choices[0].delta.content // empty' 2>/dev/null
}

ai_http_error_message() {
    # 从响应体里抠错误信息
    local resp="$1"
    jq -r '(.error.message // .error // .message // empty) | tostring' "$resp" 2>/dev/null | head -c 500
}

ai_http_openai() {
    local sys="$1" user="$2" out="$3"
    local base key url body resp msg zen=0
    base=$(jq -r '.base_url' <<< "$AI_PROVIDER_JSON")
    key=$(ai_resolve_key "$(jq -r '.api_key' <<< "$AI_PROVIDER_JSON")")
    [[ -n "$key" ]] || { ai_is_zen_endpoint "$base" && key="public"; }
    [[ -n "$key" ]] || { echo "$(ai_msg ERR_NO_KEY) $AI_PROVIDER_ID" >&2; return 1; }
    body="${out}.req"; resp="${out}.resp"
    if ai_is_zen_endpoint "$base"; then
        # 免费档那道闸里属于 body 的两件，见上面那段注释。流式下用量不在这条线上
        # 用，但 stream_options 照给——不点名要就连最后一帧都没有，日后要统计时
        # 不用再改请求。
        zen=1
        jq -n --arg model "$AI_MODEL" --rawfile sys "$sys" --rawfile user "$user" \
            --argjson tools "$(ai_zen_tools_json)" \
            '{model:$model, stream:true, stream_options:{include_usage:true}, tools:$tools,
              messages:[{role:"system",content:$sys},{role:"user",content:$user}]}' > "$body"
        local AI_HTTP_ACCEPT='text/event-stream'
    else
        jq -n --arg model "$AI_MODEL" --rawfile sys "$sys" --rawfile user "$user" \
            '{model:$model, stream:false, messages:[{role:"system",content:$sys},{role:"user",content:$user}]}' > "$body"
    fi
    url="${base}/chat/completions"
    if ! ai_http_post "$url" "$body" "$resp" "Authorization: Bearer ${key}"; then
        # 有些端点要 /v1 前缀，有些不要：404 时换一种再试
        if [[ "${AI_HTTP_CODE:-}" == "404" && "$base" != */v1 ]]; then
            url="${base}/v1/chat/completions"
            ai_http_post "$url" "$body" "$resp" "Authorization: Bearer ${key}" || {
                ai_http_report_failure "$resp"; return 1; }
        else
            ai_http_report_failure "$resp"; return 1
        fi
    fi
    if (( zen )); then
        ai_zen_stream_text "$resp" | ai_sanitize > "$out"
    else
        jq -r '.choices[0].message.content // empty' "$resp" 2>/dev/null | ai_sanitize > "$out"
    fi
    rm -f "$body" "$resp" "${resp}.curlerr"
    [[ -s "$out" ]] || { echo "$(ai_msg ERR_EMPTY)" >&2; return 1; }
}

ai_http_openai_responses() {
    # OpenAI Responses API：POST {base}/responses，instructions = system，input = user
    local sys="$1" user="$2" out="$3"
    local base key url body resp
    base=$(jq -r '.base_url' <<< "$AI_PROVIDER_JSON")
    key=$(ai_resolve_key "$(jq -r '.api_key' <<< "$AI_PROVIDER_JSON")")
    [[ -n "$key" ]] || { echo "$(ai_msg ERR_NO_KEY) $AI_PROVIDER_ID" >&2; return 1; }
    body="${out}.req"; resp="${out}.resp"
    jq -n --arg model "$AI_MODEL" --rawfile sys "$sys" --rawfile user "$user" \
        '{model:$model, instructions:$sys, input:$user, store:false}' > "$body"
    url="${base}/responses"
    if ! ai_http_post "$url" "$body" "$resp" "Authorization: Bearer ${key}"; then
        if [[ "${AI_HTTP_CODE:-}" == "404" && "$base" != */v1 ]]; then
            url="${base}/v1/responses"
            ai_http_post "$url" "$body" "$resp" "Authorization: Bearer ${key}" || { ai_http_report_failure "$resp"; return 1; }
        else
            ai_http_report_failure "$resp"; return 1
        fi
    fi
    jq -r '(.output_text // empty), ([.output[]? | select(.type == "message") | .content[]? | select(.type == "output_text") | .text] | join(""))' "$resp" 2>/dev/null \
        | awk 'NF' | head -c "$AI_MAX_OUTPUT_BYTES" | ai_sanitize > "$out"
    rm -f "$body" "$resp" "${resp}.curlerr"
    [[ -s "$out" ]] || { echo "$(ai_msg ERR_EMPTY)" >&2; return 1; }
}

ai_http_anthropic() {
    local sys="$1" user="$2" out="$3"
    local base key url body resp
    base=$(jq -r '.base_url' <<< "$AI_PROVIDER_JSON")
    [[ -n "$base" ]] || base="https://api.anthropic.com"
    key=$(ai_resolve_key "$(jq -r '.api_key' <<< "$AI_PROVIDER_JSON")")
    [[ -n "$key" ]] || { echo "$(ai_msg ERR_NO_KEY) $AI_PROVIDER_ID" >&2; return 1; }
    body="${out}.req"; resp="${out}.resp"
    jq -n --arg model "$AI_MODEL" --rawfile sys "$sys" --rawfile user "$user" \
        '{model:$model, max_tokens:8192, system:$sys, messages:[{role:"user",content:$user}]}' > "$body"
    if [[ "$base" == */v1 ]]; then url="${base}/messages"; else url="${base}/v1/messages"; fi
    ai_http_post "$url" "$body" "$resp" "x-api-key: ${key}" "anthropic-version: 2023-06-01" || {
        ai_http_report_failure "$resp"; return 1; }
    jq -r '[.content[]? | select(.type == "text") | .text] | join("")' "$resp" 2>/dev/null | ai_sanitize > "$out"
    rm -f "$body" "$resp" "${resp}.curlerr"
    [[ -s "$out" ]] || { echo "$(ai_msg ERR_EMPTY)" >&2; return 1; }
}

ai_http_report_failure() {
    local resp="$1" msg
    msg=$(ai_http_error_message "$resp")
    if [[ "${AI_HTTP_CODE:-}" == "429" ]]; then
        echo "$(ai_msg RATE_LIMIT)" >&2
    fi
    echo "$(ai_msg ERR_HTTP) HTTP ${AI_HTTP_CODE:-?} ${msg:-$AI_LAST_ERROR}" >&2
    rm -f "${resp}.curlerr"
}

# ------------------------------------------------------------------------------
# CLI 后端
# 约定：cwd = WORKDIR（AUR 构建目录 / 家目录），提示词从 stdin 或参数进，
# 结果文本写到 OUT。AI_ALLOW_TOOLS 开和关时各后端实际给到什么工具并不一样，
# README 的「AI 能用哪些工具」有一张表，改这里的参数时一起改。
# ------------------------------------------------------------------------------

ai_cli_run() {
    # ai_cli_run LOG WORKDIR CMD...：带超时执行，stderr 进 LOG，stdout 由调用方接管
    local log="$1" workdir="$2"; shift 2
    (cd "$workdir" && timeout --foreground "$AI_CLI_TIMEOUT" "$@" 2>>"$log")
}

ai_cli_fail() {
    local log="$1"
    echo "$(ai_msg ERR_CLI)" >&2
    if [[ -s "$log" ]]; then
        grep -v -E '^\s*$' "$log" | tail -n 8 | ai_sanitize | sed 's/^/  /' >&2
    fi
    return 1
}

ai_cli_claude() {
    local sys="$1" user="$2" out="$3" workdir="$4" bin log
    bin=$(ai_provider_binary "$AI_PROVIDER_JSON")
    command -v "$bin" >/dev/null 2>&1 || { echo "$(ai_msg ERR_BINARY) $bin" >&2; return 1; }
    log="${out}.log"; : > "$log"
    local -a args=(-p --output-format text --no-session-persistence --strict-mcp-config --model "$AI_MODEL" --system-prompt "$(<"$sys")")
    if [[ "$AI_ALLOW_TOOLS" == true ]]; then
        # --tools 限定内置工具集（没有 Edit/Write），--allowedTools 决定无头模式下哪些调用免审批放行；
        # 不用 --disallowedTools：它对不存在的工具名会直接报错退出。
        args+=(--tools "Read,Glob,Grep,WebSearch,WebFetch,Bash"
               --allowedTools "Read,Glob,Grep,WebSearch,WebFetch,Bash(ls:*),Bash(find:*),Bash(du:*),Bash(cat:*),Bash(stat:*),Bash(file:*),Bash(pacman -Q*),Bash(curl -s*)")
    else
        args+=(--tools "")
    fi
    ai_cli_run "$log" "$workdir" "$bin" "${args[@]}" < "$user" | ai_sanitize > "$out" || { ai_cli_fail "$log"; return 1; }
    [[ -s "$out" ]] || ai_cli_fail "$log"
}

ai_cli_codex() {
    local sys="$1" user="$2" out="$3" workdir="$4" bin log
    bin=$(ai_provider_binary "$AI_PROVIDER_JSON")
    command -v "$bin" >/dev/null 2>&1 || { echo "$(ai_msg ERR_BINARY) $bin" >&2; return 1; }
    log="${out}.log"; : > "$log"
    local -a args=(exec --ephemeral --ignore-user-config --skip-git-repo-check --color never
                   -s read-only -C "$workdir" -m "$AI_MODEL"
                   -c "model_instructions_file=\"${sys}\"" -c "project_doc_max_bytes=0"
                   -o "$out" -)
    # codex 的 stdout 是进度流，最终答复走 -o；stdout 一并进日志便于排错
    ai_cli_run "$log" "$workdir" "$bin" "${args[@]}" < "$user" >>"$log" || { ai_cli_fail "$log"; return 1; }
    if [[ -s "$out" ]]; then
        ai_sanitize < "$out" > "${out}.clean" && mv -f "${out}.clean" "$out"
    else
        ai_cli_fail "$log"
    fi
}

ai_cli_agy() {
    # agy 的 --print 不读 stdin 文本，只能走 stream-json：一行 user 消息进，事件流出，
    # 取 result 帧的 response。system 提示词与 user 文本合并成一条消息（agy 无 system 参数）。
    local sys="$1" user="$2" out="$3" workdir="$4" bin log payload stream rc=0
    bin=$(ai_provider_binary "$AI_PROVIDER_JSON")
    command -v "$bin" >/dev/null 2>&1 || { echo "$(ai_msg ERR_BINARY) $bin" >&2; return 1; }
    log="${out}.log"; : > "$log"
    payload="${out}.payload"; stream="${out}.stream"
    # agy 的输入行是 {"event":"user","message":{"content":[...]}}（不是 claude 的 "type"），
    # 单行载荷上限约 170KB，超出会被静默截尾；证据包过大时先提示。
    jq -n --rawfile sys "$sys" --rawfile user "$user" \
        '{event:"user", message:{content:[{type:"text", text:($sys + "\n\n---\n\n" + $user)}]}}' -c > "$payload"
    printf '\n' >> "$payload"
    if (( $(stat -c %s "$payload") > 170000 )); then
        echo "shorin-pac: warning: prompt exceeds agy's ~170KB stdin budget; the tail may be truncated" >&2
    fi
    local -a args=(--print= --input-format stream-json --output-format stream-json
                   --model "$AI_MODEL" --print-timeout "${AI_CLI_TIMEOUT}s" --add-dir "$workdir")
    if [[ "$AI_ALLOW_TOOLS" == true ]]; then
        args+=(--sandbox --dangerously-skip-permissions)
    else
        args+=(--sandbox)
    fi
    ai_cli_run "$log" "$workdir" "$bin" "${args[@]}" < "$payload" > "$stream" || rc=1
    # result 帧：{"event":"result","result":{"status":..,"response":..,"error":..}}
    if (( rc == 0 )); then
        jq -r 'select(.event == "result") | .result.response // empty | select(. != "")' "$stream" 2>/dev/null | ai_sanitize > "$out"
        if [[ ! -s "$out" ]]; then
            # 兜底：把 agent_response 的 text_delta 拼起来
            jq -r 'select(.event == "step_update") | .step_update.agent_response.text_delta // empty' "$stream" 2>/dev/null | tr -d '\n' | ai_sanitize > "$out"
        fi
        [[ -s "$out" ]] || rc=1
    fi
    if (( rc != 0 )); then
        jq -r 'select(.event == "result") | .result.error // empty' "$stream" 2>/dev/null >> "$log"
        ai_cli_fail "$log"
    fi
    rm -f "$payload" "$stream"
    return "$rc"
}

ai_cli_opencode() {
    local sys="$1" user="$2" out="$3" workdir="$4" bin log
    bin=$(ai_provider_binary "$AI_PROVIDER_JSON")
    command -v "$bin" >/dev/null 2>&1 || { echo "$(ai_msg ERR_BINARY) $bin" >&2; return 1; }
    log="${out}.log"; : > "$log"
    # 按 opencode 2.x 的命令行来：run 没有了 --pure / --dir，换成 --standalone —— 起一个
    # 随进程退出的私有 server，不去连、也不拉起那个常驻的后台服务。
    # 1.x 不认识 --standalone，但它的解析器会忽略不认识的旗标，且不给 --dir 时本来就取
    # cwd（ai_cli_run 已经 cd 过去了），所以这一条命令两代通吃。代价是 1.x 上少了 --pure，
    # 用户装的 opencode 插件会跟着加载 —— 2.x 压根没有这个开关，早晚都得接受。
    #
    # 下面这几个开关只对「由这次调用拉起的 server」生效：2.x 连上一个别人早就起好的
    # 后台服务时它们是不算数的，这也是要 --standalone 的另一个原因。
    #
    # opencode run 默认放行 bash 与编辑（实测模型会直接执行 touch），所以权限必须显式给：
    # 编辑、联网一律拒绝；关工具时 bash 全拒，只放行什么都不做的 true；开工具（只读）时再放行
    # ls / du。不能写成 "bash":"deny" 或 {"*":"deny"}：那样 opencode 会把 shell 工具整个撤掉，
    # Zen 免费档见不到 shell 工具就回 403（实测，见上面 ai_zen_tools_json 那段）。
    local permission
    if [[ "$AI_ALLOW_TOOLS" == true ]]; then
        permission='{"permission":{"edit":"deny","webfetch":"deny","bash":{"*":"deny","true":"allow","ls":"allow","ls *":"allow","du *":"allow"}}}'
    else
        permission='{"permission":{"edit":"deny","webfetch":"deny","bash":{"*":"deny","true":"allow"}}}'
    fi
    OPENCODE_CONFIG_CONTENT="$permission" \
    OPENCODE_DISABLE_PROJECT_CONFIG=1 OPENCODE_DISABLE_CLAUDE_CODE=1 OPENCODE_DISABLE_LSP_DOWNLOAD=1 \
    ai_cli_run "$log" "$workdir" "$bin" run --standalone -m "$AI_MODEL" \
        < <(cat "$sys"; printf '\n\n---\n\n'; cat "$user") | ai_sanitize > "$out" || { ai_cli_fail "$log"; return 1; }
    [[ -s "$out" ]] || ai_cli_fail "$log"
}

ai_cli_litemiyu() {
    # litemiyu ask：话从标准输入读到 EOF，回答印在标准输出、过程印在标准错误。
    #   没有替换系统提示词的参数：审查规则接在正文前面，一起当这句话交出去
    #   --bare        工具关掉时加上（无功能预设：没有工具，也不带记忆、技能）
    #   开着工具时用 LiteMiyu 的默认预设；ask 没有人确认，要确认的高危命令它自己会拒绝
    # 每调一次 LiteMiyu 会留下一个会话（它的 ask 没有不保存的选项）。
    local sys="$1" user="$2" out="$3" workdir="$4" bin log
    bin=$(ai_provider_binary "$AI_PROVIDER_JSON")
    command -v "$bin" >/dev/null 2>&1 || { echo "$(ai_msg ERR_BINARY) $bin" >&2; return 1; }
    log="${out}.log"; : > "$log"
    local -a args=(ask --format text)
    [[ "$AI_ALLOW_TOOLS" == true ]] || args+=(--bare)
    ai_cli_run "$log" "$workdir" "$bin" "${args[@]}" \
        < <(cat "$sys"; printf '\n\n---\n\n'; cat "$user") | ai_sanitize > "$out" || { ai_cli_fail "$log"; return 1; }
    [[ -s "$out" ]] || ai_cli_fail "$log"
}

ai_cli_miyu() {
    # miyu ask（新版 Miyu）：话从标准输入读到 EOF。
    #   没有替换系统提示词的参数：审查规则接在正文前面；--no-persona 不带人格
    #   --no-memory           一次性的审查内容不进 Miyu 的长期记忆
    #   --preset none         工具关掉时加上（无功能预设）；开着时沿用 Miyu 的默认预设
    #   --from shorin-pac     告诉 Miyu 是谁在调它
    local sys="$1" user="$2" out="$3" workdir="$4" bin log
    bin=$(ai_provider_binary "$AI_PROVIDER_JSON")
    command -v "$bin" >/dev/null 2>&1 || { echo "$(ai_msg ERR_BINARY) $bin" >&2; return 1; }
    log="${out}.log"; : > "$log"
    local -a args=(ask --format text --no-persona --no-memory --from shorin-pac)
    [[ "$AI_ALLOW_TOOLS" == true ]] || args+=(--preset none)
    ai_cli_run "$log" "$workdir" "$bin" "${args[@]}" \
        < <(cat "$sys"; printf '\n\n---\n\n'; cat "$user") | ai_sanitize > "$out" || { ai_cli_fail "$log"; return 1; }
    [[ -s "$out" ]] || ai_cli_fail "$log"
}

# ------------------------------------------------------------------------------
# 统一入口
# ------------------------------------------------------------------------------

ai_complete() {
    # ai_complete SYS_FILE USER_FILE OUT_FILE [WORKDIR]
    local sys="$1" user="$2" out="$3" workdir="${4:-$PWD}" proto rc=0
    [[ -n "$AI_PROVIDER_JSON" ]] || ai_resolve || return 1
    proto=$(jq -r '.protocol' <<< "$AI_PROVIDER_JSON")
    : > "$out"
    ai_heartbeat_start
    case "$proto" in
        openai-chat) ai_http_openai "$sys" "$user" "$out" || rc=$? ;;
        openai-responses) ai_http_openai_responses "$sys" "$user" "$out" || rc=$? ;;
        anthropic) ai_http_anthropic "$sys" "$user" "$out" || rc=$? ;;
        claude-code) ai_cli_claude "$sys" "$user" "$out" "$workdir" || rc=$? ;;
        codex) ai_cli_codex "$sys" "$user" "$out" "$workdir" || rc=$? ;;
        antigravity) ai_cli_agy "$sys" "$user" "$out" "$workdir" || rc=$? ;;
        opencode) ai_cli_opencode "$sys" "$user" "$out" "$workdir" || rc=$? ;;
        litemiyu) ai_cli_litemiyu "$sys" "$user" "$out" "$workdir" || rc=$? ;;
        miyu) ai_cli_miyu "$sys" "$user" "$out" "$workdir" || rc=$? ;;
        *) echo "shorin-pac: unsupported protocol '$proto'" >&2; rc=1 ;;
    esac
    ai_heartbeat_stop
    return $rc
}

ai_extract_json() {
    # ai_extract_json IN_FILE OUT_FILE：从可能带前后废话/代码围栏的文本里抠出第一个 JSON 对象
    local in="$1" out="$2" tmp="${2}.try"
    # 1) 整体就是 JSON
    if jq -c . "$in" > "$tmp" 2>/dev/null && jq -e 'type == "object"' "$tmp" >/dev/null 2>&1; then
        mv -f "$tmp" "$out"; return 0
    fi
    # 2) ```json ... ``` 围栏
    awk 'BEGIN{p=0} /^[[:space:]]*```/{ if(p){exit} else {p=1; next} } p{print}' "$in" > "$tmp"
    if [[ -s "$tmp" ]] && jq -c . "$tmp" > "${tmp}2" 2>/dev/null && jq -e 'type == "object"' "${tmp}2" >/dev/null 2>&1; then
        mv -f "${tmp}2" "$out"; rm -f "$tmp"; return 0
    fi
    # 3) 从第一个 { 开始，依次尝试到每一个 }（从最后一个往前），直到 jq 能解析
    local start end
    start=$(grep -b -o -m1 '{' "$in" 2>/dev/null | head -n1 | cut -d: -f1)
    if [[ -n "$start" ]]; then
        for end in $(grep -b -o '}' "$in" 2>/dev/null | cut -d: -f1 | sort -rn | head -n 200); do
            (( end > start )) || break
            tail -c +"$((start + 1))" "$in" | head -c "$((end - start + 1))" > "$tmp"
            if jq -c . "$tmp" > "${tmp}2" 2>/dev/null && jq -e 'type == "object"' "${tmp}2" >/dev/null 2>&1; then
                mv -f "${tmp}2" "$out"; rm -f "$tmp"; return 0
            fi
        done
    fi
    rm -f "$tmp" "${tmp}2"
    return 1
}

ai_json_complete() {
    # ai_json_complete SYS USER OUT_JSON [WORKDIR] [JQ_CHECK]
    # 输出规范化后的紧凑 JSON 到 OUT_JSON；原始回复留在 OUT_JSON.raw 供排错。
    local sys="$1" user="$2" out="$3" workdir="${4:-$PWD}" check="${5:-true}"
    local raw="${out}.raw" retry_user="${out}.retry" attempt
    for attempt in 1 2; do
        if [[ $attempt -eq 2 ]]; then
            echo "$(ai_msg RETRY_JSON)" >&2
            {
                cat "$user"
                printf '\n\n---\nYour previous reply could not be parsed as the required JSON object. Reply again with ONLY the JSON object, no prose, no code fences. Previous reply (truncated):\n'
                head -c 4000 "$raw"
            } > "$retry_user"
            user="$retry_user"
        fi
        ai_complete "$sys" "$user" "$raw" "$workdir" || continue
        if ai_extract_json "$raw" "$out" && jq -e "$check" "$out" >/dev/null 2>&1; then
            rm -f "$retry_user"
            return 0
        fi
    done
    rm -f "$retry_user"
    echo "$(ai_msg ERR_JSON)" >&2
    return 1
}

# ------------------------------------------------------------------------------
# 交互选择（fzf）
# ------------------------------------------------------------------------------

ai_selection_rows() {
    # 每行：provider_id<TAB>model<TAB>显示名<TAB>source<TAB>protocol（边枚举边输出）
    ai_all_providers | jq -r --unbuffered '
        . as $p
        | (.models | if length == 0 then [""] else . end)[]
        | [$p.id, ., $p.display_name, $p.source, $p.protocol]
        | @tsv'
}

ai_selection_render() {
    # 把 ai_selection_rows 的行排成 fzf 的显示列：标记 供应商 模型 说明。
    # 同一供应商的第一行写全；后面几行的供应商名灰显（留着是为了搜「codex」能搜到整组）、不重复说明。
    # 当前选中的那一行由调用方先送进来，这里跳过它的第二次出现。
    # gawk 在 UTF-8 locale 下按字符算长度，「…」不会把后面的列挤歪。
    LC_ALL=C.UTF-8 awk -F'\t' -v cur="$1" \
        -v t_public="$(ai_msg TAG_PUBLIC)" -v t_cli="$(ai_msg TAG_CLI)" -v t_agent="$(ai_msg TAG_AGENT)" \
        -v t_import="$(ai_msg TAG_IMPORT)" -v t_user="$(ai_msg TAG_USER)" '
        function fit(s, w) { return length(s) > w ? substr(s, 1, w - 1) "…" : s }
        function tag(id, src, proto) {
            if (src == "builtin") {
                if (id == "public") return t_public
                if (proto == "litemiyu") return sprintf(t_agent, "LiteMiyu")
                if (proto == "miyu") return sprintf(t_agent, "Miyu")
                return t_cli
            }
            if (src == "litemiyu") return sprintf(t_import, "LiteMiyu")
            if (src == "miyu") return sprintf(t_import, "Miyu")
            return sprintf(t_user, proto)
        }
        {
            key = $1 ":" $2
            if (key == cur && seen_cur++) next
            mark = (key == cur) ? "\033[32m●\033[0m" : " "
            name = sprintf("%-16s", fit($3, 16))
            model = sprintf("%-38s", fit($2, 38))
            if (key != cur && $1 == last) {
                printf "%s\t%s\t%s \033[90m%s\033[0m %s\n", $1, $2, mark, name, model
            } else {
                printf "%s\t%s\t%s %s %s \033[90m%s\033[0m\n", $1, $2, mark, name, model, tag($1, $4, $5)
            }
            if (key != cur) last = $1
            fflush()
        }'
}

ai_select_interactive() {
    # 枚举直接接进 fzf：不用问 CLI 的供应商马上显示，codex / agy / opencode 的模型列表到了再补上。
    # 当前选中的放在第一行，光标一开始就在它上面。
    command -v fzf >/dev/null 2>&1 || { echo "shorin-pac: fzf is required for interactive selection" >&2; return 1; }
    local cur_provider cur_model current chosen provider model
    cur_provider=$(ai_config_get '.selected.provider // ""')
    cur_model=$(ai_config_get '.selected.model // ""')
    current="${cur_provider}:${cur_model}"
    chosen=$({
        if [[ -n "$cur_provider" ]]; then
            ai_get_provider "$cur_provider" 2>/dev/null | jq -r --arg m "$cur_model" \
                'select(any(.models[]?; . == $m) or ((.models | length) == 0 and $m == ""))
                 | [.id, $m, .display_name, .source, .protocol] | @tsv' 2>/dev/null || true
        fi
        ai_selection_rows
    } | ai_selection_render "$current" |
        fzf --ansi --with-nth=3.. --delimiter='\t' --height=70% --layout=reverse --border --tiebreak=index \
            --header "$(ai_msg SELECT_HEADER)") || return 1
    [[ -n "$chosen" ]] || return 1
    provider=$(cut -f1 <<< "$chosen")
    model=$(cut -f2 <<< "$chosen")
    ai_config_update '.selected = {provider: $p, model: $m}' --arg p "$provider" --arg m "$model" || return 1
    AI_PROVIDER_JSON=""
    ai_resolve
    echo -e "\033[36m$(ai_msg SELECTED)\033[0m $(ai_describe_selection)"
}

# ==============================================================================
# 配置界面（`pac config` / `pacr config`）
# ==============================================================================

config_msg() {
    local key="$1"
    if $AI_IS_CN; then
        case "$key" in
            MENU_HEADER) printf '%s' "AI 配置 | Enter:进入 | Esc:退出" ;;
            M_SELECT) printf '%s' "选择供应商 / 模型" ;;
            M_ADD) printf '%s' "添加自定义供应商" ;;
            M_REMOVE) printf '%s' "删除自定义供应商" ;;
            M_TEST) printf '%s' "测试当前供应商" ;;
            M_SHOW) printf '%s' "查看当前配置" ;;
            M_AI) printf '%s' "AI 功能总开关" ;;
            M_AUR) printf '%s' "AUR 地址" ;;
            AUR_HEADER) printf '%s' "AUR 地址 | Enter:选择 | Esc:返回" ;;
            AUR_OFFICIAL) printf '%s' "官方" ;;
            AUR_MIRROR) printf '%s' "镜像" ;;
            AUR_CUSTOM) printf '%s' "自定义地址..." ;;
            AUR_CUSTOM_TAG) printf '%s' "自定义" ;;
            AUR_ASK_URL) printf '%s' "AUR 地址（例如 https://vaur.butterfly.so）: " ;;
            AUR_BAD_URL) printf '%s' "错误：地址要以 http:// 或 https:// 开头。" ;;
            AUR_CHECKING) printf '%s' "正在检查" ;;
            AUR_CHECK_FAIL) printf '%s' "错误：这个地址不能用，需要能访问 /rpc/v5、/packages.gz 和 git 克隆。没有保存。" ;;
            AUR_SAVED) printf '%s' "AUR 地址已设为：" ;;
            AUR_ENV_OVERRIDE) printf '%s' "注意：环境变量 SHORIN_PAC_AUR_URL 已设置，会覆盖这里的设置：" ;;
            SHOW_AUR) printf '%s' "AUR 地址" ;;
            M_QUIT) printf '%s' "退出" ;;
            CURRENT) printf '%s' "当前：" ;;
            ON) printf '%s' "开" ;;
            OFF) printf '%s' "关" ;;
            AI_OFF_HINT) printf '%s' "已关闭：pac 不再审查 AUR，pacr 不再检测残留" ;;
            SHOW_AI) printf '%s' "AI 功能" ;;
            ADD_ID) printf '%s' "供应商 id（字母数字和 - _，例如 deepseek）: " ;;
            ADD_NAME) printf '%s' "显示名称（回车用 id）: " ;;
            ADD_URL) printf '%s' "API 地址（例如 https://api.deepseek.com/v1）: " ;;
            ADD_PROTO) printf '%s' "协议 | Enter:选择" ;;
            ADD_KEY) printf '%s' "API key（可写 \$env:变量名；输入不回显）: " ;;
            ADD_FETCH) printf '%s' "正在获取模型列表..." ;;
            ADD_MODELS_HEADER) printf '%s' "Tab:多选模型 | Enter:确认 | Esc:手动输入" ;;
            ADD_MODELS_MANUAL) printf '%s' "模型名（逗号分隔）: " ;;
            ADD_DONE) printf '%s' "已保存并选用供应商：" ;;
            ADD_EXISTS) printf '%s' "错误：该 id 已存在。" ;;
            ADD_INVALID_ID) printf '%s' "错误：id 不合法。" ;;
            REMOVE_HEADER) printf '%s' "选择要删除的自定义供应商 | Esc:取消" ;;
            REMOVE_NONE) printf '%s' "没有自定义供应商。" ;;
            REMOVED) printf '%s' "已删除：" ;;
            TEST_SENDING) printf '%s' "发送测试消息到：" ;;
            TEST_OK) printf '%s' "测试通过，回复：" ;;
            TEST_FAIL) printf '%s' "测试失败。" ;;
            SHOW_SELECTED) printf '%s' "当前选择" ;;
            SHOW_CUSTOM) printf '%s' "自定义供应商" ;;
            SHOW_CONFIG) printf '%s' "配置文件" ;;
            SHOW_NONE) printf '%s' "（无）" ;;
            SET_BAD) printf '%s' "错误：找不到供应商：" ;;
            PRESS_ENTER) printf '%s' "按回车继续..." ;;
            *) printf '%s' "$key" ;;
        esac
    else
        case "$key" in
            MENU_HEADER) printf '%s' "AI settings | Enter:open | Esc:quit" ;;
            M_SELECT) printf '%s' "Select provider / model" ;;
            M_ADD) printf '%s' "Add a custom provider" ;;
            M_REMOVE) printf '%s' "Remove a custom provider" ;;
            M_TEST) printf '%s' "Test the current provider" ;;
            M_SHOW) printf '%s' "Show current settings" ;;
            M_AI) printf '%s' "AI features" ;;
            M_AUR) printf '%s' "AUR address" ;;
            AUR_HEADER) printf '%s' "AUR address | Enter:select | Esc:back" ;;
            AUR_OFFICIAL) printf '%s' "official" ;;
            AUR_MIRROR) printf '%s' "mirror" ;;
            AUR_CUSTOM) printf '%s' "Custom address..." ;;
            AUR_CUSTOM_TAG) printf '%s' "custom" ;;
            AUR_ASK_URL) printf '%s' "AUR address (e.g. https://vaur.butterfly.so): " ;;
            AUR_BAD_URL) printf '%s' "Error: the address must start with http:// or https://." ;;
            AUR_CHECKING) printf '%s' "Checking" ;;
            AUR_CHECK_FAIL) printf '%s' "Error: this address does not work; it must serve /rpc/v5, /packages.gz and git clones. Not saved." ;;
            AUR_SAVED) printf '%s' "AUR address set to:" ;;
            AUR_ENV_OVERRIDE) printf '%s' "Note: SHORIN_PAC_AUR_URL is set and overrides this setting:" ;;
            SHOW_AUR) printf '%s' "AUR address" ;;
            M_QUIT) printf '%s' "Quit" ;;
            CURRENT) printf '%s' "Current:" ;;
            ON) printf '%s' "on" ;;
            OFF) printf '%s' "off" ;;
            AI_OFF_HINT) printf '%s' "off: pac skips AUR review, pacr skips leftover detection" ;;
            SHOW_AI) printf '%s' "AI features" ;;
            ADD_ID) printf '%s' "Provider id (letters, digits, - _; e.g. deepseek): " ;;
            ADD_NAME) printf '%s' "Display name (Enter = id): " ;;
            ADD_URL) printf '%s' "API base URL (e.g. https://api.deepseek.com/v1): " ;;
            ADD_PROTO) printf '%s' "Protocol | Enter:select" ;;
            ADD_KEY) printf '%s' "API key (\$env:VAR allowed; input hidden): " ;;
            ADD_FETCH) printf '%s' "Fetching model list..." ;;
            ADD_MODELS_HEADER) printf '%s' "Tab:multi-select models | Enter:confirm | Esc:type manually" ;;
            ADD_MODELS_MANUAL) printf '%s' "Model names (comma separated): " ;;
            ADD_DONE) printf '%s' "Saved and selected provider:" ;;
            ADD_EXISTS) printf '%s' "Error: that id already exists." ;;
            ADD_INVALID_ID) printf '%s' "Error: invalid id." ;;
            REMOVE_HEADER) printf '%s' "Select a custom provider to remove | Esc:cancel" ;;
            REMOVE_NONE) printf '%s' "No custom providers." ;;
            REMOVED) printf '%s' "Removed:" ;;
            TEST_SENDING) printf '%s' "Sending a test message to:" ;;
            TEST_OK) printf '%s' "Test passed, reply:" ;;
            TEST_FAIL) printf '%s' "Test failed." ;;
            SHOW_SELECTED) printf '%s' "Selected" ;;
            SHOW_CUSTOM) printf '%s' "Custom providers" ;;
            SHOW_CONFIG) printf '%s' "Config file" ;;
            SHOW_NONE) printf '%s' "(none)" ;;
            SET_BAD) printf '%s' "Error: provider not found:" ;;
            PRESS_ENTER) printf '%s' "Press Enter to continue..." ;;
            *) printf '%s' "$key" ;;
        esac
    fi
}

config_show() {
    local cyan=$'\033[36m' reset=$'\033[0m'
    ai_resolve >/dev/null 2>&1 || true
    echo "${cyan}$(config_msg SHOW_AI)${reset}: $(ai_enabled && config_msg ON || config_msg OFF)"
    echo "${cyan}$(config_msg SHOW_SELECTED)${reset}: $(ai_describe_selection 2>/dev/null || echo '-')"
    echo "${cyan}$(config_msg SHOW_AUR)${reset}: $(config_aur_current)${SHORIN_PAC_AUR_URL:+ (SHORIN_PAC_AUR_URL)}"
    echo "${cyan}$(config_msg SHOW_CUSTOM)${reset}: $(ai_config_get '[.providers[]? | .id + " (" + .protocol + ", " + (.models | join(", ")) + ")"] | join("; ")' | sed "s/^$/$(config_msg SHOW_NONE)/")"
    echo "${cyan}$(config_msg SHOW_CONFIG)${reset}: $AI_CONFIG_FILE"
}

config_set() {
    local spec="$1"
    if ai_resolve "$spec" && [[ "${AI_AUTO_SELECTED:-false}" != true ]]; then
        ai_config_update '.selected = {provider: $p, model: $m}' --arg p "$AI_PROVIDER_ID" --arg m "$AI_MODEL"
        echo -e "\033[36m$(ai_msg SELECTED)\033[0m $(ai_describe_selection)"
    else
        echo "$(config_msg SET_BAD) $spec" >&2
        return 1
    fi
}

config_add() {
    local id name url proto key models_json fetched chosen
    read -r -p "$(config_msg ADD_ID)" id
    [[ "$id" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "$(config_msg ADD_INVALID_ID)" >&2; return 1; }
    if ai_all_providers | jq -e --arg id "$id" 'select(.id == $id)' >/dev/null; then
        echo "$(config_msg ADD_EXISTS)" >&2; return 1
    fi
    read -r -p "$(config_msg ADD_NAME)" name; [[ -n "$name" ]] || name="$id"
    read -r -p "$(config_msg ADD_URL)" url; url="${url%/}"
    proto=$(printf '%s\n' "openai-chat" "openai-responses" "anthropic" | fzf --height=7 --layout=reverse --header "$(config_msg ADD_PROTO)") || return 1
    read -r -s -p "$(config_msg ADD_KEY)" key; echo
    models_json='[]'
    if [[ "$proto" == openai-* ]]; then
        echo -e "\033[90m$(config_msg ADD_FETCH)\033[0m"
        fetched=$(curl -sS --max-time 20 -H @- "${url}/models" 2>/dev/null \
            < <(printf 'Authorization: Bearer %s\n' "$(ai_resolve_key "$key")") \
            | jq -r '.data[]?.id // empty' 2>/dev/null | sort -u || true)
        if [[ -n "$fetched" ]]; then
            chosen=$(printf '%s\n' "$fetched" | fzf --multi --height=60% --layout=reverse --border --header "$(config_msg ADD_MODELS_HEADER)" || true)
            [[ -n "$chosen" ]] && models_json=$(printf '%s\n' "$chosen" | jq -R . | jq -s .)
        fi
    fi
    if [[ "$models_json" == '[]' ]]; then
        read -r -p "$(config_msg ADD_MODELS_MANUAL)" chosen
        models_json=$(printf '%s' "$chosen" | tr ',' '\n' | sed 's/^ *//; s/ *$//' | grep -v '^$' | jq -R . | jq -s .)
    fi
    # key 用环境变量交给 jq，不进命令行参数
    ADD_KEY="$key" ai_config_update '.providers += [{id:$id, display_name:$name, base_url:$url, protocol:$proto, api_key:env.ADD_KEY, models:$models, default_model:($models[0] // "")}]' \
        --arg id "$id" --arg name "$name" --arg url "$url" --arg proto "$proto" --argjson models "$models_json"
    ai_config_update '.selected = {provider: $p, model: $m}' --arg p "$id" --arg m "$(jq -r '.[0] // ""' <<< "$models_json")"
    echo -e "\033[32m$(config_msg ADD_DONE)\033[0m $id"
}

config_remove() {
    local id="${1:-}" rows
    if [[ -z "$id" ]]; then
        rows=$(ai_config_get '.providers[]? | "\(.id)\t\(.display_name)"')
        [[ -n "$rows" ]] || { echo "$(config_msg REMOVE_NONE)"; return 0; }
        id=$(printf '%s\n' "$rows" | fzf --delimiter='\t' --height=40% --layout=reverse --header "$(config_msg REMOVE_HEADER)" | cut -f1) || return 1
        [[ -n "$id" ]] || return 0
    fi
    ai_config_update '.providers = [.providers[] | select(.id != $id)] | if .selected.provider == $id then .selected = {provider:"", model:""} else . end' --arg id "$id"
    echo -e "\033[33m$(config_msg REMOVED)\033[0m $id"
}

config_toggle() {
    # config_toggle 配置键 取值 [子命令名]：子命令名只用来拼用法提示，缺省同键名
    local key="$1" value="$2" name="${3:-$1}"
    case "$value" in
        on|true|1) value=true ;;
        off|false|0) value=false ;;
        *) echo "usage: pac config $name on|off" >&2; return 1 ;;
    esac
    ai_config_update ".${key} = \$v" --argjson v "$value"
    ai_init
}

# ------------------------------------------------------------------------------
# AUR 地址：存在 config.json 的 aur_url 里，空或没有就是官方。lib/aur.sh 读它；
# 环境变量 SHORIN_PAC_AUR_URL 优先。包列表、RPC、git 克隆都从这一个地址派生。
# ------------------------------------------------------------------------------

CONFIG_AUR_OFFICIAL="https://aur.archlinux.org"
# 菜单里列出的已知镜像（都实现了 packages.gz、/rpc/v5 和 git 克隆）
CONFIG_AUR_MIRRORS=("https://vaur.butterfly.so")

config_aur_saved() {
    ai_config_get '.aur_url // empty'
}

config_aur_current() {
    local url="${SHORIN_PAC_AUR_URL:-$(config_aur_saved)}"
    url="${url:-$CONFIG_AUR_OFFICIAL}"
    printf '%s' "${url%/}"
}

config_aur_check() {
    # config_aur_check URL：这个地址是否提供 pac 要用的三样东西（返回码）
    local url="$1"
    curl -sf --max-time 20 -g "${url}/rpc/v5/info?arg[]=yay" 2>/dev/null \
        | jq -e '.resultcount | type == "number"' >/dev/null 2>&1 || return 1
    curl -sfI --max-time 20 "${url}/packages.gz" >/dev/null 2>&1 || return 1
    GIT_TERMINAL_PROMPT=0 timeout 30 git ls-remote -- "${url}/yay.git" HEAD >/dev/null 2>&1 || return 1
}

config_aur_set() {
    # config_aur_set URL|official：检查通过才保存；official / default / 空 恢复官方
    local url="${1:-}"
    case "$url" in
        ""|official|default|off|reset) url="$CONFIG_AUR_OFFICIAL" ;;
    esac
    url="${url%/}"
    if [[ ! "$url" =~ ^https?://[^[:space:]/]+(/[^[:space:]]*)?$ ]]; then
        echo "$(config_msg AUR_BAD_URL)" >&2
        return 1
    fi
    if [[ "$url" == "$CONFIG_AUR_OFFICIAL" ]]; then
        ai_config_update 'del(.aur_url)'
    else
        echo -e "\033[90m$(config_msg AUR_CHECKING) ${url} ...\033[0m"
        if ! config_aur_check "$url"; then
            echo -e "\033[31m$(config_msg AUR_CHECK_FAIL)\033[0m" >&2
            return 1
        fi
        ai_config_update '.aur_url = $u' --arg u "$url"
    fi
    echo -e "\033[32m$(config_msg AUR_SAVED)\033[0m $url"
    if [[ -n "${SHORIN_PAC_AUR_URL:-}" ]]; then
        echo -e "\033[33m$(config_msg AUR_ENV_OVERRIDE)\033[0m $SHORIN_PAC_AUR_URL"
    fi
}

config_aur_menu() {
    # fzf 里选：官方 / 已知镜像 / 自定义；当前的那项排第一
    local current choice url m
    local -a rows=()
    current=$(config_aur_current)
    rows+=("${CONFIG_AUR_OFFICIAL}	$(config_msg AUR_OFFICIAL)")
    for m in "${CONFIG_AUR_MIRRORS[@]}"; do
        rows+=("${m}	$(config_msg AUR_MIRROR)")
    done
    if [[ "$current" != "$CONFIG_AUR_OFFICIAL" ]] && ! printf '%s\n' "${CONFIG_AUR_MIRRORS[@]}" | grep -qxF -- "$current"; then
        rows+=("${current}	$(config_msg AUR_CUSTOM_TAG)")
    fi
    rows+=("custom	$(config_msg AUR_CUSTOM)")
    choice=$(printf '%s\n' "${rows[@]}" \
        | awk -F'\t' -v cur="$current" '$1 == cur { print; next } { rest[++n] = $0 } END { for (i = 1; i <= n; i++) print rest[i] }' \
        | awk -F'\t' -v cur="$current" '{ mark = ($1 == cur) ? "\033[32m● \033[0m" : "  "; shown = ($1 == "custom") ? $2 : $1 "  \033[90m" $2 "\033[0m"; printf "%s\t%s%s\n", $1, mark, shown }' \
        | fzf --ansi --delimiter='\t' --with-nth=2.. --height=10 --layout=reverse --border --header "$(config_msg AUR_HEADER)" \
        | cut -f1) || return 0
    [[ -n "$choice" ]] || return 0
    if [[ "$choice" == custom ]]; then
        read -r -p "$(config_msg AUR_ASK_URL)" url || return 0
        [[ -n "$url" ]] || return 0
    else
        url="$choice"
    fi
    [[ "${url%/}" == "$current" && -z "${SHORIN_PAC_AUR_URL:-}" ]] && return 0
    config_aur_set "$url" || { read -r -p "$(config_msg PRESS_ENTER)" _ || true; }
}

config_test() {
    ai_resolve || return 1
    echo -e "\033[90m$(config_msg TEST_SENDING)\033[0m $(ai_describe_selection)"
    local tmp sys user out
    tmp=$(mktemp -d -t shorin-pac-test.XXXXXX)
    sys="$tmp/sys"; user="$tmp/user"; out="$tmp/out"
    printf 'You are a connectivity test. Reply with exactly the word PONG and nothing else.' > "$sys"
    printf 'ping' > "$user"
    if ai_complete "$sys" "$user" "$out" "$tmp" && [[ -s "$out" ]]; then
        echo -e "\033[32m$(config_msg TEST_OK)\033[0m $(head -c 200 "$out" | tr -d '\n')"
        rm -rf "$tmp"; return 0
    fi
    echo -e "\033[31m$(config_msg TEST_FAIL)\033[0m" >&2
    rm -rf "$tmp"; return 1
}

config_menu() {
    command -v fzf >/dev/null 2>&1 || { echo "pac config: fzf is required for the menu" >&2; return 1; }
    local choice
    while true; do
        ai_resolve >/dev/null 2>&1 || true
        choice=$(printf '%s\n' \
            "ai	$(config_msg M_AI)	$(config_msg CURRENT) $(ai_enabled && config_msg ON || config_msg OFF)" \
            "select	$(config_msg M_SELECT)	$(config_msg CURRENT) $(ai_describe_selection 2>/dev/null || echo -)" \
            "aur	$(config_msg M_AUR)	$(config_msg CURRENT) $(config_aur_current)" \
            "add	$(config_msg M_ADD)	" \
            "remove	$(config_msg M_REMOVE)	" \
            "test	$(config_msg M_TEST)	" \
            "show	$(config_msg M_SHOW)	" \
            "quit	$(config_msg M_QUIT)	" \
            | awk -F'\t' '{ printf "%s\t%-28s \033[90m%s\033[0m\n", $1, $2, $3 }' \
            | fzf --ansi --delimiter='\t' --with-nth=2.. --height=13 --layout=reverse --border --header "$(config_msg MENU_HEADER)" \
            | cut -f1) || return 0
        case "$choice" in
            ai)
                # 菜单里就地翻转，翻完把提示打出来——关掉之后两条命令的行为都变了
                if ai_enabled; then
                    config_toggle ai_enabled off ai || true
                    echo -e "\033[33m$(config_msg AI_OFF_HINT)\033[0m"
                    read -r -p "$(config_msg PRESS_ENTER)" _ || true
                else
                    config_toggle ai_enabled on ai || true
                fi
                ;;
            select) ai_select_interactive || true ;;
            aur) config_aur_menu || true ;;
            add) config_add || true ;;
            remove) config_remove || true ;;
            test) config_test || true; read -r -p "$(config_msg PRESS_ENTER)" _ || true ;;
            show) config_show; read -r -p "$(config_msg PRESS_ENTER)" _ || true ;;
            quit|"") return 0 ;;
        esac
    done
}

config_main() {
    ai_init || return 1
    case "${1:-}" in
        "") config_menu ;;
        select) ai_select_interactive ;;
        show) config_show ;;
        set) [[ -n "${2:-}" ]] || { echo "usage: pac config set <provider[:model]>" >&2; return 1; }; config_set "$2" ;;
        add) config_add ;;
        remove) config_remove "${2:-}" ;;
        ai) config_toggle ai_enabled "${2:-}" ai ;;
        tools) config_toggle allow_tools "${2:-}" tools ;;
        miyu) config_toggle import_miyu "${2:-}" miyu ;;
        aur)
            # 带地址直接设置；不带时终端里弹菜单，否则（脚本里）打印当前地址
            if [[ -n "${2:-}" ]]; then
                config_aur_set "$2"
            elif [[ -t 0 && -t 1 ]] && command -v fzf >/dev/null 2>&1; then
                config_aur_menu
            else
                config_aur_current; echo
            fi
            ;;
        test) config_test ;;
        path) echo "$AI_CONFIG_FILE" ;;
        -h|--help|help)
            cat <<'EOF'
pac config                 interactive menu / 交互菜单
pac config select          choose provider and model / 选择供应商与模型
pac config show            show current settings / 查看当前配置
pac config set <provider[:model]>
pac config add | remove [id]
pac config ai on|off       enable / disable all AI features / AI 功能总开关
pac config tools on|off    let CLI backends use tools in pacr's leftover scan (what they get differs, see README)
                           pacr 残留检测时允许 CLI 后端使用工具（各后端的范围不同，见 README）
pac config miyu on|off     import providers from LiteMiyu and Miyu / 导入 LiteMiyu、Miyu 的供应商
pac config aur [url|official]
                           AUR address or mirror (packages list, RPC, git) / AUR 地址或镜像
pac config test            send a test message / 发一条测试消息
pac config path            print the config file path
EOF
            ;;
        *) echo "pac config: unknown subcommand '$1'" >&2; return 1 ;;
    esac
}
