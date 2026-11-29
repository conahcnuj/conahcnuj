#!/usr/bin/env bash
# Configure the current git repository to operate as the GitHub App.
# Settings (APP_ID, APP_SLUG, BASH_EXE, ...) are read from app.env.
# Run from inside the repository root.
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
# A `--local` write only succeeds when git considers the current directory to
# be inside a usable, writable repository. `git rev-parse --git-dir` alone is
# not a sufficient test for that (e.g. a dubious-ownership repository, or a
# GIT_DIR pointing at a read-only gitdir), and left SCOPE at `--local` in
# those cases, crashing with "fatal: --local can only be used inside a git
# repository" (exit 128). Probe the actual capability we need -- a successful
# `git config --local` -- and fall back to `--global` whenever that probe
# fails. A helper below also retries each individual write against `--global`
# if a local write fails mid-way, so one bad setting can never abort the run.
if ! git config --local --list >/dev/null 2>&1; then
  echo "WARNING: not inside a writable git repository; applying to --global instead." >&2
  SCOPE="--global"
fi

# Write a setting, falling back to --global when a --local write is rejected
# (dubious ownership, permission denied, ...). Never let a single rejected
# write abort the run under `set -e`.
git_config_write() {
  if git config "$@" >/dev/null 2>&1; then
    return 0
  fi
  if [[ "${1:-}" == "--local" ]]; then
    shift
    git config --global "$@" >/dev/null 2>&1 || true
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
  git config ${SCOPE} --get-regexp "^(user\.(name|email)|credential\.helper|commit\.gpgsign|alias\.vc)$" 2>/dev/null || true
  echo
  echo "Test with: git ls-remote https://github.com/<owner>/<repo>.git HEAD"
fi
