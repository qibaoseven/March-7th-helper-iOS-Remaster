#!/bin/bash
# Commit a result directory to a dedicated orphan branch using GitHub Actions token.
set -euo pipefail
BRANCH="$1"
SRC="$2"
TMP="$(mktemp -d)"
cp -a "$SRC"/. "$TMP"/
cd "$TMP"
git init -q
git checkout -q -b "$BRANCH"
git config user.name "ci-bot"
git config user.email "ci-bot@users.noreply.github.com"
git add -A
git commit -q -m "CI result: $BRANCH $(date -u +%FT%TZ)"
git push -q --force "https://x-access-token:${GH_TOKEN}@github.com/${GITHUB_REPOSITORY}.git" "HEAD:refs/heads/${BRANCH}"
echo "Pushed result to $BRANCH"
