#!/usr/bin/env bash
# Configure the current git repository to operate as the GitHub App.
# Settings (APP_ID, APP_SLUG, BASH_EXE, ...) are read from app.env.
# Run from inside the repository root (or anywhere: a non-repository working
# tree falls back to the global config).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${HERE}/app.env"

# setup-git operates on the caller's working tree (or, on the global config
# when that is not a usable repository). Inherited git environment variables
# (GIT_DIR, GIT_WORK_TREE, GIT_INDEX_FILE, ...) would override the working
# tree and reproduce the very "--local can only be used inside a git
# repository" failure we are avoiding, so drop all of them for the duration of
# this script. Global writes below point GIT_DIR at /dev/null per command.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
  GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_CONFIG GIT_CONFIG_GLOBAL \
  GIT_CONFIG_SYSTEM GIT_CEILING_DIRECTORIES GIT_DISCOVERY_ACROSS_FILESYSTEM \
  GIT_PREFIX GIT_QUARANTINE_PATH GIT_NAMESPACE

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

# Determine whether we are inside a usable git repository by asking git itself,
# using --absolute-git-dir so we get a concrete config file path instead of
# relying on the --local flag (which fatals with
# "fatal: --local can only be used inside a git repository" outside a repo).
# We never pass --local to git config; local writes go through --file.
SCOPE="--global"
LOCAL_CONFIG=""
GIT_DIR_ABS=""
if GIT_DIR_ABS="$(git rev-parse --absolute-git-dir 2>/dev/null)" \
   && [[ -n "${GIT_DIR_ABS}" && -d "${GIT_DIR_ABS}" ]]; then
  SCOPE="--local"
  LOCAL_CONFIG="${GIT_DIR_ABS}/config"
fi

if [[ "${SCOPE}" == "--global" ]]; then
  echo "WARNING: not inside a git repository; applying to --global instead." >&2
fi

# Write one setting. Local writes use --file against the repository's own
# config (never the --local flag), so they cannot crash with the
# "--local can only be used inside a git repository" fatal. A rejected local
# write (dubious ownership, permission denied, ...) falls back to --global
# instead of aborting the run under set -e. Global writes use GIT_DIR=/dev/null
# so git does not try to resolve a broken `.git` entry in the caller's
# current directory.
git_config_write() {
  if [[ "${SCOPE}" == "--local" ]]; then
    if git config --file "${LOCAL_CONFIG}" "$@" >/dev/null 2>&1; then
      return 0
    fi
  fi
  GIT_DIR=/dev/null git config --global "$@" >/dev/null 2>&1 || true
  return 0
}

git_config_write user.name "${BOT_NAME}"
git_config_write user.email "${BOT_EMAIL}"
git_config_write credential.helper "${HELPER_CMD}"
git_config_write commit.gpgsign false
# `git vc` is the verified-commit alias (see plugins/gh-app-token.ts). Mirror it
# into the (local or global) git config so it is available in every shell,
# not only inside an opencode session whose plugin injects it via GIT_CONFIG_*.
git_config_write alias.vc "${API_COMMIT_CMD}"

if [[ "${CONAHCNUJ_SETUP_GIT_VERBOSE:-0}" == "1" ]]; then
  echo "Configured (${SCOPE}):"
  if [[ "${SCOPE}" == "--local" ]]; then
    git config --file "${LOCAL_CONFIG}" --get-regexp "^(user\.(name|email)|credential\.helper|commit\.gpgsign|alias\.vc)$" 2>/dev/null || true
  else
    GIT_DIR=/dev/null git config --global --get-regexp "^(user\.(name|email)|credential\.helper|commit\.gpgsign|alias\.vc)$" 2>/dev/null || true
  fi
  echo
  echo "Test with: git ls-remote https://github.com/<owner>/<repo>.git HEAD"
fi

exit 0