#!/bin/sh
# Claude Code's status line command, for Termspace. Claude Code runs it with a JSON document
# on stdin (model, context use, cost, ...) and shows what it prints.
#
# In a Termspace tab it first saves that document, unchanged, as
# $TERMSPACE_STATUS_DIR/$TERMSPACE_TAB_ID.json, where Termspace reads it for its own status bar.
# Then it prints the line Claude Code shows: the output of your earlier status line command if
# TERMSPACE_STATUSLINE_CMD holds it, otherwise a short line of its own.
#
# On a remote machine, in an ssh session a Termspace tab started (LC_TERMSPACE=1, no status
# folder), it saves the document per session in a private folder instead,
# ${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/termspace-<uid>/<session id>.json, from which hooks/signal.sh
# forwards a summary to Termspace through the terminal.
#
# Outside Termspace it only runs TERMSPACE_STATUSLINE_CMD, so an earlier status line keeps
# working in every other terminal.

show() {
    if [ -n "$TERMSPACE_STATUSLINE_CMD" ]; then
        sh -c "$TERMSPACE_STATUSLINE_CMD"
        return
    fi
    [ -n "$TERMSPACE_TAB_ID" ] || [ "$LC_TERMSPACE" = 1 ] || return 0
    # Model, context used, cost so far; a part Claude Code has not filled in yet is left out.
    # Without jq, or with input it cannot read, the line is just a name.
    line=$(jq -n -r 'input | [
        (.model.display_name // empty),
        (.context_window.used_percentage // empty | "\(floor)% context"),
        (.cost.total_cost_usd // empty | . * 100 | round
            | "$\(. / 100 | floor).\(. % 100 | if . < 10 then "0\(.)" else . end)")
    ] | join(" · ")
      # Printed into a terminal: control characters (which could start an escape sequence) go.
      | explode | map(select(. >= 32 and . != 127 and (. < 128 or . >= 160))) | implode' 2>/dev/null)
    printf '%s\n' "${line:-Claude Code}"
}

# The tab id names a file in the status folder, so it must be exactly an id (36 letters, digits
# and dashes) and nothing that could be read as a path.
is_tab_id() {
    case "$1" in *[!0-9A-Fa-f-]*) return 1 ;; esac
    [ ${#1} -eq 36 ]
}

if is_tab_id "$TERMSPACE_TAB_ID" && [ -d "$TERMSPACE_STATUS_DIR" ]; then
    file="$TERMSPACE_STATUS_DIR/$TERMSPACE_TAB_ID.json"
    # Written beside the file and then renamed over it, so Termspace never reads half a document.
    # Each run has a temporary name of its own ($$): two Claude Code sessions in one tab (tmux
    # panes) write at the same time, and one run must never publish or remove the other's
    # half-written file. It is made new (set -C refuses a name that exists), so a link someone
    # left under that name is removed, never written through. A run that is stopped takes its
    # temporary file with it.
    new="$file.$$.tmp"
    trap 'rm -f "$new"' EXIT
    trap 'exit 1' HUP INT TERM
    rm -f "$new"
    # A link under the final name goes first: mv would follow one that leads to a folder and put
    # the document in there. A real folder under that name: nothing is saved.
    [ -h "$file" ] && rm -f "$file"
    if [ ! -d "$file" ] && (set -C; cat > "$new") 2>/dev/null && mv -f "$new" "$file" 2>/dev/null; then
        show < "$file"
        exit
    fi
elif [ "$LC_TERMSPACE" = 1 ] && uid=$(id -u 2>/dev/null) && [ -n "$uid" ]; then
    rdir="${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/termspace-$uid"
    mkdir -m 700 "$rdir" 2>/dev/null
    # Only a folder of this user's own, and not a link: a shared /tmp could hold someone else's.
    if [ -d "$rdir" ] && [ -O "$rdir" ] && [ ! -h "$rdir" ]; then
        # As above: a temporary name of this run's own, made new, then renamed over the file.
        part="$rdir/.$$.tmp"
        trap 'rm -f "$part"' EXIT
        trap 'exit 1' HUP INT TERM
        rm -f "$part"
        if (set -C; cat > "$part") 2>/dev/null; then
            # The session id names the file, so it must be a plain word. Without one (or without
            # jq) nothing is kept, and the line is still printed.
            sid=$(jq -r '.session_id // empty | tostring' < "$part" 2>/dev/null)
            case "$sid" in *[!A-Za-z0-9-]*) sid= ;; esac
            file="$rdir/$sid.json"
            [ -h "$file" ] && rm -f "$file"
            if [ -n "$sid" ] && [ ${#sid} -le 64 ] && [ ! -d "$file" ] && mv -f "$part" "$file" 2>/dev/null; then
                show < "$file"
            else
                show < "$part"
            fi
            exit
        fi
    fi
fi
show
