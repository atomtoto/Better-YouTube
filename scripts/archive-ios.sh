#!/bin/bash
# Builds and exports the iPhone/iPad app as an App Store Connect .ipa — the only shape Apple
# notarizes, and so the only one AltStore PAL can distribute. The notarized build comes back as
# an Alternative Distribution Package (ADP), which scripts/release-altstore.sh hosts and lists.
#
#   scripts/archive-ios.sh                          # into build/ios, the project's version
#   scripts/archive-ios.sh --output build/ios-1.6   # somewhere else
#   scripts/archive-ios.sh --version 1.6 --build 202612171634
#
# --version and --build override MARKETING_VERSION and CURRENT_PROJECT_VERSION for this archive
# alone, which is how the release workflow stamps a version it reads from the tag; without them
# the project's own values are used.
#
# Signing is the project's own: automatic, with the team from Config/Local.xcconfig, under the
# App Store record's identifier (BY_DEVICE_BUNDLE_ID). Create the app record in App Store
# Connect before the first archive, with iCloud and push enabled on its App ID, or there is
# nothing for the profile to attach to. A machine Xcode is signed into renews the profile itself;
# a runner's has no account, so there BY_DEVELOPMENT_TEAM names the team (no Local.xcconfig to
# read it from) and the App Store Connect key authenticates -allowProvisioningUpdates. The archive
# asks for iCloud outright (BY_ICLOUD=YES): a build shipped without it launches with sync off, and
# the check below refuses one.
#
# The IPA is exported with manageAppVersionAndBuildNumber off: Xcode otherwise rewrites
# CFBundleVersion to a number of its own, and the AltStore source would list a build that does
# not exist. The version and build it was asked for are checked against the export below, so a
# rewritten number fails here instead of on Apple's side.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
project="$root/BetterYouTube/BetterYouTube.xcodeproj"
output=""
requested_version=""
requested_build=""

usage() {
    echo "Usage: scripts/archive-ios.sh [--output <directory>] [--version <version>] [--build <build>]" >&2
}

while [ $# -gt 0 ]; do
    case "$1" in
        --output|--version|--build)
            if [ $# -lt 2 ] || [ "${2#--}" != "$2" ]; then
                usage
                exit 2
            fi
            case "$1" in
                --output) output="$2" ;;
                --version) requested_version="$2" ;;
                --build) requested_build="$2" ;;
            esac
            shift 2
            ;;
        *)
            echo "Unknown option '$1'." >&2
            usage
            exit 2
            ;;
    esac
done

if [ "$(uname -s)" != Darwin ]; then
    echo "Archiving needs macOS and Xcode." >&2
    exit 2
fi
output="${output:-$root/build/ios}"
work="$output/work"
rm -rf "$work"
mkdir -p "$work"
archive="$work/BetterYouTube.xcarchive"

# Command-line settings reach every target and beat the project's own, which is what carries the
# release's version into the Watch app and the extension too. Empty unless asked for.
overrides=()
[ -z "$requested_version" ] || overrides+=("MARKETING_VERSION=$requested_version")
[ -z "$requested_build" ] || overrides+=("CURRENT_PROJECT_VERSION=$requested_build")

# A Mac with Xcode signed into an account renews the profile by itself. A runner's has no account,
# and the App Store Connect key authenticates the same -allowProvisioningUpdates: that key is
# BY_ASC_KEY_ID and BY_ASC_ISSUER with the .p8 in BY_ASC_KEY_PATH or its text in BY_ASC_KEY_P8.
BY_DEVELOPMENT_TEAM="${BY_DEVELOPMENT_TEAM:-}"
[ -z "$BY_DEVELOPMENT_TEAM" ] || overrides+=("DEVELOPMENT_TEAM=$BY_DEVELOPMENT_TEAM")
if [ -z "${BY_ASC_KEY_PATH:-}" ] && [ -n "${BY_ASC_KEY_ID:-}" ] && [ -n "${BY_ASC_KEY_P8:-}" ]; then
    BY_ASC_KEY_PATH="$work/AuthKey_$BY_ASC_KEY_ID.p8"
    (umask 077; printf '%s\n' "$BY_ASC_KEY_P8" > "$BY_ASC_KEY_PATH")
fi
auth_flags=()
if [ -n "${BY_ASC_KEY_PATH:-}" ] && [ -n "${BY_ASC_KEY_ID:-}" ] && [ -n "${BY_ASC_ISSUER:-}" ]; then
    auth_flags=(-authenticationKeyPath "$BY_ASC_KEY_PATH" -authenticationKeyID "$BY_ASC_KEY_ID" \
        -authenticationKeyIssuerID "$BY_ASC_ISSUER")
fi

echo "Archiving…"
if ! xcodebuild -project "$project" -scheme BetterYouTube -configuration Release \
        -destination 'generic/platform=iOS' -archivePath "$archive" BY_ICLOUD=YES \
        -allowProvisioningUpdates ${auth_flags[@]+"${auth_flags[@]}"} \
        archive ${overrides[@]+"${overrides[@]}"} > "$work/archive.log" 2>&1; then
    tail -40 "$work/archive.log" >&2
    echo "Archiving failed. Signing errors name the App ID or container to fix in the developer portal." >&2
    exit 1
fi

app="$archive/Products/Applications/BetterYouTube.app"
plist="$app/Info.plist"
[ -d "$app" ] || { echo "No app at $app." >&2; exit 1; }

bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")"
build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")"
minimum_system="$(/usr/libexec/PlistBuddy -c 'Print :MinimumOSVersion' "$plist")"

[ -z "$requested_version" ] || [ "$version" = "$requested_version" ] || {
    echo "The archive carries $version, not $requested_version: it ignored the version it was given." >&2
    exit 1
}
[ -z "$requested_build" ] || [ "$build" = "$requested_build" ] || {
    echo "The archive carries $build, not $requested_build: it ignored the build number it was given." >&2
    exit 1
}

team="${BY_DEVELOPMENT_TEAM:-$(xcodebuild -project "$project" -scheme BetterYouTube -configuration Release \
    -sdk iphoneos -showBuildSettings 2>/dev/null | sed -n 's/^ *DEVELOPMENT_TEAM = //p' | head -1)}"
[ -n "$team" ] || {
    echo "No DEVELOPMENT_TEAM: put your Team ID in Config/Local.xcconfig, or in BY_DEVELOPMENT_TEAM." >&2
    exit 1
}

# --- Export ---------------------------------------------------------------------------------
# `app-store-connect` is what Xcode 27 calls the App Store distribution method. The IPA is not
# uploaded here: scripts/release-altstore.sh does that, when it is ready to publish the version
# the export carries.
cat > "$work/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>app-store-connect</string>
	<key>destination</key>
	<string>export</string>
	<key>signingStyle</key>
	<string>automatic</string>
	<key>teamID</key>
	<string>$team</string>
	<key>uploadSymbols</key>
	<true/>
	<key>stripSwiftSymbols</key>
	<true/>
	<key>manageAppVersionAndBuildNumber</key>
	<false/>
</dict>
</plist>
PLIST

echo "Exporting…"
if ! xcodebuild -exportArchive -archivePath "$archive" -exportOptionsPlist "$work/ExportOptions.plist" \
        -exportPath "$work/export" -allowProvisioningUpdates > "$work/export.log" 2>&1; then
    tail -40 "$work/export.log" >&2
    echo "Exporting failed." >&2
    exit 1
fi

ipa="$(find "$work/export" -maxdepth 1 -name '*.ipa' -print -quit)"
[ -n "$ipa" ] || { echo "No .ipa in $work/export." >&2; exit 1; }

# --- Check ----------------------------------------------------------------------------------
# What Apple notarizes, and what AltStore compares against a source, is the signed bundle: read
# the export back rather than the archive, so a failed export can't pass for a release.
unpacked="$work/unpacked"
rm -rf "$unpacked"
mkdir -p "$unpacked"
ditto -x -k "$ipa" "$unpacked"
exported="$unpacked/Payload/$(basename "$app")"
[ -d "$exported" ] || { echo "The .ipa has no Payload/$(basename "$app")." >&2; exit 1; }

exported_bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$exported/Info.plist")"
[ "$exported_bundle_id" = "$bundle_id" ] || {
    echo "The export changed the bundle identifier: $exported_bundle_id." >&2
    exit 1
}
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$exported/Info.plist")" = "$version" ] || {
    echo "The export changed the version. Turn manageAppVersionAndBuildNumber off and retry." >&2
    exit 1
}
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$exported/Info.plist")" = "$build" ] || {
    echo "The export changed the build number. Turn manageAppVersionAndBuildNumber off and retry." >&2
    exit 1
}

for nested in "$exported/Watch/BetterYouTubeWatch.app" "$exported/PlugIns/YouTubeLinksExtension.appex"; do
    [ -d "$nested" ] || { echo "The .ipa is missing $(basename "$nested")." >&2; exit 1; }
done

codesign --verify --deep --strict "$exported"

entitlements="$(mktemp)"
codesign -d --entitlements :- "$exported" > "$entitlements" 2>/dev/null
if [ "$(plutil -extract get-task-allow raw -o - "$entitlements" 2>/dev/null || echo false)" = true ]; then
    echo "The .ipa is a development build (get-task-allow): Apple refuses to notarize it." >&2
    rm -f "$entitlements"
    exit 1
fi
# A distribution profile signs push for production; a development one leaves the file's value.
if [ "$(plutil -extract aps-environment raw -o - "$entitlements" 2>/dev/null || echo missing)" != production ]; then
    echo "aps-environment is not production in the signed app: check the distribution profile." >&2
    rm -f "$entitlements"
    exit 1
fi
# CloudKit is only usable when the signed app is granted a container, and the app asks for the one
# its bundle identifier names: shipped without them, it launches with sync off instead of on.
if ! /usr/libexec/PlistBuddy -c 'Print :com.apple.developer.icloud-container-identifiers' "$entitlements" 2>/dev/null \
    | grep -qxF "iCloud.$bundle_id"; then
    echo "The signed app has no iCloud container for $bundle_id: archive with BY_ICLOUD = YES." >&2
    rm -f "$entitlements"
    exit 1
fi
rm -f "$entitlements"

# --- Report ---------------------------------------------------------------------------------
# One predictable name, so the release script can pick it up without parsing this output.
published="$output/Better.YouTube-$version.ipa"
cp "$ipa" "$published"

echo
echo "Exported $published"
echo "  bundle:   $bundle_id"
echo "  version:  $version ($build)"
echo "  iOS:      $minimum_system and later"
echo "  size:     $(stat -f%z "$published") bytes"
