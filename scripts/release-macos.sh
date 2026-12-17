#!/bin/bash
# Publishes a Mac release the app can update itself from: builds the app, signs it, uploads the
# archive to the GitHub release, and adds the release to the appcast installed copies read
# (docs/appcast.xml, served at https://atomtoto.github.io/Better-YouTube/appcast.xml).
#
#   scripts/release-macos.sh 1.6                  # publish v1.6
#   scripts/release-macos.sh 1.6 --dry-run        # everything but the upload and the push
#   scripts/release-macos.sh 1.6 --no-notarize    # skip notarization
#
# The version is the one given here, which is the tag being released: it overrides
# MARKETING_VERSION, and CURRENT_PROJECT_VERSION becomes BY_BUILD_NUMBER, or a UTC timestamp when
# that is unset. Nothing in the project has to be bumped first, and the release notes are edited on
# GitHub afterwards (the script creates the release with generated notes when it doesn't exist).
#
# Sparkle only installs a new version that satisfies the installed one's code signing requirement,
# so every release must be signed by the same certificate as the last. The identity comes from
# BY_MAC_SIGN_IDENTITY when it is set; otherwise the first Developer ID Application, Apple
# Distribution or Apple Development certificate of the project's team is used. Ad-hoc signatures
# are refused here rather than published: Sparkle can never accept them.
#
# Notarization only happens with a Developer ID Application signature, the only one Apple accepts;
# with any other certificate the script says so and publishes without it. Credentials are either
# the 'betteryoutube-notary' keychain profile (BY_NOTARY_PROFILE renames it), stored once:
#
#   xcrun notarytool store-credentials betteryoutube-notary \
#       --apple-id <your Apple ID> --team-id <Developer ID team> --password <app-specific password>
#
# or an App Store Connect key, which notarizes as well as it uploads: BY_ASC_KEY_ID and
# BY_ASC_ISSUER with the .p8 in BY_ASC_KEY_PATH, or its text in BY_ASC_KEY_P8. A runner has the
# key and no keychain to keep a profile in; it also has no identity of yours, so it is given the
# Developer ID certificate as BY_MAC_CERT_P12 (base64 .p12) with BY_MAC_CERT_PASSWORD, and
# Sparkle's private key in BY_SPARKLE_PRIVATE_KEY or BY_SPARKLE_KEY_FILE. A Mac that holds all
# three in its login keychain sets none of them.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
project="$root/BetterYouTube/BetterYouTube.xcodeproj"
appcast="$root/docs/appcast.xml"
asset_name="Better.YouTube-macOS.zip"

version="${1:-}"
if [ -z "$version" ] || [ "${version#--}" != "$version" ]; then
    echo "Usage: scripts/release-macos.sh <version> [--dry-run] [--no-notarize]" >&2
    exit 2
fi
shift
dry_run=false
notarize=true
for flag in "$@"; do
    case "$flag" in
        --dry-run) dry_run=true ;;
        --no-notarize) notarize=false ;;
        *) echo "Unknown option '$flag'." >&2; exit 2 ;;
    esac
done
tag="v$version"
notary_profile="${BY_NOTARY_PROFILE:-betteryoutube-notary}"

if [ "$(uname -s)" != Darwin ]; then
    echo "Releasing needs macOS and Xcode." >&2
    exit 2
fi
if ! "$dry_run"; then
    branch="$(git -C "$root" rev-parse --abbrev-ref HEAD)"
    [ "$branch" = main ] || { echo "Releases are published from main; this is '$branch'." >&2; exit 2; }
    [ -z "$(git -C "$root" status --porcelain)" ] || {
        echo "Commit or stash your changes first: the appcast is committed at the end." >&2
        exit 2
    }
    gh auth status > /dev/null 2>&1 || { echo "gh is not signed in: run gh auth login." >&2; exit 2; }
    if gh release view "$tag" > /dev/null 2>&1; then
        echo "Release $tag already exists." >&2
        exit 2
    fi
fi

work="$root/build/macos-$version"
rm -rf "$work"
mkdir -p "$work"

# What Sparkle compares installed copies against, so it has to grow with every release; a timestamp
# does, and stays clear of the version readers see. The workflow hands the same number to both
# platforms, a local run stamps its own.
build="${BY_BUILD_NUMBER:-$(date -u '+%Y%m%d%H%M')}"

# --- Build ---------------------------------------------------------------------------------
# Signing is done below, by hand: Xcode's automatic signing wants a Mac provisioning profile,
# which the team this project builds with doesn't have — and without one, iCloud and push have no
# entitlements to go with them. The published app has always run without iCloud sync (it reads
# what it was signed with and hides it), so the release is built that way on purpose.
echo "Building ${version} (${build})…"
if ! xcodebuild -project "$project" -scheme BetterYouTube -configuration Release BY_ICLOUD=NO \
        -destination 'generic/platform=macOS' -derivedDataPath "$work/DerivedData" \
        build CODE_SIGNING_ALLOWED=NO \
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
if [ "$built_version" != "$version" ]; then
    echo "The build carries $built_version and asks for $version: it ignored the version it was given." >&2
    exit 1
fi
if [ "$built_build" != "$build" ]; then
    echo "The build carries $built_build and asks for $build: it ignored the build number it was given." >&2
    exit 1
fi

# --- Sign ----------------------------------------------------------------------------------
settings="$(xcodebuild -project "$project" -scheme BetterYouTube -configuration Release \
    BY_ICLOUD=NO -sdk macosx -showBuildSettings 2>/dev/null)"
team="$(printf '%s\n' "$settings" | sed -n 's/^ *DEVELOPMENT_TEAM = //p' | head -1)"
entitlements_source="$root/BetterYouTube/$(printf '%s\n' "$settings" | sed -n 's/^ *CODE_SIGN_ENTITLEMENTS = //p' | head -1)"
bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")"

identity="${BY_MAC_SIGN_IDENTITY:-}"

# A runner has no keychain of yours to sign from: the Developer ID certificate arrives base64'd in
# BY_MAC_CERT_P12, with whatever BY_MAC_CERT_PASSWORD unlocks it, goes into a keychain of this run's
# own — one codesign can read without asking — and is deleted on the way out. A Mac that holds the
# identity in its login keychain sets neither and never comes here.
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
    # Both keychains stay searchable: Sparkle's tools are fetched and run from a plain directory,
    # and Xcode looks for signing material in the login keychain it finds.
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

# Apple notarizes Developer ID signatures only. With any other certificate the release goes out
# as it always did: signed, but Gatekeeper asks for a right-click → Open the first time.
if "$notarize" && [ "${identity#Developer ID Application:}" = "$identity" ]; then
    echo "Not notarizing: '$identity' is not a Developer ID Application certificate." >&2
    notarize=false
fi

# Nested code first: Sparkle's framework and its services, the Safari extension, then the app.
# `--deep` is what walks them in that order; Sparkle's own services are re-signed with our
# certificate, which its documentation allows outside an Archive/Export workflow.
sign_flags=(--force --deep --sign "$identity" --options runtime --entitlements "$entitlements")
# A secure timestamp, which notarization wants on every signature.
"$notarize" && sign_flags+=(--timestamp)
codesign "${sign_flags[@]}" "$app"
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
mkdir -p "$work/upload"
zip="$work/upload/$asset_name"
# `ditto` keeps the signature and the resource forks a .app needs; `zip -r` doesn't.
ditto -c -k --keepParent "$app" "$zip"

if "$notarize"; then
    echo "Submitting to Apple for notarization; this takes a few minutes…"
    # An App Store Connect key notarizes as well as it uploads, which is what a runner has:
    # BY_ASC_KEY_ID and BY_ASC_ISSUER with the .p8 itself, in BY_ASC_KEY_PATH or BY_ASC_KEY_P8.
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
        echo "Notarizing needs credentials: the '$notary_profile' keychain profile, or an App Store" >&2
        echo "Connect key in BY_ASC_KEY_ID, BY_ASC_ISSUER and BY_ASC_KEY_PATH (or BY_ASC_KEY_P8)." >&2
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
sparkle_version="$(python3 - "$root/BetterYouTube/BetterYouTube.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved" <<'PY'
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
# Sparkle's key lives in the login keychain when a Mac signs, and in BY_SPARKLE_PRIVATE_KEY when a
# runner does: sign_update reads a key file just as well, so nothing has to be in a keychain there.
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

url="https://github.com/atomtoto/Better-YouTube/releases/download/$tag/$asset_name"
published="$(date -u '+%a, %d %b %Y %H:%M:%S +0000')"

# --- Publish -------------------------------------------------------------------------------
if "$dry_run"; then
    echo
    echo "Dry run: nothing was uploaded or committed."
    echo "  app:   $zip"
    echo "  feed:  $url"
    echo "  version $built_build ($built_version), macOS $minimum_system"
    echo "  edSignature: $signature"
    exit 0
fi

echo "Uploading to release ${tag}…"
if gh release view "$tag" > /dev/null 2>&1; then
    gh release upload "$tag" "$zip" --clobber
else
    # No release yet: this creates the tag and the release, then the notes are edited on GitHub.
    gh release create "$tag" "$zip" --title "$tag" --generate-notes \
        --notes "Mac build, published by scripts/release-macos.sh."
fi

echo "Adding $tag to the appcast…"
python3 - "$appcast" "$built_build" "$built_version" "$minimum_system" "$url" "$signature" \
    "$length" "$published" "$tag" <<'PY'
import sys

path, build, version, minimum, url, signature, length, published, tag = sys.argv[1:]
marker = "\t\t<!-- The next release goes directly below this line. -->\n"
entry = f"""\t\t<item>
\t\t\t<title>Version {version}</title>
\t\t\t<pubDate>{published}</pubDate>
\t\t\t<sparkle:version>{build}</sparkle:version>
\t\t\t<sparkle:shortVersionString>{version}</sparkle:shortVersionString>
\t\t\t<sparkle:minimumSystemVersion>{minimum}</sparkle:minimumSystemVersion>
\t\t\t<sparkle:releaseNotesLink>https://github.com/atomtoto/Better-YouTube/releases/tag/{tag}</sparkle:releaseNotesLink>
\t\t\t<enclosure url="{url}" sparkle:edSignature="{signature}" length="{length}" type="application/octet-stream" />
\t\t</item>
"""

with open(path, encoding="utf-8") as handle:
    feed = handle.read()
if marker not in feed:
    sys.exit("docs/appcast.xml lost its marker line; restore it and retry.")
if url in feed:
    sys.exit(f"{tag} is already in the appcast.")
with open(path, "w", encoding="utf-8") as handle:
    handle.write(feed.replace(marker, marker + entry, 1))
PY

python3 -c "import xml.etree.ElementTree as ET, sys; ET.parse(sys.argv[1])" "$appcast"

git -C "$root" add "$appcast"
git -C "$root" commit -q -m "Publish $tag in the Mac appcast"
git -C "$root" push -q origin main

echo
echo "$tag published."
echo "  archive: $zip"
echo "  feed:    https://atomtoto.github.io/Better-YouTube/appcast.xml (live in a minute or two)"
echo "  notes:   https://github.com/atomtoto/Better-YouTube/releases/tag/$tag"
