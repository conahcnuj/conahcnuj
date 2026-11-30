#!/usr/bin/env bash
# Configure git to operate as the GitHub App.
# Settings (APP_ID, APP_SLUG, BASH_EXE, ...) are read from app.env.
# Run from a repository root; outside a work tree the settings go to --global.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${HERE}/app.env"

# Real config wins; fall back to the committed example (e.g. fresh clone / CI).
if [[ ! -f "${ENV_FILE}" && -f "${HERE}/app.env.example" ]]; then
  ENV_FILE="${HERE}/app.env.example"
fi

set -a
# shellcheck source=gh-app/app.env.example
. "${ENV_FILE}"
set +a

# App slug: app.env value wins, otherwise auto-resolved from the API.
APP_SLUG="$(bash "${HERE}/app-slug.sh")"
export APP_SLUG
# Bot user ID: app.env value wins, otherwise auto-resolved from the API.
BOT_USER_ID="$(bash "${HERE}/bot-user-id.sh")"
BOT_NAME="${APP_SLUG}[bot]"
BOT_EMAIL="${BOT_USER_ID}+${APP_SLUG}[bot]@users.noreply.github.com"

HELPER="${HERE}/git-credential-helper.sh"
API_COMMIT="${HERE}/api-commit.sh"
BASH_EXE="${BASH_EXE:-C:/Program Files/Git/bin/bash.exe}"
HELPER_CMD="!\"${BASH_EXE}\" \"${HELPER//\\//}\""
API_COMMIT_CMD="!\"${BASH_EXE}\" \"${API_COMMIT//\\//}\""

# `git config --local` is only valid inside a work tree. Ask git, not the
# filesystem: a stray `.git` entry (or a stale GIT_DIR) can make a directory
# check disagree, which used to leave SCOPE at --local and abort the driver
# with "fatal: --local can only be used inside a git repository" (exit 128).
# Outside a work tree there is no local config to write, so use --global.
SCOPE="--global"
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  SCOPE="--local"
else
  echo "WARNING: not inside a git repository; applying to --global instead." >&2
fi

# Every write goes through one wrapper. Outside a work tree a broken `.git`
# entry in the caller's directory makes even `git config --global` fail while
# git tries to parse it; GIT_DIR=/dev/null keeps git out of that tree without
# changing the caller's cwd.
if [[ "${SCOPE}" == "--local" ]]; then
  git_cfg() { git config --local "$@"; }
else
  git_cfg() { GIT_DIR=/dev/null git config --global "$@"; }
fi

git_cfg user.name "${BOT_NAME}"
git_cfg user.email "${BOT_EMAIL}"
git_cfg credential.helper "${HELPER_CMD}"
git_cfg commit.gpgsign false
# `git vc` is the verified-commit alias (see plugins/gh-app-token.ts). Mirror it
# into the same config so it is available in every shell, not only inside an
# opencode session whose plugin injects it via GIT_CONFIG_*.
git_cfg alias.vc "${API_COMMIT_CMD}"

if [[ "${CONAHCNUJ_SETUP_GIT_VERBOSE:-0}" == "1" ]]; then
  echo "Configured (${SCOPE}):"
  git_cfg --get-regexp "^(user\.(name|email)|credential\.helper|commit\.gpgsign|alias\.vc)$" 2>/dev/null || true
  echo
  echo "Test with: git ls-remote https://github.com/<owner>/<repo>.git HEAD"
fi

exit 0
