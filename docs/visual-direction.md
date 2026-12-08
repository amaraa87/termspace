# Visual direction

Reference: a generated concept picture (2026-11-11), not kept in this repository. It was a
look-and-feel target, not a spec: the labels, agent states, versions and terminal output in it were
made up. No third-party branding or assets ship in the app.

What we take from it:

- **Title bar** (unified, full-size content): traffic lights, app mark, a workspace switcher
  (current workspace name + chevron), a centred search/command field ("Search workspaces,
  commands, or terminals… ⌘/") that opens the command palette (⌘K stays the terminal's clear), and on the right: sidebar toggle,
  new terminal, settings.
- **Sidebar**: "Workspaces" header with `+`. Each row: folder icon, name, a second line with the git
  branch, and small status dots on the right. The selected row has a filled, rounded highlight.
  Footer: workspace count, and "N need attention" and "N working", counted from trusted signals
  only (no signal says what an agent is, so it does not say "agents").
- **Pane group header** = its tab strip: tool icon, title, a muted chip "workspace • branch", a status
  dot, maximise, overflow `…`. The active tab is marked with the accent colour.
  Decision: every pane group has its own tab strip (VS Code model), so one bar is both tab strip and
  pane header. The concept's single top tab bar is left out, because with per-group strips it would
  show every tab twice.
- **Focused pane**: a 1–2 px accent border around the whole pane; other panes have a hairline border.
- **Notifications**: a compact toast at the bottom right (icon, bold title, one muted line, close).
- **Palette**: the concept's violet is now the optional Violet app theme; the default is Frost
  (blue, like the app icon). Both have a dark and a light side; the tables are in
  `Sources/App/AppThemes.swift`, made from the owner's `Termspace-Colors.json` token by token,
  and `ChromeColors` maps each role to a token (only "Match terminal theme" mixes surfaces).
  Monospace terminal text, SF Pro for chrome.

Status dots and "needs your input" toasts appear only when a trustworthy signal exists (desktop
notification / bell from the terminal stream, or an explicit agent hook). Unknown states show as
unknown, never guessed from terminal text.
