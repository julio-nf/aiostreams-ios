#!/usr/bin/env bash
# Builds AIOStreams' torrent and usenet engine (native/engine, a wrapper around the upstream
# engine's `host` crate) into build/AIOStreamsEngine.xcframework, which the iPhone and iPad app
# links. The Apple TV app (AIOStreamsTVOS) builds its own (AIOStreamsTVOS/scripts/build-engine.sh).
#
# Needs macOS with Xcode and rustup.
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
crate="$here/native/engine"
out="$here/build/AIOStreamsEngine.xcframework"

# The app's own floor, so the linker doesn't warn about objects built for an older system.
export IPHONEOS_DEPLOYMENT_TARGET=18.0

build=(cargo build --locked --release --manifest-path "$crate/Cargo.toml")

ios=(aarch64-apple-ios aarch64-apple-ios-sim)
rustup target add "${ios[@]}"
for target in "${ios[@]}"; do
  "${build[@]}" --target "$target"
done

# The headers sit in a folder named after the module: Xcode copies every xcframework's headers
# into one include folder, where a module.modulemap at the top would clash with LibDovi's.
rm -rf "$out"
mkdir -p "$here/build"
args=()
for target in "${ios[@]}"; do
  args+=(-library "$crate/target/$target/release/libaiostreams_engine.a" -headers "$crate/include")
done
xcodebuild -create-xcframework "${args[@]}" -output "$out"
echo "engine $(grep -o 'tag = "[^"]*"' "$crate/Cargo.toml") -> $out"
