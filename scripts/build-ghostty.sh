#!/bin/sh
# Builds GhosttyKit.xcframework + runtime resources from the pinned Ghostty revision.
# Output: Vendor/GhosttyKit.xcframework, Vendor/ghostty-resources/{ghostty,terminfo}
set -eu

GHOSTTY_REPO=https://github.com/ghostty-org/ghostty.git
GHOSTTY_REV=83fb95624b0439ee660c2679b43b38c8b63769cd   # tag v1.4.0 (2026-10-27)
ZIG_VERSION=0.17.0                                     # build.zig.zon minimum_zig_version
ZIG_SHA256=b607e9b9234790a008116ae5bdb71c6243b84b9fb42a53a9e70fde41c06c536a  # zig-aarch64-macos-0.17.0.tar.xz
# From translate_c's build.zig.zon (the aro dependency). Changes when GHOSTTY_REV changes.
AROCC_HASH=aro-0.0.0-JSD1QtuBNwCASyBtNF3pqTl_W3oAJQGEVyFAtrBSE_Pa

[ "$(uname -m)" = arm64 ] || { echo "Apple Silicon only (the pinned Zig is aarch64-macos)" >&2; exit 1; }

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DEPS="$ROOT/.deps"
SRC="$DEPS/ghostty"
ZIG="$DEPS/zig-$ZIG_VERSION/zig"
mkdir -p "$DEPS" "$ROOT/Vendor"
# Own Zig cache (always), so the unpack step below only sees this pin's packages.
export ZIG_GLOBAL_CACHE_DIR="$DEPS/zig-cache"
# A new pin starts from an empty package cache, so no earlier pin's packages get unpacked.
if [ "$(cat "$DEPS/zig-cache.rev" 2>/dev/null)" != "$GHOSTTY_REV" ]; then
  rm -rf "$ZIG_GLOBAL_CACHE_DIR/p"
  echo "$GHOSTTY_REV" > "$DEPS/zig-cache.rev"
fi

# Metal shaders are compiled at build time (src/build/MetallibStep.zig).
xcrun -sdk macosx metal -v >/dev/null 2>&1 || {
  echo "Metal toolchain missing: run  xcodebuild -downloadComponent MetalToolchain" >&2; exit 1; }

if [ ! -x "$ZIG" ]; then
  curl -sSfL "https://ziglang.org/download/$ZIG_VERSION/zig-aarch64-macos-$ZIG_VERSION.tar.xz" -o "$DEPS/zig.tar.xz"
  echo "$ZIG_SHA256  $DEPS/zig.tar.xz" | shasum -a 256 -c
  mkdir -p "$DEPS/zig-$ZIG_VERSION"
  tar -xf "$DEPS/zig.tar.xz" -C "$DEPS/zig-$ZIG_VERSION" --strip-components=1
  rm "$DEPS/zig.tar.xz"
fi

[ -d "$SRC/.git" ] || git clone --filter=blob:none --quiet "$GHOSTTY_REPO" "$SRC"
git -C "$SRC" cat-file -e "$GHOSTTY_REV^{commit}" 2>/dev/null || git -C "$SRC" fetch --quiet --tags origin
git -C "$SRC" checkout --quiet "$GHOSTTY_REV"
# Refuse to label edited sources as the pin.
[ -z "$(git -C "$SRC" status --porcelain --untracked-files=no)" ] || {
  echo "$SRC has local changes; the build would not be the pinned Ghostty. Reset or remove it." >&2; exit 1; }

# Fetch every Zig dependency one at a time (parallel fetches inside `zig build`
# hit TLS errors here). codeberg.org was returning 504, so arocc comes from its
# GitHub mirror; its Zig hash must equal AROCC_HASH, which proves it is the same tree.
while IFS= read -r url; do
  case "$url" in
    git+https://codeberg.org/ziglang/arocc#*)
      rev=${url#*#}; rm -rf "$DEPS/arocc-src"
      git clone --quiet --filter=blob:none --no-checkout https://github.com/Vexu/arocc.git "$DEPS/arocc-src"
      git -C "$DEPS/arocc-src" checkout --quiet "$rev"
      git -C "$DEPS/arocc-src" archive --format=tar.gz --prefix=arocc/ -o "$DEPS/arocc.tar.gz" HEAD
      url="$DEPS/arocc.tar.gz" ;;
  esac
  ok=0; for _ in 1 2 3 4; do hash=$("$ZIG" fetch "$url" 2>"$DEPS/fetch.log") && { ok=1; break; }; sleep 2; done
  [ $ok = 1 ] || { echo "fetch failed: $url" >&2; cat "$DEPS/fetch.log" >&2; exit 1; }
  if [ "$url" = "$DEPS/arocc.tar.gz" ] && [ "$hash" != "$AROCC_HASH" ]; then
    echo "arocc mirror hash $hash != $AROCC_HASH (update AROCC_HASH after a Ghostty bump)" >&2; exit 1
  fi
done < "$SRC/build.zig.zon.txt"

# `zig fetch` on this Mac leaves the tarball's top-level folder inside the cached
# package (its strip step fails with DirNotEmpty), so `zig build` re-hashes the
# wrong tree. Unpack each cached package into zig-pkg/<hash>/ ourselves.
# ponytail: "root holds exactly one folder" = the leftover nesting. A package whose real root is a
# single folder would be unwrapped once too often and fail loudly in zig build; none does at v1.4.0.
# Exact fix: hash each candidate with `zig fetch <dir>` (~45 s per package here, so not by default).
CACHE="$ZIG_GLOBAL_CACHE_DIR/p"
rm -rf "$SRC/zig-pkg"; mkdir "$SRC/zig-pkg"
for t in "$CACHE"/*.tar.gz; do
  h=$(basename "$t" .tar.gz); tmp="$SRC/zig-pkg/.x-$h"
  mkdir -p "$tmp"; tar -xzf "$t" -C "$tmp"
  inner="$tmp/$h"; first=$(ls -A "$inner" | head -1)
  if [ "$(ls -A "$inner" | wc -l | tr -d ' ')" = 1 ] && [ -d "$inner/$first" ]; then
    mv "$inner/$first" "$SRC/zig-pkg/$h"
  else
    mv "$inner" "$SRC/zig-pkg/$h"
  fi
  rm -rf "$tmp"
done

# -Dsentry=false: no Ghostty crash reporter inside our process. Its minidumps can hold terminal
# text and would land in Ghostty.app's own state folders.
rm -rf "$SRC/zig-out"
(cd "$SRC" && "$ZIG" build -Doptimize=ReleaseFast -Demit-macos-app=false -Dxcframework-target=native -Dsentry=false)

rm -rf "$ROOT/Vendor/GhosttyKit.xcframework" "$ROOT/Vendor/ghostty-resources"
cp -R "$SRC/macos/GhosttyKit.xcframework" "$ROOT/Vendor/"
mkdir -p "$ROOT/Vendor/ghostty-resources"
cp -R "$SRC/zig-out/share/ghostty" "$SRC/zig-out/share/terminfo" "$ROOT/Vendor/ghostty-resources/"
echo "GhosttyKit $(git -C "$SRC" describe --tags) -> Vendor/"
