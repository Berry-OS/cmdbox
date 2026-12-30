# ~/.zshrc - for interactive zsh

HISTFILE=~/.zsh_history
HISTSIZE=10000
SAVEHIST=10000
setopt appendhistory histignoredups interactivecomments

autoload -Uz compinit && compinit
