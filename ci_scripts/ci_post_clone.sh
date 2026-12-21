#!/bin/sh
# Xcode Cloud, right after the clone: stamps the version and the build number this build carries.
#
#   - a build of a v* tag (the Release workflow) carries the tag's version: v1.6 → 1.6;
#   - any other build (TestFlight) carries the version main is heading for, the last tag with its
#     minor number + 1 (scripts/next-version.sh): Apple takes no new build for a version it accepted;
#   - every build carries Xcode Cloud's own build number, the one App Store Connect shows.
#
# Only the project file of this throwaway clone is rewritten: nothing is committed, and no version
# is ever bumped by hand.
set -eu

repository="${CI_PRIMARY_REPOSITORY_PATH:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$repository"
project="BetterYouTube/BetterYouTube.xcodeproj/project.pbxproj"

# The version comes from the tags, which a clone may lack.
git fetch --quiet --tags origin 2> /dev/null \
    || git fetch --quiet --tags https://github.com/atomtoto/Better-YouTube.git 2> /dev/null \
    || echo "warning: could not fetch the tags; the version is worked out from the ones here." >&2

case "${CI_TAG:-}" in
    "") version="$(scripts/next-version.sh minor)" ;;
    v[0-9]*) version="${CI_TAG#v}" ;;
    *) echo "The tag '$CI_TAG' is not a version like v1.6: releases are tagged v<version>." >&2; exit 1 ;;
esac
build="${CI_BUILD_NUMBER:?Xcode Cloud sets CI_BUILD_NUMBER}"
printf '%s\n' "$version" | grep -Eq '^[0-9]+(\.[0-9]+){1,2}$' || {
    echo "'$version' is not a version." >&2
    exit 1
}

perl -pi -e "s/(MARKETING_VERSION = )[^;]+;/\${1}$version;/g; s/(CURRENT_PROJECT_VERSION = )[^;]+;/\${1}$build;/g" "$project"
if grep -E '(MARKETING_VERSION|CURRENT_PROJECT_VERSION) = ' "$project" \
        | grep -vqE "MARKETING_VERSION = $version;|CURRENT_PROJECT_VERSION = $build;"; then
    echo "The project still carries another version or build number." >&2
    exit 1
fi
echo "Building version $version ($build)."
