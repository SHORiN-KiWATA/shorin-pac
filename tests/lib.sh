# shellcheck shell=bash
# 测试公用的部分：隔离的家目录、假服务器、断言。每个 test_*.sh 开头 source 它。
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$TESTS_DIR")"
WORK=$(mktemp -d -t shorin-pac-tests.XXXXXX)
FAILURES=0
SERVER_PID=""
TEST_KEY="sk-shorin-pac-test-key"

finish() {
    [[ -z "$SERVER_PID" ]] || kill "$SERVER_PID" 2>/dev/null
    rm -rf -- "$WORK"
    if (( FAILURES > 0 )); then echo "$(basename "$0"): $FAILURES 项没有通过"; exit 1; fi
    echo "$(basename "$0"): 全部通过"
}
trap finish EXIT

export HOME="$WORK/home" XDG_CONFIG_HOME="$WORK/home/.config" XDG_CACHE_HOME="$WORK/home/.cache" XDG_DATA_HOME="$WORK/home/.local/share"
export TMPDIR="$WORK/tmp" LC_ALL=zh_CN.UTF-8 LANG=zh_CN.UTF-8
unset SHORIN_PAC_AI SHORIN_PAC_AUR_URL SRCDEST PKGDEST
mkdir -p "$XDG_CONFIG_HOME/shorin-pac" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" "$TMPDIR"

start_server() {
    python3 "$TESTS_DIR/mock_server.py" "$WORK/server" 2>"$WORK/server.err" &
    SERVER_PID=$!
    local i
    for (( i = 0; i < 150; i++ )); do
        [[ -s "$WORK/server/port" ]] && break
        sleep 0.1
    done
    [[ -s "$WORK/server/port" ]] || { echo "假服务器没有启动"; cat "$WORK/server.err"; exit 1; }
    SERVER_URL="http://127.0.0.1:$(cat "$WORK/server/port")"
    export SHORIN_PAC_AUR_URL="$SERVER_URL"
    jq -n --arg url "$SERVER_URL/ai" --arg key "$TEST_KEY" '{version: 1, selected: {provider: "mock", model: "m"},
        ai_enabled: true, allow_tools: false, import_miyu: false,
        providers: [{id: "mock", display_name: "Mock", protocol: "openai-chat", base_url: $url, api_key: $key, models: ["m"]}]}' \
        > "$XDG_CONFIG_HOME/shorin-pac/config.json"
}

use_stubs() { export PATH="$TESTS_DIR/stubs:$PATH" STUB_LOG="$WORK/stub.log"; : > "$STUB_LOG"; }

select_aur() {
    # select_aur 包名...：假 fzf 返回这些 AUR 包
    FAKE_FZF=$(printf 'PKG: aur %s -\n' "$@")
    export FAKE_FZF
}

plain() { sed $'s/\033\\[[0-9;]*[a-zA-Z]//g; s/\r//g'; }

ok() { echo "  通过  $1"; }
bad() {
    FAILURES=$((FAILURES + 1))
    echo "  失败  $1"
    [[ -z "${2:-}" ]] || printf '%s\n' "$2" | tail -n 40 | sed 's/^/        | /'
}
is() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "期望：$3"$'\n'"实际：$2"; fi; }
has() { if grep -qF -- "$3" <<< "$2"; then ok "$1"; else bad "$1（没有找到「$3」）" "$2"; fi; }
hasnt() { if grep -qF -- "$3" <<< "$2"; then bad "$1（不该出现「$3」）" "$2"; else ok "$1"; fi; }
