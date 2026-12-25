<p align="center">
  简体中文 | <a href="README.en.md">English</a>
</p>

# shorin-pac

shorin-pac 是 Arch Linux 上的终端 TUI 软件包管理工具，提供两个命令：`pac` 用来搜索、安装和升级软件包，`pacr` 用来搜索和卸载软件包。软件库、AUR 和 Flatpak 的软件包都显示在同一个列表里。

`pac` 可以独立构建 AUR 软件包，不依赖 paru 或 yay，也支持 `-S`、`-Syu`、`-Ss` 等 pacman 的选项。`pacr` 可以使用 AI 找出软件包留在主目录里的残留文件。

由于 AUR 软件包由用户上传，可能存在安全风险，`pac` 默认从 [VAUR](https://vaur.butterfly.so) 下载 AUR 软件包。VAUR 是第三方镜像，会在发布之前使用 AI 审查软件包。VAUR 尚未审查的软件包从官方 AUR 下载，并在安装前使用你选择的 AI 审查；被判定为不安全的会显示原因，由你决定是否安装。如果不想使用 VAUR，运行 `pac config aur official` 改用官方 AUR；如果不需要 AI 功能，也可以关闭。

## 预览图片

**搜索和安装**

![搜索和安装](pics/main.png)

**AUR 审查**

![AUR 审查](pics/review.png)

<details>
<summary>更多截图（清理残留文件、选择 AI 供应商）</summary>
<br>

**清理残留文件**

![清理残留文件](pics/leftovers.png)

**选择 AI 供应商**

![选择 AI 供应商](pics/provider.png)

</details>

## 快速上手

如果已经安装了 paru 或 yay，可以直接从 AUR 安装：

```bash
paru -S shorin-pac-git
```

如果没有，使用 makepkg 安装：

```bash
sudo pacman -S --needed base-devel git
git clone https://aur.archlinux.org/shorin-pac-git.git
cd shorin-pac-git
makepkg -si
```

安装完成后，可以使用下面这些命令：

```bash
pac         # 搜索并安装软件包
pac -Syu    # 升级所有软件包，包括 AUR
pacr        # 搜索并卸载软件包
pac config  # 配置 AI 供应商和 AUR 地址
```

更详细的说明可以看：

- [使用说明](docs/zh/usage.md)
- [AI 功能](docs/zh/ai.md)

## 参与开发

提交修改之前，先运行测试。测试使用临时的主目录和模拟的服务器，不会安装或卸载软件包：

```bash
tests/run.sh
```

`tests/real_install.sh` 会真实地安装和卸载软件包，只能在一次性的 Arch Linux 容器里运行，运行方法写在这个文件的开头。

## 许可证

GPL-3.0-or-later，见 `LICENSE`。
