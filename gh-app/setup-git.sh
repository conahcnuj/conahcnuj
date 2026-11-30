#!/usr/bin/env bash
# Configure the current git repository to operate as the GitHub App.
# Settings (APP_ID, APP_SLUG, BASH_EXE, ...) are read from app.env.
# Run from inside the repository root.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${HERE}/app.env"

# setup-git operates on the caller's working tree (or, on the global config
# when that is not a usable repository). An inherited GIT_DIR / GIT_WORK_TREE
# (for example from a broken checkout or a parent process) would override the
# working tree and reproduce the very "--local can only be used inside a git
# repository" failure we are avoiding, so drop them for the duration of this
# script. Global writes below point GIT_DIR at /dev/null per command.
unset GIT_DIR GIT_WORK_TREE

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

# `git config --local` is only valid inside a usable, writable git repository.
# Detect that by asking git itself rather than looking for a `.git` entry: a
# stray/empty `.git` directory, a repository with dubious ownership, a read-only
# gitdir, or a worktree whose gitdir points elsewhere can all make a filesystem
# check disagree with git, which previously left SCOPE at `--local` outside a
# repository and crashed with "fatal: --local can only be used inside a git
# repository" (exit 128). We require both a resolvable gitdir (the base
# branch's check) and a readable local config (the stricter capability probe),
# so a repository that rev-parse accepts but whose config cannot be read still
# falls back to --global instead of crashing later.
SCOPE="--local"
if ! git rev-parse --git-dir >/dev/null 2>&1 || ! git config --local --list >/dev/null 2>&1; then
  echo "WARNING: not inside a writable git repository; applying to --global instead." >&2
  SCOPE="--global"
fi

# Write one setting. A rejected --local write (dubious ownership, permission
# denied, ...) falls back to --global instead of aborting the run under set -e.
# Global writes use GIT_DIR=/dev/null so git does not try to resolve a broken
# `.git` entry in the caller's current directory.
git_config_write() {
  if git config "$@" >/dev/null 2>&1; then
    return 0
  fi
  if [[ "${1:-}" == "--local" ]]; then
    shift
    GIT_DIR=/dev/null git config --global "$@" >/dev/null 2>&1 || true
  fi
  return 0
}

git_config_write "${SCOPE}" user.name "${BOT_NAME}"
git_config_write "${SCOPE}" user.email "${BOT_EMAIL}"
git_config_write "${SCOPE}" credential.helper "${HELPER_CMD}"
git_config_write "${SCOPE}" commit.gpgsign false
# `git vc` is the verified-commit alias (see plugins/gh-app-token.ts). Mirror it
# into the (local or global) git config so it is available in every shell,
# not only inside an opencode session whose plugin injects it via GIT_CONFIG_*.
git_config_write "${SCOPE}" alias.vc "${API_COMMIT_CMD}"

if [[ "${CONAHCNUJ_SETUP_GIT_VERBOSE:-0}" == "1" ]]; then
  echo "Configured (${SCOPE}):"
  if [[ "${SCOPE}" == "--global" ]]; then
    GIT_DIR=/dev/null git config --global --get-regexp "^(user\.(name|email)|credential\.helper|commit\.gpgsign|alias\.vc)$" 2>/dev/null || true
  else
    git config --local --get-regexp "^(user\.(name|email)|credential\.helper|commit\.gpgsign|alias\.vc)$" 2>/dev/null || true
  fi
  echo
  echo "Test with: git ls-remote https://github.com/<owner>/<repo>.git HEAD"
fi
