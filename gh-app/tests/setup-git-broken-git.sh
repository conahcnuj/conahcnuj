#!/usr/bin/env bash
# setup-git.sh must never die with "fatal: --local can only be used inside a git
# repository" (exit 128). Outside a usable work tree it falls back to global
# config, and global reads/writes use GIT_DIR=/dev/null so a stray `.git` file
# or a stale GIT_DIR in the caller's directory cannot derail them. Uses real git
# with a sandboxed global config, so no key or network is needed.
# Usage: bash setup-git-broken-git.sh <staged gh-app dir>
set -euo pipefail

STAGE="${1:?staged gh-app dir required}"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# Keep every write in a sandbox: never touch the runner's real ~/.gitconfig.
export GIT_CONFIG_GLOBAL="${WORK}/global"
export GIT_CONFIG_NOSYSTEM=1
: > "${GIT_CONFIG_GLOBAL}"
# Keeps bot-user-id.sh offline (no lookup, no cache write).
export BOT_USER_ID=331119074
BOT_NAME="conahcnuj[bot]"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# --- inside a repository: local config, no warning ---------------------------
repo="${WORK}/repo"
mkdir -p "${repo}"
git init -q "${repo}"
OUT="$(
  cd "${repo}"
  bash "${STAGE}/setup-git.sh" 2>&1
)" || fail "setup-git.sh failed inside a repo: ${OUT}"
[[ "${OUT}" != *WARNING* ]] || fail "warned inside a repo: ${OUT}"
name="$(git -C "${repo}" config --local --get user.name || true)"
[[ "${name}" == "${BOT_NAME}" ]] || fail "local user.name is '${name}'"
git -C "${repo}" config --local --get alias.vc >/dev/null || fail "local alias.vc missing"
[[ -z "$(git config --global --get user.name || true)" ]] ||
  fail "a run inside a repo wrote to the global config"
echo "PASS setup-git.sh writes local config inside a repo"

# --- outside a repository with a stray .git file: global fallback ------------
outside="${WORK}/outside"
mkdir -p "${outside}"
printf 'gitdir: /does/not/exist\n' > "${outside}/.git"
OUT="$(
  cd "${outside}"
  bash "${STAGE}/setup-git.sh" 2>&1
)" || fail "setup-git.sh failed outside a repo: ${OUT}"
[[ "${OUT}" == *WARNING* ]] || fail "no fallback warning outside a repo: ${OUT}"
name="$(git config --global --get user.name || true)"
[[ "${name}" == "${BOT_NAME}" ]] || fail "global user.name is '${name}'"
echo "PASS setup-git.sh falls back to global outside a repo"

# --- stale GIT_DIR pointing nowhere must not resurrect --local ---------------
OUT="$(
  cd "${outside}"
  GIT_DIR=/does/not/exist bash "${STAGE}/setup-git.sh" 2>&1
)" || fail "setup-git.sh failed with a stale GIT_DIR: ${OUT}"
[[ "${OUT}" == *"not inside a git repository"* ]] ||
  fail "stale GIT_DIR did not fall back to global: ${OUT}"
name="$(GIT_DIR=/does/not/exist git config --global --get user.name || true)"
[[ "${name}" == "${BOT_NAME}" ]] || fail "global user.name is '${name}' with a stale GIT_DIR"
echo "PASS setup-git.sh tolerates a stale GIT_DIR"

# --- verbose mode reads the same scope back without tripping on the broken .git
OUT="$(
  cd "${outside}"
  CONAHCNUJ_SETUP_GIT_VERBOSE=1 bash "${STAGE}/setup-git.sh" 2>&1
)" || fail "setup-git.sh verbose mode failed outside a repo: ${OUT}"
[[ "${OUT}" == *"alias.vc"* ]] || fail "verbose mode did not print the global config: ${OUT}"
echo "PASS setup-git.sh verbose mode reads global config outside a repo"
