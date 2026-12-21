#!/bin/bash
# Builds the Mac release: the app signed with Developer ID, notarized with its ticket stapled, zipped,
# and signed with Sparkle's key. It publishes nothing — the Release workflow attaches the zip and
# adds the appcast entry once the iPhone build is in too.
#
#   scripts/build-macos.sh --version 1.6 --build 58
#   scripts/build-macos.sh --version 1.6 --build 58 --output build/mac --no-notarize
#
# Writes <output>/Better.YouTube-macOS.zip and <output>/appcast-item.json, which
# scripts/appcast.py turns into the feed entry.
#
# Sparkle only installs a new version that satisfies the installed one's code signing requirement,
# so every release is signed by the same certificate. The identity comes from
# BY_MAC_SIGN_IDENTITY when it is set; otherwise the first Developer ID Application, Apple
# Distribution or Apple Development certificate of the project's team is used. Ad-hoc signatures
# are refused: Sparkle can never accept them.
#
# A runner has no keychain of yours: it is given the Developer ID certificate as BY_MAC_CERT_P12
# (base64 .p12) with BY_MAC_CERT_PASSWORD, Sparkle's private key in BY_SPARKLE_PRIVATE_KEY (or a
# file in BY_SPARKLE_KEY_FILE), and an App Store Connect key for notarization (BY_ASC_KEY_ID,
# BY_ASC_ISSUER, and the .p8 in BY_ASC_KEY_P8 or BY_ASC_KEY_PATH). A Mac that holds the certificate
# and Sparkle's key in its login keychain, and a 'betteryoutube-notary' notarytool profile
# (BY_NOTARY_PROFILE renames it), sets none of them.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
project="$root/BetterYouTube/BetterYouTube.xcodeproj"
asset_name="Better.YouTube-macOS.zip"

usage() {
    echo "Usage: scripts/build-macos.sh --version <version> --build <number> [--output <dir>] [--no-notarize]" >&2
}

version=""
build=""
output=""
notarize=true
while [ $# -gt 0 ]; do
    case "$1" in
        --version|--build|--output)
            if [ $# -lt 2 ] || [ "${2#--}" != "$2" ]; then usage; exit 2; fi
            case "$1" in
                --version) version="$2" ;;
                --build) build="$2" ;;
                --output) output="$2" ;;
            esac
            shift 2
            ;;
        --no-notarize) notarize=false; shift ;;
        *) echo "Unknown option '$1'." >&2; usage; exit 2 ;;
    esac
done
[ -n "$version" ] && [ -n "$build" ] || { usage; exit 2; }
grep -Eq '^[0-9]+(\.[0-9]+){1,2}$' <<< "$version" || { echo "'$version' is not a version." >&2; exit 2; }
grep -Eq '^[0-9]+(\.[0-9]+){0,2}$' <<< "$build" || { echo "'$build' is not a build number." >&2; exit 2; }

if [ "$(uname -s)" != Darwin ]; then
    echo "Building the Mac app needs macOS and Xcode." >&2
    exit 2
fi
notary_profile="${BY_NOTARY_PROFILE:-betteryoutube-notary}"
output="${output:-$root/build/macos-$version}"
work="$output/work"
rm -rf "$work"
mkdir -p "$work"
team_override=()
[ -z "${BY_DEVELOPMENT_TEAM:-}" ] || team_override=("DEVELOPMENT_TEAM=$BY_DEVELOPMENT_TEAM")

# --- Build ---------------------------------------------------------------------------------
# Signing is done below, by hand: Xcode's automatic signing wants a Mac provisioning profile,
# which the team this project builds with doesn't have — and without one, iCloud and push have no
# entitlements to go with them. The app reads what it was signed with and hides iCloud sync. The
# keychain access group is missing too, so it can't keep a Google sign-in (see Keychain.swift).
echo "Building ${version} (${build})…"
if ! xcodebuild -project "$project" -scheme BetterYouTube -configuration Release BY_ICLOUD=NO \
        -destination 'generic/platform=macOS' -derivedDataPath "$work/DerivedData" \
        build CODE_SIGNING_ALLOWED=NO ${team_override[@]+"${team_override[@]}"} \
        MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$build" > "$work/build.log" 2>&1; then
    tail -40 "$work/build.log" >&2
    exit 1
fi

app="$work/DerivedData/Build/Products/Release/BetterYouTube.app"
plist="$app/Contents/Info.plist"
[ -d "$app" ] || { echo "No app at $app." >&2; exit 1; }
built_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")"
built_build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")"
minimum_system="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$plist")"
[ "$built_version" = "$version" ] || { echo "The build carries $built_version, not $version." >&2; exit 1; }
[ "$built_build" = "$build" ] || { echo "The build carries build $built_build, not $build." >&2; exit 1; }

# --- Sign ----------------------------------------------------------------------------------
settings="$(xcodebuild -project "$project" -scheme BetterYouTube -configuration Release \
    BY_ICLOUD=NO -sdk macosx -showBuildSettings ${team_override[@]+"${team_override[@]}"} 2>/dev/null)"
team="$(printf '%s\n' "$settings" | sed -n 's/^ *DEVELOPMENT_TEAM = //p' | head -1)"
entitlements_source="$root/BetterYouTube/$(printf '%s\n' "$settings" | sed -n 's/^ *CODE_SIGN_ENTITLEMENTS = //p' | head -1)"
bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")"

identity="${BY_MAC_SIGN_IDENTITY:-}"

# The certificate goes into a keychain of this run's own — one codesign can read without asking —
# which is deleted on the way out.
if [ -n "${BY_MAC_CERT_P12:-}" ]; then
    password="${BY_MAC_CERT_PASSWORD:-}"
    [ -n "$password" ] || { echo "BY_MAC_CERT_P12 needs BY_MAC_CERT_PASSWORD." >&2; exit 1; }
    keychain="$work/signing.keychain-db"
    security create-keychain -p "$password" "$keychain"
    trap 'security delete-keychain "$keychain" 2> /dev/null || true' EXIT
    security set-keychain-settings -lut 21600 "$keychain"
    python3 -c 'import base64, sys; sys.stdout.buffer.write(base64.b64decode(sys.stdin.read()))' \
        <<< "${BY_MAC_CERT_P12}" > "$work/identity.p12"
    security import "$work/identity.p12" -k "$keychain" -P "$password" \
        -T /usr/bin/codesign -T /usr/bin/security
    rm -f "$work/identity.p12"
    # shellcheck disable=SC2046 # the existing keychains, one word each, are what -s takes
    security list-keychains -d user -s "$keychain" $(security list-keychains -d user | tr -d '"')
    security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain" > /dev/null
fi

if [ -z "$identity" ]; then
    identities="$(security find-identity -v -p codesigning | sed -n 's/^ *[0-9]*) [0-9A-F]* "\(.*\)"$/\1/p')"
    for prefix in "Developer ID Application" "Apple Distribution" "Apple Development"; do
        candidates="$(printf '%s\n' "$identities" | grep -F "$prefix: " || true)"
        if [ -n "$candidates" ] && [ -n "$team" ]; then
            by_team="$(printf '%s\n' "$candidates" | grep -F "($team)" || true)"
            [ -n "$by_team" ] && candidates="$by_team"
        fi
        if [ -n "$candidates" ]; then
            identity="$(printf '%s\n' "$candidates" | head -1)"
            break
        fi
    done
fi
[ -n "$identity" ] || {
    echo "No code signing certificate to sign with. Install one, or set BY_MAC_SIGN_IDENTITY." >&2
    exit 1
}
echo "Signing with: $identity"

# The entitlements as the build would have used them, with the placeholders filled in. The keychain
# access group needs a provisioning profile, which a hand-signed app has none of; iCloud and push
# only come with one either.
[ -f "$entitlements_source" ] || { echo "No entitlements at $entitlements_source." >&2; exit 1; }
entitlements="$work/entitlements.plist"
python3 - "$entitlements_source" "$bundle_id" > "$entitlements" <<'PY'
import plistlib, sys

source, bundle_id = sys.argv[1], sys.argv[2]
with open(source, "rb") as handle:
    entitlements = plistlib.load(handle)

entitlements.pop("keychain-access-groups", None)
for key in list(entitlements):
    if key.startswith("com.apple.developer.icloud") or key == "com.apple.developer.aps-environment":
        sys.exit(
            "This build asks for iCloud or push, which a hand-signed app can't carry. "
            "Run it with BY_ICLOUD set to NO for the release."
        )

def expand(value):
    if isinstance(value, str):
        return value.replace("$(PRODUCT_BUNDLE_IDENTIFIER)", bundle_id)
    if isinstance(value, list):
        return [expand(item) for item in value]
    if isinstance(value, dict):
        return {key: expand(item) for key, item in value.items()}
    return value

sys.stdout.buffer.write(plistlib.dumps(expand(entitlements)))
PY

# Apple notarizes Developer ID signatures only.
if "$notarize" && [ "${identity#Developer ID Application:}" = "$identity" ]; then
    echo "Not notarizing: '$identity' is not a Developer ID Application certificate." >&2
    notarize=false
fi

# Nested code first, each piece signed as what it is, then the app. Never `--deep`, which gives
# everything inside the app's entitlements: Sparkle's installer would run sandboxed and fail to
# install the next update, and the Safari extension would carry the app's exceptions. Sparkle's
# components are re-signed in the order and with the flags its documentation gives for signing
# outside an Archive/Export workflow: https://sparkle-project.org/documentation/sandboxing/
sign_flags=(--force --sign "$identity" --options runtime)
# A secure timestamp, which notarization wants on every signature.
"$notarize" && sign_flags+=(--timestamp)
sign() { codesign "${sign_flags[@]}" "$@"; }

sparkle="$app/Contents/Frameworks/Sparkle.framework"
if [ -d "$sparkle" ]; then
    sign "$sparkle/Versions/B/XPCServices/Installer.xpc"
    # The downloader keeps the sandbox and network entitlements Sparkle signed it with.
    [ ! -e "$sparkle/Versions/B/XPCServices/Downloader.xpc" ] \
        || sign --preserve-metadata=entitlements "$sparkle/Versions/B/XPCServices/Downloader.xpc"
    sign "$sparkle/Versions/B/Autoupdate"
    sign "$sparkle/Versions/B/Updater.app"
    sign "$sparkle"
fi
# Anything else a package embeds: code with no entitlements of its own.
for framework in "$app"/Contents/Frameworks/*; do
    [ -e "$framework" ] && [ "$framework" != "$sparkle" ] || continue
    sign "$framework"
done
# The Safari extension, in its own sandbox and nothing more.
for extension in "$app"/Contents/PlugIns/*.appex; do
    [ -e "$extension" ] || continue
    case "$(basename "$extension")" in
        YouTubeLinksExtension.appex)
            extension_entitlements="$root/BetterYouTube/YouTubeLinksExtension/macOS.entitlements" ;;
        *)
            echo "No entitlements known for $(basename "$extension"): add them to this script." >&2
            exit 1 ;;
    esac
    sign --entitlements "$extension_entitlements" "$extension"
done
sign --entitlements "$entitlements" "$app"
codesign --verify --deep --strict "$app"

requirement="$(codesign -d -r- "$app" 2>&1 | sed -n 's/^designated => //p')"
case "$requirement" in
    cdhash*|"")
        echo "The app is signed ad-hoc, which Sparkle refuses to update. Check the certificate." >&2
        exit 1
        ;;
esac
echo "Signature requirement: $requirement"

# --- Package -------------------------------------------------------------------------------
mkdir -p "$output"
zip="$output/$asset_name"
rm -f "$zip"
# `ditto` keeps the signature and the resource forks a .app needs; `zip -r` doesn't.
ditto -c -k --keepParent "$app" "$zip"

if "$notarize"; then
    echo "Submitting to Apple for notarization; this takes a few minutes…"
    if [ -z "${BY_ASC_KEY_PATH:-}" ] && [ -n "${BY_ASC_KEY_ID:-}" ] && [ -n "${BY_ASC_KEY_P8:-}" ]; then
        BY_ASC_KEY_PATH="$work/AuthKey_$BY_ASC_KEY_ID.p8"
        (umask 077; printf '%s\n' "$BY_ASC_KEY_P8" > "$BY_ASC_KEY_PATH")
    fi
    notary_auth=(--keychain-profile "$notary_profile")
    if [ -n "${BY_ASC_KEY_PATH:-}" ] && [ -n "${BY_ASC_KEY_ID:-}" ] && [ -n "${BY_ASC_ISSUER:-}" ]; then
        notary_auth=(--key "$BY_ASC_KEY_PATH" --key-id "$BY_ASC_KEY_ID" --issuer "$BY_ASC_ISSUER")
    fi
    submission="$work/notarization.log"
    if ! xcrun notarytool submit "$zip" "${notary_auth[@]}" --wait > "$submission" 2>&1; then
        tail -20 "$submission" >&2
        echo "Notarizing needs credentials: an App Store Connect key in BY_ASC_KEY_ID, BY_ASC_ISSUER" >&2
        echo "and BY_ASC_KEY_P8 (or BY_ASC_KEY_PATH), or the '$notary_profile' keychain profile:" >&2
        echo "  xcrun notarytool store-credentials $notary_profile --apple-id … --team-id … --password …" >&2
        exit 1
    fi
    if ! grep -q "status: Accepted" "$submission"; then
        tail -5 "$submission" >&2
        submission_id="$(sed -n 's/^ *id: //p' "$submission" | head -1)"
        if [ -n "$submission_id" ]; then
            xcrun notarytool log "$submission_id" "${notary_auth[@]}" 2>&1 | tail -40 >&2
        fi
        echo "Apple did not accept the app for notarization." >&2
        exit 1
    fi
    # The ticket is stapled into the bundle, so the archive is made again afterwards — and that
    # second archive is the one Sparkle signs and serves.
    xcrun stapler staple "$app"
    codesign --verify --deep --strict "$app"
    rm -f "$zip"
    ditto -c -k --keepParent "$app" "$zip"
    assessment="$(spctl -a -vvv -t exec "$app" 2>&1 || true)"
    printf '%s\n' "$assessment" | sed 's/^/  /'
    case "$assessment" in
        *rejected*) echo "Gatekeeper still refuses the app after notarization." >&2; exit 1 ;;
    esac
fi

# --- Sign the archive with Sparkle's key ---------------------------------------------------
sparkle_version="$(python3 - "$project/project.xcworkspace/xcshareddata/swiftpm/Package.resolved" <<'PY'
import json, sys
with open(sys.argv[1]) as handle:
    pins = json.load(handle)["pins"]
print(next(pin["state"]["version"] for pin in pins if pin["identity"] == "sparkle"))
PY
)"
tools="$root/build/sparkle-tools-$sparkle_version"
if [ ! -x "$tools/bin/sign_update" ]; then
    echo "Fetching Sparkle $sparkle_version tools…"
    mkdir -p "$tools"
    curl -fsSL "https://github.com/sparkle-project/Sparkle/releases/download/$sparkle_version/Sparkle-for-Swift-Package-Manager.zip" \
        -o "$work/Sparkle.zip"
    unzip -q "$work/Sparkle.zip" -d "$tools"
fi
# Sparkle's key lives in the login keychain on a Mac, and in BY_SPARKLE_PRIVATE_KEY on a runner:
# sign_update reads a key file just as well.
key_flags=()
if [ -z "${BY_SPARKLE_KEY_FILE:-}" ] && [ -n "${BY_SPARKLE_PRIVATE_KEY:-}" ]; then
    BY_SPARKLE_KEY_FILE="$work/sparkle.key"
    (umask 077; printf '%s\n' "$BY_SPARKLE_PRIVATE_KEY" > "$BY_SPARKLE_KEY_FILE")
fi
[ -z "${BY_SPARKLE_KEY_FILE:-}" ] || key_flags=(--ed-key-file "$BY_SPARKLE_KEY_FILE")
signed="$("$tools/bin/sign_update" ${key_flags[@]+"${key_flags[@]}"} "$zip")"   # sparkle:edSignature="…" length="…"
signature="$(printf '%s\n' "$signed" | sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p')"
length="$(printf '%s\n' "$signed" | sed -n 's/.*length="\([0-9]*\)".*/\1/p')"
[ -n "$signature" ] && [ -n "$length" ] || { echo "sign_update failed: $signed" >&2; exit 1; }

python3 - "$output/appcast-item.json" "$built_version" "$built_build" "$minimum_system" \
    "$signature" "$length" <<'PY'
import json, sys
path, version, build, minimum, signature, length = sys.argv[1:]
with open(path, "w", encoding="utf-8") as handle:
    json.dump({
        "version": version,
        "build": build,
        "minimumSystemVersion": minimum,
        "edSignature": signature,
        "length": int(length),
    }, handle, indent=2)
    handle.write("\n")
PY
rm -rf "$work"

echo
echo "Built $version ($build) for macOS $minimum_system and later"
echo "  archive: $zip"
echo "  feed:    $output/appcast-item.json"
