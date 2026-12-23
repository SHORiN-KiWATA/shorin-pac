<p align="center">
  <a href="README.md">简体中文</a> | English
</p>

# shorin-pac

shorin-pac is a terminal TUI package manager for Arch Linux. It provides two commands: `pac` searches for, installs and upgrades packages, and `pacr` searches for and removes them. Packages from the repos, the AUR and Flatpak all appear in the same list.

`pac` builds AUR packages on its own, without paru or yay, and also accepts pacman options such as `-S`, `-Syu` and `-Ss`. Because AUR packages are uploaded by users and may pose security risks, `pac` can review them with AI before installing. `pacr` can also use AI to find the files a package leaves behind in your home directory. If you don't need the AI features, you can turn them off.

## Screenshots

**Search and install**

![Search and install](pics/main.png)

**AUR review**

![AUR review](pics/review.png)

<details>
<summary>More screenshots (cleaning up leftover files, choosing an AI provider)</summary>
<br>

**Cleaning up leftover files**

![Cleaning up leftover files](pics/leftovers.png)

**Choosing an AI provider**

![Choosing an AI provider](pics/provider.png)

</details>

## Quick start

If you already have paru or yay, install it from the AUR directly:

```bash
paru -S shorin-pac-git
```

If not, install it with makepkg:

```bash
sudo pacman -S --needed base-devel git
git clone https://aur.archlinux.org/shorin-pac-git.git
cd shorin-pac-git
makepkg -si
```

Once it is installed, you can use these commands:

```bash
pac         # Search for and install packages
pac -Syu    # Upgrade all packages, including the AUR
pacr        # Search for and remove packages
pac config  # Set up the AI provider and the AUR address
```

For more details, see:

- [Usage](docs/en/usage.md)
- [AI features](docs/en/ai.md)

## Development

Run the tests before submitting a change. They use a temporary home directory and mock servers, and never install or remove packages:

```bash
tests/run.sh
```

`tests/real_install.sh` really installs and removes packages. Run it only in a disposable Arch Linux container; the top of the file explains how.

## License

GPL-3.0-or-later, see `LICENSE`.
