#!/bin/bash
# Commits files a workflow rewrote (the appcast, the AltStore source) and pushes them to main,
# replaying the commit on top of whatever landed on main in the meantime.
#
#   scripts/commit-to-main.sh "Publish v1.6 in the Mac appcast" docs/appcast.xml
#
# Nothing to commit is not an error: a re-run finds its change already there.
set -euo pipefail

message="${1:-}"
shift || true
[ -n "$message" ] && [ $# -gt 0 ] || {
    echo "Usage: scripts/commit-to-main.sh <message> <path>…" >&2
    exit 2
}

cd "$(dirname "$0")/.."
git config user.name > /dev/null || git config user.name "github-actions[bot]"
git config user.email > /dev/null || git config user.email "41898282+github-actions[bot]@users.noreply.github.com"

git add -- "$@"
if git diff --cached --quiet; then
    echo "Nothing to commit: $* already up to date."
    exit 0
fi
git commit -q -m "$message"

for attempt in 1 2 3 4 5; do
    if git push -q origin HEAD:refs/heads/main; then
        echo "Pushed: $message"
        # GitHub Pages, which serves both feeds, doesn't build for a push made with a workflow's
        # GITHUB_TOKEN: the file would stay offline until someone else pushed to main.
        if [ "${GITHUB_ACTIONS:-}" = true ]; then
            gh api -X POST "repos/$GITHUB_REPOSITORY/pages/builds" --silent \
                || echo "::warning::GitHub Pages didn't start a build: $* goes online with the next push to main."
        fi
        exit 0
    fi
    echo "main moved; replaying the commit on top of it (attempt $attempt)…" >&2
    sleep $((attempt * 3))
    git fetch -q origin main
    git rebase -q FETCH_HEAD
done
echo "Could not push to main." >&2
exit 1
