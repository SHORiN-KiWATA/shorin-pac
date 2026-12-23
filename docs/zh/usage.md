# 使用说明

> <sub>本文档由 Anthropic 的 Claude Opus 5.6 生成。</sub>

这一页介绍怎样安装、升级和卸载软件包，以及怎样更改 AUR 地址。AI 审查和残留检测的设置可以看 [AI 功能](ai.md)。

## 搜索和安装

运行 `pac` 打开搜索界面，也可以在后面加上关键词：

```bash
pac
pac firefox
```

输入文字就能搜索。按 `Tab` 选择多个软件包，按 `Enter` 开始安装，按 `Ctrl+R` 刷新列表，按 `Esc` 退出。

`pac` 需要以普通用户的身份运行，因为 makepkg 不允许以 root 身份构建软件包。需要管理员权限时，`pac` 会调用 `sudo`。

如果只想审查 AUR 软件包、不安装，运行：

```bash
pac --check
```

## 升级

升级所有软件包，包括 AUR 软件包：

```bash
pac -Syu
```

`pac` 会先升级软件库中的软件包，再列出可以升级的 AUR 软件包，并询问 `是否全部升级？`。输入 `s` 可以选择要升级的软件包。

> `pac` 只比较 AUR 上的版本号，所以 `-git` 这类开发版软件包只在 AUR 上的版本号变化时才会列出。`pacman.conf` 中 `IgnorePkg` 指定的软件包会跳过。

如果有些软件包不在 AUR 中，例如自己打包的软件包，或者镜像没有收录的软件包，`pac` 无法检查它们的更新，会显示警告并列出名称。把它们加入 `IgnorePkg` 之后不再提示。

## 使用 pacman 的选项

`pac` 支持 pacman 的选项，用法相同，并且同时支持 AUR：

| 命令 | 说明 |
|---|---|
| `pac -S <软件包>` | 安装软件包，软件库中没有的软件包从 AUR 安装。`aur/<软件包>` 指定从 AUR 安装。 |
| `pac -Syu` | 升级所有软件包。`-Sua` 只升级 AUR 软件包。 |
| `pac -Ss <关键词>` | 搜索软件库和 AUR。 |
| `pac -Si <软件包>` | 查看软件包信息。 |
| `pac -Qu` | 列出可升级的软件包。`-Qua` 只列出 AUR 软件包。 |
| `pac -Sc` | 清理 pacman 缓存和 AUR 构建目录。`-Scc` 同时清理下载的 AUR 源码。 |
| `pac -R`、`-Q`、`-U`、`-F`、`-D`、`-T` | 由 pacman 执行。 |

还可以加上这些选项：

- `--aur`、`--repo`：只处理 AUR，或者只处理软件库。
- `--needed`、`--asdeps`、`--ignore`：作用和 pacman 相同，对 AUR 软件包同样有效。
- `--noconfirm`：不询问确认。AUR 软件包仍然会审查，中风险、高风险和审查失败的软件包不会安装。如果关闭了 AI 功能或者使用 VAUR，AUR 软件包会直接构建并安装。

> 单独使用 `-c`、`-u`、`-y` 时，作用分别是审查、升级和刷新列表，和 yay、paru 不同。yay 和 paru 专有的 `-Y`、`-P`、`-G`、`--devel` 不支持。

## 更改 AUR 地址

`pac` 默认使用官方 AUR。如果想使用镜像，运行下面的命令并保存，以 [VAUR](https://vaur.butterfly.so) 为例：

```bash
pac config aur https://vaur.butterfly.so
```

恢复官方地址：

```bash
pac config aur official
```

也可以使用和 yay 相同的写法。这条命令还会询问是否清理 AUR 的缓存：

```bash
pac -Scc --aur --save \
  --aururl https://vaur.butterfly.so \
  --aurrpcurl https://vaur.butterfly.so/rpc
```

如果不加 `--save`，`--aururl` 只对这一次运行有效。

### 什么是 VAUR

VAUR 是第三方的 AUR 镜像，会在发布之前使用 AI 审查软件包，并移除存在安全问题的软件包。因为要先审查，所以它的更新比官方 AUR 晚。

由于软件包已经审查过，使用 VAUR 时 `pac` 会跳过 AI 审查，在构建之前统一询问一次，输入 `v` 可以查看构建文件。如果仍然想审查，使用 `--check` 或者 `--ai <供应商>`。

## AUR 软件包的安装过程

选择 AUR 软件包之后，`pac` 会依次完成下面几步：

1. 解析依赖

    从 AUR 下载构建文件，找出全部依赖。如果有多个 AUR 软件包提供同一个依赖，会让你选择。这一步不会执行 PKGBUILD 中的代码。

2. 审查

    使用 AI 审查所有要安装的 AUR 软件包，包括依赖。中风险、高风险和审查失败的软件包会逐个显示报告，输入 `y` 才会安装；低风险的软件包合并显示，默认安装，输入 `s` 可以逐个选择。

    如果选择不审查，`pac` 会在构建之前再询问一次，输入 `v` 可以查看构建文件。

3. 构建和安装

    先安装软件库中的依赖，再按照依赖顺序构建并安装 AUR 软件包。如果校验源码时缺少 PGP 公钥，会询问是否导入。

4. 清理构建依赖

    列出不再需要的构建依赖，并询问是否卸载。

如果某个软件包无法下载、构建失败或者你选择了不安装，`pac` 会跳过它和需要它的软件包，继续处理其他软件包。

## 卸载和清理残留文件

运行 `pacr` 打开已安装的软件包列表，也可以在后面加上关键词：

```bash
pacr
pacr firefox
```

按 `Enter` 卸载选中的软件包，按 `Alt+C` 卸载并清理残留文件。残留文件是软件包留在主目录里的配置、缓存和数据。

清理残留文件时，`pacr` 会在卸载之前列出找到的文件，高置信度的默认选中。你确认之后才会卸载软件包，并把选中的文件移入回收站。

> `pacr` 只处理主目录里的文件。`~/.ssh`、`~/.gnupg`、密钥环、shell 的配置文件，以及 `Documents` 这类顶层目录不会列出。

可以使用这些选项：

| 选项 | 说明 |
|---|---|
| `--clean` | 不询问，直接检测残留文件。 |
| `--no-clean` | 不检测残留文件。 |
| `--scan` | 只列出残留文件，不卸载软件包。 |
| `--rm` | 直接删除残留文件，不移入回收站。 |

## 文件位置

| 路径 | 内容 |
|---|---|
| `~/.config/shorin-pac/config.json` | 配置文件，包含 API 密钥，只有你能读取。 |
| `~/.cache/shorin-pac/build/` | AUR 软件包的构建目录，每次安装都会重新下载。 |
| `~/.cache/shorin-pac/sources/` | 下载的源码。如果 `makepkg.conf` 中设置了 `SRCDEST`，使用 `SRCDEST` 指定的目录。 |

## 和 shorin-contrib 一起使用

如果安装了 [shorin-contrib](https://github.com/SHORiN-KiWATA/shorin-contrib)，也可以使用 `shorin pac` 和 `shorin pacr`，它们分别调用 `pac` 和 `pacr`；`shorin pacrrr` 调用 `pacr --clean`。如果 `~/.local/bin` 里有失效的 `pac` 或 `pacr` 链接，运行 `shorin link` 清理即可。
