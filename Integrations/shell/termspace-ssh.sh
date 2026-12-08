# Termspace: `ssh` typed at a tab's prompt gets a terminal type every server knows.
# Read by zsh and by bash (both take this syntax); Ghostty's shell integration sources it
# (scripts/hook-shell-integration.sh adds the line). README: "A plain ssh typed in a tab".
#
# A tab's TERM is xterm-ghostty, and most servers have no terminfo entry for it. So when TERM is
# still exactly that, ssh runs with TERM=xterm-256color, the value a remote tab uses (SSH.swift).
# Nothing else changes: no option is added, no other variable is set. Any other TERM (the user's
# own `TERM=vt100 ssh host`, tmux's) is passed on as it is. ssh sends TERM only when it asks the
# server for a terminal, so there is nothing to test about stdin or stdout here.
# `function ssh {`, never `ssh() {`: with an alias named ssh, the second is a parse error.
# A function named ssh that is already there (the user's own) is left alone. In bash that is one
# from the user's rc; zsh reads this from .zshenv, before .zshrc, so there a later definition
# replaces this one, and `autoload -Uz ssh` needs `unfunction ssh` first (README). Not deferred to
# the first prompt: a precmd hook would sit after Ghostty's, which wants to be last.
# ponytail: one value for every host. A host that has the xterm-ghostty entry: `command ssh host`.
typeset -f ssh >/dev/null || function ssh {
  if [[ ${TERM-} == xterm-ghostty ]]; then
    TERM=xterm-256color builtin command ssh "$@"
  else
    builtin command ssh "$@"
  fi
}
