#!/usr/bin/env bash
# Photographs the iPhone and iPad app in Apple's simulators against the demo server (tools/demo-server), whose
# catalogue is real films and shows that anyone may show, so the pictures show no one's servers or
# accounts.
#
#   scripts/screenshots.sh      # writes build/screenshots/*.png
#
# Needs macOS with Xcode and its iOS simulators, XcodeGen, ffmpeg and Pillow, and the web
# app built into AIOStreams/Resources/web (scripts/build-web.sh).
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
cd "$here"
out="$here/build/screenshots"
derived="$here/build/SimDerivedData"
rm -rf "$out"
mkdir -p "$out"

port=8096
server="http://127.0.0.1:$port/jellyfin"
# The catalogue's artwork, from Wikimedia Commons (not kept in the repository).
python3 tools/demo-server/fetch-artwork.py
tools/demo-server/make-video.sh
python3 tools/demo-server/server.py --port "$port" > "$here/build/demo-server.log" 2>&1 &
server_pid=$!
trap 'kill $server_pid 2>/dev/null || true' EXIT
for _ in $(seq 1 30); do curl -sf "$server/System/Info/Public" >/dev/null && break; sleep 1; done

# The demo catalogue's ids, as the server makes them.
id() { python3 -c "import sys; sys.path.insert(0, 'tools/demo-server'); import server; print(server.make_id(*sys.argv[1:]))" "$@"; }
show=$(id show Caminandes)
movie=$(id movie Sintel)
source=$(id src 0 "$movie")
user=$(id user Alex)
server_id=$(python3 -c "import sys; sys.path.insert(0, 'tools/demo-server'); import server; print(server.SERVER_ID)")

xcodegen generate

# Apple Silicon simulators only: LibDovi ships no Intel simulator slice.
build() {
  xcodebuild build -project AIOStreams.xcodeproj -scheme "$1" -configuration Debug \
    -destination "generic/platform=$2" -derivedDataPath "$derived" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO > "$here/build/xcodebuild-$1.log" 2>&1 || {
    # The compiler's own errors, which the end of the log leaves out.
    grep -E "error:|BUILD FAILED" "$here/build/xcodebuild-$1.log" | head -40
    return 1
  }
  tail -1 "$here/build/xcodebuild-$1.log"
}
build AIOStreams "iOS Simulator"
ios_app="$derived/Build/Products/Debug-iphonesimulator/AIOStreams.app"

# A booted simulator of the newest device whose name matches, on the newest runtime that has it.
simulator() {
  python3 - "$1" "$2" <<'PY'
import json, subprocess, sys
pattern, platform = sys.argv[1], sys.argv[2]
types = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "-j", "devicetypes"]))["devicetypes"]
runtimes = [r for r in json.loads(subprocess.check_output(["xcrun", "simctl", "list", "-j", "runtimes"]))["runtimes"]
            if r["isAvailable"] and r["platform"] == platform]
runtime = sorted(runtimes, key=lambda r: [int(p) for p in r["version"].split(".")])[-1]
supported = {t["identifier"] for t in runtime.get("supportedDeviceTypes", [])}
matches = [t for t in types if pattern in t["name"] and (not supported or t["identifier"] in supported)]
device = matches[-1]
udid = subprocess.check_output(["xcrun", "simctl", "create", f"Shots {device['name']}", device["identifier"], runtime["identifier"]]).decode().strip()
print(udid)
PY
}

prepare() {
  local udid="$1"
  xcrun simctl boot "$udid"
  xcrun simctl bootstatus "$udid" -b >/dev/null
  xcrun simctl ui "$udid" appearance dark || true
}

shot() {
  local udid="$1" bundle="$2" name="$3" wait="$4"
  shift 4
  [ -z "${SHOT:-}" ] || [ "$name" = "$SHOT" ] || return 0
  xcrun simctl terminate "$udid" "$bundle" 2>/dev/null || true
  xcrun simctl launch "$udid" "$bundle" -demoServer "$server" "$@" >/dev/null
  sleep "$wait"
  xcrun simctl spawn "$udid" launchctl list | grep -q "$bundle" || echo "::warning::$name: the app is no longer running"
  xcrun simctl io "$udid" screenshot "$out/$name.png" >/dev/null
  echo "captured $name"
}

# Crash reports the simulators' apps left, for working out why one quit.
cp ~/Library/Logs/DiagnosticReports/*.ips "$out/" 2>/dev/null || true

# iPhone and iPad: the web app, signed in to the demo server.
web() {
  local udid="$1" prefix="$2"
  xcrun simctl status_bar "$udid" override --time 9:41 --batteryState charged --batteryLevel 100 \
    --cellularMode active --cellularBars 4 --wifiBars 3 || true
  xcrun simctl install "$udid" "$ios_app"
  local args=(-demoServerId "$server_id" -demoUserId "$user" -demoToken demo-token)
  local appid=io.github.aiostreams-ios.app
  shot "$udid" $appid "$prefix-home" 14 "${args[@]}" -demoRoute "/"
  shot "$udid" $appid "$prefix-show" 14 "${args[@]}" -demoRoute "/item/$show"
  shot "$udid" $appid "$prefix-movie" 14 "${args[@]}" -demoRoute "/item/$movie"
  shot "$udid" $appid "$prefix-versions" 16 "${args[@]}" -demoRoute "/item/$movie?pick=$movie"
  shot "$udid" $appid "$prefix-player" 20 "${args[@]}" -demoRoute "/play/$movie?source=$source"
}

phone=$(simulator "Pro Max" iOS)
prepare "$phone"
web "$phone" iphone
xcrun simctl shutdown "$phone" || true

ipad=$(simulator "iPad Pro 13" iOS)
prepare "$ipad"
web "$ipad" ipad
xcrun simctl shutdown "$ipad" || true

# The phone's player turns it to landscape, which the simulator captures on its side.
python3 - "$out" <<'PY'
import sys
from pathlib import Path
from PIL import Image
for path in Path(sys.argv[1]).glob("iphone-player.png"):
    image = Image.open(path)
    if image.height > image.width:
        image.rotate(90, expand=True).save(path)
PY

ls -l "$out"
