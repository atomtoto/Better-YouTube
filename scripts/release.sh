#!/bin/bash
# Publishes a version in one command: settles the project's version, commits it, tags the commit,
# pushes both, and follows the workflow that publishes from the tag.
#
#   scripts/release.sh 1.6                 # the usual way to release
#   scripts/release.sh 1.6 --skip-checks   # the checks already ran
#   scripts/release.sh 1.6 --no-watch      # tag and leave, follow it on GitHub
#
# The tag is the version. The build carries it as MARKETING_VERSION and a UTC timestamp as
# CURRENT_PROJECT_VERSION, both stamped by the workflow: the values committed here are what a
# local build reports, and a published build carries its own, so a failed release is published
# again by re-running the workflow, with nothing to bump and no second tag. Apple refuses a build
# number it already has, and AltStore lists the build that was notarized, which is why the two
# are never the same number by accident.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
project="$root/BetterYouTube/BetterYouTube.xcodeproj/project.pbxproj"
workflow="Release"

usage() {
    echo "Usage: scripts/release.sh <version> [--skip-checks] [--no-watch]" >&2
}

version="${1:-}"
if [ -z "$version" ] || [ "${version#--}" != "$version" ]; then
    usage
    exit 2
fi
shift
checks=true
watch=true
while [ $# -gt 0 ]; do
    case "$1" in
        --skip-checks) checks=false ; shift ;;
        --no-watch) watch=false ; shift ;;
        *) echo "Unknown option '$1'." >&2; usage; exit 2 ;;
    esac
done
printf '%s\n' "$version" | grep -Eq '^[0-9]+(\.[0-9]+)+$' || {
    echo "'$version' is not a dotted number: 1.6 or 1.6.1, and the tag adds the v." >&2
    exit 2
}
tag="v$version"

cd "$root"
# The checks need Xcode; the tag does not. Anywhere else, --skip-checks is how a version is cut —
# the workflow's own verify job then refuses what a tag cannot publish.
if [ "$(uname -s)" != Darwin ] && "$checks"; then
    echo "The checks need macOS and Xcode. Pass --skip-checks to tag from here." >&2
    exit 2
fi
git fetch --quiet origin "+refs/heads/main:refs/remotes/origin/main"
[ "$(git rev-parse --abbrev-ref HEAD)" = main ] || { echo "Releases are published from main." >&2; exit 2; }
[ -z "$(git status --porcelain)" ] || {
    echo "Commit or stash your changes first: the version is committed here." >&2
    exit 2
}
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || {
    echo "main is not what origin has: pull, or push what is waiting." >&2
    exit 2
}
git rev-parse -q --verify "refs/tags/$tag" > /dev/null && {
    echo "$tag exists already: a version is published once." >&2
    exit 2
}
gh auth status > /dev/null 2>&1 || { echo "gh is not signed in: run gh auth login." >&2; exit 2; }
gh release view "$tag" > /dev/null 2>&1 && { echo "Release $tag exists already." >&2; exit 2; }

# The runner builds what these checks would have caught, but it can only say so 90 minutes later.
if "$checks"; then
    scripts/check-all.sh
fi
conclusion="$(gh run list --workflow Checks --branch main --limit 1 --json conclusion \
    --jq '.[0].conclusion // empty' 2> /dev/null || true)"
[ "$conclusion" = success ] || {
    echo "The last Checks run on main did not pass (${conclusion:-still running}): let it, or push the fix." >&2
    exit 2
}

echo "Setting $version in the project…"
perl -pi -e "s/((?:MARKETING|CURRENT_PROJECT)_VERSION = )[^;]+;/\${1}$version;/g" "$project"
for setting in MARKETING_VERSION CURRENT_PROJECT_VERSION; do
    grep -q "$setting = $version;" "$project" || {
        echo "The project still carries another $setting." >&2
        exit 1
    }
done

git add -- "$project"
git commit -q -m "Version $version"
if [ -n "$(git config user.signingkey || true)" ]; then
    git tag -s "$tag" -m "Version $version"
else
    git tag -a "$tag" -m "Version $version"
fi
git push -q origin main
git push -q origin "$tag"
echo "Pushed $tag."

"$watch" || exit 0

# A run on the Mac's runner waits for it: queued is the normal answer while that Mac is asleep.
run=""
for _ in 1 2 3 4 5 6 7 8 9 10; do
    run="$(gh run list --workflow "$workflow" --commit "$(git rev-parse HEAD)" --limit 1 \
        --json databaseId --jq '.[0].databaseId // empty' 2> /dev/null || true)"
    [ -n "$run" ] && break
    sleep 3
done
[ -n "$run" ] || { echo "$tag pushed; find its run with gh run list --workflow $workflow." >&2; exit 0; }

echo "Following https://github.com/$(git remote get-url origin | sed -e 's|.*github.com[:/]||' -e 's|\.git$||')/actions/runs/$run"
echo "  (a run stays queued until the Mac runner is online)"
if ! gh run watch "$run" --interval 20 --exit-status; then
    echo "The release failed:" >&2
    gh run view "$run" --log-failed >&2 || true
    exit 1
fi
echo "$tag published."
