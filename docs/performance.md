# Performance measurements

Numbers apply only to the conditions listed. They say nothing about cmux yet: no comparison has
been run. Do not quote them as "faster" or "lighter" than anything.

## Results so far — 2026-11-11

**Conditions**
- Mac16,13 (MacBook Air, Apple Silicon), 32 GB, macOS 27.2.1 (26B131).
- Termspace Release build; GhosttyKit v1.4.0, `ReleaseFast`, `-Dsentry=false`.
- Each pane runs `/bin/zsh -f` (no rc files), idle at a prompt.
- The app is not frontmost during a run: it is launched in the background and its window sits
  behind the others. The run forces rendering (`ignoreWindowOcclusion`), treats the app as active
  for terminal focus (`assumeAppActive`) and sets `window-vsync = false`; `perf.json` records these.
- Method: `open -n -g -W --env TERMSPACE_PERF=<dir> Termspace.app` (`Sources/App/Perf.swift`).
  - Start-up is the kernel's process start time until the first frame that shows text. It is polled
    every 20 ms, and each poll's frame read-back costs 3–4 ms (`snapshotCostMs`): read it as ±0.03 s.
  - Memory is the app's `phys_footprint` (Activity Monitor's "Memory").
  - "Shells" is the summed RSS of all descendant processes, not counting the `ps` that measures them.
  - Idle CPU is the app's CPU time over 5 s, after 2 s of settling.
  - `perf.json` gets an `error` whenever a step fails; the heavy-output step is skipped after one.

**Stable across every run today** (13 runs, four code states, screen locked and in use; the shells column is from the 11 runs after `ps` stopped being counted):

| panes | app memory | shells RSS |
|---|---|---|
| 1 | 128–131 MB | 13 MB |
| 4 | 161–167 MB | 52 MB |
| 8 | 208–215 MB | 104 MB |
| 12 | 244–252 MB | 156 MB |

Each extra pane costs about 11 MB in the app, plus about 13 MB for its shell (`login` + `zsh`).

**Not stable: these moved with the machine's state, not with the code.**

| | range seen | note |
|---|---|---|
| process start → first frame | 0.17–0.67 s | the first launch after a build is the slowest; warm launches were 0.17–0.27 s |
| idle CPU, 12 panes | 0.1–0.9 % | |
| `seq 1 2000000` in one of 12 panes, wall time | 4.1–8.7 s | |
| same, app CPU time | 4.6–18 s | |

What is known about the spread:
- With the screen locked, the heavy-output run took 8.4–8.7 s. The same commit (`73a7c31`), rebuilt
  and measured again with the Mac in use, took 4.2–4.3 s, and so did the then-current code.
- In the background, behind other windows, single runs ranged from 4.1 to 8.6 s.
- So screen and window state move this number by a factor of two. Compare runs only when those match.

These are single runs. They show the order of magnitude, not a benchmark.

## Not measured yet

- cmux on the same Mac with the same workloads (needs matched runs, with cmux's own settings recorded).
- A true cold start (purged caches), and runs with a visible window and vsync on.
- Typing latency, tab and workspace switching, pane resizing, and stability over long agent sessions.
