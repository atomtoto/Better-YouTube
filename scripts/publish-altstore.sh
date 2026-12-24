#!/bin/bash
# Publishes on AltStore PAL the iPhone build Apple notarized: downloads its Alternative Distribution
# Package (ADP) from AltStore, attaches its files to the version's GitHub release, and lists the
# version in docs/altstore-source.json, which the caller commits. The AltStore PAL workflow runs
# it every hour: until Apple accepts a version the source doesn't list yet, it does nothing.
#
#   scripts/publish-altstore.sh                              # the newest version Apple accepted
#   scripts/publish-altstore.sh --version 1.6 --adp-id <id>  # the ID App Store Connect shows
#   --wait <seconds>   wait that long for AltStore to process the package (default: no wait)
#   --dry-run          download and check, upload nothing; the source is written under build/
#
# Without --adp-id it asks App Store Connect (scripts/asc.py, the BY_ASC_* key). It needs gh with
# write access to the releases. The notes come from the GitHub release, edited or not.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
source_file="$root/docs/altstore-source.json"
repository="atomtoto/Better-YouTube"
altstore_api="https://api.altstore.io/adps"

usage() {
    echo "Usage: scripts/publish-altstore.sh [--version <version> --adp-id <id>] [--wait <seconds>] [--dry-run]" >&2
}

version=""
adp_id=""
wait_seconds=0
dry_run=false
while [ $# -gt 0 ]; do
    case "$1" in
        --version|--adp-id|--wait)
            if [ $# -lt 2 ] || [ "${2#--}" != "$2" ]; then usage; exit 2; fi
            case "$1" in
                --version) version="$2" ;;
                --adp-id) adp_id="$2" ;;
                --wait) wait_seconds="$2" ;;
            esac
            shift 2
            ;;
        --dry-run) dry_run=true; shift ;;
        *) echo "Unknown option '$1'." >&2; usage; exit 2 ;;
    esac
done
if [ -n "$adp_id" ] && [ -z "$version" ]; then
    echo "--adp-id needs --version: the release the package belongs to." >&2
    exit 2
fi

# Tells the workflow what happened, and stops here: nothing to do is not a failure.
finish() {
    echo "$1"
    if [ -n "${GITHUB_OUTPUT:-}" ]; then
        echo "published=$2" >> "$GITHUB_OUTPUT"
        echo "version=$version" >> "$GITHUB_OUTPUT"
    fi
    exit 0
}

# --- Which version --------------------------------------------------------------------------
if [ -z "$adp_id" ]; then
    found="$(python3 "$root/scripts/asc.py" adp ${version:+--version "$version"})"
    [ "$found" != null ] || finish "Apple has not accepted a version for alternative distribution yet." false
    version="$(printf '%s' "$found" | python3 -c 'import json, sys; print(json.load(sys.stdin)["version"])')"
    adp_id="$(printf '%s' "$found" | python3 -c 'import json, sys; print(json.load(sys.stdin)["adpId"])')"
fi
tag="v$version"
echo "Version $version, package $adp_id."

listed="$(python3 - "$source_file" "$version" <<'PY'
import json, sys
source = json.load(open(sys.argv[1], encoding="utf-8"))
versions = (source.get("apps") or [{}])[0].get("versions") or []
print("yes" if any(entry.get("version") == sys.argv[2] for entry in versions) else "no")
PY
)"
[ "$listed" = no ] || finish "$version is already on AltStore PAL." false

release="$(gh release view "$tag" --repo "$repository" --json isDraft,body 2> /dev/null || true)"
# The Release workflow makes the release last: Apple can accept the version before it exists.
[ -n "$release" ] || finish "There is no GitHub release $tag yet to host the package: the Release workflow makes it." false
if [ "$(printf '%s' "$release" | python3 -c 'import json, sys; print(json.load(sys.stdin)["isDraft"])')" = True ]; then
    finish "Release $tag is still a draft: its files can't be downloaded yet. Publish it first." false
fi

# --- The package ----------------------------------------------------------------------------
work="$root/build/altstore-$version"
rm -rf "$work"
mkdir -p "$work"

# AltStore processes a package once App Store Connect notifies it; asking for it does the same
# when the notification never came.
started=$SECONDS
requested=false
download_url=""
failed_at=""  # when the failure a new request is meant to replace was recorded
note=""
request_processing() {
    requested=true
    curl -fsS -X POST -H 'Content-Type: application/json' \
        --data "{\"adpID\": \"$adp_id\"}" "$altstore_api" > /dev/null
}
while :; do
    code="$(curl -sS -o "$work/adp.json" -w '%{http_code}' "$altstore_api/$adp_id" || echo 000)"
    status="unknown"
    if [ "$code" = 200 ]; then
        fields="$(python3 - "$work/adp.json" <<'PY'
import json, sys
entry = json.load(open(sys.argv[1]))
for key in ("status", "downloadURL", "updated", "note"):
    print(" ".join(str(entry.get(key) or "").split()))
PY
)"
        { read -r status; read -r download_url; read -r updated; read -r note; } <<< "$fields" || true
        status="${status:-unknown}"
        [ -z "$download_url" ] || break
        case "$status" in
            *fail*|*Fail*|*FAIL*|*error*|*Error*|*ERROR*)
                failure="AltStore could not process package $adp_id: $status${note:+. $note}"
                if ! "$requested"; then
                    # AltStore keeps a failure on record: only a new request clears it, once what
                    # it complained about is fixed. Wait for the answer, so a run that still
                    # fails says so.
                    echo "$failure"
                    echo "Asking AltStore to process it again."
                    failed_at="$updated"
                    request_processing || { echo "$failure" >&2; exit 1; }
                    [ "$wait_seconds" -ge 300 ] || wait_seconds=$((SECONDS - started + 300))
                elif [ "$updated" != "$failed_at" ] || [ $((SECONDS - started)) -ge "$wait_seconds" ]; then
                    echo "$failure" >&2
                    exit 1
                fi
                ;;
        esac
    elif [ "$code" = 404 ] && ! "$requested"; then
        echo "AltStore doesn't have package $adp_id yet: asking it to process it."
        request_processing || echo "AltStore refused the request; the next run tries again." >&2
        status="requested"
    fi
    if [ $((SECONDS - started)) -ge "$wait_seconds" ]; then
        finish "AltStore is still processing $version ($status); the next run publishes it." false
    fi
    sleep "${BY_ADP_POLL_SECONDS:-30}"
done

echo "Downloading the package…"
curl -fsSL "$download_url" -o "$work/adp.zip"
adp="$work/adp"
python3 - "$work/adp.zip" "$adp" <<'PY'
import pathlib, sys, zipfile
archive, into = sys.argv[1], pathlib.Path(sys.argv[2])
try:
    with zipfile.ZipFile(archive) as package:
        root = into.resolve()
        for member in package.infolist():
            target = (into / member.filename).resolve()
            if target != root and root not in target.parents:
                sys.exit(f"The package has an entry outside its folder: {member.filename}")
        package.extractall(into)
except zipfile.BadZipFile:
    sys.exit("AltStore's download is not a zip archive.")
PY

manifest="$(find "$adp" -name manifest.json -type f -not -path '*/__MACOSX/*' -print -quit)"
[ -n "$manifest" ] || { echo "The package has no manifest.json." >&2; exit 1; }
adp_root="$(dirname "$manifest")"
[ -f "$adp_root/signature" ] || { echo "The package has no signature." >&2; exit 1; }

files=()
while IFS= read -r file; do
    files+=("$file")
done < <(find "$adp_root" -type f -not -name '.*' -not -path '*/__MACOSX/*' | sort)

# A release keeps a flat set of files; assetURLs is how AltStore maps them back onto the package's
# own layout: manifest.json → manifest, variant/<uuid>.ipa → <uuid>.
assets_json="$(python3 - "$tag" "${files[@]}" <<'PY'
import json, os, sys
tag, *files = sys.argv[1:]
base = f"https://github.com/atomtoto/Better-YouTube/releases/download/{tag}"
assets = {}
for path in files:
    name = os.path.basename(path)
    key = os.path.splitext(name)[0]
    if key in assets:
        sys.exit(f"Two files in the package are named {name}; a GitHub release cannot hold both.")
    assets[key] = f"{base}/{name}"
print(json.dumps(assets))
PY
)"

# The release notes as users read them on GitHub, without the parts that only make sense there.
notes="$(printf '%s' "$release" | python3 -c '
import json, re, sys
body = json.load(sys.stdin)["body"] or ""
body = re.sub(r"<!--.*?-->", "", body, flags=re.S)
lines = [line.rstrip() for line in body.splitlines()
         if not line.startswith("**Full Changelog**")]
text = "\n".join(re.sub(r"^#+\s*", "", line) for line in lines).strip()
print(text[:3000] or "Bug fixes and improvements.")
')"

entry_source="$source_file"
if "$dry_run"; then
    entry_source="$work/altstore-source.json"
    cp "$source_file" "$entry_source"
fi
python3 "$root/scripts/altstore-entry.py" --source "$entry_source" --adp "$adp" \
    --manifest-url "https://github.com/$repository/releases/download/$tag/manifest.json" \
    --asset-urls "$assets_json" --notes "$notes"
python3 "$root/scripts/check-altstore-source.py" --source "$entry_source" --publishable

if "$dry_run"; then
    finish "Dry run: nothing was uploaded. The source is at $entry_source." false
fi

echo "Attaching the package to release ${tag}…"
gh release upload "$tag" "${files[@]}" --repo "$repository" --clobber
finish "$version is ready for AltStore PAL: commit docs/altstore-source.json to publish it." true
