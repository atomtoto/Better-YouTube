#!/bin/sh
# Xcode Cloud: settle the signing capabilities before the build reads them, so a TestFlight or a
# macOS distribution build keeps iCloud. A runner has no Xcode preferences for
# scripts/detect-signing.sh to read, and what it signs comes from an App Store Connect record — a
# paid team — so the answer there is YES; BY_SIGNING_ICLOUD=NO in a workflow's environment turns it
# off for a build that must not have it.
#
# Xcode Cloud runs this from ci_scripts/, next to the Xcode project — the only place it looks —
# before the build starts and whatever the scheme's own pre-action does.
set -eu

root="${CI_PRIMARY_REPOSITORY_PATH:-$(cd "$(dirname "$0")/../.." && pwd)}"
sh "$root/scripts/detect-signing.sh"
