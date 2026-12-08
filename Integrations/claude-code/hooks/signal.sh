#!/bin/sh
# Tells Termspace what Claude Code is doing in this tab. Run by the hooks in hooks.json:
#   signal.sh busy            Claude started working
#   signal.sh stop            Claude answered: done, unless work it started is still running
#   signal.sh idle            Claude stopped
#   signal.sh end             The session ended: also forget its status file
#   signal.sh notify [idle]   Claude needs you
#   signal.sh beat            A tool call ended: on a remote machine, a status frame at most once a minute
# The hook's JSON arrives on stdin.
#
# A hook has no terminal to write to. It prints {"terminalSequence": "..."} instead and
# Claude Code sends that escape sequence to the terminal, which is how it reaches the right
# tab. Everything printed here must be that one JSON object or nothing: other text from a
# UserPromptSubmit hook would be handed to Claude as part of the prompt.
#
# On a remote machine (an ssh session a Termspace tab started: its ssh command sets LC_TERMSPACE=1,
# and there is no status folder here) the same marks are sent, and before them a status frame:
# a window title "termspace;1;m=Opus&c=42&…" made from the document statusline.sh keeps for the
# session, which Termspace reads and never shows as a title. "termspace;1;end" ends it.

# Not in a Termspace tab, here or at the other end of an ssh session: nothing to do.
[ -n "$TERMSPACE_TAB_ID" ] || [ "$LC_TERMSPACE" = 1 ] || exit 0
exec 2>/dev/null
# The tab id names a file below. If it is not exactly an id (36 letters, digits and dashes), no
# file is touched.
case "$TERMSPACE_TAB_ID" in *[!0-9A-Fa-f-]*) TERMSPACE_STATUS_DIR= ;; esac
[ ${#TERMSPACE_TAB_ID} -eq 36 ] || TERMSPACE_STATUS_DIR=

# A tool call's heartbeat in a local tab: nothing to say (the status document is read here).
[ "$1" = beat ] && [ -d "$TERMSPACE_STATUS_DIR" ] && exit 0
# The sequences as JSON text: \u001b is ESC, \u0007 is BEL. OSC 9;4;3 means "busy", 9;4;0 "done".
busy='\u001b]9;4;3\u0007'
idle='\u001b]9;4;0\u0007'
emit() { printf '{"terminalSequence":"%s"}\n' "$1"; }
# The hook's JSON, read once: the frame and the cases below both need it.
input=$(cat)

remote=
[ "$LC_TERMSPACE" = 1 ] && [ ! -d "$TERMSPACE_STATUS_DIR" ] && remote=1
# statusline.sh's folder on a remote machine, one file per session. Only a folder of this user's
# own is used: a shared /tmp could hold someone else's under that name.
[ -n "$remote" ] && rdir="${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/termspace-$(id -u)"
own_rdir() { [ -d "$rdir" ] && [ -O "$rdir" ] && [ ! -h "$rdir" ]; }
# A session id names a file, so it must be a plain word.
session() {
    sid=$(printf '%s' "$input" | jq -r '.session_id // empty | tostring')
    case "$sid" in *[!A-Za-z0-9-]*) sid= ;; esac
    [ ${#sid} -le 64 ] || sid=
}

# The status frame (remote only): what the session's status document says, as a query of short
# keys. Ghostty drops a title of 256 bytes or more whole, so it is kept to 200: the folder goes
# first, then the name, then the model, and if it is still too long nothing is said. Every part
# is a number or URI-encoded (ASCII, no quotes or backslashes), so its length is its size in bytes
# and it can go into the JSON above as it is: a reset time that is not a number is left out. No document yet (the first prompt): "termspace;1;", Claude Code
# is there and has reported nothing. Without jq: no frame.
frame() {
    [ -n "$remote" ] && command -v jq >/dev/null || return 0
    session
    file="$rdir/$sid.json"
    q=
    # Only a plain file is read (jq would wait for ever on a pipe; a link could lead anywhere).
    if [ -n "$sid" ] && own_rdir && [ -f "$file" ] && [ ! -h "$file" ]; then
        q=$(jq -r '[ (.model.display_name // empty | tostring | .[0:40] | @uri "m=\(.)"),
            (.context_window.used_percentage | numbers | "c=\(.)"),
            (.context_window.context_window_size | numbers | "cw=\(.)"),
            (.cost.total_cost_usd | numbers | "usd=\(.)"),
            (.cost.total_duration_ms | numbers | "t=\(.)"),
            (.rate_limits.five_hour | objects | select(.used_percentage | type == "number") | "h=\(.used_percentage),\((.resets_at | numbers) // "")"),
            (.rate_limits.seven_day | objects | select(.used_percentage | type == "number") | "w=\(.used_percentage),\((.resets_at | numbers) // "")"),
            (.session_name // empty | tostring | .[0:40] | @uri "n=\(.)"),
            ((.workspace.current_dir // .cwd // empty) | tostring | .[-60:] | @uri "d=\(.)") ]
            | reduce ("d=", "n=", "m=") as $k (.; if (join("&") | length) > 200 then map(select(startswith($k) | not)) else . end)
            | join("&") | if length > 200 then "" else . end' "$file") || q=
    fi
    printf '%s' '\u001b]2;termspace;1;'"$q"'\u0007'
}

case "$1" in
busy) emit "$(frame)$busy" ;;
idle) emit "$(frame)$idle" ;;
stop)
    # Subagents or workflows Claude started may still be running. Claude takes another turn
    # when they report back, so the tab stays busy until the stop after that one. Without jq,
    # or on a Claude Code too old to list them, every stop counts as done. A remote frame goes
    # out either way: the figures changed, only the busy mark stays.
    f=$(frame)
    if printf '%s' "$input" | jq -e '.background_tasks // [] | any(.type == "subagent" or .type == "workflow")' >/dev/null; then
        [ -z "$f" ] || emit "$f"
    else
        emit "$f$idle"
    fi
    ;;
end)
    # A second Claude Code inside this tab (a `claude -p` run by a hook or a script) gets the
    # tab's variables too and ends first. It must not wipe the status file of the session the
    # user is in: when the file was written by another session, this leaves it and says nothing.
    # That is all it protects. A tab has one busy mark, so two interactive sessions in one tab
    # (tmux panes) share it and the last signal wins; Stop and Notification are not told apart
    # by session. (`claude -p` itself never changes the mark: Claude Code ignores terminal
    # sequences from non-interactive runs.)
    # ponytail: without jq both ids read as empty, so any session ending removes the file and
    # reports done.
    file="$TERMSPACE_STATUS_DIR/$TERMSPACE_TAB_ID.json"
    mine=$(printf '%s' "$input" | jq -r '.session_id // empty')
    theirs=
    # Only a plain file is read: jq would wait for ever on a pipe left under that name, and a
    # link could lead to some other session's document.
    [ -n "$TERMSPACE_STATUS_DIR" ] && [ -f "$file" ] && [ ! -h "$file" ] && theirs=$(jq -r '.session_id // empty' "$file")
    if [ -n "$theirs" ] && [ "$mine" != "$theirs" ]; then exit 0; fi
    # Only the document goes. A temporary file beside it may belong to a status line run that is
    # still writing for another session in this tab; one a stopped run left goes with the tab.
    # (A run that is still writing for this session can bring the document back after this.
    # Termspace also clears a tab's status when the command that ran in its shell has ended, as
    # `claude` has by then, so with shell integration it does not stay.)
    [ -n "$TERMSPACE_STATUS_DIR" ] && rm -f "$file"
    # On a remote machine: this session's own document goes (it is named after the session, so
    # another session's is never touched), and Termspace is told the session ended.
    if [ -n "$remote" ]; then
        session
        [ -n "$sid" ] && own_rdir && rm -f "$rdir/$sid.json" "$rdir/$sid.beat"
        emit '\u001b]2;termspace;1;end\u0007'"$idle"
        exit 0
    fi
    emit "$idle"
    ;;
beat)
    # No other hook runs during a long turn: a frame from a tool call, at most one a minute (the
    # time of the last is kept beside the session's document), tells Termspace the session is
    # still there. Locally, without the folder, or within the minute: nothing is printed.
    [ -n "$remote" ] && own_rdir || exit 0
    session
    [ -n "$sid" ] || exit 0
    stamp="$rdir/$sid.beat"
    now=$(date +%s)
    last=
    [ -f "$stamp" ] && [ ! -h "$stamp" ] && last=$(cat "$stamp")
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    [ $((now - last)) -ge 60 ] || exit 0
    # Written aside and renamed over it: a link or a pipe left under that name is replaced, never
    # followed or waited on.
    printf '%s' "$now" > "$stamp.$$" && mv -f "$stamp.$$" "$stamp"
    emit "$(frame)"
    ;;
notify)
    # The message, as JSON text, with control characters turned into spaces (one of them could
    # end the sequence early) and cut to 180 characters. Without jq, or with input it cannot
    # read, a fixed message is used.
    body=$(printf '%s' "$input" | jq -n 'input | .message // "" | tostring | explode
        | map(if . < 32 or (. >= 127 and . < 160) then 32 else . end) | implode | .[0:180]')
    body=${body#\"}
    body=${body%\"}
    [ -n "$body" ] || body='Needs your attention'
    # "idle": Claude has been waiting for a minute, so it is not working. Stop is not sent when
    # a turn is interrupted with Esc; this clears the busy mark that would otherwise stay.
    [ "$2" = idle ] && clear=$idle || clear=
    emit "$(frame)$clear"'\u001b]777;notify;Claude Code;'"$body"'\u0007'
    ;;
esac
exit 0
