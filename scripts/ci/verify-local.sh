#!/usr/bin/env bash
# ==============================================================================
# Kanso Dictate Local Pre-Commit Verification Guard
# Fast (< 5s), zero-dependency sanity check for staged & modified files.
# Invoked by .githooks/pre-commit as the single source of truth.
# ==============================================================================

set -eo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

echo "==> Running Kanso Dictate local verification guard..."

# Determine files to inspect: staged files if any, otherwise modified tracked files
TARGET_FILES=$(git diff --cached --name-only --diff-filter=ACM)
if [ -z "$TARGET_FILES" ]; then
    TARGET_FILES=$(git diff --name-only --diff-filter=ACM)
fi

if [ -z "$TARGET_FILES" ]; then
    echo "Notice: No staged or modified files detected. Working tree clean."
    exit 0
fi

# 1. Check for unresolved merge conflict markers
CONFLICT_FILES=$(echo "$TARGET_FILES" | while read -r f; do
    if [ -f "$f" ] && grep -En "^(<<<<<<<|=======$|>>>>>>>)" "$f" >/dev/null 2>&1; then
        echo "$f"
    fi
done)
if [ -n "$CONFLICT_FILES" ]; then
    echo "ERROR: Unresolved merge conflict markers found in:"
    echo "$CONFLICT_FILES"
    echo "Resolve all conflict markers before proceeding."
    exit 1
fi

# 2. Block runtime artifacts that must never enter git history:
#    Whistle weights (.cact) are downloaded at first use and SHA-verified,
#    never committed; .dmg/.app bundles are build outputs of scripts/.
FORBIDDEN=$(echo "$TARGET_FILES" | grep -E '\.(cact|dmg)$|^[^/]+\.app/' || true)
if [ -n "$FORBIDDEN" ]; then
    echo "ERROR: Forbidden artifacts staged:"
    echo "$FORBIDDEN"
    echo "Whistle weights (.cact) download at runtime (see WhistleModelDownloader);"
    echo ".dmg/.app files are build outputs. Neither belongs in git history."
    exit 1
fi

# 3. Check for oversized assets (> 5MB). The one intentional exception-class
#    binary, the pinned Cactus static library (~2.3MB), stays under this.
MAX_BYTES=5242880
OVERSIZED=$(echo "$TARGET_FILES" | while read -r f; do
    if [ -f "$f" ]; then
        size=$(stat -f%z "$f" 2>/dev/null || stat -c%s "$f" 2>/dev/null || echo 0)
        if [ "$size" -gt "$MAX_BYTES" ]; then echo "$f ($((size/1024/1024))MB)"; fi
    fi
done)
if [ -n "$OVERSIZED" ]; then
    echo "ERROR: The following files exceed 5MB limit:"
    echo "$OVERSIZED"
    echo "Avoid committing large binary assets into git history."
    exit 1
fi

echo "✅ Local verification guard passed."
exit 0
