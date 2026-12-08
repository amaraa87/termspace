# Third-party licences

**Draft, not a compliant notice set.** Termspace is distributed as a signed image (the
repository's Releases), and the app itself does not carry these texts yet. Still to do: check this
folder against what the binary really links (and against each licence), and build the
About → Acknowledgements screen from that check.

Licence texts of Ghostty (MIT, `ghostty.txt`), of every Zig package its pinned build fetches
(`scripts/build-ghostty.sh`, Ghostty v1.4.0, collected from `.deps/ghostty/zig-pkg`), and of the
code Ghostty vendors in its own tree (`pkg/`, `vendor/`). Collected on 2026-11-11.

This is a superset. Several packages are Linux-only and are not linked into the macOS build
(wayland*, gtk4_layer_shell, gobject, fontconfig, plasma_wayland_protocols). Sentry and breakpad
are off (`-Dsentry=false`).

Needs attention, and still open now that the app is distributed:
- **gettext / libintl (LGPL-2.1, `gettext-libintl.txt`)** is linked statically on Darwin
  (`src/build/SharedDeps.zig`). A closed-source release must let users relink it.
  `gettext.txt` (GPL-3.0) covers the gettext tools, which are not linked.
- **FreeType**: `freetype.txt` only offers a choice; the licence we use is the FTL
  (`freetype-FTL.txt`), which requires a credit line in the product's documentation:
  "Portions of this software are copyright © <year> The FreeType Project (www.freetype.org).
  All rights reserved."
- **simdutf** (vendored, `pkg/simdutf/vendor`, Apache-2.0 OR MIT) ships no licence file in the
  Ghostty tree; take it from https://github.com/simdutf/simdutf.
- **glad** (vendored, `vendor/glad`, (WTFPL OR CC0-1.0) AND Apache-2.0) is the OpenGL loader of
  the Linux renderer and is not used by the Metal build.
- **Symbols Nerd Font** is also vendored (`vendor/nerd-fonts`, `nerd-fonts-vendored.txt`).
  Open: its package text says MIT, while the Nerd Fonts licence puts the fonts under OFL-1.1.
  Confirm which applies to the embedded font before listing it.
- **z2d (MPL-2.0)**: link to its source.
- **iterm2_themes** (the bundled themes, MIT) ships no licence file in its package; credit
  https://github.com/mbadolato/iTerm2-Color-Schemes.
- **JetBrains Mono (OFL-1.1)** and **Symbols Nerd Font (MIT)** are embedded fonts.

Refresh this folder on every Ghostty pin change.
