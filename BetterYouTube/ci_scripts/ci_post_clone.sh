#!/bin/sh
# Xcode Cloud, right after the clone: stamps the version and the build number this build carries.
#
#   - GitHub's TestFlight and Release workflows start every build by pushing a temporary tag,
#     ci/v<version>/<run>, deleted once the build is done: the version comes from it
#     (ci/v1.6/123-1 → 1.6);
#   - a build started some other way (Start Build in Xcode) carries the version main is heading
#     for, the last v* tag with its minor number + 1 (scripts/next-version.sh);
#   - every build carries Xcode Cloud's own build number, the one App Store Connect shows.
#
# Only the project file of this throwaway clone is rewritten: nothing is committed. Xcode Cloud only
# looks for ci_scripts/ next to the Xcode project: anywhere else none of these scripts run, and the
# build goes out with whatever version the project file says.
set -eu

repository="${CI_PRIMARY_REPOSITORY_PATH:-$(cd "$(dirname "$0")/../.." && pwd)}"
cd "$repository"
project="BetterYouTube/BetterYouTube.xcodeproj/project.pbxproj"

case "${CI_TAG:-}" in
    ci/v*/*)
        version="${CI_TAG#ci/v}"
        version="${version%%/*}"
        ;;
    *)
        # The version comes from the tags, which a clone may lack.
        git fetch --quiet --tags origin 2> /dev/null \
            || git fetch --quiet --tags https://github.com/atomtoto/Better-YouTube.git 2> /dev/null \
            || echo "warning: could not fetch the tags; the version is worked out from the ones here." >&2
        version="$(scripts/next-version.sh minor)"
        echo "Not started by GitHub (${CI_TAG:-no tag}): building the next version."
        ;;
esac
build="${CI_BUILD_NUMBER:?Xcode Cloud sets CI_BUILD_NUMBER}"
printf '%s\n' "$version" | grep -Eq '^[0-9]+(\.[0-9]+){1,2}$' || {
    echo "error: '$version' (from ${CI_TAG:-the tags}) is not a version like 1.6." >&2
    exit 1
}

perl -pi -e "s/(MARKETING_VERSION = )[^;]+;/\${1}$version;/g; s/(CURRENT_PROJECT_VERSION = )[^;]+;/\${1}$build;/g" "$project"
if grep -E '(MARKETING_VERSION|CURRENT_PROJECT_VERSION) = ' "$project" \
        | grep -vqE "MARKETING_VERSION = $version;|CURRENT_PROJECT_VERSION = $build;"; then
    echo "error: the project still carries another version or build number." >&2
    exit 1
fi
echo "Building version $version ($build)."
