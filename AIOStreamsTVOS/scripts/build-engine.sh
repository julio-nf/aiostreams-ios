#!/usr/bin/env bash
# Builds AIOStreams' torrent and usenet engine (Engine/, its host crate behind C functions) for tvOS
# and packs it as Packages/AIOEngine/AIOEngineFFI.xcframework, which the app links. tvOS is a tier 2
# Rust target with a prebuilt standard library, so it builds with the stable Rust pinned in
# Engine/rust-toolchain.toml. Needs rustup and Xcode.
#
#   bash scripts/build-engine.sh                                     # the Apple TV and the simulator
#   ENGINE_TARGETS=aarch64-apple-tvos bash scripts/build-engine.sh   # the Apple TV only, as CI builds
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
crate="$here/Engine"
out="$here/Packages/AIOEngine/AIOEngineFFI.xcframework"
read -r -a targets <<< "${ENGINE_TARGETS:-aarch64-apple-tvos aarch64-apple-tvos-sim}"

if ! command -v rustup >/dev/null 2>&1; then
  echo "The engine needs rustup (https://rustup.rs)" >&2
  exit 1
fi

# The engine at its release with Engine/patches applied (Cargo.toml takes host from here). The commit
# is checked, so a tag moved upstream fails the build. A checkout already at this commit with these
# patches is kept: Cargo rebuilds a path crate whose files are newer, so a fresh one each build would
# rebuild the whole engine.
engine_tag=v1.2.11
engine_commit=89948f22de1d96ea24fbb9b42e07d1c138841e84
vendor="$crate/vendor/engine"
stamp="$engine_commit $(cat "$crate"/patches/*.patch 2>/dev/null | git hash-object --stdin)"
if [ "$(cat "$vendor/.aio-checkout" 2>/dev/null)" != "$stamp" ]; then
  rm -rf "$vendor"
  git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$engine_tag" \
    https://github.com/AIOStreams/engine.git "$vendor"
  got="$(git -C "$vendor" rev-parse HEAD)"
  if [ "$got" != "$engine_commit" ]; then
    echo "The engine's $engine_tag is $got, not $engine_commit" >&2
    exit 1
  fi
  for patch in "$crate"/patches/*.patch; do
    [ -e "$patch" ] || continue
    git -C "$vendor" apply --whitespace=nowarn "$patch"
    echo "Applied $(basename "$patch")"
  done
  echo "$stamp" > "$vendor/.aio-checkout"
else
  echo "The engine's checkout is already $engine_tag with these patches"
fi

cd "$crate"
# Newer rustup no longer installs a pinned toolchain on first use, and a toolchain installed before
# gets the targets' standard library added here.
channel="$(sed -n 's/^channel *= *"\(.*\)"/\1/p' rust-toolchain.toml)"
rustup toolchain install "$channel" --profile minimal
rustup target add --toolchain "$channel" "${targets[@]}"
cargo --version

# The app's own floor, for rustc and for the C that ring and others compile (cc reads it too).
export TVOS_DEPLOYMENT_TARGET=18.0

# Cargo ignores a git dependency's own lockfile, so without ours every crate under the engine floats
# to its newest release on each build. Committed, it holds them; --locked fails rather than change it.
locked=()
if [ -f Cargo.lock ]; then locked=(--locked); else echo "No Engine/Cargo.lock: the crates resolve afresh" >&2; fi

libraries=()
for target in "${targets[@]}"; do
  # ${a[@]+...}: macOS's bash 3.2 calls an empty array unbound under set -u.
  cargo build --release ${locked[@]+"${locked[@]}"} --target "$target"
  lib="$crate/target/$target/release/libaio_engine.a"
  ls -lh "$lib"
  # The header and module map sit in include/AIOEngineFFI/, not at the top: Xcode copies every static
  # xcframework's headers into one include/ folder, where LibDovi's module.modulemap already is
  # ("Multiple commands produce .../include/module.modulemap"). Clang finds a module's map in a
  # subfolder named for it.
  libraries+=(-library "$lib" -headers "$crate/include")
done

rm -rf "$out"
xcodebuild -create-xcframework "${libraries[@]}" -output "$out"
echo "Built $(basename "$out") with engine $engine_tag and $(ls "$crate"/patches/*.patch 2>/dev/null | wc -l | tr -d ' ') patches for ${targets[*]}"
