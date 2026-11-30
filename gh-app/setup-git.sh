#!/usr/bin/env bash
# Configure the current git repository to operate as the GitHub App.
# Settings (APP_ID, APP_SLUG, BASH_EXE, ...) are read from app.env.
# Run from inside the repository root (or anywhere: a non-repository working
# tree falls back to the global config).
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

SCOPE="--local"
# Detect a usable git work tree by asking git itself, not by looking for a
# `.git` directory: a stray/empty `.git` directory, a worktree whose gitdir
# points elsewhere, or a run from a subdirectory of a repository can all make
# the filesystem check disagree with git, which previously left SCOPE at
# `--local` outside a repository and crashed with
# "fatal: --local can only be used inside a git repository" (exit 128).
if ! git rev-parse --git-dir >/dev/null 2>&1; then
  echo "WARNING: not inside a git repository; applying to --global instead." >&2
  SCOPE="--global"
fi

# Asking git for the scope is not enough: when a broken `.git` entry sits in
# the caller's directory, even `git config --global` dies while git parses it
# ("gitfile does not point to a valid repository", exit 128). Keep git out of
# that tree for global writes without changing the caller's cwd. Every write
# goes through this one wrapper so reads in verbose mode behave identically.
if [[ "${SCOPE}" == "--global" ]]; then
  git_cfg() { GIT_DIR=/dev/null git config --global "$@"; }
else
  git_cfg() { git config --local "$@"; }
fi

git_cfg user.name "${BOT_NAME}"
git_cfg user.email "${BOT_EMAIL}"
git_cfg credential.helper "${HELPER_CMD}"
git_cfg commit.gpgsign false
# `git vc` is the verified-commit alias (see plugins/gh-app-token.ts). Mirror it
# into the (local or global) config so it is available in every shell,
# not only inside an opencode session whose plugin injects it via GIT_CONFIG_*.
git_cfg alias.vc "${API_COMMIT_CMD}"

if [[ "${CONAHCNUJ_SETUP_GIT_VERBOSE:-0}" == "1" ]]; then
  echo "Configured (${SCOPE}):"
  git_cfg --get-regexp "^(user\.(name|email)|credential\.helper|commit\.gpgsign|alias\.vc)$" 2>/dev/null || true
  echo
  echo "Test with: git ls-remote https://github.com/<owner>/<repo>.git HEAD"
fi

exit 0
