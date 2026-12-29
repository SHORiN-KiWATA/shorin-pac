complete -c pacr -f
complete -c pacr -n '__fish_use_subcommand' -a 'config' -d 'Configure the AI provider and the AUR address'
complete -c pacr -l clean -d 'Detect leftover files before removal'
complete -c pacr -l no-clean -d 'Do not detect leftover files'
complete -c pacr -l scan -d 'List leftover files without removing packages'
complete -c pacr -l rm -d 'Delete leftover files instead of moving them to the trash'
complete -c pacr -l ai -r -d 'AI provider and model for this run'
complete -c pacr -l no-ai -d 'Disable AI for this run'
