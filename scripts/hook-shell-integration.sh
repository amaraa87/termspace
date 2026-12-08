#!/bin/sh
# Adds one line to the app's copies of Ghostty's zsh and bash integration scripts, so that a tab's
# shell also loads Termspace's own ssh function (Resources/shell/termspace-ssh.sh).
# Run by the Xcode build after the resources are copied and before the app is signed (project.yml).
# It works on the built app only: Vendor/ is never changed. Run again, it changes nothing.
# Usage: scripts/hook-shell-integration.sh <Termspace.app>/Contents/Resources/ghostty/shell-integration
set -eu
DIR=$1
LINE='[[ ! -r "$GHOSTTY_RESOURCES_DIR/../shell/termspace-ssh.sh" ]] || builtin source "$GHOSTTY_RESOURCES_DIR/../shell/termspace-ssh.sh"  # Added by Termspace (2026-11), not part of Ghostty: its ssh function.'
for f in zsh/ghostty-integration bash/ghostty.bash; do
  [ -f "$DIR/$f" ] || { echo "hook-shell-integration: no $DIR/$f (did Ghostty move it?)" >&2; exit 1; }
  grep -qF 'shell/termspace-ssh.sh' "$DIR/$f" || printf '\n%s\n' "$LINE" >> "$DIR/$f"
done
