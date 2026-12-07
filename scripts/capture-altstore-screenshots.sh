#!/bin/bash
# Captures the AltStore PAL screenshots from the demo, the way a person would see the app: an
# iPhone Pro Max and an iPad Pro, English, no account. The images go to docs/screenshots, which
# the site serves, and the sizes in docs/altstore-source.json follow.
#
#   scripts/capture-altstore-screenshots.sh
#
# One simulator at a time, and only one that is shut down: another agent on this Mac may be
# driving its own. A booted device is never touched, and each one booted here is shut down again.
#
# The demo is entered with the app's own defaults, passed as launch arguments: the
# `betteryoutube://demo` link needs a tap on "Open" that no command line can give. That also means
# only screens the app opens on its own can be captured — Home and Library. Search, Settings and
# the player need a finger, so they are taken by hand if they are wanted.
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
booted=()
trap 'for device in ${booted[@]+"${booted[@]}"}; do xcrun simctl shutdown "$device" 2>/dev/null || true; done; rm -rf "$staging"' EXIT

# A shut-down device whose name contains the fragment, by UDID: `booted` would land on whichever
# simulator someone else has open.
device_udid() {
    xcrun simctl list devices available --json | python3 -c '
import json, sys
fragment = sys.argv[1]
devices = json.load(sys.stdin)["devices"]
found = [
    device["udid"]
    for runtime in devices.values()
    for device in runtime
    if fragment in device["name"]
    and device["isAvailable"] and device["state"] == "Shutdown"
]
print(found[0] if found else "")
' "$1"
}

phone="$(device_udid "Pro Max")"
ipad="$(device_udid "iPad Pro 13-inch")"
[ -n "$phone" ] || { echo "No shut-down iPhone Pro Max simulator." >&2; exit 1; }
[ -n "$ipad" ] || { echo "No shut-down 13-inch iPad Pro simulator." >&2; exit 1; }

echo "Building for the simulator…"
xcodebuild -project "$project" -scheme BetterYouTube -configuration Debug \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$work/DerivedData" build \
    CODE_SIGNING_ALLOWED=NO > "$work/build.log" 2>&1 || {
    tail -40 "$work/build.log" >&2
    exit 1
}
app="$work/DerivedData/Build/Products/Debug-iphonesimulator/BetterYouTube.app"
[ -d "$app" ] || { echo "No app at $app." >&2; exit 1; }

boot() {
    echo "Booting $1…"
    xcrun simctl boot "$1"
    booted+=("$1")
    xcrun simctl bootstatus "$1" -b > /dev/null
    xcrun simctl install "$1" "$app"
}

capture() {
    local device="$1" appearance="$2" section="$3" name="$4" wait="${5:-15}"
    xcrun simctl ui "$device" appearance "$appearance" > /dev/null
    xcrun simctl terminate "$device" com.atomtoto.BetterYouTube > /dev/null 2>&1 || true
    xcrun simctl launch "$device" com.atomtoto.BetterYouTube \
        -AppleLanguages "(en)" -AppleLocale en_US \
        -onboarding_started YES -onboarding_completed YES -demo_mode_running YES \
        -launch_section "$section" > /dev/null
    sleep "$wait"
    # A freshly booted simulator sometimes has no display to capture yet: ask again rather than
    # ending up with a missing screenshot. The simulator writes into its own temporary folder, not
    # the checkout: its services are sandboxed, and a file in the repo is not theirs to create.
    for attempt in 1 2 3 4 5; do
        if error="$(xcrun simctl io "$device" screenshot "$staging/$name.png" 2>&1 > /dev/null)"; then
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
boot "$phone"
capture "$phone" light home iphone-home
capture "$phone" light library iphone-library
capture "$phone" dark home iphone-home-dark
xcrun simctl ui "$phone" appearance light > /dev/null
xcrun simctl shutdown "$phone"

boot "$ipad"
# An iPad fills twelve cells at once, and their thumbnails come from YouTube's CDN: it needs
# longer than a phone before the grid is a picture rather than a set of spinners.
capture "$ipad" light home ipad-home 45
capture "$ipad" light library ipad-library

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
