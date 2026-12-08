# Termspace

A native macOS terminal workspace for running several AI coding agents, shells and SSH sessions
side by side. Terminals are rendered by [Ghostty](https://ghostty.org) through its embedding
library. It is not an IDE.

Download the signed, notarized app from [Releases](https://github.com/amaraa87/termspace/releases/latest);
the website is https://amaraa87.github.io/termspace/ (its source is in `site/`).

Status: version 0.6.10, usable day to day by its author; a release is signed with a Developer ID and
notarized by Apple (`scripts/package.sh --sign "Developer ID Application"`, then `xcrun notarytool submit … --wait`
and `xcrun stapler staple` on the image). See `docs/architecture.md`
for the design and its limits.

## Build (Apple Silicon)

1. `xcodebuild -downloadComponent MetalToolchain` (once; Xcode 26+ ships without it)
2. `./scripts/build-ghostty.sh` (about 6 minutes; builds the pinned Ghostty into `Vendor/`)
3. `xcodegen generate` (`brew install xcodegen`; the `.xcodeproj` is generated, not committed)
4. `xcodebuild -project Termspace.xcodeproj -scheme Termspace -derivedDataPath build/DerivedData build`
5. `open build/DerivedData/Build/Products/Debug/Termspace.app`

The first time a shell in Termspace touches a protected folder (Desktop, Documents, Downloads),
macOS asks whether Termspace may access it. Until you answer, that shell waits.

This Debug build is its own app to macOS (`com.amaraa87.termspace.debug`, "Termspace Debug"): it
keeps its settings, saved layout and permissions apart from an installed Termspace.

## Install

`./scripts/package.sh` builds the Release app and writes `build/Termspace-<version>.dmg`. Open the
image and drag Termspace to Applications. To update, quit Termspace and replace the whole app.

- As built, the app is signed for this Mac only. It runs here, but macOS takes every rebuild for a
  new app and asks again for folder, microphone and automation access.
- `./scripts/package.sh --sign "Developer ID Application"` signs the app and the image with your
  Developer ID certificate (the keychain asks once for the key; the time stamp needs the network).
  macOS then knows the app across rebuilds. Opening it on another Mac also needs notarization,
  which the script does not do.
- Run the self-test against the app in the image before trusting a build:
  `./scripts/selftest.sh /path/to/a/copy/of/Termspace.app`. The optimised build is a different
  program from the Debug one: it once refused every ssh host while Debug accepted them.

Only one Termspace runs at a time; opening it again brings the running one forward. Programs in
a tab that ask for AppleScript, the microphone or the camera are asked about as "Termspace".

## Workspaces

A workspace is one layout of panes and tabs; the sidebar lists them. Only the one on screen
renders. The others keep their shells running.

| | |
|---|---|
| ⌘N | New workspace (in the window's default layout, or choose one; shells start in your home folder) |
| ⌥⌘N | New workspace, choosing its layout |
| ⇧⌘N | New window |
| ⌘O | Open a folder as a workspace (shells start there) |
| ⌘1 … ⌘9 | Switch workspace |
| ⌃⌘] / ⌃⌘[ | Next / previous workspace |
| ⇧⌘W | Close the workspace (asks first when something is running) |
| ⌘T | New tab |
| ⇧⌘K | New remote connection (ssh) |
| ⌘D / ⇧⌘D | Split right / split down |
| ⌘W / ⌥⌘W | Close the tab / the whole pane (asks first when something is running) |
| ⌘} / ⌘{ | Next / previous tab (⇧⌘] and ⇧⌘[ on a US keyboard) |
| ⌥⌘← → ↑ ↓ | Give the keyboard to the pane on that side |
| ⌘] / ⌘[ | Next / previous pane |
| ⌃⌘→ / ⌃⌘← | Move the tab to the next / previous pane |
| ⇧⌘↩ | Zoom the focused pane (again to bring the others back) |
| ⌘K | Clear the terminal |
| ⌘+ / ⌘- / ⌘0 | Bigger text / smaller text / actual size (⌘= works as ⌘+) |
| ⌘B | Hide or show the sidebar |
| ⌘/ | Command palette: search workspaces, terminals and every menu command |
| ⌘, | Settings |

These are the defaults; every one of them can be changed (see Shortcuts below). Rename Tab and
Move Sidebar have no key until you give them one. The macOS keys are there too and stay as they
are: ⌘Q, ⌘H, ⌥⌘H, ⌘M, ⌃⌘F, and ⌘Z ⇧⌘Z ⌘X ⌘C ⌘V ⌘A.

Drag a tab onto another pane: dropped in the middle it joins that pane's tabs, dropped near an
edge it splits the pane on that side (left, right, top or bottom). Drag the line between two
panes to resize them.

Double-click a tab to rename it (Return keeps the name, Esc drops it, an empty name goes back to
the terminal's own title). Double-click a workspace in the sidebar to rename it too (Return
keeps the name, Esc drops it; an empty name keeps the one it had); right-click it to rename it,
give it a colour, group it, move it up or down, or close it. Its Colour menu (2026-11-15) has None, Red, Green, Blue, Purple and
Pink: a coloured workspace shows a dot in that colour in place of its folder, the same colour in
every theme (a deeper shade in Light), and keeps it at the next launch. A double-click on the
sidebar's empty space, below the last workspace, opens a new workspace in that window (2026-11-15),
as the sidebar's + and ⌘N do. Drag the sidebar's edge to resize it; View → Move Sidebar puts it
on the other side. Its place and size are remembered.

Layouts for a new workspace (2026-11-16): New Workspace (⌘N, the sidebar's +, a double-click on its
empty space, the title bar's switcher) and Open Folder ask which layout to open in: One pane, Side
by side, Stacked, Main and two, or Grid of four, and, when the workspace on screen has panes
arranged another way, Like “its name”: a copy of its splits and their proportions and nothing
else (no folders, names, tabs or sessions). ← and → move the pick, Return opens it, Esc opens
nothing. Each pane opens a shell in your home folder, or in the folder you opened; nothing is typed
or run. Tick "Use as default for this window" (Space) and Open: from then on every new workspace in
that window opens in that layout without asking, Open Folder too. Workspace → New Workspace with
Layout… (⌥⌘N) asks anyway: the default's tile is picked and says Default; untick the box there and
Open to have the window ask again (that opens a workspace too). The default is per window and comes
back at the next launch.

Group workspaces in the sidebar (2026-11-15): right-click a workspace → New Group, or Group with ▸
another group or another workspace. A group has a header row with a fold arrow and its name (and
its dot, when it has a colour), and its workspaces sit indented under it. A new group's name field
opens at once; double-click its name to rename it later. Right-click the header to rename the
group, give it a colour, Collapse or Expand it, or Ungroup it (its workspaces stay where they are;
nothing closes). Right-click a workspace in a group to Remove it from the group. A group's colour
shows on its workspaces that have none of their own: their Colour menu then starts with Same as
Group. Click the arrow, or choose Collapse Group, to fold a group (2026-11-15): only its header
stays, with the workspace on screen under it when that one is in the group; folding selects nothing
and closes nothing, and a name being typed in a row that folds away is kept. When a click selects
a workspace below, the folded group's row stays a moment, so a double-click there renames the
workspace clicked. Right-click a
workspace → Move Up or Move Down (2026-11-15) to move it one place: in a group, among that group's
workspaces only; in none, among the others, past a whole group at once. Right-click a header →
Move Group Up or Move Group Down to move the whole group one place. An item that would move nothing
is grey. Drag a workspace (2026-11-15) to move it in its window's sidebar: dropped on the upper or
lower half of another workspace it goes just above or below that one, into its group (or out of any,
when that one is in none); on a group's header, just above the group (upper half) or first in it
(lower half); on the empty space, last and in no group. A bar shows where it will go. A folded
group that gets a workspace other than the one on screen, this way or by Group with, opens, so the
workspace is seen where it went. Drag a group's header (0.6.10) to move the
whole group: dropped on another group's header it goes just above that group, on a workspace in no
group just above or below it, on the empty space last; it never goes into another group, so the
rows inside one refuse it. (Before 0.6.10 no drag could be dropped at all: the app did not declare
the type a drag carries.) Another window refuses a dragged item, and it cannot be dropped into a
terminal or another app. ⌘1…⌘9, Next and Previous Workspace, the Workspace menu, the title bar's switcher and the
palette follow the sidebar's order from the top, folded workspaces counted. The order, the groups
and their folds come back at the next launch, in each window. A group ends with its last
workspace; there are no keys or menu-bar items for groups or for moving a workspace up or down,
only the right-click menus, the arrow and dragging.

Several windows (2026-11-13): ⇧⌘N (Shell → New Window) opens a window with its own workspaces,
sidebar, inspector and palette; ⌘N still opens a workspace in the window you are in. A new window
starts with a copy of the default layout of the window it came from, and its first workspace opens
in it (one pane, when there is none). Commands act
on the window in front. The Window menu lists every window (⌘` is macOS's own key for the next one). Closing a
window ends its terminals, asking first when something runs, and leaves the other windows open;
closing the last one quits, as before. Every window comes back at the next launch where it was,
the one in front in front. An older Termspace opens only the first window, and its next save drops
the others. Termspace 0.5.0 and older open a file with workspace colours and groups but forget
them at their next save, and 0.5.1 and older forget each window's default layout when they next save.

Move a workspace to its own window (2026-11-13): Workspace → Move Workspace to New Window (also in
the Window menu; no key by default, give it one in Settings → Shortcuts) takes the workspace on
screen out of the window you are in and puts it in a new window beside it. Its terminals keep
running as they are: nothing restarts, and what was on screen stays there. It is off while the
window has only that workspace. A moved workspace leaves its sidebar group and keeps its own
colour, and the new window starts with a copy of the old window's default layout. Dragging tabs or
workspaces between windows is not there yet.

Drag the inspector's edge to resize it; each of its tabs keeps its own width (and so do the
expanded Git review and an open file), and a double-click on the edge gives back the starting width.

## Settings

⌘, or the gear in the title bar (Termspace › About Termspace opens its About tab: version, build,
author and copyright). Appearance (System, Light, Dark), an app theme, a terminal theme for dark and
one for light (pick from previews of the themes Ghostty ships), font family and size, ligatures,
cursor style and blink, and selection colours. Changes apply to open terminals at once; no shell
is restarted. One exception: at a shell prompt, a tab that is already open keeps its cursor's
shape and blink until it is reopened. The settings are kept in
`~/Library/Application Support/com.amaraa87.termspace/settings.json`; if you edit that file by
hand and it no longer parses, it is moved aside as `settings.json.unreadable`, not overwritten.
The app theme is the look of the window itself (sidebar, tabs, title bar) and of the built-in
terminal theme: Frost (blue, the default) or Violet (the earlier purple), each with a dark and a
light side. A terminal theme you pick from the previews only changes what is inside the terminals.
The third choice, Match terminal theme, takes the window's colours from that terminal theme
instead. With Appearance set to System everything switches with the Mac.

## Claude Code

Termspace ships a small Claude Code plugin (`Integrations/claude-code`, in the app at
`Contents/Resources/claude-code`; its own README has the install steps). With it, a tab running
Claude Code reports that it is working, that it needs you (a mark and a toast with Claude's
message), and when it has stopped; and Claude Code's status line data (model, context use, cost)
reaches Termspace for that tab. The signals travel through the terminal itself, so they always
belong to the right tab. Each terminal is told its tab (`TERMSPACE_TAB_ID`) and a folder for the
status data (`TERMSPACE_STATUS_DIR`). Outside Termspace the plugin does nothing, except on a server
reached from a Termspace remote tab, where it forwards its figures (below).

Shell → Install Claude Code Integration… copies the plugin to
`~/Library/Application Support/com.amaraa87.termspace/claude-code` and shows the two steps that
switch it on (two `claude plugin` commands, and one entry in `~/.claude/settings.json` for the
status line), with buttons to copy each. Termspace never edits anything under `~/.claude` itself.
After a Termspace release that raises the plugin's version, run `claude plugin update
termspace@termspace` once and restart Claude Code: Claude Code runs the plugin's hooks from its own
cached copy (`Integrations/claude-code/README.md`).

### Start Claude Here and Start Codex Here

Workspace › Start Claude Here and Start Codex Here open a new tab in the workspace on screen and type
`claude` or `codex` at its first prompt, never run: Return starts it.

### Claude Tools: Claude Code's commands as sidebar buttons

Settings › Claude Tools lists what you can ask Claude Code for by name. That covers its own commands
(`/ship`, `/code-review`, `/simplify`, `/model`, `/advisor`…), your skills and commands in
`~/.claude`, and every installed plugin's skills and commands, each with a checkbox. A ticked one is
pinned: the sidebar's Claude tools, above its footer, show it as a button. A click types the command
into the focused tab at the cursor, never run, so Return sends it. Termspace types it only when
Claude Code runs in that tab and waits for you; anywhere else, or while it works, a notice says so.
Add Command pins one the list doesn't have. Claude Code lists its own commands nowhere on disk, so
Termspace's list of them comes from its documentation. Until you pick your own, `/ship`,
`/code-review`, `/simplify`, `/advisor` and `/model` are pinned.

### New Task: a git worktree per task

Workspace › New Task… makes a branch and a git worktree for it beside the repository, in
`<repo>-wt/<task>`, and opens a workspace there. It works on the focused tab's repository, or on a
folder you pick. You choose the base branch, the task's name (which names the folder and the
workspace), the branch (it follows the name until you edit it), and what to type at the first prompt:
nothing, `claude` or `codex`. Termspace types it and never runs it. The
sheet shows the exact `git worktree add` it runs, and Copy Exact Commands copies it with every safety
flag. The new folder starts from the base as last committed; nothing in the repository's own checkout
changes, uncommitted work included. Hooks stay off (a post-checkout step such as husky's does not
run), no network is used (Git LFS files arrive as pointers), and the repository's own filters run, so
files come out as they should.

A workspace in any linked worktree shows `branch · repository` in the sidebar, and its Git panel says
"Worktree of <repository>". Workspace › Remove Task… looks first, then says what would be lost:
uncommitted files, commits on no other branch, a branch `git branch -d` would keep, ignored files that
go with the folder. It runs `git worktree remove` without `--force`, then `git branch -d` if you leave
the box ticked, then closes the workspace (a window's last one is replaced by a new one first). What
it can't check, it says so, and it never calls that folder clean. git's own refusals guard your work: Termspace never runs
`--force` or `git branch -D`, and Remove is off while something runs in the workspace.

## Inspector and status bar

The column on the other side from the workspaces (Opt-Cmd-B, or the title bar's second button)
shows the focused tab in three tabs. By default it lies over the terminals: it slides in from the
window's edge, starts closed, and closes on a click in the terminals, or on Esc while you type in it
(the keyboard stays in the terminal when it opens, so Esc there still goes to the terminal). Settings › Appearance ›
Inspector › Beside puts it beside them instead, and the terminals make room for it.

Beside the title bar's buttons are the plan's usage icons for the tab in view: the 5-hour and weekly
windows and a model's own weekly limit ("Fable"), as small battery bars or rings, coloured by how
full each is or in one colour (Settings › AI Tools › Plan usage). The status bar shows the plan's
windows the same way. An icon is dimmed when its reading is an hour old or more, or when it is the
window's last reading kept while a tab without any is in view; a click opens the Session tab at its
usage. A narrow title bar drops them first.

- **Session**: the Claude Code session in that tab: its name, context use, the plan's 5-hour and
  weekly windows, its tokens (with or without subagents), its task list (or, without one, its
  recent steps with how each went), its subagents and the agents of its workflows (running, done or
  failed, model, tokens), the folder's changes, and integrations.
- **Git**: the branch (with how far it is ahead of or behind its upstream), the staged, changed and
  untracked files with their line counts, and a read-only diff of a file that you step through
  change by change (Previous and Next change), side by side when the review is wide enough.
- **Tools**: a search box, skills used and their tokens, plugins, and MCP servers, with a note on
  where each figure comes from.

The session panels need no setup: Termspace finds the `claude` running in the tab through Claude
Code's own session files (`~/.claude/sessions`) and reads its transcript, read-only. The Git panel
runs `git` (with the repository's hooks and helpers switched off) only while it is open, and only
for local tabs; otherwise git runs only when you ask New Task or Remove Task, whose checkout runs the
repository's filters (hooks stay off). The plan's windows come from Claude Code's status line (the step above), which also
brings the context percentage. Without that step they are read from Claude Code's own cache of them
(`cachedUsageUtilization` in `~/.claude.json`, at most every 30 seconds), and the panel says so and
how old the figures are. That cache is not a published format: if Claude Code changes it, the
windows are simply not shown. It belongs to the account that is signed in, so a session run on an
API key in the same folder shows the plan's windows too until the status line step is done.

The Usage card follows Claude's own Usage screen (2026-11-12): the context window is a coloured bar
with a legend (the messages, and what the session started from: memory files, skills and MCP
instructions estimated from their text, marked ≈, then the system prompt and tools), the plan's
windows are bars ("Current session", "All models", and a model's own weekly limit from Claude Code's
cache), amber from 75% and red from 90%, and a heads-up says when the pace since a window began would
run out before its reset. Codex's bar has one used part: its file does not say what fills it.

A tab running Codex CLI is shown the same way, with no setup (2026-11-12): Termspace finds the
session file the `codex` in the tab keeps open for writing and reads it, read-only (never
`auth.json`). It shows Codex's model and effort, what it is doing, context use as Codex counts it,
its plan windows (as of its newest request), its tokens and its finished commands and file changes.
Codex records no cost, subagents, skills, plugins or MCP servers, so those are not shown. The file
is Codex's internal format: if it changes, the panel shows less, never made-up numbers.

MCP servers show the tokens of the replies made for them (2026-11-12), from the transcript's own
attribution, with no setup: "· 4.1k attributed tokens".

A remote tab shows Claude Code running on the server too (2026-11-12), once the plugin is installed
there (its README, "On a remote machine"): model, context use, cost and the plan's windows, for
that tab only and labelled with the host ("Forwarded from Claude Code on atlas"). They may be
another account's, so they never count towards anything shown for this Mac. Steps, subagents,
tokens and tools stay on the server. A remote tab with no figures from the server (no plugin there,
or Claude Code not running) says "Remote telemetry unavailable", and figures with no word from the
server for 30 minutes during a turn, or 4 hours otherwise, are marked stale and leave the status bar
(the plugin sends word after each tool call, at most once a minute; a session waiting at a prompt
you have already looked at counts as in its turn, and one tool call over 30 minutes goes stale too). To check it once on your server: open a remote tab, start `claude`, send a prompt,
and look for that line in the Session tab; `sshd -T | grep -i acceptenv` there should list `LC_*`
or `LC_TERMSPACE`. If a host is set to opt out (`SetEnv LC_TERMSPACE=0`), `echo $LC_TERMSPACE` in
a remote tab to it should print 0.

Claude Code's own token counter can be shown beside the transcript's figures (2026-11-12, off by
default): Settings → AI Tools → Claude Code → Local usage telemetry. New terminals then tell Claude Code to send
its OpenTelemetry metrics (no logs, so no prompts, replies or tool details) to Termspace on
127.0.0.1, with a token made at each launch; terminals already open are unchanged, and switching it
off forgets what came in and drops or refuses what those terminals still send (Termspace keeps that port until
it quits, so no other program can take it). The Usage card adds "Telemetry since 14:02 · 38.5k"
under its other figures, split into main, subagent and auxiliary requests with their cost and the
subagent types; the transcript's numbers stay as they are. It counts only from when that `claude`
started with telemetry on, so a resumed session shows less than its transcript. Claude Code hides the
names of third-party skills, plugins, agents and MCP servers there ("third-party", "custom"); Details
lists those buckets as hidden. Other programs you start by hand in those terminals that use
OpenTelemetry send their metrics here too (Termspace drops them); their traces and logs go where they
did. If `OTEL_*` or
`CLAUDE_CODE_ENABLE_TELEMETRY` is already set in the app's environment, in the `settings.json` of
`~/.claude`, any `~/.claude-*` folder or the app's `CLAUDE_CONFIG_DIR`, or in managed settings, or one
of those files is there but cannot be read, Termspace leaves it alone and says where. It looks again
before each new terminal and every few seconds: set up there later, new terminals get nothing (those
already open keep reporting); removed, new terminals get the variables again. A project's own
settings cannot send it elsewhere (Claude Code ignores those variables there). Your shell's rc file
runs after Termspace sets the variables and Termspace cannot see it: once the switch is on, `OTEL_*`
exports there apply to Claude Code too. An export of the metrics' own `OTEL_EXPORTER_OTLP_METRICS_ENDPOINT`
wins, so Claude Code's metrics (with your account's email and the session id) and Termspace's token go
to that endpoint and the Usage card shows "nothing received"; a logs exporter there (`OTEL_LOGS_EXPORTER`
with an endpoint) gets Claude Code's event logs. Remove such exports or leave the switch off. The
general `OTEL_EXPORTER_OTLP_ENDPOINT` alone does not take the metrics (the metrics endpoint overrides
it, and the metrics headers are merged with the general ones). Details says how old the telemetry figures are,
beside the transcript's age. The port listens on loopback only; a Mac with its application firewall
on may still ask once whether Termspace may accept incoming connections.

The status bar shows the same session: its branch, model and effort (with ultracode and the
advisor), what it is doing, context use, the plan's 5-hour and weekly windows ("5h 26% · 7d 48%",
amber from 75% and red from 90%), its time, its MCP servers and the machine; a click on a part
opens the panel behind it. A workspace whose terminal waits for you gets an orange hand in the sidebar (with a
count when several do), and the Dock icon counts them. A workspace hidden in a folded group shows its
hand on the group's header instead.

## Shortcuts

Settings → Shortcuts lists every command with its key. Click a key and press the new one. Esc
cancels, Delete leaves the command without a key, the arrow beside a changed key puts the default
back.
- A shortcut needs ⌘ or ⌃. Keys that macOS conventions own (⌘Q, ⌘C, ⌘1 … ⌘9 and the others
  listed above) are refused, and the row says whose they are.
- A key that another command has moves to the new one; the row says which command lost it.
- A key the terminal itself uses is accepted with a warning, because the command then takes it
  away from the terminal: anything without ⌘ (Ctrl+R, Ctrl+Tab), and the terminal's own
  ⌘← ⌘→ (start and end of the line), ⌘⌫ (delete to the start of the line), ⌘↑ ⌘↓ (previous and
  next prompt), ⌘Home ⌘End ⌘PageUp ⌘PageDown (scrollback). ⌥← and ⌥→ move by word.
- Everything else goes to the program in the terminal untouched: Esc, Shift+Tab, Shift+Enter
  (with ssh in front it is sent as Ctrl+J, see "Shift+Enter over ssh"), Ctrl+Enter, Option+Enter
  and every Ctrl key. ⌘C with nothing selected goes to the program too.
- Option is Meta: Option+B reaches a program as Esc B, which shells, editors and coding agents
  use. If you type characters with Option (é, €, π), set "Option key" in Settings → Terminal to "Left Option is Meta"
  or "Types characters". On a Japanese keyboard Option+¥ still types a backslash (with "Left
  Option is Meta", the right Option does).
- macOS takes some keys before any app sees them, when they are switched on in System Settings →
  Keyboard → Keyboard Shortcuts: Ctrl+↑ and Ctrl+↓ (Mission Control), Ctrl+Space (input source).
  Option+↑ and Option+↓ do reach the program.

In `settings.json` only what you changed is kept: `"shortcuts": { "tab.next": "ctrl+tab",
"pane.zoom": "" }, "shortcutDefaults": 5` (`""` = no key) and `"optionAsMeta": "both" | "left" | "off"`. A key is
written as modifiers and a key name joined by `+`: `cmd`, `ctrl`, `opt`, `shift`, then a
character or `left right up down return tab space delete home end pageup pagedown plus`. Shift
with a symbol is written as the symbol itself (`cmd+}`). An entry that can't be read is ignored,
and when two commands ask for the same key the first in menu order has it. To edit the file by hand, quit Termspace first (it reads the file at launch and saves its own
copy when a setting changes), and keep `"shortcutDefaults": 5` in it. A file without that line,
or with an older number, is read against the defaults it was written for (before 2026-11-12, ⌘K
was the palette and ⌥⌘K Clear; before 3, ⇧⌘O was free; before 4, ⇧⌘N was free; before 5, ⌥⌘N was free): every key in it keeps its old meaning,
including keys you add. ⌘F, ⌘G and ⇧⌘G now belong to Find (in a file open beside the terminals);
a command given one of them before loses it and has its default key again. So before editing an older file, change
any setting once and quit; the app then writes the line.

⌘V of a file copied in Finder pastes its full path, escaped for the shell.

## Notifications

When a program in a tab you are not looking at rings the bell or sends a desktop notification
(OSC 9 or OSC 777, as Claude Code and other agents do when they need you), the tab gets a dot
(so does its pane's header). In the sidebar its workspace gets an orange hand for a notification
(with a count when several of its terminals wait), or a bell for a bell; the Dock icon counts the
terminals waiting. A notification also shows a small toast at the bottom right. Click the toast to
go to that tab. If nobody can see the window (another app is in front, or the window is minimised
or covered), macOS shows the notification too.
Looking at the tab clears its mark. A program that reports progress (OSC 9;4, as agents and build
tools do) gets a dot in the theme's second colour on its tab and a small spinner on its workspace
while it works, and the sidebar's footer counts them ("2 working"). A workspace hidden in a folded
group shows its hand, bell or spinner on the group's header instead. Nothing is ever guessed from
what a terminal prints.

Each pane's header shows its tabs, a chip with the workspace and the git branch of the folder the
tab in front is in, and at the right a maximise button (with more than one pane) and a "…" menu
with that pane's commands.

## Remote tabs (ssh)

Shell → New Remote Connection… asks for a host (`user@host`, or an alias from your
`~/.ssh/config`, which the list offers) and opens a tab that runs the system `ssh` for it. It is
a normal local shell in which the command is typed for you, so you see exactly what runs, and
when the connection ends the shell is still there.

- Passwords, keys, ports and jump hosts stay with ssh and your `~/.ssh/config`. Termspace keeps
  only the host name.
- The command sets `TERM=xterm-256color` for the connection, because most servers don't know
  Ghostty's own terminal type, and `LC_TERMSPACE=1`, which switches on the Claude Code plugin if it
  is installed on the server (macOS's ssh sends `LC_*` variables by default; add
  `SetEnv LC_TERMSPACE=0` for a host in `~/.ssh/config` to stop it, on that host's `SetEnv` line if
  it has one, since ssh uses only the first that applies). It is a constant, never an id.
- After a relaunch a remote tab comes back with its ssh command typed but not run: press Return
  to connect.
- The command is typed when the shell shows its first prompt, which Termspace learns from
  Ghostty's shell integration (it sets itself up in zsh, fish, elvish, nushell and bash; macOS's
  own `/bin/bash` is not covered). If no prompt is seen within 10 seconds, nothing is
  typed. A tab you just asked to connect then stays a plain local shell and a note tells you to
  run ssh there yourself; a restored tab keeps its host for the next launch, unless Claude Code or
  Codex runs in it when the arrangement is saved: it is then saved as a local tab with that session.

### A plain `ssh` typed in a tab (2026-11-14)

A tab's own terminal type is `xterm-ghostty`, which most servers don't know (tmux there says
"missing or unsuitable terminal"). So in a tab's zsh or bash, Termspace defines a shell
function named `ssh` (`type ssh` shows it): while `TERM` is `xterm-ghostty` it runs ssh with
`TERM=xterm-256color`, the value a remote tab uses, and changes nothing else. It applies to what
you type, your aliases included.

- Yours wins: `TERM=vt100 ssh host` is sent as typed, and a function named `ssh` of your own is
  used in place of Termspace's (to switch this off, define one:
  `function ssh { command ssh "$@"; }`). In zsh Termspace's is defined before `~/.zshrc` runs,
  so there a definition replaces it, but `autoload -Uz ssh` or a `typeset -f ssh ||` guard finds
  it already there: put `unfunction ssh 2>/dev/null` before either.
- Left alone: ssh started by a program or by a script run as one (not one you `source`), git,
  rsync, scp and sftp, and `command ssh host` or `env ssh host`; `command ssh host` is also how
  to connect with `xterm-ghostty`. `TERM=xterm-ghostty ssh host` can't be told from
  the tab's own value and is sent as `xterm-256color`.
- Not reached: fish, a zsh or bash started inside the tab, macOS's own `/bin/bash`, sh, elvish,
  nushell, and programs that start ssh themselves (mosh). Type `env TERM=xterm-256color ssh host`
  there. For zsh and bash (macOS's own included), this line in `~/.zshrc`, or for bash in
  `~/.bash_profile` (a tab's shell is a login shell; `~/.bashrc` covers a bash started inside the
  tab), brings the function along:
  `[ ! -r "${GHOSTTY_RESOURCES_DIR-}/../shell/termspace-ssh.sh" ] || . "${GHOSTTY_RESOURCES_DIR-}/../shell/termspace-ssh.sh"`
- For Ghostty's full terminal type on a server, install its entry there once, from a Termspace
  tab: `infocmp -x xterm-ghostty | ssh host -- tic -x -` (it needs `tic` on the server and writes
  `~/.terminfo` there). Termspace never runs this for you. Afterwards `command ssh host`
  connects with `xterm-ghostty`.
- Ghostty's own `ssh-env` and `ssh-terminfo` features stay off: they need a `ghostty` program
  that Termspace does not ship.

Shift+Enter over ssh (2026-11-16): while ssh is the program in front of a tab (a remote tab, or ssh
typed in a local one), Shift+Enter is sent as Ctrl+J. Ghostty's own Shift+Enter (`ESC [27;2;13~`, or
the kitty keyboard form) is often not read by a program on a server: `TERM_PROGRAM` doesn't cross ssh,
so the program there doesn't know the terminal. Ctrl+J is a new line in Claude Code and Codex, and
works like Return in a shell or an editor. Local programs get Shift+Enter as before.
- A program on the server that reads Shift+Enter through the kitty protocol, such as a Neovim
  `<S-CR>` mapping, gets Ctrl+J there.

## What is saved between launches

The arrangement, in `~/Library/Application Support/com.amaraa87.termspace/layouts.json`:
workspaces with their folders, colours, sidebar groups, panes and divider positions, tab order, the names you
gave, which tab was selected, and the folder each shell was last in, and each window's default layout for new
workspaces. Every window comes back where it was.
The sidebar and the inspector (shown or hidden, side, widths, tab) are one setting for all windows:
every window comes back with them as they were in the window where one of them was last changed.

Nothing that was running is saved, only which Claude Code or Codex session a tab had (below).
After a relaunch every tab is a new shell in its last folder (or your home folder if that folder
is gone). No command is ever run again, and no scrollback is kept.

Claude Code and Codex sessions (2026-11-13): after a crash, a restart or ⌘Q, a local tab that ran
one comes back with the command that resumes it typed at its prompt, never run (for example
`cd '/Users/you/project' && claude --resume 3f1c…`). Return resumes it; ⌃U keeps a plain shell.
Only the session id and its folders are kept: no arguments, no environment, nothing of the
conversation, and nothing is written in `~/.claude*` or `~/.codex*`. Tabs are looked at about
every 10 seconds and again at quit, so a session started just before a crash may be missed;
remote tabs, ended sessions and a Codex that can't be told apart beyond doubt get no offer (one
exception: the plugin's Codex beside a Claude Code installed with npm, whose config folder Termspace
doesn't know, can be offered).

After a crash, Force Quit or power cut (2026-11-13): the file is written whole each time, so it
is the last one saved or the one before, never half of each. It is written a second after any
change, a divider drag or a move to another pane included. The next launch says that Termspace
quit unexpectedly and when the arrangement it brought back was saved (and how many tabs, when
not all of them could open). If a save fails (a full
disk), a note says so once (and again if saving fails again after a save that worked; a
macOS notification too when the window is out of sight), the last file is kept, and the next
change tries again. When the save at quit fails, the next launch says so.

When macOS's own quit says it is for a restart, shut down or log out, Termspace skips "Quit
Termspace?", saves and quits, even with something running. That is not yet checked on a real
restart or macOS update: if macOS sends no such reason there, the question still comes and holds
the restart, as before. ⌘Q still asks.

Termspace does not open by itself after a restart unless macOS reopens it. To have it open at
every login, add it in System Settings → General → Login Items (the + under "Open at Login"), or
Control-click its Dock icon and choose Options → Open at Login.

## Self-test

`scripts/selftest.sh` (after a Debug build)

It drives the real app with synthetic key and mouse events, then checks the report
(`report.json`: complete, 262 checks plus one that counts them, all passed), that nothing hung, that
no shell outlived the app, that no test ran a bare `claude` or `codex` (stubs come first on its
PATH; a bare `ssh` there reaches a stand-in the same way), and that the app quit by itself after
the last tab's `exit`.
It then launches the app a second time with the arrangement the first launch saved, and checks
that it came back, settings and a changed shortcut included (25 more checks, in `restore/report.json`).
Keys that belong to the program in the terminal are checked byte for byte: a small reader in the
shell writes down what arrives for Esc, Shift+Tab, Shift+Enter, the Ctrl keys, Option as Meta and
the kitty keyboard mode.
It needs no Accessibility or Screen Recording permission. Your login shell must be zsh (the macOS
default); the run stops with a clear failure otherwise.
- By default it runs behind your other windows and does not take focus (a check at the end
  confirms that). It uses your login zsh with Ghostty's shell integration, but with an empty
  `ZDOTDIR`, so your zsh rc files don't run.
- In that mode the Edit shortcuts (Cmd+V/A/C) and the close confirmation are sent as actions, not
  keys, and the layout chooser's Open and Cancel are clicked; the report's `info` says so.
  `scripts/selftest.sh --front` brings the app to the front and uses real keys for those too
  (Return and Esc in the chooser). Don't type while that runs.
- It replaces your clipboard for a moment and restores every item on it.
- Not covered: mouse drag-and-drop of tabs and of sidebar workspaces (what a workspace's drop does
  is checked through the command it runs), IME input, your own rc files, the Open Folder panel,
  opening the sidebar's right-click menus with the mouse (their items, and what each colour,
  group and move item does, are checked), the ssh function in a bash that Ghostty sets up (none is on
  the test Mac) and with a real server, the layout chooser's look, a mouse click on one of its tiles,
  what VoiceOver says in it and Space with Keyboard navigation on, and the look on a visible display.
- Shortcuts not covered: keys from a real keyboard (every key in the run is a made-up event, so
  a layout other than US, and ⌘= standing in for ⌘+, are not tried); what ⌘H, ⌥⌘H, ⌘M and ⌃⌘F
  do (only that their menu items are there); ⌘C with nothing selected, and ⌘Z ⇧⌘Z ⌘X, going on
  to the program (that needs the window to have the keyboard); ⌘↑ and ⌘↓ between prompts;
  clicking a row in Settings → Shortcuts (recording is started directly, then driven by keys);
  the keys macOS takes for itself.

`open -n -g -W --env TERMSPACE_PERF=<dir> Termspace.app` records the numbers in `docs/performance.md`.

## Licences

Termspace's own code is MIT-licensed: see `LICENSE`. The parts it builds on keep their own licences.

Ghostty is MIT-licensed; adapted files say so in their header. Its zsh and bash shell-integration
scripts are GPLv3 (they started as Kitty's); in the app two of them, `zsh/ghostty-integration` and
`bash/ghostty.bash`, carry one added line each, marked as added. Third-party notices: see
`docs/architecture.md` §7; the licence texts are in `ThirdParty/licenses/`, and the app carries
them too (Settings › About › Licences).
