# Termspace plugin for Claude Code

Makes Claude Code tell Termspace what it is doing, so each tab can show it.

- **Working / done.** When you send a prompt the tab is marked busy; when Claude stops (finished,
  or stopped by an error) the mark goes away. It stays while subagents or workflows that Claude
  started are still running (Claude Code sends no "waiting for you" notice during that time
  either).
- **Needs you.** When Claude waits for a permission, an answer or your next prompt, the tab gets
  an attention mark and Termspace shows a notification with Claude's message.
- **Status bar.** Model, context use and cost, read from the same data Claude Code gives its
  own status line.

Outside Termspace the plugin does nothing: every script first looks for the `TERMSPACE_TAB_ID`
variable that Termspace sets in its terminals, or `LC_TERMSPACE=1`, which a Termspace remote tab
sends over ssh (see "On a remote machine"), and stops if neither is there.

Needs Claude Code 2.1.141 or later (`claude --version`).

## Install

In Termspace choose **Install Claude Code Integration…**. It copies this folder to
`~/Library/Application Support/com.amaraa87.termspace/claude-code` and shows the steps below
with the right paths filled in.

1. Register the folder with Claude Code and switch the plugin on (once, in any terminal):

   ```sh
   claude plugin marketplace add '<the folder above>'
   claude plugin install termspace@termspace
   ```

2. For the status bar, add this to `~/.claude/settings.json`, inside its outer `{ }`. A plugin is
   not allowed to set the status line, so this step is by hand. Entries in that file are
   separated by commas: put one after this entry if another follows it, or after the entry
   before it if this one comes last.

   ```json
   "statusLine": { "type": "command", "command": "sh '<the folder above>/statusline.sh'" }
   ```

   If you already have a status line, keep it: change only its `command` to the one above and
   put the command you had, exactly as it was, into `env`. Termspace's script passes Claude
   Code's data on to it and shows its output, in Termspace and everywhere else.

   ```json
   "env": { "TERMSPACE_STATUSLINE_CMD": "<the command you had>" }
   ```

3. Start Claude Code in a Termspace tab (in a running session: `/reload-plugins`).

After a Termspace update, Termspace refreshes the folder above by itself. That reaches the status
line at once. Claude Code runs the hooks from its own copy under `~/.claude/plugins/cache`, one
per version, so when a Termspace release raises this plugin's version (in
`.claude-plugin/plugin.json`), run `claude plugin update termspace@termspace` once and restart
Claude Code. Raise that version with every change to this folder.

Step 1 alone gives the tab marks and notifications; step 2 alone gives the status bar.

## On a remote machine

Installed on a server you reach from a Termspace remote tab, the plugin forwards Claude Code's
model, context use, cost and plan windows to that tab, labelled with the host. Steps, subagents,
tokens, skills, plugins and MCP servers stay in the transcript on the server and are not shown.
Nothing here touches the server: these are steps you take there yourself.

1. Copy this folder to the server, for example
   `scp -r '<the folder above>' host:~/.termspace-claude-code`.
2. On the server, once:

   ```sh
   claude plugin marketplace add ~/.termspace-claude-code
   claude plugin install termspace@termspace
   ```

3. In the server's `~/.claude/settings.json`, the status line entry from step 2 above, with the
   server's own path (`~` is not expanded inside the quotes):

   ```json
   "statusLine": { "type": "command", "command": "sh \"$HOME/.termspace-claude-code/statusline.sh\"" }
   ```
4. Install `jq` there (`sudo apt install jq` on Debian and Ubuntu). Without it the marks still
   travel, the figures do not.
5. The server must accept the `LC_TERMSPACE` variable. `sshd -T | grep -i acceptenv` on the server
   shows it; macOS's `AcceptEnv LANG LC_*` does, and Debian and Ubuntu ship the same line (not
   checked here). Otherwise add `AcceptEnv LC_TERMSPACE` to its `sshd_config`.
6. In tmux on the server: `set -g allow-passthrough on` (tmux 3.3 or later). Whether Claude Code's
   sequences then pass through tmux is not known yet.

To check it once: open a remote tab to the server, start `claude` there, send one prompt. The
inspector's Session tab then says "Forwarded from Claude Code on <host>", and the status bar shows
its model and context. With no figures from there (no plugin, or Claude Code not running) it says
"Remote telemetry unavailable".
To stop a host getting the variable, add `SetEnv LC_TERMSPACE=0` to its block in `~/.ssh/config`
(on its `SetEnv` line if it has one: ssh uses only the first that applies); `echo $LC_TERMSPACE`
in a remote tab to it then prints 0, and the plugin there does nothing (not checked on a real
server yet).

How it travels: Termspace's ssh command sets `LC_TERMSPACE=1` (macOS's ssh sends `LC_*`
variables by default; `SendEnv -LC_TERMSPACE` does not stop it, see above). On the
server, with that variable and no status folder, `statusline.sh` keeps Claude Code's document per
session in `${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/termspace-<uid>/` (a folder only you can open), and each
hook sends, before its usual mark, a window title `termspace;1;m=Opus&c=42&…` of at most 212 bytes
made from it. Termspace takes any title that starts `termspace;` as data for that tab and never
shows it; `termspace;1;end` (sent when the session ends) clears it, and so does the end of the
command that ran in the tab. During a turn, the end of a tool call (`PostToolUse`) sends the title
again, at most once a minute, so Termspace can tell a long turn from a session that ended without
saying so. A tmux session started from such a tab and attached later from another
terminal still has the variable, so the titles show there as odd window titles.

## Remove

```sh
claude plugin marketplace remove termspace
```

Then delete the `statusLine` entry from `~/.claude/settings.json` (or put your own command back)
and `TERMSPACE_STATUSLINE_CMD` from `env`. The copy in Application Support can be deleted too.

## What it writes, and where

- **To the terminal**, through Claude Code: `ESC ] 9;4;3 BEL` (busy), `ESC ] 9;4;0 BEL` (done) and
  `ESC ] 777;notify;Claude Code;<message> BEL`. These are the standard progress and notification
  sequences; they travel with the terminal's own output, so they reach the right tab.
- **One file per tab**, `$TERMSPACE_STATUS_DIR/$TERMSPACE_TAB_ID.json`: the JSON document Claude
  Code hands its status line, unchanged. It is replaced each time the status line updates and
  removed when that session ends. Termspace sets both variables and reads the file.
- **On a remote machine** (`LC_TERMSPACE=1`, no status folder): that document per session in
  `${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/termspace-<uid>/<session id>.json` and the time of its last
  heartbeat in `<session id>.beat` beside it, both removed when the session ends (each is written
  under a temporary name in that folder, `.<pid>.tmp` or `<session id>.beat.<pid>`, then renamed),
  and a window title `ESC ] 2;termspace;1;<model, context, cost, windows, name, folder> BEL` before
  each mark, or `termspace;1;end` at the end. No tokens, prompts or transcript text.
- Nothing else. No network, no log, nothing under `~/.claude` (Claude Code itself keeps its copy
  of the installed plugin in `~/.claude/plugins/cache`).

## What is in the folder

| | |
|---|---|
| `hooks/hooks.json` | Which Claude Code events run `hooks/signal.sh`, and with which word |
| `hooks/signal.sh` | Prints the escape sequence for Claude Code to send |
| `statusline.sh` | Saves the status document, then prints the status line |
| `.claude-plugin/` | The plugin's name, and the one-plugin marketplace Claude Code installs it from |
| `test.sh` | `sh test.sh` checks all of the above without Claude Code or Termspace |

The scripts are plain `sh` and use `jq` (part of macOS since 15) only to read Claude's message
and the status data. Without `jq` the marks still work; the notification says "Needs your
attention", the status line says "Claude Code", and a remote machine forwards no figures.
