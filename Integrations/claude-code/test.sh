#!/bin/sh
# Checks the plugin's scripts without Claude Code or Termspace: feeds each one the JSON that
# Claude Code would send and compares what comes back, byte for byte.
#   sh test.sh        prints one line per check; exits 0 when all pass, 1 otherwise.
# The hooks are run exactly as hooks/hooks.json declares them, from a copy of the plugin in a
# folder with a space in its name (as "Application Support" has).

here=$(cd "$(dirname "$0")" && pwd)
command -v jq >/dev/null || { echo "FAIL  test.sh needs jq (macOS 15 and later have /usr/bin/jq)"; exit 1; }
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT
plug="$tmp/plug in"
status="$tmp/status dir"
tab=3F2504E0-4F89-11D3-9A0C-0305E82C3301
other=11111111-2222-3333-4444-555555555555
cp -R "$here" "$plug"
mkdir "$status" "$tmp/bin"
# A PATH with the basic tools but no jq, for the "jq is missing" checks.
for tool in sh cat mv rm env; do ln -s "$(command -v $tool)" "$tmp/bin/$tool"; done

passed=0
failed=0
ok() { passed=$((passed + 1)); echo "ok    $1"; }
bad() { failed=$((failed + 1)); echo "FAIL  $1"; [ -z "$2" ] || echo "      $2"; }

# Where a command runs: in a Termspace tab, in a tab on a machine that has no status folder
# (ssh), in a tab without jq, or in some other terminal. `env -i` keeps this test honest when
# it is itself started from a Termspace tab. `rmt` is the far end of an ssh session a Termspace
# tab started: no tab id, no status folder, LC_TERMSPACE=1 (its ssh command sets it).
inside() { env -i PATH="$PATH" TERMSPACE_TAB_ID="$tab" TERMSPACE_STATUS_DIR="$status" "$@"; }
remote() { env -i PATH="$PATH" TERMSPACE_TAB_ID="$tab" "$@"; }
rmt() { env -i PATH="$PATH" LC_TERMSPACE=1 TMPDIR="$tmp" "$@"; }
rmt_nojq() { env -i PATH="$tmp/bin" LC_TERMSPACE=1 TMPDIR="$tmp" "$@"; }
nojq() { env -i PATH="$tmp/bin" TERMSPACE_TAB_ID="$tab" TERMSPACE_STATUS_DIR="$status" "$@"; }
outside() { env -i PATH="$PATH" "$@"; }

# feed <text>: what the next commands get on stdin. A file, not a pipe: in a pipe `expect`
# would run in a subshell and its count of failures would be lost.
feed() { printf '%s' "$1" > "$tmp/in"; }

# expect <name> <file with the wanted stdout> <command...>
# Passes when the command exits 0, writes nothing to stderr, and stdout matches exactly.
expect() {
    name=$1
    want=$2
    shift 2
    "$@" < "$tmp/in" > "$tmp/got" 2> "$tmp/err"
    rc=$?
    if [ "$rc" -eq 0 ] && [ ! -s "$tmp/err" ] && cmp -s "$want" "$tmp/got"; then
        ok "$name"
    else
        bad "$name" "exit $rc, stderr: $(cat "$tmp/err")"
        echo "      wanted:"; od -c "$want" | sed 's/^/        /'
        echo "      got:"; od -c "$tmp/got" | sed 's/^/        /'
    fi
}

# sequence <name> <file with the wanted bytes>: the terminalSequence in the last output, decoded
# from JSON, is exactly these bytes (this is what Claude Code writes to the terminal).
sequence() {
    if jq -j '.terminalSequence' "$tmp/got" 2>/dev/null | cmp -s "$2" -; then
        ok "$1"
    else
        bad "$1"
        echo "      wanted:"; od -c "$2" | sed 's/^/        /'
        echo "      got:"; jq -j '.terminalSequence' "$tmp/got" 2>&1 | od -c | sed 's/^/        /'
    fi
}

# hook <where> <event> <entry>: runs the command of that entry in hooks.json, as declared.
hook() {
    where=$1
    spec=$(jq -r --arg event "$2" --argjson entry "$3" --arg root "$plug" \
        '.hooks[$event][$entry].hooks[0] | [.command] + .args | .[] | split("${CLAUDE_PLUGIN_ROOT}") | join($root)' \
        "$plug/hooks/hooks.json") || return 98
    set --
    while IFS= read -r word; do set -- "$@" "$word"; done <<LINES
$spec
LINES
    "$where" "$@"
}

# has <name> <path> / gone <name> <path>: a file is there, or is not.
has() { [ -e "$2" ] && ok "$1" || bad "$1"; }
gone() { [ ! -e "$2" ] && ok "$1" || bad "$1"; }
# saved <name> <file>: this tab's status file holds exactly that document.
saved() { cmp -s "$2" "$status/$tab.json" && ok "$1" || bad "$1"; }
# tidy <name>: no temporary file is left in the status folder.
tidy() { [ -z "$(ls "$status" | grep '\.tmp$')" ] && ok "$1" || bad "$1" "$(ls "$status")"; }

text() { printf '%s\n' "$1" > "$tmp/$2"; }
: > "$tmp/nothing"
text '{"terminalSequence":"\u001b]9;4;3\u0007"}' busy.json
text '{"terminalSequence":"\u001b]9;4;0\u0007"}' idle.json
printf '\033]9;4;3\007' > "$tmp/busy.bin"
printf '\033]9;4;0\007' > "$tmp/idle.bin"

common='"session_id":"abc123","transcript_path":"/Users/me/.claude/projects/p/00893aaf.jsonl","cwd":"/Users/me/project"'
prompt="{$common,\"permission_mode\":\"default\",\"hook_event_name\":\"UserPromptSubmit\",\"prompt\":\"Write a function\\nwith \\\"quotes\\\"\"}"
stop="{$common,\"hook_event_name\":\"Stop\",\"stop_hook_active\":false,\"last_assistant_message\":\"Done.\",\"background_tasks\":[],\"session_crons\":[]}"
# The same, with something Claude started still running in the background.
waiting_on() { printf '%s' "{$common,\"hook_event_name\":\"Stop\",\"stop_hook_active\":false,\"last_assistant_message\":\"Started.\",\"background_tasks\":[$1],\"session_crons\":[]}"; }
subagent='{"id":"task-001","type":"subagent","status":"running","description":"review the diff","agent_type":"Explore"}'
workflow='{"id":"task-002","type":"workflow","status":"running","description":"ship","name":"ship"}'
shell='{"id":"task-003","type":"shell","status":"running","description":"tail logs","command":"tail -f /var/log/syslog"}'
failure="{$common,\"hook_event_name\":\"StopFailure\",\"error\":\"rate_limit\",\"error_details\":\"429 Too Many Requests\",\"last_assistant_message\":\"API Error: Rate limit reached\"}"
ended="{$common,\"hook_event_name\":\"SessionEnd\",\"reason\":\"other\"}"
# A second Claude Code that ran inside the same tab, such as `claude -p` started by a script.
nested='{"session_id":"nested-77","transcript_path":"/Users/me/.claude/projects/p/77.jsonl","cwd":"/Users/me/project","hook_event_name":"SessionEnd","reason":"other"}'
permission="{$common,\"hook_event_name\":\"Notification\",\"message\":\"Claude needs your permission to use Bash\",\"title\":\"Permission needed\",\"notification_type\":\"permission_prompt\"}"
waiting="{$common,\"hook_event_name\":\"Notification\",\"message\":\"Claude is waiting for your input\",\"notification_type\":\"idle_prompt\"}"

echo "# Progress: working and done"
feed "$prompt"
expect "UserPromptSubmit reports busy" "$tmp/busy.json" hook inside UserPromptSubmit 0
sequence "  ... as ESC ] 9;4;3 BEL" "$tmp/busy.bin"
expect "busy needs no jq" "$tmp/busy.json" hook nojq UserPromptSubmit 0
feed "$stop"
expect "Stop reports done" "$tmp/idle.json" hook inside Stop 0
sequence "  ... as ESC ] 9;4;0 BEL" "$tmp/idle.bin"
feed "$(waiting_on "$shell,$subagent")"
expect "Stop with a subagent still running says nothing: the tab stays busy" "$tmp/nothing" hook inside Stop 0
feed "$(waiting_on "$workflow")"
expect "Stop with a workflow still running says nothing" "$tmp/nothing" hook inside Stop 0
feed "$(waiting_on "$shell")"
expect "Stop with only a background shell command reports done" "$tmp/idle.json" hook inside Stop 0
feed "$(waiting_on "$subagent")"
expect "no jq: every Stop reports done" "$tmp/idle.json" hook nojq Stop 0
feed "$failure"
expect "StopFailure reports done" "$tmp/idle.json" hook inside StopFailure 0

echo "# Session end"
printf '{"session_id":"abc123","model":{"display_name":"Opus"}}' > "$status/$tab.json"
printf 'half' > "$status/$tab.json.123.tmp"
printf '{}' > "$status/$other.json"
feed "$nested"
expect "SessionEnd of a session that does not own the status file says nothing" "$tmp/nothing" hook inside SessionEnd 0
has "  ... and leaves the status file of the session that wrote it" "$status/$tab.json"
feed "$ended"
expect "SessionEnd reports done" "$tmp/idle.json" hook inside SessionEnd 0
gone "  ... and removes its own status file" "$status/$tab.json"
has "  ... but not a temporary file beside it: a run may still be writing it" "$status/$tab.json.123.tmp"
rm -f "$status/$tab.json.123.tmp"
has "  ... and leaves another tab's file alone" "$status/$other.json"
# A pipe or a link left under the status file's name is never read (jq would wait on the pipe
# for ever; the link could lead to another session's document) and is removed. The run gets
# five seconds (perl's alarm outlives the exec), so a hook that waits fails instead of hanging.
mkfifo "$status/$tab.json"
[ -p "$status/$tab.json" ] || bad "fixture: the pipe was not made"
expect "SessionEnd does not wait on a pipe left as the status file" "$tmp/idle.json" \
    inside perl -e 'alarm 5; exec @ARGV or die' "$plug/hooks/signal.sh" end
# Should a reader still be waiting on the pipe (a failed check), this lets it go.
perl -e 'use Fcntl; sysopen(my $f, $ARGV[0], O_WRONLY | O_NONBLOCK)' "$status/$tab.json" 2>/dev/null
gone "  ... and removes the pipe" "$status/$tab.json"
rm -f "$status/$tab.json"
printf '{"session_id":"someone-else"}' > "$tmp/elsewhere.json"
ln -s "$tmp/elsewhere.json" "$status/$tab.json"
[ -h "$status/$tab.json" ] || bad "fixture: the link was not made"
expect "SessionEnd does not read through a link left as the status file" "$tmp/idle.json" hook inside SessionEnd 0
gone "  ... and removes the link" "$status/$tab.json"
has "  ... leaving what it led to" "$tmp/elsewhere.json"
rm -f "$status/$tab.json"
expect "SessionEnd with no status file left still reports done" "$tmp/idle.json" hook inside SessionEnd 0
expect "SessionEnd without a status folder still reports done" "$tmp/idle.json" hook remote SessionEnd 0
printf '{"session_id":"someone-else"}' > "$status/$tab.json"
expect "no jq: SessionEnd reports done" "$tmp/idle.json" hook nojq SessionEnd 0
gone "  ... and removes the file whoever wrote it" "$status/$tab.json"

echo "# Claude needs you"
feed "$permission"
text '{"terminalSequence":"\u001b]777;notify;Claude Code;Claude needs your permission to use Bash\u0007"}' want
expect "a permission prompt sends a notification" "$tmp/want" hook inside Notification 1
printf '\033]777;notify;Claude Code;Claude needs your permission to use Bash\007' > "$tmp/want.bin"
sequence "  ... as ESC ] 777;notify;title;body BEL" "$tmp/want.bin"
text '{"terminalSequence":"\u001b]777;notify;Claude Code;Needs your attention\u0007"}' want
expect "no jq: a fixed message" "$tmp/want" hook nojq Notification 1

feed "$waiting"
text '{"terminalSequence":"\u001b]9;4;0\u0007\u001b]777;notify;Claude Code;Claude is waiting for your input\u0007"}' want
expect "an idle prompt reports done, then notifies" "$tmp/want" hook inside Notification 0
printf '\033]9;4;0\007\033]777;notify;Claude Code;Claude is waiting for your input\007' > "$tmp/want.bin"
sequence "  ... as two sequences" "$tmp/want.bin"
text '{"terminalSequence":"\u001b]9;4;0\u0007\u001b]777;notify;Claude Code;Needs your attention\u0007"}' want
expect "no jq, idle prompt: still reports done" "$tmp/want" hook nojq Notification 0

# Quotes, a backslash, a line break and a smuggled escape sequence in the message. The six
# control characters (LF, BEL, ESC, BEL, U+009C, DEL) each become one space.
feed "{$common,\"hook_event_name\":\"Notification\",\"notification_type\":\"permission_prompt\",\"message\":\"Deploy \\\"prod\\\"?\\nline2\\u0007\\u001b]0;x\\u0007; ok\\u009c\\u007fҮргэлжлүүлэх үү\\\\\"}"
text '{"terminalSequence":"\u001b]777;notify;Claude Code;Deploy \"prod\"? line2  ]0;x ; ok  Үргэлжлүүлэх үү\\\u0007"}' want
expect "control characters in a message become spaces; quotes and backslashes survive" "$tmp/want" hook inside Notification 1
{ printf '\033]777;notify;Claude Code;'; printf '%s' 'Deploy "prod"? line2  ]0;x ; ok  Үргэлжлүүлэх үү\'; printf '\007'; } > "$tmp/want.bin"
sequence "  ... leaving one ESC and one BEL" "$tmp/want.bin"

feed "{\"message\":\"$(printf '%0300d' 0 | tr 0 x)\",\"notification_type\":\"permission_prompt\"}"
text "{\"terminalSequence\":\"\\u001b]777;notify;Claude Code;$(printf '%0180d' 0 | tr 0 x)\\u0007\"}" want
expect "a long message is cut to 180 characters" "$tmp/want" hook inside Notification 1

text '{"terminalSequence":"\u001b]777;notify;Claude Code;Needs your attention\u0007"}' want
feed '{"notification_type":"agent_needs_input"}'
expect "no message: a fixed one" "$tmp/want" hook inside Notification 1
feed 'not json'
expect "unreadable input: a fixed message" "$tmp/want" hook inside Notification 1

echo "# Outside Termspace: silence"
printf '{}' > "$status/$tab.json"
feed "$prompt"
expect "UserPromptSubmit prints nothing" "$tmp/nothing" hook outside UserPromptSubmit 0
feed "$stop"
expect "Stop prints nothing" "$tmp/nothing" hook outside Stop 0
feed "$failure"
expect "StopFailure prints nothing" "$tmp/nothing" hook outside StopFailure 0
feed "$ended"
expect "SessionEnd prints nothing" "$tmp/nothing" hook outside SessionEnd 0
feed "$permission"
expect "Notification prints nothing" "$tmp/nothing" hook outside Notification 1
has "  ... and no file is touched" "$status/$tab.json"

echo "# Status line"
# A document shaped like the one in Claude Code's documentation, line breaks included, to show
# it is saved as it came.
cat > "$tmp/doc.json" <<'DOC'
{
  "cwd": "/Users/me/project",
  "session_id": "abc123",
  "session_name": "my-session",
  "transcript_path": "/path/to/transcript.jsonl",
  "model": { "id": "claude-opus-5-5", "display_name": "Opus" },
  "workspace": { "current_dir": "/Users/me/project", "project_dir": "/Users/me/project", "added_dirs": [] },
  "version": "2.1.90",
  "cost": { "total_cost_usd": 0.01234, "total_duration_ms": 45000 },
  "context_window": { "context_window_size": 200000, "used_percentage": 8, "remaining_percentage": 92 },
  "exceeds_200k_tokens": false
}
DOC
line="sh '$plug/statusline.sh'" # the command as settings.json holds it
cp "$tmp/doc.json" "$tmp/in"
text 'Opus · 8% context · $0.01' want
expect "prints model, context and cost" "$tmp/want" inside sh -c "$line"
saved "  ... and saves the document unchanged for Termspace" "$tmp/doc.json"
tidy "  ... leaving no temporary file"
text 'Claude Code' want
expect "no jq: just a name" "$tmp/want" nojq sh -c "$line"
saved "  ... and the document is still saved" "$tmp/doc.json"

# The start of a session: no percentage yet, no cost.
feed '{"model":{"display_name":"Sonnet"},"context_window":{"used_percentage":null,"current_usage":null}}'
cp "$tmp/in" "$tmp/early.json"
text 'Sonnet' want
expect "leaves out what is null or missing" "$tmp/want" inside sh -c "$line"
saved "  ... and replaces the saved document" "$tmp/early.json"
feed 'not json'
text 'Claude Code' want
expect "unreadable input: just a name" "$tmp/want" inside sh -c "$line"

# Hostile surroundings: a tab id that is a path, a link left where the temporary file goes, and
# a model name that carries an escape sequence.
printf 'keep' > "$tmp/victim"
cp "$tmp/doc.json" "$tmp/in"
text 'Opus · 8% context · $0.01' want
# The temporary name carries the run's process id. `exec` keeps the id, so the link is in place
# under exactly that name when the script starts (and the check fails if it could not be made).
expect "a link left as the temporary file is not written through" "$tmp/want" \
    inside sh -c "ln -s '$tmp/victim' '$status/$tab.json.'\$\$.tmp && exec $line"
saved "  ... the document is saved" "$tmp/doc.json"
printf 'keep' | cmp -s - "$tmp/victim" && ok "  ... and the link's target is untouched" || bad "  ... and the link's target is untouched"
tidy "  ... and the link is gone: the run's temporary name is its own"
# A link to a folder under the final name: replaced by the document, not followed.
mkdir "$tmp/elsewhere"
rm -f "$status/$tab.json"
ln -s "$tmp/elsewhere" "$status/$tab.json"
[ -h "$status/$tab.json" ] || bad "fixture: the link to a folder was not made"
expect "a link to a folder left as the status file is not followed" "$tmp/want" inside sh -c "$line"
saved "  ... the document is saved in its place" "$tmp/doc.json"
[ -z "$(ls "$tmp/elsewhere")" ] && ok "  ... and nothing is written where the link led" || bad "  ... and nothing is written where the link led" "$(ls "$tmp/elsewhere")"
# Two sessions in one tab (tmux panes) writing at once. The first run is held half-way through
# its document while a second one runs from start to end; then the first finishes. Each must
# publish its own document, so the first one's is what is left.
mkfifo "$tmp/slow"
inside sh -c "$line" < "$tmp/slow" > "$tmp/slow.out" 2> "$tmp/slow.err" &
slow=$!
exec 3> "$tmp/slow"
printf '{"model":' >&3
n=0
until ls "$status" | grep -q '\.tmp$' || [ "$n" -ge 100 ]; do n=$((n + 1)); sleep 0.05; done
ls "$status" | grep -q '\.tmp$' || bad "fixture: the first run never started writing"
feed '{"model":{"display_name":"Second"}}'
text 'Second' wantB
expect "a second run in the same tab publishes while the first is still writing" "$tmp/wantB" inside sh -c "$line"
saved "  ... its own document" "$tmp/in"
printf '{"display_name":"First"}}' >&3
exec 3>&-
wait "$slow"
text 'First' wantA
printf '{"model":{"display_name":"First"}}' > "$tmp/first.json"
cmp -s "$tmp/wantA" "$tmp/slow.out" && [ ! -s "$tmp/slow.err" ] && ok "  ... and the first run still finishes with its own" || bad "  ... and the first run still finishes with its own" "$(cat "$tmp/slow.out" "$tmp/slow.err")"
saved "  ... which is the document left, whole" "$tmp/first.json"
tidy "  ... and neither leaves a temporary file"
cp "$tmp/doc.json" "$tmp/in"
expect "a tab id that is a path saves nothing" "$tmp/want" \
    env -i PATH="$PATH" TERMSPACE_TAB_ID="../escape" TERMSPACE_STATUS_DIR="$status" sh -c "$line"
gone "  ... nothing was written outside the folder" "$tmp/escape.json"
printf 'mine' > "$tmp/escape.json"
feed '{"session_id":"x"}'
expect "a tab id that is a path: SessionEnd still reports done" "$tmp/idle.json" \
    env -i PATH="$PATH" TERMSPACE_TAB_ID="../escape" TERMSPACE_STATUS_DIR="$status" "$plug/hooks/signal.sh" end
has "  ... and removes nothing outside the folder" "$tmp/escape.json"
rm -f "$tmp/escape.json"
feed '{"model":{"display_name":"Opus\u001b]52;c;x\u0007"}}'
text 'Opus]52;c;x' want
expect "control characters in a name are not printed" "$tmp/want" inside sh -c "$line"

mv "$status/$tab.json" "$tmp/put-aside.json"
cp "$tmp/doc.json" "$tmp/in"
text 'Opus · 8% context · $0.01' want
expect "no status folder (ssh): prints, saves nothing" "$tmp/want" remote sh -c "$line"
expect "a status folder that is gone: prints, saves nothing" "$tmp/want" \
    env -i PATH="$PATH" TERMSPACE_TAB_ID="$tab" TERMSPACE_STATUS_DIR="$tmp/gone" sh -c "$line"
gone "  ... nothing was written" "$status/$tab.json"
gone "  ... and the folder was not made" "$tmp/gone"

# An earlier status line, kept through TERMSPACE_STATUSLINE_CMD (settings.json's "env" sets it).
# This one has quotes of both kinds in it, like the inline example in Claude Code's documentation.
earlier="jq -r '\"[\\(.model.display_name)] \\(.context_window.used_percentage // 0)% context\"'"
text '[Opus] 8% context' want
expect "TERMSPACE_STATUSLINE_CMD: the earlier command gets the same document" "$tmp/want" \
    inside env TERMSPACE_STATUSLINE_CMD="$earlier" sh -c "$line"
saved "  ... and the document is saved too" "$tmp/doc.json"
expect "  ... byte for byte" "$tmp/doc.json" inside env TERMSPACE_STATUSLINE_CMD=cat sh -c "$line"
mv "$status/$tab.json" "$tmp/put-aside.json"
expect "outside Termspace the earlier command still runs" "$tmp/want" \
    outside env TERMSPACE_STATUSLINE_CMD="$earlier" sh -c "$line"
expect "outside Termspace with no earlier command: nothing" "$tmp/nothing" outside sh -c "$line"
gone "  ... and nothing is saved" "$status/$tab.json"

echo "# On a remote machine: the status is kept per session and forwarded as a title frame"
rdir="$tmp/termspace-$(id -u)"
cat > "$tmp/rdoc.json" <<'DOC'
{"session_id": "abc123", "session_name": "fix-login", "cwd": "/home/me/app",
 "model": {"display_name": "Opus 4.5"}, "workspace": {"current_dir": "/home/me/app"},
 "cost": {"total_cost_usd": 1.25, "total_duration_ms": 60000},
 "context_window": {"context_window_size": 200000, "used_percentage": 42},
 "rate_limits": {"five_hour": {"used_percentage": 30, "resets_at": 1900000000}, "seven_day": {"used_percentage": 98}}}
DOC
cp "$tmp/rdoc.json" "$tmp/in"
text 'Opus 4.5 · 42% context · $1.25' want
expect "the status line prints its line" "$tmp/want" rmt sh -c "$line"
cmp -s "$tmp/rdoc.json" "$rdir/abc123.json" && ok "  ... and keeps the document, byte for byte, under its session id" || bad "  ... and keeps the document, byte for byte, under its session id" "$(ls -A "$rdir" 2>&1)"
[ "$(ls -A "$rdir")" = "abc123.json" ] && ls -ld "$rdir" | grep -q '^drwx------' && ok "  ... in a folder only this user can open, with nothing else in it" \
    || bad "  ... in a folder only this user can open, with nothing else in it" "$(ls -ldA "$rdir" "$rdir"/* "$rdir"/.* 2>&1)"
feed '{"session_id":"../x","model":{"display_name":"Opus"}}'
text 'Opus' want
expect "a session id that is a path: prints, keeps nothing" "$tmp/want" rmt sh -c "$line"
feed '{"model":{"display_name":"Opus"}}'
expect "no session id: prints, keeps nothing" "$tmp/want" rmt sh -c "$line"
[ "$(ls -A "$rdir")" = "abc123.json" ] && [ ! -e "$tmp/x.json" ] && ok "  ... nothing was kept, in the folder or outside it" || bad "  ... nothing was kept, in the folder or outside it" "$(ls -A "$rdir" "$tmp")"
mkdir "$tmp/linked" "$tmp/linked-to"
ln -s "$tmp/linked-to" "$tmp/linked/termspace-$(id -u)"
cp "$tmp/rdoc.json" "$tmp/in"
text 'Opus 4.5 · 42% context · $1.25' want
expect "a link left where the folder goes: prints, keeps nothing" "$tmp/want" env -i PATH="$PATH" LC_TERMSPACE=1 TMPDIR="$tmp/linked" sh -c "$line"
[ -z "$(ls -A "$tmp/linked-to")" ] && ok "  ... and nothing is written where the link led" || bad "  ... and nothing is written where the link led" "$(ls -A "$tmp/linked-to")"

# The hooks put the frame before the marks they send today.
q='m=Opus%204.5&c=42&cw=200000&usd=1.25&t=60000&h=30,1900000000&w=98,&n=fix-login&d=%2Fhome%2Fme%2Fapp'
feed "$prompt"
text '{"terminalSequence":"\u001b]2;termspace;1;'"$q"'\u0007\u001b]9;4;3\u0007"}' want
expect "UserPromptSubmit sends the status frame, then busy" "$tmp/want" hook rmt UserPromptSubmit 0
{ printf '\033]2;termspace;1;%s\007' "$q"; printf '\033]9;4;3\007'; } > "$tmp/want.bin"
sequence "  ... as ESC ] 2;termspace;1;<the status> BEL ESC ] 9;4;3 BEL" "$tmp/want.bin"
feed "$(waiting_on "$subagent")"
text '{"terminalSequence":"\u001b]2;termspace;1;'"$q"'\u0007"}' want
expect "Stop with a subagent still running: the frame alone, the tab stays busy" "$tmp/want" hook rmt Stop 0
feed "$waiting"
text '{"terminalSequence":"\u001b]2;termspace;1;'"$q"'\u0007\u001b]9;4;0\u0007\u001b]777;notify;Claude Code;Claude is waiting for your input\u0007"}' want
expect "an idle prompt: the frame, done, then the notification" "$tmp/want" hook rmt Notification 0
feed '{"session_id":"fresh-1","hook_event_name":"UserPromptSubmit","prompt":"hi"}'
text '{"terminalSequence":"\u001b]2;termspace;1;\u0007\u001b]9;4;3\u0007"}' want
expect "a session with no status yet: an empty frame (Claude Code is there, nothing reported)" "$tmp/want" hook rmt UserPromptSubmit 0
feed "$prompt"
expect "no jq: busy only, no frame" "$tmp/busy.json" hook rmt_nojq UserPromptSubmit 0
# frame: the title in the last output, up to its BEL; size: its bytes, ESC ] 2; included.
frame() { jq -j '.terminalSequence' "$tmp/got" | tr '\007' '\n' | head -n 1; }
size() { frame | tr -d '\n' | wc -c | tr -d ' '; }
# Every part at its longest: 212 bytes with the folder, so the folder goes.
long=$(printf '%040d' 0 | tr 0 M)
printf '{"session_id":"long-1","model":{"display_name":"%s"},"session_name":"%s","cwd":"/%s","cost":{"total_cost_usd":1.25,"total_duration_ms":60000},"context_window":{"context_window_size":200000,"used_percentage":42},"rate_limits":{"five_hour":{"used_percentage":30,"resets_at":1900000000},"seven_day":{"used_percentage":98,"resets_at":1900500000}}}' \
    "$long$long" "$long$long" "$long$long" > "$rdir/long-1.json"
feed '{"session_id":"long-1"}'
hook rmt UserPromptSubmit 0 < "$tmp/in" > "$tmp/got"
case "$(frame)" in *"&n=$long"*"d="*) bad "a frame too long loses the folder first" "$(frame)" ;; *"m=$long&"*"&n=$long") [ "$(size)" -le 211 ] && ok "a frame too long loses the folder first" || bad "a frame too long loses the folder first" "$(size) bytes" ;; *) bad "a frame too long loses the folder first" "$(frame)" ;; esac
# A model of 40 characters that are 3 bytes each: 360 bytes encoded, so the name and model go too.
wide=$(jq -rn '[range(40)] | map("一") | join("")')
printf '{"session_id":"wide-1","model":{"display_name":"%s"},"session_name":"%s","cwd":"/%s","context_window":{"used_percentage":42}}' "$wide" "$long" "$long" > "$rdir/wide-1.json"
feed '{"session_id":"wide-1"}'
hook rmt UserPromptSubmit 0 < "$tmp/in" > "$tmp/got"
[ "$(frame)" = "$(printf '\033]2;termspace;1;c=42')" ] && ok "a model that is too wide when encoded is left out, with the name and folder, never cut mid-character" || bad "a model that is too wide when encoded is left out, with the name and folder, never cut mid-character" "$(frame) ($(size) bytes)"
# A reset time that is not a number (a string with quotes, separators and escapes; an object) is
# left out, the window kept: put into the JSON as it is, it would break the hook's output or
# start a sequence of its own.
cat > "$rdir/bad-1.json" <<'DOC'
{"session_id": "bad-1", "rate_limits": {"five_hour": {"used_percentage": 30, "resets_at": "x\"&,\u0007\u001b]2;other\\"},
 "seven_day": {"used_percentage": 98, "resets_at": {"at": 1}}}}
DOC
feed '{"session_id":"bad-1"}'
text '{"terminalSequence":"\u001b]2;termspace;1;h=30,&w=98,\u0007\u001b]9;4;3\u0007"}' want
expect "a reset time that is not a number is left out, the window kept" "$tmp/want" hook rmt UserPromptSubmit 0
# The folder and the file are read only when they are what statusline.sh makes: a link to a
# document, a session id of more than 64 characters or a folder that is a link give an empty frame.
empty='{"terminalSequence":"\u001b]2;termspace;1;\u0007\u001b]9;4;3\u0007"}'
text "$empty" want
ln -s "$rdir/abc123.json" "$rdir/link-1.json"
feed '{"session_id":"link-1"}'
expect "a session document that is a link is not read" "$tmp/want" hook rmt UserPromptSubmit 0
sid65=$(printf '%065d' 0 | tr 0 a)
feed '{"session_id":"'"$sid65"'","model":{"display_name":"Opus"}}'
text 'Opus' want
expect "a session id of 65 characters: the status line prints, keeps nothing" "$tmp/want" rmt sh -c "$line"
gone "  ... no file is named after it" "$rdir/$sid65.json"
cp "$tmp/rdoc.json" "$rdir/$sid65.json"
text "$empty" want
expect "  ... and a document under such a name is not read" "$tmp/want" hook rmt UserPromptSubmit 0
cp "$tmp/rdoc.json" "$tmp/linked-to/abc123.json"
feed "$prompt"
rmt_linked() { env -i PATH="$PATH" LC_TERMSPACE=1 TMPDIR="$tmp/linked" "$@"; }
expect "a folder that is a link is not read" "$tmp/want" hook rmt_linked UserPromptSubmit 0
# Numbers alone can be too long (a document that is not Claude Code's): then nothing is said.
n=1.2345678901234567e-300
printf '{"model":{"display_name":"M"},"context_window":{"used_percentage":%s,"context_window_size":%s},"cost":{"total_cost_usd":%s,"total_duration_ms":%s},"rate_limits":{"five_hour":{"used_percentage":%s,"resets_at":%s},"seven_day":{"used_percentage":%s,"resets_at":%s}}}' \
    $n $n $n $n $n $n $n $n > "$rdir/num-1.json"
feed '{"session_id":"num-1"}'
expect "a frame still too long without folder, name and model says nothing" "$tmp/want" hook rmt UserPromptSubmit 0
# A host opted out sends LC_TERMSPACE=0 (README): the plugin there does nothing.
feed "$prompt"
optout() { env -i PATH="$PATH" LC_TERMSPACE=0 TMPDIR="$tmp" "$@"; }
expect "LC_TERMSPACE=0: the hooks send nothing" "$tmp/nothing" hook optout UserPromptSubmit 0
# A tool call's heartbeat during a long turn: a frame, then nothing within the minute; a time
# kept from over a minute ago, or one that is not a number, sends again; locally, nothing.
feed '{"session_id":"beat-1"}'
text '{"terminalSequence":"\u001b]2;termspace;1;\u0007"}' want
expect "a tool call sends a frame (the heartbeat of a long turn)" "$tmp/want" hook rmt PostToolUse 0
expect "  ... and nothing again within the minute" "$tmp/nothing" hook rmt PostToolUse 0
echo 1 > "$rdir/beat-1.beat"
expect "  ... but again once the last was over a minute ago" "$tmp/want" hook rmt PostToolUse 0
printf 'x' > "$rdir/beat-1.beat"
expect "  ... or when the time kept is not a number" "$tmp/want" hook rmt PostToolUse 0
expect "in a Termspace tab on this machine a tool call sends nothing" "$tmp/nothing" hook inside PostToolUse 0
printf 'keep' > "$tmp/beat-target"
ln -s "$tmp/beat-target" "$rdir/beat-2.beat"
mkfifo "$rdir/beat-3.beat"
feed '{"session_id":"beat-2"}'
expect "a link left where the time is kept: the frame goes" "$tmp/want" hook rmt PostToolUse 0
[ "$(cat "$tmp/beat-target")" = keep ] && [ ! -h "$rdir/beat-2.beat" ] && ok "  ... the link is replaced and what it led to is left alone" \
    || bad "  ... the link is replaced and what it led to is left alone" "$(cat "$tmp/beat-target")"
feed '{"session_id":"beat-3"}'
expect "a pipe left there: the frame goes, nothing waits on it" "$tmp/want" hook rmt PostToolUse 0
feed '{"session_id":"beat-1"}'
text '{"terminalSequence":"\u001b]2;termspace;1;end\u0007\u001b]9;4;0\u0007"}' want
expect "SessionEnd of the first session ends its frame" "$tmp/want" hook rmt SessionEnd 0
gone "  ... and removes the time it kept" "$rdir/beat-1.beat"
printf '{}' > "$rdir/other-1.json"
feed "$ended"
text '{"terminalSequence":"\u001b]2;termspace;1;end\u0007\u001b]9;4;0\u0007"}' want
expect "SessionEnd ends the frame and reports done" "$tmp/want" hook rmt SessionEnd 0
gone "  ... and removes its own document" "$rdir/abc123.json"
has "  ... but not another session's" "$rdir/other-1.json"

echo "# Files"
jq -e '.name == "termspace"' "$plug/.claude-plugin/plugin.json" >/dev/null 2>&1 \
    && jq -e '.name == "termspace" and .plugins[0].name == "termspace" and .plugins[0].source == "./"' "$plug/.claude-plugin/marketplace.json" >/dev/null 2>&1 \
    && ok "the plugin and its marketplace are both named termspace" || bad "the plugin and its marketplace are both named termspace"
events=$(jq -r '.hooks | keys | join(" ")' "$plug/hooks/hooks.json" 2>&1)
[ "$events" = "Notification PostToolUse SessionEnd Stop StopFailure UserPromptSubmit" ] && ok "hooks.json covers the six events" || bad "hooks.json covers the six events" "$events"
# Claude Code picks the Notification entry by these; the checks above ran each entry whatever
# they say. The other events have one entry each, for every occurrence.
matchers=$(jq -c '[.hooks[][].matcher]' "$plug/hooks/hooks.json" 2>&1)
[ "$matchers" = '[null,null,null,null,null,"idle_prompt","permission_prompt|agent_needs_input|elicitation_dialog|elicitation_url_dialog"]' ] \
    && ok "each Notification entry is tied to the notification types it is for" || bad "each Notification entry is tied to the notification types it is for" "$matchers"
# Claude Code runs the hooks from its own copy, one per plugin.json version (README "After a
# Termspace update"), so a change to the files it runs needs a raised version. When this fails:
# raise "version" in .claude-plugin/plugin.json, then put that version and the hash shown here.
released_version=1.1.0
released_hash=17f8c63e1ae7a21bbf9531c49d8c15e7e918e9b43ad32788fce2303adb0c00c5
# Hidden and backup files (.DS_Store, editor swap files, foo~) are not part of the plugin.
hash=$(cd "$here" && find hooks statusline.sh .claude-plugin/marketplace.json -type f ! -name '.*' ! -name '*~' | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256 | cut -c1-64)
version=$(jq -r .version "$here/.claude-plugin/plugin.json" 2>&1)
[ "$version" = "$released_version" ] && [ "$hash" = "$released_hash" ] \
    && ok "the files Claude Code runs are the ones released as $released_version" \
    || bad "the files Claude Code runs are the ones released as $released_version (changed: raise the version, record it here)" "version $version, hash $hash"

echo
if [ "$failed" -eq 0 ]; then
    echo "all $passed checks passed"
else
    echo "$failed of $((passed + failed)) checks FAILED"
    exit 1
fi
