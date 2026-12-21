#!/usr/bin/env bash
set -euo pipefail

# publish_to_github.sh
# One-command helper to initialize/connect your standalone GitHub repository for FineTune Dual Engine,
# preserve `upstream` pointing to ronitsingh10/FineTune (GPL-3.0), push `main`, and optionally push
# the `v1.9.8` release tag to trigger GitHub Actions automated OTA Release packaging.
#
# Usage:
#   ./scripts/publish_to_github.sh                                    # Uses default 1To-5at0sh1/FineTune-Dual-Engine + pushes v1.9.8 tag
#   ./scripts/publish_to_github.sh <owner/repo>                       # Uses custom owner/repo + pushes v1.9.8 tag
#   ./scripts/publish_to_github.sh <owner/repo> --no-release-tag      # Pushes main branch only without tagging

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${ROOT_DIR}"

RAW_TARGET="${1:-1To-5at0sh1/FineTune-Dual-Engine}"
PUSH_TAG=1
if [[ "${2:-}" == "--no-release-tag" || "${1:-}" == "--no-release-tag" ]]; then
    PUSH_TAG=0
    if [[ "${1:-}" == "--no-release-tag" ]]; then
        RAW_TARGET="1To-5at0sh1/FineTune-Dual-Engine"
    fi
fi

# Normalize slug (`owner/repo`) from either `owner/repo` or full GitHub URL
REPO_SLUG="$(echo "${RAW_TARGET}" | sed -E 's#^https?://github\.com/##; s#^git@github\.com:##; s#\.git$##; s#/$##')"
if [[ "${REPO_SLUG}" != */* ]]; then
    echo "[Error] Invalid repository '${RAW_TARGET}'. Expected 'owner/repo' (e.g. 1To-5at0sh1/FineTune-Dual-Engine)." >&2
    exit 1
fi

UPSTREAM_URL="https://github.com/ronitsingh10/FineTune.git"
ORIGIN_HTTPS="https://github.com/${REPO_SLUG}.git"
RELEASE_TAG="${RELEASE_TAG:-v1.9.8}"

echo "==> Preparing FineTune Dual Engine repository for GitHub (${REPO_SLUG})..."

if [[ ! -d ".git" ]]; then
    git init -b main
fi

CURRENT_BRANCH="$(git symbolic-ref --short HEAD 2>/dev/null || echo "main")"
if [[ "${CURRENT_BRANCH}" != "main" ]]; then
    git branch -M main
fi

# Update default FTGitHubRepo in FineTune/Info.plist and UpdateManager.swift if a custom slug was chosen
python3 - "${REPO_SLUG}" << 'PYEOF'
import pathlib
import plistlib
import re
import sys

slug = sys.argv[1]
plist_path = pathlib.Path("FineTune/Info.plist")
if plist_path.exists():
    with plist_path.open("rb") as f:
        data = plistlib.load(f)
    if data.get("FTGitHubRepo") != slug:
        data["FTGitHubRepo"] = slug
        with plist_path.open("wb") as f:
            plistlib.dump(data, f)

um_path = pathlib.Path("FineTune/Utilities/UpdateManager.swift")
if um_path.exists():
    txt = um_path.read_text(encoding="utf-8")
    updated = re.sub(
        r'static let defaultGitHubRepo = "[^"]+"',
        f'static let defaultGitHubRepo = "{slug}"',
        txt,
        count=1,
    )
    if updated != txt:
        um_path.write_text(updated, encoding="utf-8")
PYEOF

if [[ -n "$(git status --porcelain)" ]]; then
    git add -A
    git commit -m "Configure FineTune Dual Engine OTA repository (${REPO_SLUG})"
fi

# Preserve upstream remote for GPL-3.0 upstream syncing
if git remote get-url upstream >/dev/null 2>&1; then
    git remote set-url upstream "${UPSTREAM_URL}"
else
    git remote add upstream "${UPSTREAM_URL}"
fi

# Configure origin remote
if git remote get-url origin >/dev/null 2>&1; then
    git remote set-url origin "${ORIGIN_HTTPS}"
else
    git remote add origin "${ORIGIN_HTTPS}"
fi

# If GitHub CLI (`gh`) is installed and authenticated, auto-create the standalone repository if missing
if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    if ! gh repo view "${REPO_SLUG}" >/dev/null 2>&1; then
        echo "==> Creating public standalone GitHub repository ${REPO_SLUG} via GitHub CLI..."
        gh repo create "${REPO_SLUG}" \
            --public \
            --description "FineTune Dual Engine — macOS per-app audio mixer & 10-band EQ with Zero-Dot CoreAudio HAL driver, Process Tap hot-swap, and 1-click OTA updates (GPL-3.0)"
    fi
fi

echo "==> Pushing main branch to ${ORIGIN_HTTPS}..."
if ! git push -u origin main; then
    echo ""
    echo "[Action Needed] Could not push to ${ORIGIN_HTTPS} yet."
    echo "1. Make sure you have created an EMPTY public repository (no README/License checked) at:"
    echo "   https://github.com/new  ->  Repository name: $(basename "${REPO_SLUG}")"
    echo "2. Then re-run:"
    echo "   ./scripts/publish_to_github.sh ${REPO_SLUG}"
    exit 1
fi

if [[ "${PUSH_TAG}" -eq 1 ]]; then
    echo "==> Tagging and pushing ${RELEASE_TAG} to trigger GitHub Actions OTA Release build..."
    git tag -f "${RELEASE_TAG}"
    git push -f origin "${RELEASE_TAG}"
    echo ""
    echo "==> Done! GitHub Actions is now building & publishing your OTA Release:"
    echo "    Repository : https://github.com/${REPO_SLUG}"
    echo "    Actions    : https://github.com/${REPO_SLUG}/actions"
    echo "    Releases   : https://github.com/${REPO_SLUG}/releases"
else
    echo ""
    echo "==> Done! Pushed main branch to https://github.com/${REPO_SLUG}"
fi
