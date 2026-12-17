#!/bin/bash
# Refuses a tag the Release workflow could not publish, in seconds instead of after a Mac build:
#
#   scripts/verify-release.sh 1.6
#
# The shape of the version, the tag on the commit main points at, nothing published under that
# tag yet, and no entry for it in the Mac appcast. It needs git, gh and nothing of Xcode, so the
# workflow runs it on a hosted runner before it takes the Mac.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
version="${1:-}"
if [ -z "$version" ] || [ "${version#--}" != "$version" ]; then
    echo "Usage: scripts/verify-release.sh <version>" >&2
    exit 2
fi
tag="v$version"

fail() { echo "$*" >&2; exit 1; }

printf '%s\n' "$version" | grep -Eq '^[0-9]+(\.[0-9]+)+$' || {
    fail "'$version' is not a dotted number. Versions are 1.6 or 1.6.1, and the tag adds the v."
}

cd "$root"
# Both refs, whatever the checkout was: a tag push checks the tag out, a re-run from main has only
# the branch.
git fetch --quiet origin "+refs/tags/$tag:refs/tags/$tag" 2> /dev/null || true
git fetch --quiet origin "+refs/heads/main:refs/remotes/origin/main"

git rev-parse -q --verify "refs/tags/$tag" > /dev/null || {
    fail "No $tag. scripts/release.sh tags the version it publishes; push that tag."
}
commit="$(git rev-parse "refs/tags/$tag^{commit}")"
tip="$(git rev-parse origin/main)"
if [ "$commit" != "$tip" ]; then
    fail "$tag is $(git rev-parse --short "$commit"), not the tip of main ($(git rev-parse --short "$tip")). Releases are published from the commit main points at."
fi

# The Mac half writes its appcast entry and pushes it onto main; the iOS half hosts its IPA on the
# same release. Either one already there means this version was published.
grep -qF "/releases/download/$tag/" docs/appcast.xml && {
    fail "$tag is in docs/appcast.xml already: the Mac app offered it."
}
if command -v gh > /dev/null; then
    gh release view "$tag" > /dev/null 2>&1 && fail "Release $tag exists already."
fi

echo "$tag can be published."
