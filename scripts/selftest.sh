#!/bin/sh
# Runs the in-app self-test and checks what the app can't check about itself:
# the report is complete and passed, nothing hung, and no shell outlived the app.
# Then launches a second time with the arrangement the first run saved, to check it comes back.
# Usage: scripts/selftest.sh [--front] [path/to/Termspace.app]   (default: the Debug build)
#   default   runs behind your other windows and never takes focus. Edit shortcuts (Cmd+V/A/C) and
#             the close confirmation are then sent as actions, not keys (report "info" says so).
#   --front   brings the app to the front for the run, so those go through real keys too.
#             Don't type while it runs: your keys would land in its terminals.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
FRONT=""
if [ "${1:-}" = "--front" ]; then FRONT=1; shift; fi
APP=${1:-$ROOT/build/DerivedData/Build/Products/Debug/Termspace.app}
OUT=$(mktemp -d "${TMPDIR:-/tmp}/termspace-selftest.XXXXXX")
OUT=$(cd "$OUT" && pwd -P) # one spelling of the path everywhere (no "//", no symlink): the orphan check matches on it
fail=0

# launch <report dir> [more `open` options]
launch() {
  dir=$1; shift
  mkdir -p "$dir"
  # If the app reports a hang, record where its threads are (it waits 20 s for this before it exits).
  ( while :; do
      if [ -f "$dir/hang.txt" ] && [ -f "$dir/app.pid" ]; then
        sample "$(cat "$dir/app.pid")" 3 -file "$dir/hang-sample.txt" >/dev/null 2>&1
        break
      fi
      sleep 1
    done ) &
  watcher=$!
  # -n: always a new instance (a running Termspace would swallow --env and -W).
  if [ -n "$FRONT" ]; then
    open -n -W --env TERMSPACE_SELFTEST="$dir" --env TERMSPACE_FRONT=1 "$@" "$APP"
  else
    open -n -g -W --env TERMSPACE_SELFTEST="$dir" "$@" "$APP"
  fi
  kill "$watcher" 2>/dev/null
}

# verify <report dir> <name of the launch>
verify() {
  if [ -f "$1/hang.txt" ]; then echo "$2 HANG: $(cat "$1/hang.txt") (threads: $1/hang-sample.txt)"; fail=1; fi
  python3 - "$1/report.json" "$2" <<'PY' || fail=1
import json, sys
try:
    r = json.load(open(sys.argv[1]))
except OSError:
    print(sys.argv[2], "wrote no report"); sys.exit(1)
bad = [c for c in r.get("checks", []) if not c["ok"]]
for c in bad: print("FAIL", c["name"], "|", c["detail"][:160])
print(f'{sys.argv[2]}: {len(r.get("checks", []))} checks, {len(bad)} failed, complete={r.get("complete")}')
sys.exit(0 if r.get("complete") and r.get("passed") else 1)
PY
  for pid in $(cat "$1/pids.txt" 2>/dev/null); do
    if kill -0 "$pid" 2>/dev/null; then echo "$2 ORPHAN: shell $pid still running after quit"; fail=1; fi
  done
  [ -s "$1/pids.txt" ] || { echo "$2: no shell PIDs recorded"; fail=1; }
  # The stand-in jobs that ignore hangups (one closed with its tab; then, when the first launch
  # closes its last tab, one running in a shell that ignores hangups too and has a second one as
  # its next command): closing and quitting must have ended all of it. Whether that second one
  # ever started is not asked: ending the shell before it gets there is just as good.
  if pgrep -f "$1/survivor.pl" >/dev/null 2>&1; then
    echo "$2 ORPHAN: a job outlived the app ($(pgrep -f "$1/survivor.pl" | tr '\n' ' '))"; pkill -9 -f "$1/survivor.pl"; fail=1
  fi
  # A bare `claude` or `codex` reached the stubs the app put first on the test shells' PATH
  # (`SelfTest.installAIStubs`): a test left an AI command to run. The real ones never start.
  if [ -e "$1/real-ai-ran.txt" ]; then echo "$2 REAL AI FAIL: a test ran a bare claude or codex: $(head -c 300 "$1/real-ai-ran.txt")"; fail=1; fi
  # Each launch ends with its last tab ending (closed under a running job, or `exit` typed); the
  # app must then quit by itself, and says so from that code path only ("armed" alone means it
  # crashed or was killed first).
  case "$(cat "$1/lasttab.txt" 2>/dev/null)" in
    quit-by-itself) ;;
    "") echo "$2 LAST TAB: the exit step never ran"; fail=1 ;;
    armed) echo "$2 LAST TAB: the app ended after the last exit, but not through its own quit path"; fail=1 ;;
    *) echo "$2 LAST TAB: $(cat "$1/lasttab.txt")"; fail=1 ;;
  esac
}

launch "$OUT" --env TERMSPACE_SETTINGS_FILE="$OUT/settings.json"
verify "$OUT" "first launch"
# A clean quit removes the launch marker (`LaunchMarker`, Layout.swift) as its very last step.
if [ -e "$OUT/running" ]; then echo "first launch MARKER FAIL: the launch marker was left after a clean quit"; fail=1; fi
if [ -f "$OUT/layout-fixture.json" ]; then
  # The app saves over the layout file it is given, so it gets a copy and the fixture stays as saved.
  cp "$OUT/layout-fixture.json" "$OUT/restore-layout.json"
  cp "$OUT/settings-fixture.json" "$OUT/restore-settings.json" 2>/dev/null
  # The marker the first launch had while it ran: the second launch starts as after a crash.
  mkdir -p "$OUT/restore"
  cp "$OUT/running-fixture" "$OUT/restore/running" 2>/dev/null || { echo "RESTORE MARKER FAIL: the first launch left no running-fixture"; fail=1; }
  launch "$OUT/restore" --env TERMSPACE_SELFTEST_RESTORE=1 --env TERMSPACE_LAYOUT_FILE="$OUT/restore-layout.json" \
    --env TERMSPACE_SETTINGS_FILE="$OUT/restore-settings.json"
  verify "$OUT/restore" "second launch (restore)"
  if [ -e "$OUT/restore/running" ]; then echo "second launch MARKER FAIL: the launch marker was left after a clean quit"; fail=1; fi
else
  echo "RESTORE: the first launch saved no arrangement, so the second launch did not run"; fail=1
fi
echo "artifacts: $OUT"
exit $fail
