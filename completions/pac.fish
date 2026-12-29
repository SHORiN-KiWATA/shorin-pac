complete -c pac -f
complete -c pac -w pacman
complete -c pac -n '__fish_use_subcommand' -a 'config' -d 'Configure the AI provider and the AUR address'
complete -c pac -l check -s c -d 'Review AUR packages without installing'
complete -c pac -l upgrade -s u -d 'Upgrade all packages, including the AUR'
complete -c pac -l refresh -s y -d 'Refresh the AUR and Flatpak package lists'
complete -c pac -l ai -r -d 'AI provider and model for this run'
complete -c pac -l no-ai -d 'Disable AI for this run'
complete -c pac -l aur -d 'Only the AUR'
complete -c pac -l repo -d 'Only the repos'
complete -c pac -l aururl -x -a 'https://vaur.butterfly.so https://aur.archlinux.org' -d 'AUR address for this run'
complete -c pac -l save -d 'Save the address given with --aururl'
