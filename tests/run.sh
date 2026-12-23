#!/usr/bin/env bash
# 运行全部测试：tests/run.sh。需要 bash 5、pacman、git、jq、curl、python3，有 shellcheck 时顺带检查语法。
# 每个测试用自己的临时家目录和假服务器，sudo、fzf、flatpak、makepkg 是假的，不会安装、卸载任何东西。
# 真的构建并安装见 tests/real_install.sh，只能在容器里运行。
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
rc=0
logs=$(mktemp -d)
pids=()
if command -v shellcheck > /dev/null; then
    { shellcheck -S warning bin/pac bin/pacr lib/*.sh tests/*.sh tests/stubs/* && echo "shellcheck: 全部通过"; } > "$logs/shellcheck" 2>&1 &
    pids+=("$!")
else
    echo "shellcheck: 没有安装，跳过"
fi
for t in tests/test_*.sh; do
    bash "$t" > "$logs/$(basename "$t")" 2>&1 &
    pids+=("$!")
done
for pid in "${pids[@]}"; do wait "$pid" || rc=1; done
cat "$logs"/*
rm -rf -- "$logs"
exit "$rc"
