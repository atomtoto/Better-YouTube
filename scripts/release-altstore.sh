#!/bin/bash
# Publishes an iPhone/iPad build through AltStore PAL, Apple's alternative marketplace route (EU,
# Japan, Brazil), instead of the App Store. Apple notarizes between the two halves, so this runs
# twice:
#
#   scripts/release-altstore.sh 1.5
#       archives, exports and uploads the build to App Store Connect for notarization, then stops.
#
#   scripts/release-altstore.sh 1.5 --adp-id <ADP ID>
#       once Apple has notarized it, downloads the Alternative Distribution Package (ADP) from
#       AltStore, hosts its files on the GitHub release v1.5, and adds the version to
#       docs/altstore-source.json, the source AltStore reads.
#
#   --dry-run           stop before anything is uploaded or committed
#   --notes "<text>"    what is new (optional for a first release, required after it)
#   --marketplace-id <id>  the app's Apple ID, once App Store Connect gives it one
#
# What has to be set up once, outside this script:
#
#   1. An App Store Connect record for atomtoto.BetterYouTube (the device bundle identifier), with
#      iCloud and push enabled on its App ID and the CloudKit schema deployed to production.
#   2. The app's Review Type set to "Notarization" (App Store Connect → the app → App Review).
#   3. AltStore PAL registered as an alternative marketplace: POST your Developer ID and e-mail to
#      https://api.altstore.io/register, then paste the token into App Store Connect →
#      Users and Access → Integrations → Marketplace, with this app selected and notifications on.
#   4. An App Store Connect API key for uploads, in the environment:
#        BY_ASC_KEY_ID=… BY_ASC_ISSUER=… (BY_ASC_KEY_PATH if the .p8 is not where altool looks)
#
# The build number has to differ for every upload Apple receives, and the AltStore source lists
# what the archive shipped: bump CURRENT_PROJECT_VERSION (and MARKETING_VERSION) in the project.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
project="$root/BetterYouTube/BetterYouTube.xcodeproj"
source_file="$root/docs/altstore-source.json"
repository="atomtoto/Better-YouTube"
altstore_api="https://api.altstore.io/adps"

usage() {
    echo "Usage: scripts/release-altstore.sh <version> [--adp-id <id>] [--marketplace-id <id>]" >&2
    echo "                                      [--notes <text>] [--dry-run]" >&2
}

version="${1:-}"
if [ -z "$version" ] || [ "${version#--}" != "$version" ]; then
    usage
    exit 2
fi
shift

adp_id=""
marketplace_id=""
notes=""
dry_run=false
while [ $# -gt 0 ]; do
    case "$1" in
        --adp-id|--marketplace-id)
            if [ $# -lt 2 ] || [ "${2#--}" != "$2" ]; then
                echo "$1 needs a value." >&2
                exit 2
            fi
            if [ "$1" = --adp-id ]; then adp_id="$2"; else marketplace_id="$2"; fi
            shift 2
            ;;
        --notes)
            if [ $# -lt 2 ]; then
                echo "--notes needs a value." >&2
                exit 2
            fi
            notes="$2"
            shift 2
            ;;
        --dry-run) dry_run=true; shift ;;
        *) echo "Unknown option '$1'." >&2; usage; exit 2 ;;
    esac
done

if [ "$(uname -s)" != Darwin ]; then
    echo "Releasing needs macOS and Xcode." >&2
    exit 2
fi

settings="$(xcodebuild -project "$project" -scheme BetterYouTube -configuration Release \
    -sdk iphoneos -showBuildSettings 2>/dev/null)"
project_version="$(printf '%s\n' "$settings" | sed -n 's/^ *MARKETING_VERSION = //p' | head -1)"
project_build="$(printf '%s\n' "$settings" | sed -n 's/^ *CURRENT_PROJECT_VERSION = //p' | head -1)"
if [ "$project_version" != "$version" ]; then
    echo "The project builds $project_version, not $version: bump MARKETING_VERSION first." >&2
    exit 2
fi

work="$root/build/altstore-$version"
tag="v$version"
tag_url_prefix="https://github.com/$repository/releases/download/$tag"

# --- Upload for notarization ----------------------------------------------------------------
if [ -z "$adp_id" ]; then
    key_id="${BY_ASC_KEY_ID:-}"
    issuer="${BY_ASC_ISSUER:-}"
    if ! "$dry_run"; then
        [ -n "$key_id" ] && [ -n "$issuer" ] || {
            echo "No App Store Connect API key: set BY_ASC_KEY_ID and BY_ASC_ISSUER." >&2
            echo "  App Store Connect → Users and Access → Integrations → App Store Connect API → Team Keys," >&2
            echo "  role App Manager; download AuthKey_<id>.p8 once." >&2
            exit 2
        }
    fi

    "$root/scripts/archive-ios.sh" --output "$work"
    ipa="$work/Better.YouTube-$version.ipa"
    [ -f "$ipa" ] || { echo "No .ipa at $ipa." >&2; exit 1; }

    if "$dry_run"; then
        echo
        echo "Dry run: nothing was uploaded. The build is at $ipa."
        exit 0
    fi

    echo
    echo "Uploading $ipa to App Store Connect…"
    upload=(--upload-app -f "$ipa" -t ios --api-key "$key_id" --api-issuer "$issuer")
    if [ -n "${BY_ASC_KEY_PATH:-}" ]; then
        upload+=(--p8-file-path "$BY_ASC_KEY_PATH")
    fi
    if ! xcrun altool "${upload[@]}" 2>&1 | tee "$work/upload.log"; then
        echo "Uploading failed. altool names the reason above; a missing app record and a build" >&2
        echo "number Apple already has are the two usual ones." >&2
        exit 1
    fi

    echo
    echo "Uploaded $version ($project_build). Apple notarizes it only once it is submitted for"
    echo "review, which is a review of its own:"
    echo "  App Store Connect → the app → the version → Add for Review → Submit"
    echo "Once it is notarized, App Store Connect shows an Alternative Distribution Package ID:"
    echo "  scripts/release-altstore.sh $version --adp-id <ADP ID>"
    exit 0
fi

# --- Publish the notarized package ----------------------------------------------------------
case "$adp_id" in
    *[!0-9]*) echo "The ADP ID is numeric; '$adp_id' is not." >&2; exit 2 ;;
esac

if ! "$dry_run"; then
    branch="$(git -C "$root" rev-parse --abbrev-ref HEAD)"
    [ "$branch" = main ] || { echo "Releases are published from main; this is '$branch'." >&2; exit 2; }
    [ -z "$(git -C "$root" status --porcelain)" ] || {
        echo "Commit or stash your changes first: the source is committed at the end." >&2
        exit 2
    }
    gh auth status > /dev/null 2>&1 || { echo "gh is not signed in: run gh auth login." >&2; exit 2; }
fi

rm -rf "$work"
mkdir -p "$work"

# The ADP is what Apple notarized. AltStore processes it once it has the marketplace
# notification, which takes a few minutes after the notarization is accepted.
echo "Asking AltStore for ADP ${adp_id}…"
wait_seconds="${BY_ADP_WAIT:-900}"
started=$SECONDS
download_url=""
while :; do
    status_json="$work/adp-status.json"
    if ! curl -fsS "$altstore_api/$adp_id" -o "$status_json"; then
        echo "AltStore does not know ADP $adp_id (yet). Check the ID and try again." >&2
        exit 1
    fi
    pair="$(python3 - "$status_json" <<'PY'
import json, sys
entry = json.load(open(sys.argv[1]))
print(f"{entry.get('status', 'unknown')}\t{entry.get('downloadURL') or ''}")
PY
)"
    status="${pair%%$'\t'*}"
    download_url="${pair#*$'\t'}"
    if [ -n "$download_url" ]; then
        break
    fi
    case "$status" in
        *fail*|*Fail*|*error*|*Error*)
            echo "AltStore could not process ADP $adp_id: $status" >&2
            exit 1
            ;;
    esac
    if [ $((SECONDS - started)) -ge "$wait_seconds" ]; then
        echo "Still '$status' after ${wait_seconds}s. Nothing was published; run this again once it" >&2
        echo "is ready (BY_ADP_WAIT changes the wait)." >&2
        exit 1
    fi
    sleep 30
done

echo "Downloading the package…"
download="$work/adp-download"
curl -fL "$download_url" -o "$download"
adp="$work/adp"
mkdir -p "$adp"
if unzip -tq "$download" > /dev/null 2>&1; then
    unzip -q "$download" -d "$adp"
else
    echo "The download is not a zip archive. AltStore answered $download_url; see its content at" >&2
    echo "  $download" >&2
    exit 1
fi

manifest="$(find "$adp" -name manifest.json -type f -print -quit)"
[ -n "$manifest" ] || { echo "The package has no manifest.json." >&2; exit 1; }
adp_root="$(dirname "$manifest")"
[ -f "$adp_root/signature" ] || { echo "The package has no signature." >&2; exit 1; }
variant="$(find "$adp_root" -name '*.ipa' -type f -print -quit)"
[ -n "$variant" ] || { echo "The package has no .ipa." >&2; exit 1; }

files=()
while IFS= read -r file; do
    files+=("$file")
done < <(find "$adp_root" -type f -not -name '.*' -not -path '*/__MACOSX/*' | sort)

# GitHub releases keep a flat set of assets, and this is what AltStore's assetURLs maps back onto
# the package's own layout: manifest.json → manifest, variant/<uuid>.ipa → <uuid>.
assets_json="$(python3 - "$tag" "${files[@]}" <<'PY'
import json, os, sys
tag, *files = sys.argv[1:]
base = f"https://github.com/atomtoto/Better-YouTube/releases/download/{tag}"
assets = {}
for path in files:
    name = os.path.basename(path)
    key = os.path.splitext(name)[0]
    if key in assets:
        sys.exit(f"Two files in the package are named {name}; GitHub releases cannot hold both.")
    assets[key] = f"{base}/{name}"
print(json.dumps(assets))
PY
)"
manifest_url="$tag_url_prefix/manifest.json"

# An app without its Apple ID cannot be installed from AltStore at all: say so before the source
# is rewritten, rather than after, with the working tree dirty.
listed_id="$(python3 - "$source_file" <<'PY'
import json, sys
source = json.load(open(sys.argv[1]))
apps = source.get("apps") or [{}]
print(apps[0].get("marketplaceID", ""))
PY
)"
if [ -z "$marketplace_id" ] && [ -z "$listed_id" ]; then
    echo "No Apple ID in the source yet: pass --marketplace-id <the app's Apple ID>." >&2
    echo "It is the number under App Information in App Store Connect." >&2
    exit 2
fi

entry_source="$source_file"
if "$dry_run"; then
    entry_source="$work/altstore-source.json"
    cp "$source_file" "$entry_source"
fi

echo "Adding $version to the AltStore source…"
arguments=(--source "$entry_source" --adp "$adp" --manifest-url "$manifest_url" \
    --asset-urls "$assets_json")
[ -n "$notes" ] && arguments+=(--notes "$notes")
[ -n "$marketplace_id" ] && arguments+=(--marketplace-id "$marketplace_id")
python3 "$root/scripts/altstore-entry.py" "${arguments[@]}"
python3 "$root/scripts/check-altstore-source.py" --source "$entry_source" --publishable

if "$dry_run"; then
    echo
    echo "Dry run: nothing was uploaded or committed."
    echo "  package:  $manifest_url"
    echo "  source:   $entry_source"
    exit 0
fi

echo "Uploading the package to release ${tag}…"
if ! gh release view "$tag" > /dev/null 2>&1; then
    gh release create "$tag" --title "$tag" --generate-notes \
        --notes "iPhone and iPad build, published by scripts/release-altstore.sh."
fi
gh release upload "$tag" "${files[@]}" --clobber

git -C "$root" add "$source_file"
git -C "$root" commit -q -m "Publish $tag on AltStore PAL"
git -C "$root" push -q origin main

echo
echo "$tag published on AltStore PAL."
echo "  source:  https://atomtoto.github.io/$repository/altstore-source.json"
echo "  package: $manifest_url"
echo "  notes:   https://github.com/$repository/releases/tag/$tag"
echo "Users add the source once, in AltStore PAL → Sources → +."
