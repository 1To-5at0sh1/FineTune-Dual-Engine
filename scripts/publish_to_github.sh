#!/usr/bin/env bash
set -euo pipefail

# publish_to_github.sh
# One-command helper to connect/push your standalone GitHub repository for FineTune Dual Engine,
# auto-unshallow if needed, ensure GitHub Actions is enabled, push `main` + `v1.9.9` tag,
# and explicitly trigger `release.yml` via `gh workflow run` if GitHub didn't auto-queue it on first push.
#
# Usage:
#   ./scripts/publish_to_github.sh                                    # Uses default 1To-5at0sh1/FineTune-Dual-Engine + publishes v1.9.9 release
#   ./scripts/publish_to_github.sh <owner/repo>                       # Uses custom owner/repo + publishes v1.9.9 release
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

REPO_SLUG="$(echo "${RAW_TARGET}" | sed -E 's#^https?://github\.com/##; s#^git@github\.com:##; s#\.git$##; s#/$##')"
if [[ "${REPO_SLUG}" != */* ]]; then
    echo "[Error] Invalid repository '${RAW_TARGET}'. Expected 'owner/repo' (e.g. 1To-5at0sh1/FineTune-Dual-Engine)." >&2
    exit 1
fi

UPSTREAM_URL="https://github.com/ronitsingh10/FineTune.git"
ORIGIN_HTTPS="https://github.com/${REPO_SLUG}.git"
RELEASE_TAG="${RELEASE_TAG:-v1.9.9}"

echo "==> Preparing FineTune Dual Engine repository for GitHub (${REPO_SLUG})..."

if [[ ! -d ".git" ]]; then
    git init -b main
fi

CURRENT_BRANCH="$(git symbolic-ref --short HEAD 2>/dev/null || echo "main")"
if [[ "${CURRENT_BRANCH}" != "main" ]]; then
    git branch -M main
fi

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

if git remote get-url upstream >/dev/null 2>&1; then
    git remote set-url upstream "${UPSTREAM_URL}"
else
    git remote add upstream "${UPSTREAM_URL}"
fi

if git remote get-url origin >/dev/null 2>&1; then
    OLD_ORIGIN="$(git remote get-url origin 2>/dev/null || true)"
    if [[ "${OLD_ORIGIN}" != "${ORIGIN_HTTPS}" ]]; then
        git update-ref --no-deref -d refs/remotes/origin/HEAD 2>/dev/null || true
        git update-ref -d refs/remotes/origin/main 2>/dev/null || true
    fi
    git remote set-url origin "${ORIGIN_HTTPS}"
else
    git remote add origin "${ORIGIN_HTTPS}"
fi

# Automatically unshallow if packaged from a shallow clone so pushing to a new/remote repo never fails
if [[ -f ".git/shallow" ]]; then
    echo "==> Fetching full upstream commit history to unshallow repository..."
    git update-ref --no-deref -d refs/remotes/origin/HEAD 2>/dev/null || true
    git update-ref -d refs/remotes/origin/main 2>/dev/null || true
    git fetch --unshallow origin 2>/dev/null || git fetch --unshallow upstream
fi

HAS_GH=0
if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    HAS_GH=1
    if ! gh repo view "${REPO_SLUG}" >/dev/null 2>&1; then
        echo "==> Creating public standalone GitHub repository ${REPO_SLUG} via GitHub CLI..."
        gh repo create "${REPO_SLUG}" \
            --public \
            --description "FineTune Dual Engine — macOS per-app audio mixer & 10-band EQ with Zero-Dot CoreAudio HAL driver, Process Tap hot-swap, and 1-click OTA updates (GPL-3.0)"
    fi
    # Ensure GitHub Actions is explicitly enabled on the repository
    gh api -X PUT "repos/${REPO_SLUG}/actions/permissions" -F enabled=true -f allowed_actions=all >/dev/null 2>&1 || true
fi

echo "==> Pushing main branch to ${ORIGIN_HTTPS}..."
git push -u origin main

if [[ "${PUSH_TAG}" -eq 1 ]]; then
    # Give GitHub 2 seconds to index .github/workflows/*.yml on main before pushing the release tag
    sleep 2
    echo "==> Tagging and pushing ${RELEASE_TAG}..."
    git push origin ":refs/tags/${RELEASE_TAG}" 2>/dev/null || true
    git tag -f "${RELEASE_TAG}"
    git push -f origin "${RELEASE_TAG}"

    if [[ "${HAS_GH}" -eq 1 ]]; then
        echo "==> Verifying GitHub Actions release workflow status..."
        gh workflow enable ci.yml --repo "${REPO_SLUG}" >/dev/null 2>&1 || true
        gh workflow enable release.yml --repo "${REPO_SLUG}" >/dev/null 2>&1 || true
        sleep 4

        RECENT_RUNS="$(gh run list --repo "${REPO_SLUG}" --workflow release.yml --limit 1 --json databaseId,status --jq 'length' 2>/dev/null || echo "0")"
        if [[ "${RECENT_RUNS}" == "0" ]]; then
            echo "==> Triggering Build and Publish OTA Release (${RELEASE_TAG}) explicitly via GitHub CLI..."
            gh workflow run release.yml --repo "${REPO_SLUG}" -f tag_name="${RELEASE_TAG}" || true
            sleep 3
        fi

        echo "==> Active GitHub Actions runs on ${REPO_SLUG}:"
        gh run list --repo "${REPO_SLUG}" --limit 5 || true
    fi

    echo ""
    echo "==> Done! GitHub Actions is building & publishing your OTA Release (${RELEASE_TAG}):"
    echo "    Repository : https://github.com/${REPO_SLUG}"
    echo "    Actions    : https://github.com/${REPO_SLUG}/actions"
    echo "    Releases   : https://github.com/${REPO_SLUG}/releases"
else
    echo ""
    echo "==> Done! Pushed main branch to https://github.com/${REPO_SLUG}"
fi
