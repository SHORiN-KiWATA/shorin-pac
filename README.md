# shorin-pac

基于 fzf 的简易 TUI 程序，方便在 Arch 上进行 pacman、AUR、Flatpak 软件的卸载和安装，支持 AI 审核 AUR、AI 清理软件残留等功能。

Simple fzf-based TUI to install and remove pacman, AUR and Flatpak packages on Arch Linux, with AI-assisted AUR review and AI-assisted leftover cleanup.

## Preview 预览

![](./pics/main.png)

![](./pics/aur.png)

![](./pics/aur-provider.png)

![](./pics/result.png)

## 安装 / Install

shorin-pac 自己就能构建 AUR 包，不需要 paru、yay 这类 AUR 助手。第一次安装时用 makepkg 手动装上它：

```
sudo pacman -S --needed base-devel git
git clone https://aur.archlinux.org/shorin-pac-git.git
cd shorin-pac-git && makepkg -si
pac config                  # 选择 AI 供应商和模型（可选，不配也能用本机 CLI 或公共 key）
```

已经装了 paru 或 yay 的话，也可以直接执行 `paru -S shorin-pac-git`。

装好以后有两个命令：`pac` 用来安装和升级，`pacr` 用来卸载。

## 命令 / Commands

| 命令                                   | 作用                                                                                                                      |
| -------------------------------------- | ------------------------------------------------------------------------------------------------------------------------- |
| `pac [关键词]`                         | 模糊搜索并安装 pacman / AUR / Flatpak 包（检测到 flatpak 时自动纳入），AUR 包安装前可做 AI 安全审查                        |
| `pac --check [关键词]`                 | 只审查 AUR 包，不安装                                                                                                     |
| `pac -u [包名...]`                     | 升级系统：先执行 `pacman -Syu`，再列出 AUR 上有新版本的包，审查后重新构建；给出包名时只升级这几个                         |
| `pacr [关键词]`                        | 模糊搜索并卸载 pacman / AUR / Flatpak 包；回车后询问是否用 AI 检测家目录残留，fzf 里按 Alt+C 直接“卸载并清残留”           |
| `pacr --scan [关键词]`                 | 只检测并列出残留，不卸载不删除                                                                                            |
| `pacr --clean` / `--no-clean` / `--rm` | 不询问直接检测 / 跳过检测 / 残留直接删除而不是进回收站                                                                    |
| `pac --no-ai` / `pacr --no-ai`         | 本次不用 AI，见下面「关掉 AI」                                                                                            |
| `pac config`                           | 配置 AI 供应商和模型、AUR 地址（菜单）；也有 `select` / `show` / `set` / `add` / `remove` / `test` / `ai` / `tools` / `miyu` / `aur` 子命令 |

## AUR 包是怎么装的 / How AUR packages are installed

pac 不调用 paru 或 yay，而是自己完成解析、审查、构建和安装四步。

1. **解析依赖**：从 AUR 克隆你选的包，读取 `.SRCINFO` 里的 `depends`、`makedepends` 和 `checkdepends`（包括本机架构专属的那几项）。每个依赖按下面的顺序查找：本机已经满足的跳过，然后看已经计划要装的 AUR 包，再看官方源，最后才去 AUR 找同名的包或者 provides 它的包。AUR 里有多个包都能满足同一个依赖时，pac 会列出来让你选。这一步只读静态的 `.SRCINFO`，不会执行 PKGBUILD 里的任何代码。
2. **审查**：依赖树里的每个 AUR 包都要经过同一套 AI 审查，不只是你选的那几个，因为投毒的包也可能藏在依赖里。pac 只问一次要不要审查，然后同时审查最多 4 个包（使用 `public` 时一次审查 1 个），全部完成以后开始显示报告。高风险、中风险和审查失败的包依次各占一框，报告下面就是提问，需要明确输入 `y` 才会安装；低风险的包最后合成一框，只问一次，默认安装，输入 `s` 可以逐个选择。如果你不装某个依赖，需要它的包也会跳过，只有被跳过的包才需要的依赖也不会构建，这些包都不会再问你。
3. **构建**：先用一条 `pacman -S --asdeps` 命令装好所有官方源依赖，然后按照「被依赖的包先构建」的顺序，逐个执行 `makepkg -sf` 并用 `pacman -U` 安装。新装的 AUR 依赖会被标记为「作为依赖安装」，已经装着的包保持原来的安装原因。源码带 PGP 签名而本机缺少公钥时，pac 会询问你是否用 `gpg --recv-keys` 导入。
4. **清理**：全部装完以后，pac 会列出只在构建时用到、现在没有别的包需要的依赖，并询问是否卸掉。

如果某个包的依赖在官方源和 AUR 里都找不到，或者下载失败，pac 只跳过这个包和需要它的包，其他包继续安装，最后会列出没有装上的包。

构建目录在 `~/.cache/shorin-pac/build/<pkgbase>`，每次都重新完整克隆，因为审查需要完整的 Git 历史，目录里也不能留有上次构建的文件。下载的源码按 pkgbase 缓存在 `~/.cache/shorin-pac/sources/`。如果你在 `makepkg.conf` 里设置了 `SRCDEST`，pac 会使用你的设置。

`pac -u` 判断升级时只比较 AUR 上的版本号，所以 `-git` 这类包只有在 AUR 上的版本号变化时才会出现在升级列表里。`pacman.conf` 里 `IgnorePkg` 列出的包会被跳过。

AUR 访问慢的话可以换成镜像：`pac config` 菜单里的「AUR 地址」，或者 `pac config aur https://vaur.butterfly.so`（`pac config aur official` 换回官方）。包列表、包信息和 git 克隆都会走这个地址。也可以用环境变量 `SHORIN_PAC_AUR_URL` 临时指定。

pac 不能用 root 运行，因为 makepkg 不允许 root 构建，需要权限的步骤会调用 `sudo`。

## 残留清理是怎么做的 / How leftover cleanup works

1. 选好要卸载的包后，pacr 先（在卸载之前）收集包的描述、上游 URL、二进制名、desktop 文件，派生出匹配关键词。
2. 在家目录按“每个应用一个条目”的粒度枚举候选：`~/.config`、`~/.cache`、`~/.local/share`、`~/.local/state`、`~/.var/app`、根级点目录，外加对 `Documents` 等可见目录的限深关键词搜索（能找到 `~/Documents/Tencent Files` 这类偏门位置）。
3. 候选连同包信息交给 AI 判断置信度；使用本机 CLI 后端时，AI 还可以用工具自己在家目录里查找，范围见 [AI 能用哪些工具](#ai-能用哪些工具--what-tools-the-ai-can-use)。AI 没提到但与包名完全同名的候选也会以低置信度列出，由你决定。
4. fzf 里勾选（高置信度预选）→ 确认卸载 → 卸载 → 卸载成功后才把勾选项移入回收站（优先使用 `gio trash`，其次是 `trash-put`，都没有时由 pacr 按 FreeDesktop 规范自己移入回收站）。只有加了 `--rm` 才会直接删除。
5. 硬边界：只动家目录；`.ssh`、`.gnupg`、密钥环、shell rc、`Documents` 这类顶层目录本身、共享的 mime/icons/fonts 等永远不会出现在清单里，AI 给出的路径也要过同一道校验。

## AI 供应商 / AI providers

AI 只负责“看证据、报发现”：pac 自己收集 PKGBUILD、`.install`、补丁、AUR 元数据、git 历史和最近几次提交的 diff，交给模型做一次性审查；模型只报告它看到的信号（每条都要附原文），风险等级由 pac 按固定规则算出来。所有后端行为一致。

### AUR 审查怎么定级 / How AUR review is rated

模型把看到的问题分成三类，pac 先核实它引用的原文确实在文件里（找不到出处的不算），再看这个包本身靠不靠谱，最后定级：

| 类别 | 例子 | 一般的包 | 新包，或最近换了人更新的包 |
| ---- | ---- | -------- | -------------------------- |
| 恶意操作 | `curl \| sh`、解码后执行、读 `~/.ssh`、往外发数据、偷偷开机自启、`.install` 联网或执行下载来的东西 | 高 | 高 |
| 可疑的地方 | 冒名顶替、下载地址和上游对不上（含仿冒的域名/账号）、AUR 网页显示的下载地址和实际不一致、最近一次更新换了下载地址、试图说服 AI 放行的话 | 一处为中，两处及以上为高 | 高 |
| 没法完全检查的地方 | 装的是预编译程序、构建时联网下载没锁定版本的依赖、下载校验偏弱、附带文件太大没有看全 | 低（构建时下载没锁定的依赖算中，老牌热门包除外；有文件没有看全时一律算中） | 中 |

“新包”指上架不满 90 天；“最近换了人更新”指最新的改动来自一个最近 60 天才出现的提交者；“老牌热门包”指上架满一年且至少 50 票。这些都由 pac 从 AUR 信息和 git 历史里算出来，报告的第一行会写出上架时间和票数，最后一行用一句话说明定级的原因。只有低风险默认安装，中、高都要你明确输入 `y`。

审查的主体是 `PKGBUILD`、`.SRCINFO` 和 `.install`，这三种文件必须完整送审，超过 128 KB 时算审查失败。其他附带文件（例如内核包的 `config`）超过 128 KB 时只送审开头和结尾各 16 KB，报告里会写明是哪个文件。

这套做法是 A/B 测试出来的：在 58 个正常包、14 个恶意样本上，原来让模型自己定级时约四分之一的正常包被判成高风险，改成这样之后降到 3%～5%（两个模型）；恶意样本 deepseek 全部判高，sonnet 有 1 个只判成了中。`.SRCINFO` 与 PKGBUILD 的比对由 pac 自己完成，不依赖模型。

可用后端：

| 供应商        | 说明                                                                                                                                             |
| ------------- | ------------------------------------------------------------------------------------------------------------------------------------------------ |
| 自定义 HTTP   | OpenAI Chat Completions 兼容端点（DeepSeek、智谱、OpenRouter、Ollama…）、OpenAI Responses 端点或 Anthropic Messages 端点，在 `pac config` 里添加 |
| `claude-code` | 本机 `claude` CLI，走 Claude 订阅额度                                                                                                            |
| `codex`       | 本机 `codex` CLI                                                                                                                                 |
| `antigravity` | 本机 `agy` CLI                                                                                                                                   |
| `opencode`    | 本机 `opencode` CLI                                                                                                                              |
| `litemiyu`    | 本机 [LiteMiyu](https://github.com/miyu-agent/litemiyu)，用 LiteMiyu 当前的模型                                                                   |
| `miyu`        | 本机 [Miyu](https://github.com/miyu-agent/miyu)（2026 年起的新版），交给 Miyu 当前的模型路由                                                       |
| `public`      | opencode zen 公共 key（免配置，但额度很小，常被限流，只作兜底）                                                                                  |

选择顺序：`--ai <供应商[:模型]>` 参数 > 环境变量 `SHORIN_PAC_AI` > `pac config` 里的选择 > 自动探测（opencode → claude → codex → agy → litemiyu → miyu → public）。

### AI 能用哪些工具 / What tools the AI can use

AUR 审查需要的原文都在证据包里，不需要工具，所以 pac 会让每个后端关掉工具。但是各个 CLI 能关到什么程度不一样，下面是实际的情况：

| 后端 | AUR 审查 | `pacr` 残留检测（`pac config tools on`，默认） |
| ---- | -------- | ---------------------------------------------- |
| 自定义 HTTP、`public` | 没有工具 | 没有工具 |
| `claude-code` | 没有工具 | 读取和搜索文件、联网搜索、打开网页；命令只放行 `ls`、`find`、`du`、`cat`、`stat`、`file`、`pacman -Q`、`curl -s` |
| `codex` | 可以运行命令和读取文件，但是在 codex 的只读沙箱（`-s read-only`）里 | 和 AUR 审查相同 |
| `antigravity` | agy 自己的工具，在 agy 的沙箱（`--sandbox`）里 | 仍然在沙箱里，并且自动批准所有操作（`--dangerously-skip-permissions`） |
| `opencode` | 可以读取文件；不能修改文件、联网和运行命令 | 另外放行 `ls` 和 `du` |
| `litemiyu` | 没有工具（`--bare`） | LiteMiyu 默认预设里的全部工具 |
| `miyu` | 没有工具（`--preset none`） | Miyu 默认预设里的全部工具，出厂的默认预设是「全部功能」 |

残留检测在家目录里运行，而且 `antigravity`、`litemiyu` 和 `miyu` 拿到的不只是读取权限。如果你不希望这样，运行 `pac config tools off` 即可，此时残留检测的权限和 AUR 审查相同，AI 只根据 pacr 收集的候选判断。

### opencode zen 的免费模型 / Free models on opencode zen

opencode zen 从 09-19 起给免费模型加了一道「只能从 OpenCode 里用」的闸，第三方客户端一律 `403 · OpenCode's free tier can only be used from within OpenCode`。实测判据是请求得长得像 opencode 发的：流式、工具清单里有 `shell` 和 `read`、带 `x-opencode-*` 头。所以发往 `opencode.ai/zen` 的请求（`public` 兜底和自己配的 zen 节点）会自动改成这个形状——流式，外加两条永不调用的占位工具声明，HTTP 后端本身仍然不开工具。其他端点一个字节都不动。这是对面服务端的策略，他们随时可能改判据。

### 关掉 AI / Turning AI off

不想用 AI 的话，两条命令都退回纯粹的包管理器包装器：

- 只关这一次：`pac --no-ai <包名>`、`pacr --no-ai <包名>`。
- 永久关掉：`pac config` 菜单第一项「AI 功能总开关」，或直接 `pac config ai off`（`pac config ai on` 打开）。开关存在 `~/.config/shorin-pac/config.json` 的 `ai_enabled` 里，老配置没有这一项时按开着算。

关掉之后：

- `pac` 不再用 AI 审查 AUR 包，而是在构建每个包之前问你一句「构建并安装？[Y/n/v]」。输入 `v` 可以先用分页器查看 PKGBUILD 等构建文件。你关掉的是 AI，不是所有复核。
- `pacr` 不再检测残留，也不再追问。仍然想要没有 AI 的那版（纯按名称匹配的启发式）就明确写 `pacr --clean` 或 `pacr --scan`。
- `pac --check` 是「只做 AI 审查」，和关掉 AI 自相矛盾：和 `--no-ai` 一起给会直接报错，总开关关着时会提示后退出。
- `pac config` 本身不受开关影响，否则关掉就没法再打开了。

### 与 LiteMiyu、Miyu 互通

装了 [LiteMiyu](https://github.com/miyu-agent/litemiyu) 或者 [Miyu](https://github.com/miyu-agent/miyu) 的话，它们里面配好的供应商和模型会以 `litemiyu/<id>`、`miyu/<id>` 的名字出现在选择列表里（连同 API key），shorin-pac 只读不写。所以在 LiteMiyu 里配好供应商以后，这里不用再配一遍。

- 读的是 `~/.config/litemiyu/config.toml` 和 `~/.miyu/etc/config.toml`（以及各自的密钥文件）。这两份是 TOML，读它们要 `python3`（3.11 以上）；没有的话这一项不起作用，别的照常。
- 不想导入可以用 `pac config miyu off` 关掉（两家一起关）。
- 也可以不导入、直接选 `litemiyu` 或 `miyu` 这两个本机后端，交给它们当前的模型。用 `litemiyu` 时每审查一次，LiteMiyu 的会话列表里会多一个会话。
- 旧版 Miyu（0.7.x）不再支持：它的配置文件和命令行都和新版不一样。

## 与 shorin-contrib 的关系 / Relationship to shorin-contrib

这几个脚本原本在 [shorin-contrib](https://github.com/SHORiN-KiWATA/shorin-contrib) 里。现在 `shorin-contrib` 依赖 `shorin-pac`，`shorin pac`、`shorin pacr` 会转交给全局的 `pac` / `pacr`，`shorin pacrrr` 转到 `pacr --clean`，老用法不受影响。之前用 `shorin link` 在 `~/.local/bin` 里建的 `pac` / `pacr` 链接会失效并遮住新命令，重跑一次 `shorin link` 会自动清理。

## 测试 / Tests

运行 `tests/run.sh` 可以检查语法并运行全部测试。测试使用临时的家目录和一个假的 AUR、AI 服务器，不会安装或者卸载任何软件，需要 `git`、`jq`、`python3`，有 `shellcheck` 时会顺带检查语法。

`tests/real_install.sh` 会真的构建、安装、升级和卸载几个测试包，只能在一次性的 Arch 容器里运行，用法写在文件开头。每次推送和 PR 都会在 GitHub Actions 里运行这两个脚本。

## 配置与缓存 / Paths

- 配置：`~/.config/shorin-pac/config.json`（含 API key，权限 600）
- 缓存：`~/.cache/shorin-pac/`

## 许可 / License

GPL-3.0-or-later
