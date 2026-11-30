#!/usr/bin/env bash
# setup-git.sh: --local is used only inside a work tree. Outside one (including
# a stray `.git` entry or a stale GIT_DIR) it falls back to --global and exits 0
# instead of dying with "fatal: --local can only be used inside a git
# repository" (exit 128).
# Usage: bash setup-git.sh <staged gh-app dir>
set -euo pipefail

STAGE="${1:?staged gh-app dir required}"
ROOT="$(dirname "${STAGE}")"

# Keep every write in a sandbox: never touch the runner's real ~/.gitconfig.
export GIT_CONFIG_GLOBAL="${ROOT}/setup-git-global"
export GIT_CONFIG_NOSYSTEM=1
: > "${GIT_CONFIG_GLOBAL}"

# The staged fixture carries bot-id.cache (777) so no key or network is needed.
BOT_NAME="conahcnuj[bot]"

# --- inside a repository: local config, no warning ---------------------------
repo="${ROOT}/setup-git-repo"
mkdir -p "${repo}"
git init -q "${repo}"
OUT="$(
  cd "${repo}"
  bash "${STAGE}/setup-git.sh" 2>&1
)" || { echo "FAIL: setup-git.sh failed inside a repo: ${OUT}" >&2; exit 1; }
[[ "${OUT}" != *WARNING* ]] || { echo "FAIL: warned inside a repo: ${OUT}" >&2; exit 1; }
name="$(git -C "${repo}" config --local --get user.name || true)"
[[ "${name}" == "${BOT_NAME}" ]] || { echo "FAIL: local user.name is '${name}'" >&2; exit 1; }
git -C "${repo}" config --local --get alias.vc >/dev/null || { echo "FAIL: local alias.vc missing" >&2; exit 1; }
[[ -z "$(git config --global --get user.name || true)" ]] || {
  echo "FAIL: a run inside a repo wrote to the global config" >&2; exit 1;
}
echo "PASS setup-git.sh writes local config inside a repo"

# --- outside a repository with a stray .git file: global fallback ------------
outside="${ROOT}/setup-git-outside"
mkdir -p "${outside}"
printf 'gitdir: /does/not/exist\n' > "${outside}/.git"
OUT="$(
  cd "${outside}"
  bash "${STAGE}/setup-git.sh" 2>&1
)" || { echo "FAIL: setup-git.sh failed outside a repo: ${OUT}" >&2; exit 1; }
[[ "${OUT}" == *WARNING* ]] || { echo "FAIL: no fallback warning outside a repo: ${OUT}" >&2; exit 1; }
name="$(git config --global --get user.name || true)"
[[ "${name}" == "${BOT_NAME}" ]] || { echo "FAIL: global user.name is '${name}'" >&2; exit 1; }
echo "PASS setup-git.sh falls back to global outside a repo"

# --- stale GIT_DIR pointing nowhere must not resurrect --local ---------------
OUT="$(
  cd "${outside}"
  GIT_DIR=/does/not/exist bash "${STAGE}/setup-git.sh" 2>&1
)" || { echo "FAIL: setup-git.sh failed with a stale GIT_DIR: ${OUT}" >&2; exit 1; }
echo "PASS setup-git.sh tolerates a stale GIT_DIR"
