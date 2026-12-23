# shorin-pac

基于 fzf 的简易 TUI 程序，用于在 Arch Linux 上安装和卸载 pacman、AUR 和 Flatpak 软件包，支持 AI 审查 AUR 软件包和 AI 检测残留文件。

Simple fzf-based TUI to install and remove pacman, AUR and Flatpak packages on Arch Linux, with AI-assisted AUR review and AI-assisted leftover cleanup.

## Preview 预览

![](./pics/main.png)

![](./pics/aur.png)

![](./pics/aur-provider.png)

![](./pics/result.png)

## 安装 / Install

shorin-pac 可独立构建 AUR 软件包，不依赖 paru 或 yay。首次安装需使用 makepkg：

```
sudo pacman -S --needed base-devel git
git clone https://aur.archlinux.org/shorin-pac-git.git
cd shorin-pac-git && makepkg -si
```

如已安装 paru 或 yay，可直接运行 `paru -S shorin-pac-git`。

安装后提供两个命令：`pac` 用于安装和升级，`pacr` 用于卸载。

## 命令 / Commands

| 命令 | 说明 |
| ---- | ---- |
| `pac [关键词]` | 搜索并安装软件包，支持软件库、AUR 和 Flatpak |
| `pac -u [软件包]` | 升级所有软件包，包括 AUR；指定软件包时仅升级指定的软件包 |
| `pac --check [关键词]` | 仅审查 AUR 软件包，不安装 |
| `pac config` | 配置 AI 供应商、AUR 地址等，子命令见 `pac config --help` |
| `pacr [关键词]` | 搜索并卸载软件包；在列表中按 Alt+C 可卸载并清理残留文件 |
| `pacr --scan [关键词]` | 仅列出残留文件，不卸载 |
| `pacr --clean` / `--no-clean` | 直接检测残留文件 / 不检测 |
| `pacr --rm` | 直接删除残留文件，不移入回收站 |

### pacman 式用法 / pacman-style usage

`pac` 兼容 pacman 的操作选项，并支持 AUR。不指定操作时打开搜索界面。

| 命令 | 说明 |
| ---- | ---- |
| `pac -S <软件包>` | 安装软件包，软件库中没有的从 AUR 安装；`aur/<软件包>` 指定从 AUR 安装 |
| `pac -Syu` | 升级所有软件包；`-Sua` 仅升级 AUR 软件包 |
| `pac -Ss <关键词>` | 搜索软件库和 AUR |
| `pac -Si <软件包>` | 查看软件包信息 |
| `pac -Qu` | 列出可升级的软件包；`-Qua` 仅列出 AUR 软件包 |
| `pac -Sc` | 清理 pacman 缓存和 AUR 构建目录；`-Scc` 同时清理 AUR 源码 |
| `pac -R` / `-Q` / `-U` / `-F` / `-D` / `-T` | 由 pacman 执行 |

- `--aur` 和 `--repo` 用于仅处理 AUR 或软件库。`--needed`、`--asdeps` 和 `--ignore` 同样适用于 AUR 软件包。
- `--noconfirm` 不询问确认。AUR 软件包仍会审查，中、高风险和审查失败的不会安装；`yes | pac` 同理。AI 功能关闭时，AUR 软件包将直接构建。
- 单独使用时，`-c`、`-u` 和 `-y` 分别为审查、升级和刷新列表，与 yay、paru 不同。
- 不支持 yay 和 paru 专有的 `-Y`、`-P`、`-G` 和 `--devel`。

### AUR 镜像 / AUR mirror

运行 `pac config aur https://vaur.butterfly.so` 更改 AUR 地址，运行 `pac config aur official` 恢复官方地址。`--aururl` 和环境变量 `SHORIN_PAC_AUR_URL` 仅对本次运行有效。

也可以使用与 yay 相同的选项：

```
pac -Scc --aur --save \
  --aururl https://vaur.butterfly.so \
  --aurrpcurl https://vaur.butterfly.so/rpc
```

[VAUR](https://vaur.butterfly.so) 是第三方 AUR 镜像，在发布前使用 AI 审查软件包，并移除存在安全问题的软件包。其更新晚于官方 AUR。

## AUR 软件包的安装流程 / How AUR packages are installed

1. **解析依赖**：从 AUR 克隆所选软件包，读取 `.SRCINFO` 中的 `depends`、`makedepends` 和 `checkdepends`。依次在已安装的软件包、待安装的 AUR 软件包、软件库和 AUR 中查找依赖。多个 AUR 软件包提供同一依赖时，由用户选择。此步骤不执行 PKGBUILD 中的代码。
2. **审查**：审查依赖树中的所有 AUR 软件包，最多同时审查 4 个。中、高风险和审查失败的软件包逐个显示报告，需输入 `y` 才会安装；低风险的软件包合并显示，默认安装。未安装某个依赖时，需要它的软件包也会跳过。
3. **构建**：使用 `pacman -S --asdeps` 安装软件库依赖，再按依赖顺序使用 `makepkg -sf` 构建，并使用 `pacman -U` 安装。新安装的 AUR 依赖标记为“作为依赖关系安装”，已安装的软件包保留原安装原因。缺少校验源码所需的 PGP 公钥时，询问是否导入。
4. **清理**：列出不再需要的构建依赖，并询问是否卸载。

无法解析或下载某个软件包时，仅跳过此软件包和需要它的软件包，并在最后列出未安装的软件包。

- 构建目录为 `~/.cache/shorin-pac/build/<pkgbase>`，每次重新克隆。源码缓存在 `~/.cache/shorin-pac/sources/`；如在 `makepkg.conf` 中设置了 `SRCDEST`，则使用该设置。
- 升级时仅比较 AUR 中的版本号，`-git` 等开发版软件包仅在 AUR 版本号变化时列出。`pacman.conf` 中 `IgnorePkg` 指定的软件包会跳过。
- makepkg 不允许以 root 身份构建，因此 `pac` 需以普通用户运行，必要时调用 `sudo`。

## 残留文件的清理流程 / How leftover cleanup works

1. 卸载前收集软件包的描述、上游 URL、程序名和 desktop 文件，生成关键词。
2. 在主目录中查找候选项，包括 `~/.config`、`~/.cache`、`~/.local/share`、`~/.local/state`、`~/.var/app` 和主目录下的隐藏目录，并在 `Documents` 等目录中按关键词进行限定深度的搜索。
3. 由 AI 判断候选项是否属于所选软件包。使用本机命令行工具时，AI 还可自行查找，见 [AI 可使用的工具](#ai-可使用的工具--what-tools-the-ai-can-use)。与软件包同名但 AI 未提及的候选项以低置信度列出。
4. 选择需要清理的项目，高置信度的项目默认选中。卸载成功后，所选项目移入回收站；使用 `--rm` 时直接删除。

仅处理主目录中的文件。`.ssh`、`.gnupg`、密钥环、shell 配置文件、`Documents` 等顶层目录，以及共享的 mime、icons 和 fonts 目录不会列出，AI 返回的路径同样受此限制。

## AI 功能 / AI features

AUR 软件包由用户上传，可能存在安全风险。推荐使用 AI 审查，卸载时也能使用 AI 检查残留。首次使用时会询问是否启用，选择 `n` 将关闭 AI 功能，可在 `pac config` 中重新启用。启用后，相关文件内容和路径将发送给所选的 AI 供应商。

### AI 供应商 / AI providers

| 供应商 | 说明 |
| ------ | ---- |
| `claude-code` | 本机 `claude` 命令 |
| `codex` | 本机 `codex` 命令 |
| `antigravity` | 本机 `agy` 命令 |
| `opencode` | 本机 `opencode` 命令，不支持 OpenCode Zen 的免费模型 |
| `litemiyu` | 本机 [LiteMiyu](https://github.com/miyu-agent/litemiyu)，使用其当前模型 |
| `miyu` | 本机 [Miyu](https://github.com/miyu-agent/miyu)（2026 年及之后的版本），使用其当前模型 |
| 常用 API | OpenCode Go、DeepSeek、Command Code、OpenAI、Anthropic、Google Gemini、OpenRouter、Meta Muse、智谱 GLM / Z.AI、Kimi、阿里云百炼、硅基流动、MiniMax，只需输入 API 密钥；Ollama 不需要密钥 |
| 自定义 | 其他兼容 OpenAI Chat Completions、OpenAI Responses 或 Anthropic Messages 的 API，需输入地址和密钥 |

运行 `pac config select` 可配置供应商和模型。

- 智谱 GLM、Kimi、硅基流动和 MiniMax 分为国内和海外，阿里云百炼分为国内和新加坡。密钥不通用，请选择创建密钥的那一项；其他地域可在“自定义”中填写地址。
- OpenCode Go 的免费模型只能在 OpenCode 中使用，因此不列出。
- Command Code 需要包含 Provider API 的套餐。

优先级：`--ai <供应商[:模型]>` > 环境变量 `SHORIN_PAC_AI` > `pac config` 中的设置 > 自动选择（已添加的供应商、claude、codex、agy、litemiyu、miyu、opencode）。

### 关闭 AI 功能 / Turning AI off

- 仅本次关闭：`pac --no-ai` 或 `pacr --no-ai`。
- 始终关闭：`pac config ai off`；重新启用：`pac config ai on`。

关闭后，`pac` 在构建每个 AUR 软件包前询问确认，输入 `v` 可查看构建文件；`pacr` 不检测残留文件，使用 `--clean` 或 `--scan` 时仅按名称匹配。

### AUR 审查的风险等级 / How AUR review is rated

AI 仅报告发现的问题并引用原文，风险等级由 `pac` 按固定规则计算。引用的原文在文件中不存在时，此问题不计入评级。

| 类别 | 示例 | 一般软件包 | 新软件包或提交者近期变更 |
| ---- | ---- | ---------- | ------------------------ |
| 恶意行为 | `curl \| sh`、解码后执行、读取 `~/.ssh`、外传数据、设置隐蔽的自启动项、`.install` 联网或执行下载的内容 | 高 | 高 |
| 可疑内容 | 仿冒其他软件、下载地址与上游不符、`.SRCINFO` 与实际下载地址不一致、最近一次更新更改了下载地址、诱导 AI 通过审查的文字 | 一处为中，两处及以上为高 | 高 |
| 无法完整审查 | 预编译程序、构建时下载未锁定版本的依赖、完整性校验较弱、附带文件过大 | 低；构建时下载未锁定版本的依赖为中（成熟软件包除外），附带文件过大为中 | 中 |

- 新软件包：首次提交未满 90 天。
- 提交者近期变更：最近的提交者在 60 天内首次出现。
- 成熟软件包：首次提交已满一年，且至少 50 票。

`PKGBUILD`、`.SRCINFO` 和 `.install` 必须完整审查，超过 128 KB 时审查失败。其他文件超过 128 KB 时，仅审查开头和结尾各 16 KB，并在报告中注明。

在 58 个正常软件包和 14 个恶意样本的测试中，由模型直接评级时，约四分之一的正常软件包被评为高风险；使用固定规则后降至 3%～5%（两个模型）。恶意样本中，deepseek 全部评为高风险，sonnet 有 1 个评为中风险。

### AI 可使用的工具 / What tools the AI can use

审查 AUR 软件包时，`pac` 会关闭各供应商的工具，但不同命令行工具支持的限制程度不同：

| 供应商 | AUR 审查 | 残留检测（`pac config tools on`，默认） |
| ------ | -------- | --------------------------------------- |
| 常用 API 和自定义 | 无 | 无 |
| `claude-code` | 无 | 读取和搜索文件、搜索和访问网页；命令仅限 `ls`、`find`、`du`、`cat`、`stat`、`file`、`pacman -Q`、`curl -s` |
| `codex` | 在只读沙箱（`-s read-only`）中运行命令和读取文件 | 与 AUR 审查相同 |
| `antigravity` | 在沙箱（`--sandbox`）中使用其自带工具 | 在沙箱中自动批准所有操作（`--dangerously-skip-permissions`） |
| `opencode` | 读取文件 | 读取文件，运行 `ls` 和 `du` |
| `litemiyu` | 无（`--bare`） | 默认预设中的全部工具 |
| `miyu` | 无（`--preset none`） | 默认预设中的全部工具 |

残留检测在主目录中运行，且 `antigravity`、`litemiyu` 和 `miyu` 的权限不限于读取。运行 `pac config tools off` 可使残留检测与 AUR 审查使用相同的限制。

### 从 LiteMiyu 和 Miyu 导入供应商 / Importing from LiteMiyu and Miyu

[LiteMiyu](https://github.com/miyu-agent/litemiyu) 和 [Miyu](https://github.com/miyu-agent/miyu) 中已配置的供应商和模型会以 `litemiyu/<id>` 和 `miyu/<id>` 的形式列出，包括 API 密钥。

- 读取 `~/.config/litemiyu/config.toml`、`~/.miyu/etc/config.toml` 及对应的密钥文件，不会修改。需要 `python3` 3.11 或更高版本。
- 运行 `pac config miyu off` 可停止导入。
- 使用本机 `litemiyu` 时，每次审查会在 LiteMiyu 中新增一个会话。
- 不支持 Miyu 0.7.x。

## 与 shorin-contrib 的关系 / Relationship to shorin-contrib

这些脚本原属于 [shorin-contrib](https://github.com/SHORiN-KiWATA/shorin-contrib)，现为其依赖。`shorin pac` 和 `shorin pacr` 分别调用 `pac` 和 `pacr`，`shorin pacrrr` 调用 `pacr --clean`。如之前使用 `shorin link` 在 `~/.local/bin` 中创建过 `pac` 或 `pacr` 链接，请重新运行 `shorin link` 清理失效的链接。

## 测试 / Tests

运行 `tests/run.sh` 检查语法并执行全部测试。测试使用临时主目录和模拟的 AUR、AI 服务器，不会安装或卸载软件包。需要 `git`、`jq` 和 `python3`，`shellcheck` 可选。

`tests/real_install.sh` 会实际构建、安装、升级和卸载测试软件包，仅可在一次性 Arch 容器中运行，用法见文件开头。推送和 PR 会在 GitHub Actions 中运行这两个脚本。

## 配置与缓存 / Paths

- 配置：`~/.config/shorin-pac/config.json`（包含 API 密钥，权限为 600）
- 缓存：`~/.cache/shorin-pac/`

## 许可 / License

GPL-3.0-or-later
