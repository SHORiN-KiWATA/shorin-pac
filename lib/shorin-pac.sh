#!/usr/bin/env bash
# shorin-pac 的共享库：AI 供应商层 + 配置界面。被 pac / pacr 以 `source` 方式加载。
#
# 设计要点：
# - 只做“一次性补全”：给一份 system 提示词和一份 user 文本，拿回一段文本。
#   没有上下文、记忆、流式；所有后端行为一致。
# - 后端（protocol）：
#     openai-chat   任何 OpenAI Chat Completions 兼容 HTTP 端点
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
#   没有的话这一层就是空的）；内置（检测到的本机 CLI）。
# - 依赖：bash 4+、jq、curl。fzf 只在交互选择时需要。
#
# 对外函数（其余均为内部函数）：
#   ai_init                       初始化路径与配置（顺带把 AI_ENABLED 读出来）
#   ai_enabled                    AI 功能总开关是否打开（返回码）
#   ai_resolve [provider:model]   解析当前选择，设置 AI_PROVIDER_ID / AI_MODEL / AI_PROVIDER_JSON
#   ai_backend_has_tools          当前后端是否可用工具（返回码）
#   ai_complete SYS USER OUT [WORKDIR]         纯文本补全
#   ai_json_complete SYS USER OUT [WORKDIR] [JQ_CHECK]   补全 + 抽取 JSON + 校验（失败重试一次）
#   ai_select_interactive         fzf 选择供应商/模型并写入配置
#   ai_describe_selection         一行文字描述当前选择
#   ai_first_run                  首次使用时询问是否启用 AI，回答过或配置过就什么也不做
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
            THINKING) printf '%s' "正在等待 AI 响应" ;;
            NO_PROVIDER) printf '%s' "错误：未找到可用的 AI 供应商，请运行 pac config 配置。" ;;
            AUTO_HINT) printf '%s' "（自动选择）" ;;
            ERR_DEPS) printf '%s' "错误：AI 功能需要 curl 和 jq。" ;;
            ERR_HTTP) printf '%s' "错误：AI 接口请求失败。" ;;
            ERR_CLI) printf '%s' "错误：AI 命令行工具运行失败。" ;;
            ERR_EMPTY) printf '%s' "错误：AI 返回内容为空。" ;;
            ERR_JSON) printf '%s' "错误：无法解析 AI 返回的内容。" ;;
            RETRY) printf '%s' "正在重试……" ;;
            RETRY_JSON) printf '%s' "无法解析 AI 返回的内容，正在重试……" ;;
            ERR_BINARY) printf '%s' "错误：未找到命令：" ;;
            ERR_NO_KEY) printf '%s' "错误：未配置 API 密钥：" ;;
            SELECT_HEADER) printf '%s' "选择供应商 | Enter:选择 | Esc:取消 | ● 当前" ;;
            TAG_CLI) printf '%s' "本机命令行工具" ;;
            TAG_AGENT) printf '%s' "使用 %s 当前的模型" ;;
            TAG_IMPORT) printf '%s' "从 %s 导入" ;;
            TAG_USER) printf '%s' "已添加" ;;
            SELECTED) printf '%s' "已选择：" ;;
            RATE_LIMIT) printf '%s' "请求过于频繁（429），请稍后重试或更换供应商。" ;;
            SETUP_TITLE) printf '%s' "AI 功能" ;;
            SETUP_BODY) printf '%s\n' "AUR 软件包由用户上传，可能存在安全风险。" "推荐使用 AI 审查，卸载时也能使用 AI 检查残留。" "选择 n 将关闭 AI 功能，可在 pac config 中重新启用。" ;;
            SETUP_ENABLE) printf '%s' "是否启用 AI 功能？[Y/n] " ;;
            TAG_API) printf '%s' "API，需要密钥" ;;
            TAG_LOCAL) printf '%s' "本机服务" ;;
            TAG_CUSTOM) printf '%s' "兼容 OpenAI 或 Anthropic 的 API" ;;
            NAME_CUSTOM) printf '%s' "自定义" ;;
            MODEL_HEADER) printf '%s' "选择模型 | Enter:选择 | Esc:返回 | ● 当前" ;;
            MODEL_FETCH) printf '%s' "正在获取模型列表……" ;;
            MODEL_FETCH_FAIL) printf '%s' "无法获取模型列表%s。" ;;
            MODEL_INPUT) printf '%s' "模型名：" ;;
            MODEL_NONE) printf '%s' "错误：%s 中没有可用的模型。" ;;
            KEY_INPUT) printf '%s' "%s API 密钥（输入不显示，支持 \$env:变量名）：" ;;
            KEY_BAD) printf '%s' "错误：API 密钥无效。" ;;
            KEY_DENIED) printf '%s' "错误：此 API 密钥没有访问权限。" ;;
            URL_INPUT) printf '%s' "API 地址（例如 https://api.example.com/v1）：" ;;
            URL_BAD) printf '%s' "错误：API 地址必须以 http:// 或 https:// 开头。" ;;
            PROTO_HEADER) printf '%s' "选择 API 协议 | Enter:选择 | Esc:返回" ;;
            *) printf '%s' "$key" ;;
        esac
    else
        case "$key" in
            THINKING) printf '%s' "Waiting for the AI" ;;
            NO_PROVIDER) printf '%s' "Error: no usable AI provider found. Run 'pac config' to set one up." ;;
            AUTO_HINT) printf '%s' "(auto-selected)" ;;
            ERR_DEPS) printf '%s' "Error: AI features require curl and jq." ;;
            ERR_HTTP) printf '%s' "Error: the AI API request failed." ;;
            ERR_CLI) printf '%s' "Error: the AI command-line tool failed." ;;
            ERR_EMPTY) printf '%s' "Error: the AI returned an empty response." ;;
            ERR_JSON) printf '%s' "Error: could not parse the AI response." ;;
            RETRY) printf '%s' "Retrying..." ;;
            RETRY_JSON) printf '%s' "Could not parse the AI response; retrying..." ;;
            ERR_BINARY) printf '%s' "Error: command not found: " ;;
            ERR_NO_KEY) printf '%s' "Error: no API key configured: " ;;
            SELECT_HEADER) printf '%s' "Provider | Enter:select | Esc:cancel | ● current" ;;
            TAG_CLI) printf '%s' "local command-line tool" ;;
            TAG_AGENT) printf '%s' "uses the current model of %s" ;;
            TAG_IMPORT) printf '%s' "imported from %s" ;;
            TAG_USER) printf '%s' "added" ;;
            SELECTED) printf '%s' "Selected: " ;;
            RATE_LIMIT) printf '%s' "Too many requests (429). Try again later or switch to another provider." ;;
            SETUP_TITLE) printf '%s' "AI features" ;;
            SETUP_BODY) printf '%s\n' "AUR packages are uploaded by users and may pose security risks." "AI review is recommended. AI can also check for leftover files when you remove packages." "Choosing n turns the AI features off. Turn them on again in 'pac config'." ;;
            SETUP_ENABLE) printf '%s' "Enable AI features? [Y/n] " ;;
            TAG_API) printf '%s' "API, key required" ;;
            TAG_LOCAL) printf '%s' "local service" ;;
            TAG_CUSTOM) printf '%s' "OpenAI or Anthropic compatible API" ;;
            NAME_CUSTOM) printf '%s' "Custom" ;;
            MODEL_HEADER) printf '%s' "Model | Enter:select | Esc:back | ● current" ;;
            MODEL_FETCH) printf '%s' "Getting the model list..." ;;
            MODEL_FETCH_FAIL) printf '%s' "Could not get the model list%s." ;;
            MODEL_INPUT) printf '%s' "Model: " ;;
            MODEL_NONE) printf '%s' "Error: %s has no usable models." ;;
            KEY_INPUT) printf '%s' "%s API key (hidden; \$env:VAR is supported): " ;;
            KEY_BAD) printf '%s' "Error: the API key is invalid." ;;
            KEY_DENIED) printf '%s' "Error: this API key has no access." ;;
            URL_INPUT) printf '%s' "API address (e.g. https://api.example.com/v1): " ;;
            URL_BAD) printf '%s' "Error: the API address must start with http:// or https://." ;;
            PROTO_HEADER) printf '%s' "API protocol | Enter:select | Esc:back" ;;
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
            # Zen 的免费模型要求保留 shell 工具，这里禁用了它，调用会返回 403，因此不列出
            m=$(ai_cli_models opencode | { grep -vE '^opencode/(big-pickle|.*-free)$' || true; } | jq -Rn '[inputs]')
            [[ "$m" != '[]' ]] || return 0
            jq -cn --argjson m "$m" \
                '{id:"opencode", source:"builtin", display_name:"opencode", protocol:"opencode", models:$m, default_model:$m[0]}'
            ;;
    esac
}

ai_builtin_provider() {
    # ai_builtin_provider <id>：本机命令行工具，命令不存在时没有输出。
    # codex / agy / opencode 要向它们查询模型列表（有缓存时不查询），所以只构造要用的那一个。
    case "$1" in
        claude-code)
            command -v claude >/dev/null 2>&1 || return 0
            jq -cn '{id:"claude-code", source:"builtin", display_name:"Claude Code", protocol:"claude-code",
                     models:["sonnet","opus","haiku","fable"], default_model:"sonnet"}'
            ;;
        litemiyu)
            command -v litemiyu >/dev/null 2>&1 || return 0
            jq -cn '{id:"litemiyu", source:"builtin", display_name:"LiteMiyu", protocol:"litemiyu", models:["auto"], default_model:"auto"}'
            ;;
        miyu)
            command -v miyu >/dev/null 2>&1 && ai_miyu_is_current || return 0
            jq -cn '{id:"miyu", source:"builtin", display_name:"Miyu", protocol:"miyu", models:["auto"], default_model:"auto"}'
            ;;
        codex|opencode) ! command -v "$1" >/dev/null 2>&1 || ai_cli_provider_json "$1" ;;
        antigravity) ! command -v agy >/dev/null 2>&1 || ai_cli_provider_json antigravity ;;
    esac
}

ai_get_provider() {
    # ai_get_provider <id> → JSON 或失败
    # 同 id 时的优先级：用户配置 > LiteMiyu / Miyu 导入 > 本机命令行工具。
    local id="$1" found
    found=$({
        ai_user_providers
        ai_agent_providers litemiyu
        ai_agent_providers miyu
        ai_builtin_provider "$id" | while IFS= read -r line; do printf '%s\n' "$line" | ai_normalize_provider; done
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
    # 逐个检测，找到就停：全部列一遍要等每个命令行工具报出模型列表，得好几秒。
    # opencode 放在最后：它的列表里第一个模型是什么说不准，取列表也最慢。
    # 先看用户自己添加的，再看本机命令行工具
    local id
    id=$(ai_config_get '.providers[0].id // ""')
    [[ -z "$id" ]] || { printf '%s' "$id"; return 0; }
    for id in claude-code codex antigravity litemiyu miyu opencode; do
        if ai_get_provider "$id" >/dev/null; then
            printf '%s' "$id"
            return 0
        fi
    done
    return 1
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
    AI_PROVIDER_JSON=""
    [[ -z "$provider" ]] || AI_PROVIDER_JSON=$(ai_get_provider "$provider") || AI_PROVIDER_JSON=""
    if [[ -z "$AI_PROVIDER_JSON" ]]; then
        # 没有选过，或者选过的供应商已不可用（例如 CLI 被卸载）：自动探测
        model=""
        auto=true
        if ! provider=$(ai_auto_provider_id) || ! AI_PROVIDER_JSON=$(ai_get_provider "$provider"); then
            AI_PROVIDER_JSON=""
            echo "$(ai_msg NO_PROVIDER)" >&2
            return 1
        fi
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
    [[ -n "$AI_PROVIDER_JSON" ]] || return 1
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
    # 终端里每秒在同一行刷新，写完光标回到行首，后面的输出直接盖住它；写进文件时每 10 秒一行
    local label="${1:-$(ai_msg THINKING)}" every=10 end='\n'
    [[ ! -t 2 ]] || { every=1; end='\033[K\r'; }
    (
        trap 'exit 0' TERM INT
        started=$SECONDS
        while true; do
            sleep "$every" &
            wait $! || exit 0
            printf "\033[90m   %s (%ss)\033[0m$end" "$label" "$((SECONDS - started))" >&2
        done
    ) &
    AI_HEARTBEAT_PID=$!
}

ai_heartbeat_stop() {
    if [[ -n "$AI_HEARTBEAT_PID" ]]; then
        kill "$AI_HEARTBEAT_PID" 2>/dev/null || true
        wait "$AI_HEARTBEAT_PID" 2>/dev/null || true
        [[ ! -t 2 ]] || printf '\033[K' >&2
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

ai_new_session() { printf 'ses_%s' "$(od -An -N13 -tx1 /dev/urandom | tr -d ' \n')"; }

ai_provider_headers() {
    # ai_provider_headers URL：供应商要求的请求头。按地址判断，自定义和导入的供应商也会带上。
    # OpenCode Go 不带会话编号时返回 400 MissingSessionID；Command Code 自 2026-12-23 起返回 400 session_id_required。
    # 同一次审查（包括重试）使用同一个编号。
    case "$1" in
        https://opencode.ai/*) printf 'x-opencode-session: %s\n' "${AI_SESSION_ID:-$(ai_new_session)}" ;;
        https://api.commandcode.ai/*) printf 'CommandCode-Session-Id: %s\n' "${AI_SESSION_ID:-$(ai_new_session)}" ;;
    esac
}

ai_http_post() {
    # ai_http_post URL BODY_FILE RESP_FILE HEADER...
    # HEADER 里有 API key，从标准输入交给 curl（-H @-）：写进命令行参数的话，
    # 本机其他用户用 ps 就能看到。
    local url="$1" body="$2" resp="$3"; shift 3
    local code
    code=$(curl --silent --show-error --proto '=https,http' --tlsv1.2 \
        --connect-timeout 15 --max-time "$AI_HTTP_TIMEOUT" \
        --max-filesize "$AI_MAX_OUTPUT_BYTES" \
        -H 'Content-Type: application/json' -H 'Accept: application/json' \
        --user-agent 'shorin-pac/1' \
        -H @- --data-binary "@${body}" \
        -o "$resp" -w '%{http_code}' "$url" 2>"${resp}.curlerr" < <(printf '%s\n' "$@"; ai_provider_headers "$url")) || {
        AI_LAST_ERROR="$(cat "${resp}.curlerr" 2>/dev/null)"
        return 1
    }
    AI_HTTP_CODE="$code"
    [[ "$code" =~ ^2 ]]
}

ai_http_error_message() {
    # 从响应体里抠错误信息
    local resp="$1"
    jq -r '(.error.message // .error // .message // empty) | tostring' "$resp" 2>/dev/null | head -c 500
}

ai_http_openai() {
    local sys="$1" user="$2" out="$3"
    local base key url body resp
    base=$(jq -r '.base_url' <<< "$AI_PROVIDER_JSON")
    key=$(ai_resolve_key "$(jq -r '.api_key' <<< "$AI_PROVIDER_JSON")")
    [[ -n "$key" ]] || { echo "$(ai_msg ERR_NO_KEY)$AI_PROVIDER_ID" >&2; return 1; }
    body="${out}.req"; resp="${out}.resp"
    jq -n --arg model "$AI_MODEL" --rawfile sys "$sys" --rawfile user "$user" \
        '{model:$model, stream:false, messages:[{role:"system",content:$sys},{role:"user",content:$user}]}' > "$body"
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
    jq -r '.choices[0].message.content // empty' "$resp" 2>/dev/null | ai_sanitize > "$out"
    rm -f "$body" "$resp" "${resp}.curlerr"
    [[ -s "$out" ]] || { echo "$(ai_msg ERR_EMPTY)" >&2; return 1; }
}

ai_http_openai_responses() {
    # OpenAI Responses API：POST {base}/responses，instructions = system，input = user
    local sys="$1" user="$2" out="$3"
    local base key url body resp
    base=$(jq -r '.base_url' <<< "$AI_PROVIDER_JSON")
    key=$(ai_resolve_key "$(jq -r '.api_key' <<< "$AI_PROVIDER_JSON")")
    [[ -n "$key" ]] || { echo "$(ai_msg ERR_NO_KEY)$AI_PROVIDER_ID" >&2; return 1; }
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
    [[ -n "$key" ]] || { echo "$(ai_msg ERR_NO_KEY)$AI_PROVIDER_ID" >&2; return 1; }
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
    echo "$(ai_msg ERR_HTTP)${AI_HTTP_CODE:+ HTTP $AI_HTTP_CODE} ${msg:-$AI_LAST_ERROR}" >&2
    rm -f "${resp}.curlerr"
}

# ------------------------------------------------------------------------------
# CLI 后端
# 约定：cwd = WORKDIR（AUR 构建目录 / 家目录），提示词从 stdin 或参数进，
# 结果文本写到 OUT。AI_ALLOW_TOOLS 开和关时各后端实际给到什么工具并不一样，
# docs/zh/ai.md 的「AI 可以使用的工具」有一张表，改这里的参数时一起改。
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
    command -v "$bin" >/dev/null 2>&1 || { echo "$(ai_msg ERR_BINARY)$bin" >&2; return 1; }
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
    command -v "$bin" >/dev/null 2>&1 || { echo "$(ai_msg ERR_BINARY)$bin" >&2; return 1; }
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
    command -v "$bin" >/dev/null 2>&1 || { echo "$(ai_msg ERR_BINARY)$bin" >&2; return 1; }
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
    command -v "$bin" >/dev/null 2>&1 || { echo "$(ai_msg ERR_BINARY)$bin" >&2; return 1; }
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
    # 编辑、联网一律拒绝；关工具时不能运行任何命令，开工具（只读）时放行 ls / du。
    local permission
    if [[ "$AI_ALLOW_TOOLS" == true ]]; then
        permission='{"permission":{"edit":"deny","webfetch":"deny","bash":{"*":"deny","ls":"allow","ls *":"allow","du *":"allow"}}}'
    else
        permission='{"permission":{"edit":"deny","webfetch":"deny","bash":"deny"}}'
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
    #   --ephemeral   不保存会话，审查内容不进会话列表。旧版没有这个选项，加上会报错，所以先看它认不认
    local sys="$1" user="$2" out="$3" workdir="$4" bin log
    bin=$(ai_provider_binary "$AI_PROVIDER_JSON")
    command -v "$bin" >/dev/null 2>&1 || { echo "$(ai_msg ERR_BINARY)$bin" >&2; return 1; }
    log="${out}.log"; : > "$log"
    local -a args=(ask --format text)
    [[ "$AI_ALLOW_TOOLS" == true ]] || args+=(--bare)
    if [[ "$("$bin" ask --help 2>/dev/null </dev/null)" == *--ephemeral* ]]; then args+=(--ephemeral); fi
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
    command -v "$bin" >/dev/null 2>&1 || { echo "$(ai_msg ERR_BINARY)$bin" >&2; return 1; }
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
    # Command Code 的 Claude 模型只有 Anthropic 接口，其余模型用 Chat Completions
    if [[ "$AI_MODEL" == claude-* && "$(jq -r '.base_url // ""' <<< "$AI_PROVIDER_JSON")" == https://api.commandcode.ai/* ]]; then proto=anthropic; fi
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
    local raw="${out}.raw" retry_user="${out}.retry" attempt replied=false AI_SESSION_ID
    AI_SESSION_ID=$(ai_new_session)
    for attempt in 1 2; do
        if [[ $attempt -eq 2 && "$replied" == false ]]; then
            echo "$(ai_msg RETRY)" >&2
        elif [[ $attempt -eq 2 ]]; then
            echo "$(ai_msg RETRY_JSON)" >&2
            {
                cat "$user"
                printf '\n\n---\nYour previous reply could not be parsed as the required JSON object. Reply again with ONLY the JSON object, no prose, no code fences. Previous reply (truncated):\n'
                head -c 4000 "$raw"
            } > "$retry_user"
            user="$retry_user"
        fi
        # 请求本身失败时，原因已经由后端输出，不能说成「无法解析」
        ai_complete "$sys" "$user" "$raw" "$workdir" || { replied=false; continue; }
        replied=true
        if ai_extract_json "$raw" "$out" && jq -e "$check" "$out" >/dev/null 2>&1; then
            rm -f "$retry_user"
            return 0
        fi
    done
    rm -f "$retry_user"
    [[ "$replied" == false ]] || echo "$(ai_msg ERR_JSON)" >&2
    return 1
}

# ------------------------------------------------------------------------------
# 交互选择（fzf）
# ------------------------------------------------------------------------------

# 常用 API：id|中文名|英文名|地址|协议。只需输入密钥，地址预先填好；id 与 models.dev 一致。
# 国内和海外（以及阿里云百炼的不同地域）的密钥不通用，所以各列一行。
AI_PRESETS='opencode-go|OpenCode Go|OpenCode Go|https://opencode.ai/inference/go/openai/v1|openai-chat
deepseek|DeepSeek|DeepSeek|https://api.deepseek.com/v1|openai-chat
commandcode|Command Code|Command Code|https://api.commandcode.ai/provider/v1|openai-chat
openai|OpenAI|OpenAI|https://api.openai.com/v1|openai-chat
anthropic|Anthropic|Anthropic|https://api.anthropic.com/v1|anthropic
google|Google Gemini|Google Gemini|https://generativelanguage.googleapis.com/v1beta/openai|openai-chat
openrouter|OpenRouter|OpenRouter|https://openrouter.ai/api/v1|openai-chat
meta|Meta Muse|Meta Muse|https://api.meta.ai/v1|openai-chat
zhipuai|智谱 GLM（国内）|Zhipu GLM (China)|https://open.bigmodel.cn/api/paas/v4|openai-chat
zai|Z.AI GLM（海外）|Z.AI GLM (Global)|https://api.z.ai/api/paas/v4|openai-chat
moonshotai-cn|Kimi（国内）|Kimi (China)|https://api.moonshot.cn/v1|openai-chat
moonshotai|Kimi（海外）|Kimi (Global)|https://api.moonshot.ai/v1|openai-chat
alibaba-cn|阿里云百炼（国内）|Alibaba Cloud (China)|https://dashscope.aliyuncs.com/compatible-mode/v1|openai-chat
alibaba|阿里云百炼（新加坡）|Alibaba Cloud (Singapore)|https://dashscope-intl.aliyuncs.com/compatible-mode/v1|openai-chat
siliconflow-cn|硅基流动（国内）|SiliconFlow (China)|https://api.siliconflow.cn/v1|openai-chat
siliconflow|硅基流动（海外）|SiliconFlow (Global)|https://api.siliconflow.com/v1|openai-chat
minimax-cn|MiniMax（国内）|MiniMax (China)|https://api.minimax.cn/v1|openai-chat
minimax|MiniMax（海外）|MiniMax (Global)|https://api.minimax.io/v1|openai-chat
ollama|Ollama|Ollama|http://localhost:11434/v1|openai-chat'

# 本机命令行工具：id|名称|命令。只列出已安装的
AI_CLIS='claude-code|Claude Code|claude
codex|Codex|codex
antigravity|Antigravity|agy
litemiyu|LiteMiyu|litemiyu
miyu|Miyu|miyu
opencode|opencode|opencode'

ai_provider_rows() {
    # 每行：id<TAB>类型<TAB>名称<TAB>说明。不向命令行工具查询模型，列表能立刻显示。
    local id name name_en bin url proto agent added
    added=$(ai_config_get '.providers[]?.id')
    ai_user_providers | jq -r --arg t "$(ai_msg TAG_USER)" '[.id, "have", .display_name, $t] | @tsv'
    while IFS='|' read -r id name bin; do
        if ! command -v "$bin" >/dev/null 2>&1 || { [[ "$id" == miyu ]] && ! ai_miyu_is_current; }; then
            continue
        elif [[ "$id" == *miyu ]]; then
            # shellcheck disable=SC2059
            printf '%s\thave\t%s\t%s\n' "$id" "$name" "$(printf "$(ai_msg TAG_AGENT)" "$name")"
        else
            printf '%s\thave\t%s\t%s\n' "$id" "$name" "$(ai_msg TAG_CLI)"
        fi
    done <<< "$AI_CLIS"
    for agent in litemiyu:LiteMiyu miyu:Miyu; do
        # shellcheck disable=SC2059
        ai_agent_providers "${agent%%:*}" | jq -r --arg t "$(printf "$(ai_msg TAG_IMPORT)" "${agent#*:}")" '[.id, "have", .display_name, $t] | @tsv'
    done
    while IFS='|' read -r id name name_en url proto; do
        ! grep -qxF -- "$id" <<< "$added" || continue
        $AI_IS_CN || name="$name_en"
        printf '%s\tpreset\t%s\t%s\n' "$id" "$name" "$(if [[ "$id" == ollama ]]; then ai_msg TAG_LOCAL; else ai_msg TAG_API; fi)"
    done <<< "$AI_PRESETS"
    printf 'custom\tcustom\t%s\t%s\n' "$(ai_msg NAME_CUSTOM)" "$(ai_msg TAG_CUSTOM)"
}

ai_fetch_models() {
    # ai_fetch_models 地址 协议 密钥：结果在 AI_FETCHED（每行一个模型），HTTP 状态码在 AI_FETCH_CODE（连不上时为 000）
    local url="$1" proto="$2" key resp try query=""
    local -a hdr
    key=$(ai_resolve_key "$3")
    AI_FETCHED=""
    if [[ "$proto" == anthropic ]]; then hdr=("x-api-key: $key" "anthropic-version: 2023-06-01"); query="?limit=1000"; else hdr=("Authorization: Bearer $key"); fi
    case "$url" in
        https://openrouter.ai/*) query="/user" ;; # /models 不验证密钥，/models/user 才验证
        https://api.siliconflow.*) query="?sub_type=chat" ;;
    esac
    echo -e "\033[90m$(ai_msg MODEL_FETCH)\033[0m"
    for try in "$url/models$query" "$url/v1/models$query"; do
        # 密钥从标准输入交给 curl，不出现在命令行参数里
        resp=$(curl -sS --proto '=https,http' --connect-timeout 10 --max-time 20 --user-agent 'shorin-pac/1' \
            -w '\n%{http_code}' -H @- "$try" 2>/dev/null < <(printf '%s\n' "${hdr[@]}")) || true
        AI_FETCH_CODE="${resp##*$'\n'}"
        [[ "$AI_FETCH_CODE" == 404 && "$url" != */v1 ]] || break
    done
    [[ "$AI_FETCH_CODE" == 2* ]] || return 1
    AI_FETCHED=$(jq -r '.data[]? | select((.type // "") | IN("decision", "embedding") | not) | .id // empty | sub("^models/"; "")' \
        <<< "${resp%$'\n'*}" 2>/dev/null | sort -u) || AI_FETCHED=""
    case "$url" in
        # 免费模型只能在 OpenCode 中使用，其他客户端会收到 403
        https://opencode.ai/*) AI_FETCHED=$(grep -v -- '-free$' <<< "$AI_FETCHED") || true ;;
        https://api.commandcode.ai/*)
            # 模型列表不验证密钥：发一个空请求，密钥无效时返回 401，有效时因缺少参数返回 400，不计费
            try=$(curl -sS --proto '=https' --connect-timeout 10 --max-time 20 --user-agent 'shorin-pac/1' -o /dev/null -w '%{http_code}' \
                -H 'Content-Type: application/json' -H @- -d '{}' "$url/chat/completions" 2>/dev/null \
                < <(printf '%s\n' "${hdr[@]}"; ai_provider_headers "$url")) || true
            if [[ "$try" == 401 ]]; then AI_FETCH_CODE=401; AI_FETCHED=""; return 1; fi
            ;;
    esac
    # 去掉不能对话的模型；全被去掉时保留原样
    resp=$(grep -viE 'embed|whisper|tts|dall-e|moderation|image|audio|realtime|transcribe|rerank|speech|video|sora' <<< "$AI_FETCHED") || true
    [[ -z "$resp" ]] || AI_FETCHED="$resp"
    [[ -n "$AI_FETCHED" ]]
}

ai_pick_model() {
    # ai_pick_model 模型列表 当前模型：结果在 AI_PICKED。只有一个时直接用，一个都没有时手动输入
    local models="$1" cur="$2" count
    AI_PICKED=""
    count=$(grep -c . <<< "$models") || true
    if (( count == 0 )); then
        read -r -p "$(ai_msg MODEL_INPUT)" AI_PICKED || return 1
    elif (( count == 1 )); then
        AI_PICKED="$models"
    else
        AI_PICKED=$({
            ! grep -qxF -- "$cur" <<< "$models" || printf '%s\t\033[32m●\033[0m %s\n' "$cur" "$cur"
            grep -vxF -- "$cur" <<< "$models" | awk '{ printf "%s\t  %s\n", $0, $0 }'
        } | fzf --ansi --delimiter='\t' --with-nth=2.. --height=~90% --layout=reverse --border --tiebreak=index \
            --header "$(ai_msg MODEL_HEADER)" | cut -f1) || return 1
    fi
    [[ -n "$AI_PICKED" ]]
}

ai_setup_api() {
    # ai_setup_api id 名称 地址 协议 密钥 已有的模型：密钥为空时询问；获取模型、选择、保存。
    local id="$1" name="$2" url="$3" proto="$4" key="$5" known="$6" cur=""
    [[ "$(ai_config_get '.selected.provider // ""')" != "$id" ]] || cur=$(ai_config_get '.selected.model // ""')
    while true; do
        if [[ -z "$key" ]]; then
            # shellcheck disable=SC2059
            read -r -s -p "$(printf "$(ai_msg KEY_INPUT)" "$name")" key || key=""
            echo
            if [[ -z "$key" && "$id" == custom ]]; then key=none; fi
            [[ -n "$key" ]] || return 1
        fi
        ai_fetch_models "$url" "$proto" "$key" && break
        # Gemini 对无效的密钥返回 400
        case "$AI_FETCH_CODE" in
            400|401) echo -e "\033[31m$(ai_msg KEY_BAD)\033[0m" >&2; key="" ;;
            403) echo -e "\033[31m$(ai_msg KEY_DENIED)\033[0m" >&2; key="" ;;
            *)
                # shellcheck disable=SC2059
                printf "\033[33m$(ai_msg MODEL_FETCH_FAIL)\033[0m\n" "$(if [[ "$AI_FETCH_CODE" == [1-9]* ]]; then printf ' (HTTP %s)' "$AI_FETCH_CODE"; else printf ' (%s)' "$url"; fi)" >&2
                # 固定地址都连不上时，输入模型名也没有用
                [[ -n "$known" || "$id" == custom ]] || return 1
                AI_FETCHED="$known"
                break
                ;;
        esac
    done
    ai_pick_model "$AI_FETCHED" "$cur" || return 1
    if [[ "$id" == custom ]]; then
        # id 由地址生成：冒号用来分隔供应商和模型，不能出现在 id 里
        id="${name//[^A-Za-z0-9.-]/-}"
        while [[ "$(ID="$id" URL="$url" jq -r '[.providers[]? | select(.id == env.ID and .base_url != env.URL)] | length' "$AI_CONFIG_FILE")" != 0 ]]; do id+="-2"; done
    fi
    # 密钥用环境变量交给 jq，不进命令行参数
    ADD_KEY="$key" ai_config_update '
        ([.providers[]? | select(.id == $id) | .models[]?] + [$m] | unique) as $models
        | .providers = [.providers[]? | select(.id != $id)] + [{id:$id, display_name:$name, base_url:$url, protocol:$proto,
            api_key:env.ADD_KEY, models:$models, default_model:$m}]
        | .selected = {provider: $id, model: $m}' \
        --arg id "$id" --arg name "$name" --arg url "$url" --arg proto "$proto" --arg m "$AI_PICKED"
}

ai_setup_custom() {
    local url proto name
    read -r -p "$(ai_msg URL_INPUT)" url || return 1
    [[ -n "$url" ]] || return 1
    [[ "$url" =~ ^https?://[^/]+ ]] || { echo -e "\033[31m$(ai_msg URL_BAD)\033[0m" >&2; return 1; }
    proto=$(printf '%s\t%s\n' openai-chat "OpenAI Chat Completions" openai-responses "OpenAI Responses" anthropic "Anthropic Messages" |
        fzf --delimiter='\t' --with-nth=2.. --height=8 --layout=reverse --border --header "$(ai_msg PROTO_HEADER)" | cut -f1) || return 1
    name="${url#*://}"
    ai_setup_api custom "${name%%/*}" "${url%/}" "$proto" "" ""
}

ai_setup_provider() {
    # ai_setup_provider id 类型 名称：选好供应商之后的步骤；失败或取消时返回 1，回到供应商列表
    local id="$1" kind="$2" name="$3" json preset url proto cur=""
    case "$kind" in
        custom) ai_setup_custom; return ;;
        preset)
            preset=$(grep -- "^$id|" <<< "$AI_PRESETS")
            IFS='|' read -r id _ _ url proto <<< "$preset"
            ai_setup_api "$id" "$name" "$url" "$proto" "$([[ "$id" != ollama ]] || printf ollama)" ""
            return
            ;;
    esac
    [[ "$id" == */* ]] || echo -e "\033[90m$(ai_msg MODEL_FETCH)\033[0m"
    if ! json=$(ai_get_provider "$id"); then
        # shellcheck disable=SC2059
        printf "\033[31m$(ai_msg MODEL_NONE)\033[0m\n" "$name" >&2
        return 1
    fi
    if [[ "$(jq -r .source <<< "$json")" == user && "$(jq -r .base_url <<< "$json")" == http* ]]; then
        ai_setup_api "$id" "$name" "$(jq -r .base_url <<< "$json")" "$(jq -r .protocol <<< "$json")" \
            "$(jq -r .api_key <<< "$json")" "$(jq -r '.models[]?' <<< "$json")"
        return
    fi
    if [[ "$(ai_config_get '.selected.provider // ""')" == "$id" ]]; then
        cur=$(ai_config_get '.selected.model // ""')
    elif [[ "${AI_PROVIDER_ID:-}" == "$id" ]]; then
        cur="$AI_MODEL"
    fi
    ai_pick_model "$(jq -r '.models[]?' <<< "$json")" "$cur" || return 1
    ai_config_update '.selected = {provider: $p, model: $m}' --arg p "$id" --arg m "$AI_PICKED"
}

ai_select_interactive() {
    # 配置供应商和模型：先选供应商，再按需要输入密钥，最后选模型。当前的供应商排在第一行。
    command -v fzf >/dev/null 2>&1 || { echo "shorin-pac: fzf is required for interactive selection" >&2; return 1; }
    local cur rows chosen id kind name
    cur=$(ai_config_get '.selected.provider // ""')
    # 还没选过时，自动选中的那个就是当前的
    [[ -n "$cur" || -z "$AI_PROVIDER_JSON" ]] || cur="$AI_PROVIDER_ID"
    rows=$(ai_provider_rows)
    while true; do
        chosen=$(LC_ALL=C awk -F'\t' -v cur="$cur" '
            # 长度按字节算：一个汉字 3 字节、占 2 列，减去汉字个数就是显示宽度
            { label = $3; wide = gsub(/[\340-\357]/, "&", label)
              line = sprintf("%s\t%s\t%s\t%s %s%*s \033[90m%s\033[0m", $1, $2, $3, $1 == cur ? "\033[32m●\033[0m" : " ", $3, 27 - length($3) + wide, "", $4)
              if ($1 == cur) print line; else rest = rest line "\n" }
            END { printf "%s", rest }' <<< "$rows" |
            fzf --ansi --with-nth=4.. --delimiter='\t' --height=~90% --layout=reverse --border --tiebreak=index \
                --header "$(ai_msg SELECT_HEADER)") || return 1
        IFS=$'\t' read -r id kind name _ <<< "$chosen"
        [[ -n "$id" ]] || return 1
        if ai_setup_provider "$id" "$kind" "$name"; then break; fi
    done
    AI_PROVIDER_JSON=""
    ai_resolve "$(ai_config_get '.selected.provider + ":" + .selected.model')"
    echo -e "\033[36m$(ai_msg SELECTED)\033[0m$(ai_describe_selection)"
}

# ------------------------------------------------------------------------------
# 首次使用 AI 时的引导
# ------------------------------------------------------------------------------

ai_first_run() {
    # 首次使用时询问是否启用 AI。选过供应商、改过总开关或回答过的不再询问；
    # 没有终端，或用环境变量指定了供应商时跳过，下次仍会询问。
    # 本次刚启用时 AI_JUST_ENABLED=true，调用方据此省去紧接着的「是否使用 AI」。
    local answer line
    AI_JUST_ENABLED=false
    [[ -t 0 && -t 1 && -z "${SHORIN_PAC_AI:-}" ]] || return 0
    # 旧版本的 public 供应商已移除，选过它的等于没有选过
    [[ "$(ai_config_get '(.ai_setup_done == true) or (.ai_enabled == false) or ((.selected.provider // "") | IN("", "public") | not)')" == false ]] || return 0
    while true; do
        echo
        echo -e "\033[35m╭─ $(ai_msg SETUP_TITLE)\n│\033[0m"
        while IFS= read -r line; do echo -e "\033[35m│\033[0m $line"; done < <(ai_msg SETUP_BODY)
        printf '\033[35m│\n╰─\033[0m %s' "$(ai_msg SETUP_ENABLE)"
        read -r answer || { echo; return 0; }
        # 配置成功就是要启用，不再问一次；取消配置或输入了别的内容则重新询问，不能当成关闭
        case "${answer:-Y}" in
            [yY]|yes|YES) if ai_select_interactive; then break; fi ;;
            [nN]|no|NO) config_toggle ai_enabled off ai; return 0 ;;
        esac
    done
    ai_config_update '.ai_setup_done = true' || true
    AI_JUST_ENABLED=true
}

# ==============================================================================
# 配置界面（`pac config` / `pacr config`）
# ==============================================================================

config_msg() {
    local key="$1"
    if $AI_IS_CN; then
        case "$key" in
            MENU_HEADER) printf '%s' "配置 | Enter:进入 | Esc:退出" ;;
            M_SELECT) printf '%s' "AI 供应商和模型" ;;
            M_REMOVE) printf '%s' "删除供应商" ;;
            M_TEST) printf '%s' "测试连接" ;;
            M_SHOW) printf '%s' "查看配置" ;;
            M_AI) printf '%s' "AI 功能" ;;
            M_AUR) printf '%s' "AUR 地址" ;;
            AUR_HEADER) printf '%s' "AUR 地址 | Enter:选择 | Esc:返回" ;;
            AUR_OFFICIAL) printf '%s' "官方" ;;
            AUR_MIRROR) printf '%s' "默认，发布前审查软件包的镜像" ;;
            AUR_CUSTOM) printf '%s' "自定义地址……" ;;
            AUR_CUSTOM_TAG) printf '%s' "自定义" ;;
            AUR_ASK_URL) printf '%s' "AUR 地址：" ;;
            AUR_BAD_URL) printf '%s' "错误：AUR 地址必须以 http:// 或 https:// 开头。" ;;
            AUR_CHECKING) printf '%s' "正在检查" ;;
            AUR_CHECK_FAIL) printf '%s' "错误：无法使用此地址，配置未更改。" ;;
            AUR_SAVED) printf '%s' "AUR 地址已更改为：" ;;
            AUR_VAUR_NOTE) printf '%s' "来自 VAUR 的软件包已经过 AI 审查，安装时不再审查。" ;;
            AUR_ENV_OVERRIDE) printf '%s' "注意：环境变量 SHORIN_PAC_AUR_URL 优先于此设置：" ;;
            SHOW_AUR) printf '%s' "AUR 地址" ;;
            M_QUIT) printf '%s' "退出" ;;
            CURRENT) printf '%s' "当前：" ;;
            ON) printf '%s' "开" ;;
            OFF) printf '%s' "关" ;;
            AI_OFF_HINT) printf '%s' "AI 功能已关闭。" ;;
            SHOW_AI) printf '%s' "AI 功能" ;;
            REMOVE_HEADER) printf '%s' "删除供应商 | Enter:确认 | Esc:取消" ;;
            REMOVE_NONE) printf '%s' "没有可删除的供应商。" ;;
            REMOVED) printf '%s' "已删除：" ;;
            TEST_SENDING) printf '%s' "正在测试：" ;;
            TEST_OK) printf '%s' "测试成功：" ;;
            TEST_FAIL) printf '%s' "错误：测试失败。" ;;
            SHOW_SELECTED) printf '%s' "当前 AI" ;;
            SHOW_CUSTOM) printf '%s' "已添加的供应商" ;;
            SHOW_CONFIG) printf '%s' "配置文件" ;;
            SHOW_NONE) printf '%s' "无" ;;
            SET_BAD) printf '%s' "错误：未找到供应商：" ;;
            PRESS_ENTER) printf '%s' "按 Enter 继续……" ;;
            USAGE) printf '%s' "用法：" ;;
            ERR_SUBCOMMAND) printf '%s' "错误：无效的子命令：" ;;
            ERR_FZF) printf '%s' "错误：未找到 fzf，请运行 sudo pacman -S fzf 安装。" ;;
            *) printf '%s' "$key" ;;
        esac
    else
        case "$key" in
            MENU_HEADER) printf '%s' "Settings | Enter:open | Esc:quit" ;;
            M_SELECT) printf '%s' "AI provider and model" ;;
            M_REMOVE) printf '%s' "Remove a provider" ;;
            M_TEST) printf '%s' "Test the connection" ;;
            M_SHOW) printf '%s' "Show settings" ;;
            M_AI) printf '%s' "AI features" ;;
            M_AUR) printf '%s' "AUR address" ;;
            AUR_HEADER) printf '%s' "AUR address | Enter:select | Esc:back" ;;
            AUR_OFFICIAL) printf '%s' "official" ;;
            AUR_MIRROR) printf '%s' "default, a mirror that reviews packages before publishing" ;;
            AUR_CUSTOM) printf '%s' "Custom address..." ;;
            AUR_CUSTOM_TAG) printf '%s' "custom" ;;
            AUR_ASK_URL) printf '%s' "AUR address: " ;;
            AUR_BAD_URL) printf '%s' "Error: the AUR address must start with http:// or https://." ;;
            AUR_CHECKING) printf '%s' "Checking" ;;
            AUR_CHECK_FAIL) printf '%s' "Error: this address cannot be used. The settings were not changed." ;;
            AUR_SAVED) printf '%s' "AUR address changed to: " ;;
            AUR_VAUR_NOTE) printf '%s' "Packages from VAUR have already been reviewed by AI and are not reviewed again." ;;
            AUR_ENV_OVERRIDE) printf '%s' "Note: the environment variable SHORIN_PAC_AUR_URL overrides this setting: " ;;
            SHOW_AUR) printf '%s' "AUR address" ;;
            M_QUIT) printf '%s' "Quit" ;;
            CURRENT) printf '%s' "Current: " ;;
            ON) printf '%s' "on" ;;
            OFF) printf '%s' "off" ;;
            AI_OFF_HINT) printf '%s' "AI features are off." ;;
            SHOW_AI) printf '%s' "AI features" ;;
            REMOVE_HEADER) printf '%s' "Remove a provider | Enter:confirm | Esc:cancel" ;;
            REMOVE_NONE) printf '%s' "There are no providers to remove." ;;
            REMOVED) printf '%s' "Removed: " ;;
            TEST_SENDING) printf '%s' "Testing: " ;;
            TEST_OK) printf '%s' "Test passed: " ;;
            TEST_FAIL) printf '%s' "Error: the test failed." ;;
            SHOW_SELECTED) printf '%s' "Current AI" ;;
            SHOW_CUSTOM) printf '%s' "Added providers" ;;
            SHOW_CONFIG) printf '%s' "Config file" ;;
            SHOW_NONE) printf '%s' "none" ;;
            SET_BAD) printf '%s' "Error: provider not found: " ;;
            PRESS_ENTER) printf '%s' "Press Enter to continue..." ;;
            USAGE) printf '%s' "Usage: " ;;
            ERR_SUBCOMMAND) printf '%s' "Error: invalid subcommand: " ;;
            ERR_FZF) printf '%s' "Error: fzf not found. Install it with: sudo pacman -S fzf" ;;
            *) printf '%s' "$key" ;;
        esac
    fi
}

config_show() {
    local cyan=$'\033[36m' reset=$'\033[0m' colon=': '
    [[ "$AI_IS_CN" != true ]] || colon="："
    ai_resolve >/dev/null 2>&1 || true
    echo "${cyan}$(config_msg SHOW_AI)${reset}${colon}$(ai_enabled && config_msg ON || config_msg OFF)"
    echo "${cyan}$(config_msg SHOW_SELECTED)${reset}${colon}$(ai_describe_selection 2>/dev/null || echo '-')"
    echo "${cyan}$(config_msg SHOW_AUR)${reset}${colon}$(config_aur_current)${SHORIN_PAC_AUR_URL:+ (SHORIN_PAC_AUR_URL)}"
    echo "${cyan}$(config_msg SHOW_CUSTOM)${reset}${colon}$(ai_config_get '[.providers[]? | .id + " (" + .protocol + ", " + (.models | join(", ")) + ")"] | join("; ")' | sed "s/^$/$(config_msg SHOW_NONE)/")"
    echo "${cyan}$(config_msg SHOW_CONFIG)${reset}${colon}$AI_CONFIG_FILE"
}

config_set() {
    local spec="$1"
    if ai_resolve "$spec" && [[ "${AI_AUTO_SELECTED:-false}" != true ]]; then
        ai_config_update '.selected = {provider: $p, model: $m}' --arg p "$AI_PROVIDER_ID" --arg m "$AI_MODEL"
        echo -e "\033[36m$(ai_msg SELECTED)\033[0m$(ai_describe_selection)"
    else
        echo "$(config_msg SET_BAD)$spec" >&2
        return 1
    fi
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
    echo -e "\033[33m$(config_msg REMOVED)\033[0m$id"
}

config_toggle() {
    # config_toggle 配置键 取值 [子命令名]：子命令名只用来拼用法提示，缺省同键名
    local key="$1" value="$2" name="${3:-$1}"
    case "$value" in
        on|true|1) value=true ;;
        off|false|0) value=false ;;
        *) echo "$(config_msg USAGE)pac config $name on|off" >&2; return 1 ;;
    esac
    ai_config_update ".${key} = \$v" --argjson v "$value"
    # 改过总开关就不再显示首次引导
    [[ "$key" != ai_enabled ]] || ai_config_update '.ai_setup_done = true'
    ai_init
}

# ------------------------------------------------------------------------------
# AUR 地址：存在 config.json 的 aur_url 里，没有就是 VAUR。lib/aur.sh 读它；
# 环境变量 SHORIN_PAC_AUR_URL 优先。包列表、RPC、git 克隆都从这一个地址派生。
# ------------------------------------------------------------------------------

CONFIG_AUR_OFFICIAL="https://aur.archlinux.org"
# 菜单里列出的已知镜像（都实现了 packages.gz、/rpc/v5 和 git 克隆）
CONFIG_AUR_VAUR="https://vaur.butterfly.so"

config_aur_saved() {
    ai_config_get '.aur_url // empty'
}

config_aur_current() {
    local url="${SHORIN_PAC_AUR_URL:-$(config_aur_saved)}"
    url="${url:-$CONFIG_AUR_VAUR}"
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
    # config_aur_set URL|vaur|official：检查通过才保存。official 也要存下来，才能和「没有选过」区分
    local url="${1:-}"
    case "$url" in
        official) url="$CONFIG_AUR_OFFICIAL" ;;
        vaur|default) url="$CONFIG_AUR_VAUR" ;;
    esac
    url="${url%/}"
    if [[ ! "$url" =~ ^https?://[^[:space:]/]+(/[^[:space:]]*)?$ ]]; then
        echo "$(config_msg AUR_BAD_URL)" >&2
        return 1
    fi
    if [[ "$url" != "$CONFIG_AUR_OFFICIAL" ]]; then
        echo -e "\033[90m$(config_msg AUR_CHECKING) ${url} ...\033[0m"
        if ! config_aur_check "$url"; then
            echo -e "\033[31m$(config_msg AUR_CHECK_FAIL)\033[0m" >&2
            return 1
        fi
    fi
    ai_config_update '.aur_url = $u' --arg u "$url"
    # 换源后下次打开时重新下载列表
    rm -f -- "${AI_CACHE_DIR}"/aur_packages*.gz.txt
    echo -e "\033[32m$(config_msg AUR_SAVED)\033[0m$url"
    [[ "$url" != "$CONFIG_AUR_VAUR" ]] || echo -e "\033[90m$(config_msg AUR_VAUR_NOTE)\033[0m"
    if [[ -n "${SHORIN_PAC_AUR_URL:-}" ]]; then
        echo -e "\033[33m$(config_msg AUR_ENV_OVERRIDE)\033[0m$SHORIN_PAC_AUR_URL"
    fi
}

config_aur_menu() {
    # fzf 里选：VAUR / 官方 / 自定义；当前的那项排第一
    local current choice url
    local -a rows=()
    current=$(config_aur_current)
    rows+=("${CONFIG_AUR_VAUR}	$(config_msg AUR_MIRROR)" "${CONFIG_AUR_OFFICIAL}	$(config_msg AUR_OFFICIAL)")
    if [[ "$current" != "$CONFIG_AUR_VAUR" && "$current" != "$CONFIG_AUR_OFFICIAL" ]]; then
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
    echo -e "\033[90m$(config_msg TEST_SENDING)\033[0m$(ai_describe_selection)"
    local tmp sys user out
    tmp=$(mktemp -d -t shorin-pac-test.XXXXXX)
    sys="$tmp/sys"; user="$tmp/user"; out="$tmp/out"
    printf 'You are a connectivity test. Reply with exactly the word PONG and nothing else.' > "$sys"
    printf 'ping' > "$user"
    if ai_complete "$sys" "$user" "$out" "$tmp" && [[ -s "$out" ]]; then
        echo -e "\033[32m$(config_msg TEST_OK)\033[0m$(head -c 200 "$out" | tr -d '\n')"
        rm -rf "$tmp"; return 0
    fi
    echo -e "\033[31m$(config_msg TEST_FAIL)\033[0m" >&2
    rm -rf "$tmp"; return 1
}

config_menu() {
    command -v fzf >/dev/null 2>&1 || { config_msg ERR_FZF >&2; echo >&2; return 1; }
    local choice
    while true; do
        ai_resolve >/dev/null 2>&1 || true
        choice=$(printf '%s\n' \
            "ai	$(config_msg M_AI)	$(config_msg CURRENT)$(ai_enabled && config_msg ON || config_msg OFF)" \
            "select	$(config_msg M_SELECT)	$(config_msg CURRENT)$(ai_describe_selection 2>/dev/null || echo -)" \
            "aur	$(config_msg M_AUR)	$(config_msg CURRENT)$(config_aur_current)" \
            "remove	$(config_msg M_REMOVE)	" \
            "test	$(config_msg M_TEST)	" \
            "show	$(config_msg M_SHOW)	" \
            "quit	$(config_msg M_QUIT)	" \
            | LC_ALL=C awk -F'\t' '{
                # 长度按字节算：一个汉字 3 字节、占 2 列，减去汉字个数就是显示宽度
                label = $2; wide = gsub(/[\340-\357]/, "&", label)
                printf "%s\t%s%*s \033[90m%s\033[0m\n", $1, $2, 24 - length($2) + wide, "", $3 }' \
            | fzf --ansi --delimiter='\t' --with-nth=2.. --height=12 --layout=reverse --border --header "$(config_msg MENU_HEADER)" \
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
            remove) config_remove || true ;;
            test) config_test || true; read -r -p "$(config_msg PRESS_ENTER)" _ || true ;;
            show) config_show; read -r -p "$(config_msg PRESS_ENTER)" _ || true ;;
            quit|"") return 0 ;;
        esac
    done
}

config_help() {
    if $AI_IS_CN; then
        cat <<'EOF'
用法：pac config [子命令]

不指定子命令时打开配置菜单。

子命令：
  select                      配置 AI 供应商和模型
  set <供应商[:模型]>         指定 AI 供应商和模型
  remove [供应商]             删除供应商
  test                        测试连接
  ai on|off                   启用或关闭 AI 功能
  tools on|off                允许或禁止 AI 在检测残留文件时使用工具
  miyu on|off                 启用或关闭从 LiteMiyu 和 Miyu 导入供应商
  aur [地址|vaur|official]    查看或更改 AUR 地址
  show                        查看配置
  path                        显示配置文件路径
EOF
    else
        cat <<'EOF'
Usage: pac config [subcommand]

Without a subcommand, the settings menu opens.

Subcommands:
  select                      Set up the AI provider and model
  set <provider[:model]>      Set the AI provider and model
  remove [provider]           Remove a provider
  test                        Test the connection
  ai on|off                   Enable or disable the AI features
  tools on|off                Allow or forbid tools when the AI detects leftover files
  miyu on|off                 Enable or disable importing providers from LiteMiyu and Miyu
  aur [address|vaur|official] Show or change the AUR address
  show                        Show settings
  path                        Print the path of the configuration file
EOF
    fi
}

config_main() {
    ai_init || return 1
    case "${1:-}" in
        "") config_menu ;;
        select|add) ai_select_interactive ;;
        show) config_show ;;
        set) [[ -n "${2:-}" ]] || { echo "$(config_msg USAGE)pac config set <provider[:model]>" >&2; return 1; }; config_set "$2" ;;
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
        -h|--help|help) config_help ;;
        *) echo "$(config_msg ERR_SUBCOMMAND)$1" >&2; return 1 ;;
    esac
}
