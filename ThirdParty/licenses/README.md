# Third-party licences

Since 0.6.8 the app carries this whole folder (`Termspace.app/Contents/Resources/licenses`, beside
Termspace's own `LICENSE`), and Settings › About shows it (Licences › Show in Finder) with the
FreeType credit line. The list below has not been checked against everything the binary really
links: what is still open is listed under "Needs attention".

Licence texts of Ghostty (MIT, `ghostty.txt`), of every Zig package its pinned build fetches
(`scripts/build-ghostty.sh`, Ghostty v1.4.0, collected from `.deps/ghostty/zig-pkg`), and of the
code Ghostty vendors in its own tree (`pkg/`, `vendor/`). Collected on 2026-11-11.

This is a superset. Several packages are Linux-only and are not linked into the macOS build
(wayland*, gtk4_layer_shell, gobject, fontconfig, plasma_wayland_protocols). Sentry and breakpad
are off (`-Dsentry=false`).

Needs attention:
- **gettext / libintl (LGPL-2.1, `gettext-libintl.txt`)** is linked statically on Darwin
  (`src/build/SharedDeps.zig`). Termspace's source is public and its build scripts are in this
  repository, so a user can rebuild it against a changed libintl.
  `gettext.txt` (GPL-3.0) covers the gettext tools, which are not linked.
- **Ghostty's zsh and bash shell-integration scripts** are GPL-3.0 (they started as Kitty's) and
  ship as plain text in the app; the full GPL-3.0 text is `gettext.txt`.
- **FreeType**: `freetype.txt` only offers a choice; the licence we use is the FTL
  (`freetype-FTL.txt`), which requires a credit line in the product's documentation:
  "Portions of this software are copyright © <year> The FreeType Project (www.freetype.org).
  All rights reserved."
- **simdutf** (vendored, `pkg/simdutf/vendor`, Apache-2.0 OR MIT) ships no licence file in the
  Ghostty tree. `simdutf.txt` is its MIT text, from https://github.com/simdutf/simdutf (2026-12-08).
- **glad** (vendored, `vendor/glad`, (WTFPL OR CC0-1.0) AND Apache-2.0) is the OpenGL loader of
  the Linux renderer and is not used by the Metal build.
- **Symbols Nerd Font** is also vendored (`vendor/nerd-fonts`, `nerd-fonts-vendored.txt`).
  Open: its package text says MIT, while the Nerd Fonts licence puts the fonts under OFL-1.1.
  Confirm which applies to the embedded font before listing it.
- **z2d (MPL-2.0)**: link to its source.
- **iterm2_themes** (the bundled themes, MIT) ships no licence file in its package.
  `iterm2_themes.txt` is the licence of https://github.com/mbadolato/iTerm2-Color-Schemes (2026-12-08).
- **JetBrains Mono (OFL-1.1)** and **Symbols Nerd Font (MIT)** are embedded fonts.

Refresh this folder on every Ghostty pin change.
