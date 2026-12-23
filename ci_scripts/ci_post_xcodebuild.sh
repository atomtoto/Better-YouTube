#!/bin/sh
# Xcode Cloud, after each xcodebuild action. On an iOS archive that succeeded, checks that the build
# headed for App Store Connect is signed the way a release has to be — for distribution, with push
# for production and the iCloud container (a runner once signed it without, DEVELOPMENT.md →
# Signing). A failure here stops the build before it is uploaded.
#
# What to Test and the Ad Hoc IPA are GitHub's business: its workflows write the first and download
# the second through the App Store Connect API (scripts/asc.py).
set -eu

[ "${CI_XCODEBUILD_ACTION:-}" = archive ] || exit 0
[ "${CI_PRODUCT_PLATFORM:-}" = iOS ] || exit 0
[ "${CI_XCODEBUILD_EXIT_CODE:-1}" = 0 ] || exit 0

work="${TMPDIR:-/tmp}/betteryoutube-post-xcodebuild"
rm -rf "$work"
mkdir -p "$work"

ipa_in() {
    [ -n "${1:-}" ] && [ -d "$1" ] || return 0
    find "$1" -name '*.ipa' -type f -print | head -1
}

store_ipa="$(ipa_in "${CI_APP_STORE_SIGNED_APP_PATH:-}")"
if [ -n "$store_ipa" ]; then
    mkdir -p "$work/store"
    ditto -x -k "$store_ipa" "$work/store"
    app="$(find "$work/store/Payload" -maxdepth 1 -name '*.app' -print | head -1)"
    bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")"
    entitlements="$work/entitlements.plist"
    codesign -d --entitlements :- "$app" > "$entitlements" 2> /dev/null
    problem=""
    if [ "$(plutil -extract get-task-allow raw -o - "$entitlements" 2> /dev/null || echo false)" = true ]; then
        problem="it is a development build (get-task-allow)"
    elif [ "$(plutil -extract aps-environment raw -o - "$entitlements" 2> /dev/null || echo missing)" != production ]; then
        problem="aps-environment is not production"
    elif ! /usr/libexec/PlistBuddy -c 'Print :com.apple.developer.icloud-container-identifiers' "$entitlements" 2> /dev/null \
            | sed 's/^[[:space:]]*//' | grep -qxF "iCloud.$bundle_id"; then
        problem="it has no iCloud container (iCloud.$bundle_id): check BY_ICLOUD and the App ID"
    fi
    if [ -n "$problem" ]; then
        echo "error: the TestFlight build is signed wrong: $problem." >&2
        exit 1
    fi
    echo "Signature checked: distribution, push for production, iCloud.$bundle_id."
else
    echo "warning: no App Store export to check (is the archive's deployment preparation TestFlight?)." >&2
fi
