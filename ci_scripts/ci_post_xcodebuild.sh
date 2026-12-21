#!/bin/sh
# Xcode Cloud, after each xcodebuild action. On an iOS archive that succeeded:
#
#   1. checks that the build headed for TestFlight is signed the way a release has to be — for
#      distribution, with push for production and the iCloud container (a runner once signed it
#      without, DEVELOPMENT.md → Signing). A failure here stops the build before TestFlight;
#   2. writes the "What to Test" notes TestFlight shows: the commits since the last release;
#   3. on a release (a build of a v* tag), attaches the Ad Hoc IPA to that tag's GitHub release as
#      Better.YouTube.ipa, with the token in the workflow's BY_GITHUB_TOKEN secret. A failed upload
#      doesn't stop TestFlight: the Release workflow on GitHub notices the missing file and says so.
set -eu

[ "${CI_XCODEBUILD_ACTION:-}" = archive ] || exit 0
[ "${CI_PRODUCT_PLATFORM:-}" = iOS ] || exit 0
[ "${CI_XCODEBUILD_EXIT_CODE:-1}" = 0 ] || exit 0

repository="${CI_PRIMARY_REPOSITORY_PATH:-$(cd "$(dirname "$0")/.." && pwd)}"
github_repository="${BY_GITHUB_REPOSITORY:-atomtoto/Better-YouTube}"
work="${TMPDIR:-/tmp}/betteryoutube-post-xcodebuild"
rm -rf "$work"
mkdir -p "$work"

ipa_in() {
    [ -n "${1:-}" ] && [ -d "$1" ] || return 0
    find "$1" -name '*.ipa' -type f -print | head -1
}

# --- 1. The signature ------------------------------------------------------------------------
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

# --- 2. What to Test ---------------------------------------------------------------------------
# TestFlight reads it from a TestFlight folder beside the Xcode project.
notes_folder="$repository/BetterYouTube/TestFlight"
mkdir -p "$notes_folder"
cd "$repository"
previous="$(git describe --tags --abbrev=0 --match 'v[0-9]*' HEAD^ 2> /dev/null || true)"
range="HEAD"
[ -z "$previous" ] || range="$previous..HEAD"
{
    if [ -n "$previous" ]; then echo "Changes since $previous:"; else echo "Latest changes:"; fi
    git log --no-merges --format='- %s' -n 40 "$range" 2> /dev/null | grep -v '^- Publish v' || true
} | cut -c1-200 | head -c 3900 > "$notes_folder/WhatToTest.en-US.txt"

# --- 3. The Ad Hoc IPA, on a release -------------------------------------------------------------
case "${CI_TAG:-}" in
    v[0-9]*) ;;
    *) exit 0 ;;
esac
ad_hoc_ipa="$(ipa_in "${CI_AD_HOC_SIGNED_APP_PATH:-}")"
if [ -z "$ad_hoc_ipa" ]; then
    echo "error: Xcode Cloud made no Ad Hoc export, so GitHub gets no IPA. It needs devices registered" >&2
    echo "       in the developer account (developer.apple.com → Devices)." >&2
    exit 0
fi
if [ -z "${BY_GITHUB_TOKEN:-}" ]; then
    echo "error: no BY_GITHUB_TOKEN secret in this Xcode Cloud workflow: the IPA stays here." >&2
    exit 0
fi
if ! python3 - "$ad_hoc_ipa" "$CI_TAG" "$github_repository" <<'PY'
import json, os, sys, time, urllib.error, urllib.request

ipa, tag, repository = sys.argv[1:]
name = "Better.YouTube.ipa"
headers = {
    "Authorization": f"Bearer {os.environ['BY_GITHUB_TOKEN']}",
    "Accept": "application/vnd.github+json",
    "X-GitHub-Api-Version": "2022-11-28",
}

def call(method, url, data=None, content_type=None):
    request = urllib.request.Request(url, data=data, method=method, headers=headers)
    if content_type:
        request.add_header("Content-Type", content_type)
    with urllib.request.urlopen(request, timeout=300) as response:
        body = response.read()
        return json.loads(body) if body else None

# The Release workflow creates the draft right after the tag: allow it a few minutes.
release = None
for _ in range(20):
    releases = call("GET", f"https://api.github.com/repos/{repository}/releases?per_page=30")
    release = next((item for item in releases if item["tag_name"] == tag), None)
    if release:
        break
    time.sleep(30)
if not release:
    sys.exit(f"No GitHub release for {tag}.")
for asset in release["assets"]:
    if asset["name"] == name:
        call("DELETE", asset["url"])
with open(ipa, "rb") as handle:
    data = handle.read()
call("POST", f"https://uploads.github.com/repos/{repository}/releases/{release['id']}/assets?name={name}",
     data, "application/octet-stream")
print(f"Attached {name} ({len(data)} bytes) to {tag}.")
PY
then
    echo "error: the Ad Hoc IPA could not be attached to the GitHub release $CI_TAG." >&2
fi
