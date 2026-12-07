#!/bin/bash
# Publishes a built app as a GitHub release that installed copies (yours and the people you share
# with) pick up through their "Check for Updates". Called by ./build.sh --publish.
# Usage: scripts/publish-release.sh <path/App.app> <short-version> <build-number> <owner/repo>
set -euo pipefail
APP="$1"; SHORT="$2"; BUILD="$3"; REPO="$4"
NAME="$(basename "$APP" .app)"
TAG="v$SHORT-b$BUILD"

command -v gh >/dev/null || { echo "Install the GitHub CLI first:  brew install gh"; exit 1; }
gh auth status >/dev/null 2>&1 || { echo "Sign in to GitHub first:  gh auth login"; exit 1; }
if [[ -n "$(git status --porcelain)" ]]; then
    echo "Commit your changes before publishing (git status shows uncommitted work)."; exit 1
fi

git push -q origin HEAD

WORK="$(mktemp -d)"
ZIP="$WORK/$(echo "$NAME" | tr -cd '[:alnum:]-').zip"
ditto -c -k --keepParent "$APP" "$ZIP"

# Release notes: commit subjects since the previous release.
PREV_TAG="$(gh release view --repo "$REPO" --json tagName -q .tagName 2>/dev/null || true)"
PREV_SHA=""
if [[ -n "$PREV_TAG" ]]; then PREV_SHA="$(gh api "repos/$REPO/commits/$PREV_TAG" -q .sha 2>/dev/null || true)"; fi
if [[ -n "$PREV_SHA" ]] && git cat-file -e "$PREV_SHA" 2>/dev/null; then
    NOTES="$(git log --pretty='- %s' "$PREV_SHA"..HEAD)"
else
    NOTES="$(git log -5 --pretty='- %s')"
fi
[[ -n "$NOTES" ]] || NOTES="- Rebuilt"

gh release create "$TAG" "$ZIP" --repo "$REPO" --target "$(git rev-parse HEAD)" \
    --title "$NAME $SHORT" --notes "$NOTES"
rm -rf "$WORK"
echo "Published https://github.com/$REPO/releases/tag/$TAG"
echo "Installed copies will offer this update the next time they check (within ~2 hours, or Check for Updates…)."
