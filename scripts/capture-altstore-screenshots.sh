#!/bin/bash
# Captures the AltStore PAL screenshots from the demo, the way a person would see the app: one
# iPhone Pro Max simulator, English, no account. The images go to docs/screenshots, which the
# site serves, and the sizes in docs/altstore-source.json follow.
#
#   scripts/capture-altstore-screenshots.sh
#
# Only a simulator that is shut down is used, and it is shut down again afterwards: another
# agent on this Mac may be driving its own. A booted Pro Max is never touched.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
project="$root/BetterYouTube/BetterYouTube.xcodeproj"
source_file="$root/docs/altstore-source.json"
shots="$root/docs/screenshots"
work="$root/build/screenshots"

if [ "$(uname -s)" != Darwin ]; then
    echo "Capturing needs macOS and Xcode." >&2
    exit 2
fi
mkdir -p "$work" "$shots"
staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT

udid="$(xcrun simctl list devices available --json | python3 -c '
import json, sys
devices = json.load(sys.stdin)["devices"]
candidates = [
    device["udid"]
    for runtime in devices.values()
    for device in runtime
    if device["name"].startswith("iPhone") and "Pro Max" in device["name"]
    and device["isAvailable"] and device["state"] == "Shutdown"
]
print(candidates[0] if candidates else "")
')"
[ -n "$udid" ] || {
    echo "No shut-down iPhone Pro Max simulator: boot one, or clone one first (xcrun simctl clone)." >&2
    exit 1
}

echo "Booting ${udid}…"
xcrun simctl boot "$udid"
trap 'xcrun simctl shutdown "$udid" 2>/dev/null || true; rm -rf "$staging"' EXIT
xcrun simctl bootstatus "$udid" -b > /dev/null

echo "Building for the simulator…"
xcodebuild -project "$project" -scheme BetterYouTube -configuration Debug \
    -destination "id=$udid" -derivedDataPath "$work/DerivedData" build \
    CODE_SIGNING_ALLOWED=NO > "$work/build.log" 2>&1 || {
    tail -40 "$work/build.log" >&2
    exit 1
}
app="$work/DerivedData/Build/Products/Debug-iphonesimulator/BetterYouTube.app"
[ -d "$app" ] || { echo "No app at $app." >&2; exit 1; }

xcrun simctl install "$udid" "$app"

# The demo is entered with the app's own defaults, passed as launch arguments: the
# `betteryoutube://demo` link needs a tap on "Open" that no command line can give.
capture() {
    local name="$1"
    local section="$2"
    xcrun simctl terminate "$udid" com.atomtoto.BetterYouTube > /dev/null 2>&1 || true
    xcrun simctl launch "$udid" com.atomtoto.BetterYouTube \
        -AppleLanguages "(en)" -AppleLocale en_US \
        -onboarding_started YES -onboarding_completed YES -demo_mode_running YES \
        -launch_section "$section" > /dev/null
    sleep 15
    # A freshly booted simulator sometimes has no display to capture yet: ask again rather than
    # ending up with a missing screenshot.
    for attempt in 1 2 3 4 5; do
        # The simulator writes into its own temporary folder, not the checkout: its services are
        # sandboxed, and a file in the repo is not theirs to create.
        if error="$(xcrun simctl io "$udid" screenshot "$staging/$name.png" 2>&1 > /dev/null)"; then
            cp "$staging/$name.png" "$shots/$name.png"
            echo "  $name.png"
            return 0
        fi
        sleep 4
    done
    echo "Could not capture $name: $error" >&2
    exit 1
}

echo "Capturing…"
capture iphone-home home
capture iphone-library library

# The source states each screenshot's size, and AltStore lays the page out from it: keep the two
# in step rather than letting a different simulator quietly change the layout.
python3 - "$source_file" "$shots" <<'PY'
import json, pathlib, subprocess, sys

source_path, shots = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
source = json.loads(source_path.read_text(encoding="utf-8"))
changed = False
for app in source.get("apps", []):
    for device in ("iphone", "ipad"):
        for shot in (app.get("screenshots") or {}).get(device, []):
            if not isinstance(shot, dict):
                continue
            name = shot["imageURL"].rsplit("/", 1)[-1]
            path = shots / name
            if not path.exists():
                continue
            size = subprocess.run(["sips", "-g", "pixelWidth", "-g", "pixelHeight", str(path)],
                                  capture_output=True, text=True).stdout
            width = int(size.split("pixelWidth:")[1].split()[0])
            height = int(size.split("pixelHeight:")[1].split()[0])
            if (shot.get("width"), shot.get("height")) != (width, height):
                shot["width"], shot["height"] = width, height
                changed = True
if changed:
    source_path.write_text(json.dumps(source, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"Updated the screenshot sizes in {source_path.name}.")
else:
    print("Screenshot sizes already match the source.")
PY

echo
echo "Screenshots are in $shots. Check them before committing: the demo fills every screen."
