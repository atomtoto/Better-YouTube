#!/bin/bash
# Prints a version worked out from the release tags (v1.5, v1.6.1…): the one in the project file only
# shows in builds made by hand.
#
#   scripts/next-version.sh             # the version main is heading for: the last tag, minor + 1
#   scripts/next-version.sh patch       # 1.6 → 1.6.1
#   scripts/next-version.sh minor       # 1.6 → 1.7, 1.6.1 → 1.7
#   scripts/next-version.sh major       # 1.6 → 2.0
#   scripts/next-version.sh --current   # the last tag itself
#
# It serves the builds Xcode Cloud starts without GitHub (ci_post_clone.sh), which carry the version
# being prepared: Apple takes no new build for a version it already accepted. The Release and
# TestFlight workflows count the same way, from the last version Apple approved if it is higher.
set -euo pipefail

bump="${1:-minor}"
case "$bump" in
    major|minor|patch|--current) ;;
    *) echo "Usage: scripts/next-version.sh [major|minor|patch|--current]" >&2; exit 2 ;;
esac

cd "$(dirname "$0")/.."
# git's own version sort puts v1.10 after v1.9; anything that isn't a plain dotted number is
# skipped rather than guessed at.
current="$(git tag -l 'v*' --sort=-v:refname | sed -n 's/^v\([0-9]*\.[0-9]*\(\.[0-9]*\)\{0,1\}\)$/\1/p' | head -1)"
current="${current:-0.0}"

if [ "$bump" = --current ]; then
    echo "$current"
    exit 0
fi

IFS=. read -r major minor patch <<< "$current"
case "$bump" in
    major) echo "$((major + 1)).0" ;;
    minor) echo "$major.$((minor + 1))" ;;
    patch) echo "$major.$minor.$((${patch:-0} + 1))" ;;
esac
