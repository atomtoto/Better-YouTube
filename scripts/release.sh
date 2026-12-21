#!/bin/bash
# Starts the Release workflow from a terminal and follows it — the same as Actions → Release →
# Run workflow. The version is worked out from the last tag; nothing is committed here.
#
#   scripts/release.sh                    # minor: 1.6 → 1.7
#   scripts/release.sh patch              # 1.6 → 1.6.1
#   scripts/release.sh major --notes "…"  # 1.6 → 2.0, with what's new
#
# A TestFlight build alone is `gh workflow run testflight.yml`, or Xcode Cloud's Start Build.
set -euo pipefail

bump=minor
notes=""
while [ $# -gt 0 ]; do
    case "$1" in
        major|minor|patch) bump="$1"; shift ;;
        --notes)
            [ $# -ge 2 ] || { echo "--notes needs a value." >&2; exit 2; }
            notes="$2"; shift 2 ;;
        *) echo "Usage: scripts/release.sh [major|minor|patch] [--notes <text>]" >&2; exit 2 ;;
    esac
done

cd "$(dirname "$0")/.."
gh auth status > /dev/null 2>&1 || { echo "gh is not signed in: run gh auth login." >&2; exit 2; }
git fetch --quiet --tags origin
echo "Releasing $(scripts/next-version.sh "$bump") from origin/main…"
before="$(gh run list --workflow release.yml --limit 1 --json databaseId --jq '.[0].databaseId // empty' || true)"
gh workflow run release.yml --ref main -f bump="$bump" -f notes="$notes"

run=""
for _ in $(seq 1 20); do
    run="$(gh run list --workflow release.yml --limit 1 --json databaseId --jq '.[0].databaseId // empty' || true)"
    [ -n "$run" ] && [ "$run" != "$before" ] && break
    run=""
    sleep 3
done
[ -n "$run" ] || { echo "Started; follow it with gh run list --workflow release.yml." >&2; exit 0; }
gh run watch "$run" --interval 30 --exit-status
