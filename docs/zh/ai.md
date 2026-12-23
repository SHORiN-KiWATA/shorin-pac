# AI 功能

> <sub>本文档由 Anthropic 的 Claude Opus 5.6 生成。</sub>

shorin-pac 在两个地方使用 AI：`pac` 安装 AUR 软件包之前，使用 AI 审查构建文件；`pacr` 卸载软件包时，使用 AI 找出残留文件。这一页介绍怎样选择 AI 供应商、怎样看懂审查结果，以及 AI 可以使用哪些工具。

> 启用 AI 功能后，AUR 软件包的构建文件，以及残留文件的路径和软件包信息，会发送给你选择的 AI 供应商。

## 启用和关闭

第一次安装 AUR 软件包或者卸载软件包时，会询问 `是否启用 AI 功能？`。选择 `Y` 会打开供应商列表，选择 `n` 会关闭 AI 功能。

以后可以随时更改：

```bash
pac config ai on    # 启用
pac config ai off   # 关闭
```

如果只想在这一次运行中关闭，使用 `--no-ai`：

```bash
pac --no-ai
pacr --no-ai
```

关闭 AI 功能之后，`pac` 会在构建每个 AUR 软件包之前询问，输入 `v` 可以查看构建文件；`pacr` 不会检测残留文件，如果加上 `--clean` 或 `--scan`，只按照名称匹配。

## 选择供应商和模型

运行下面的命令，先选择供应商，再选择模型：

```bash
pac config select
```

有三类供应商可以选择：

- 本机的命令行工具：Claude Code、Codex、Antigravity、opencode、[LiteMiyu](https://github.com/miyu-agent/litemiyu) 和 [Miyu](https://github.com/miyu-agent/miyu)。安装之后会自动出现在列表里，不需要输入密钥。LiteMiyu 和 Miyu 使用它们当前的模型。
- 常用的 API：OpenCode Go、DeepSeek、Command Code、OpenAI、Anthropic、Google Gemini、OpenRouter、Meta Muse、智谱 GLM（海外为 Z.AI）、Kimi、阿里云百炼、硅基流动和 MiniMax，只需要输入密钥。Ollama 是本机服务，不需要密钥。
- 自定义：其他兼容 OpenAI 或 Anthropic 的 API，需要输入地址和密钥。

> 智谱 GLM、Kimi、硅基流动和 MiniMax 分为国内和海外，阿里云百炼分为国内和新加坡。它们的密钥不通用，选择创建密钥的那一项。Command Code 需要包含 Provider API 的套餐。

在 `是否审查？` 和 `是否检测残留文件？` 处输入 `m`，也可以打开供应商列表。

选择完成后，可以测试连接：

```bash
pac config test
```

可选：如果只想在这一次运行中使用其他供应商，加上 `--ai`，也可以设置环境变量 `SHORIN_PAC_AI`：

```bash
pac --ai codex
pac --ai claude-code:sonnet   # 同时指定模型
```

### 从 LiteMiyu 和 Miyu 导入

LiteMiyu 和 Miyu 中已经配置好的供应商会自动出现在列表里，可以直接选择。`pac` 只读取它们的配置和密钥，不会修改。这个功能需要 Python 3.11 或更高版本，不支持 Miyu 0.7.x。

不需要的话可以关闭：

```bash
pac config miyu off
```

## 审查结果

AI 只负责找出问题，并且必须引用文件中的原文；风险等级由 `pac` 按照固定的规则计算。如果引用的内容在文件中不存在，恶意行为会降为可疑内容，其他问题不计入风险等级。

| 类别 | 例子 | 一般软件包 | 新软件包，或者提交者最近有变化 |
|---|---|---|---|
| 恶意行为 | 下载并直接执行脚本、读取 `~/.ssh`、向外发送数据、设置隐蔽的自启动项 | 高风险 | 高风险 |
| 可疑内容 | 仿冒其他软件、下载地址和上游不一致、最近一次更新更换了下载地址、诱导 AI 通过审查的文字 | 一类为中风险，两类及以上为高风险 | 高风险 |
| 无法完整审查 | 预编译的程序、完整性校验较弱 | 低风险 | 中风险 |
| 无法完整审查 | 构建时下载没有锁定版本的依赖 | 中风险，成熟软件包为低风险 | 中风险 |
| 无法完整审查 | 附带的文件过大 | 中风险 | 中风险 |

表格中的几个说法：

- 新软件包：第一次提交到现在不满 90 天。
- 提交者最近有变化：最近的提交者在 60 天内第一次出现。
- 成熟软件包：第一次提交已满一年，并且至少有 50 票。

> AI 审查不能保证软件包安全。对不熟悉的软件包，建议自己再查看一遍构建文件。

`PKGBUILD`、`.SRCINFO` 和 `.install` 必须完整审查，如果超过 128 KB，审查失败。其他文件超过 128 KB 时，只审查开头和结尾各 16 KB，并在报告中注明。

## 残留检测

`pacr` 先根据软件包的名称、程序名和上游地址，在主目录里查找可能的残留文件，再由 AI 判断它们是否属于这个软件包。每一项都会标明置信度，高置信度的默认选中。和软件包同名、但是 AI 没有提到的文件，会以低置信度列出。

## AI 可以使用的工具

审查 AUR 软件包时，`pac` 会关闭 AI 的工具，避免软件包中的内容诱导 AI 执行命令。由于不同的命令行工具支持的限制不同，有些仍然可以读取文件，或者在沙箱中运行命令：

| 供应商 | 审查 AUR 软件包 | 检测残留文件 |
|---|---|---|
| 常用的 API、自定义 | 无 | 无 |
| Claude Code | 无 | 读取和搜索文件，搜索和访问网页，运行 `ls`、`find`、`du`、`cat`、`stat`、`file`、`pacman -Q`、`curl -s` |
| Codex | 在只读沙箱中运行命令和读取文件 | 和审查时相同 |
| Antigravity | 在沙箱中使用自带的工具 | 在沙箱中使用自带的工具，自动批准所有操作 |
| opencode | 读取文件 | 读取文件，运行 `ls` 和 `du` |
| LiteMiyu、Miyu | 无 | 默认预设中的全部工具 |

检测残留文件时，AI 在主目录中运行，而且 Antigravity、LiteMiyu 和 Miyu 的权限不限于读取。如果想使用和审查时相同的限制，运行：

```bash
pac config tools off
```
