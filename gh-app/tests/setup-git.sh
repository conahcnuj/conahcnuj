#!/usr/bin/env bash
# setup-git.sh scope handling. `--local` is used only inside a usable work tree;
# outside one (including a stray `.git` entry or a stale GIT_DIR) it falls back
# to `--global` and exits 0 instead of dying with "fatal: --local can only be
# used inside a git repository" (exit 128). A repository owned by another user
# is refused by git as "dubious ownership" with the same misleading message;
# setup-git.sh must trust that work tree through safe.directory and keep using
# `--local` (falling back to `--global` alone leaves the repository unusable).
# The real-git cases use a sandboxed global config; the dubious-ownership case
# is simulated with a `git` shell function loaded through BASH_ENV so the test
# runs as a single user on every platform.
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

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

APP="${WORK}/gh-app"
mkdir -p "${APP}"
cp "${STAGE}/setup-git.sh" "${STAGE}/app-slug.sh" "${STAGE}/bot-user-id.sh" \
  "${STAGE}/api-commit.sh" "${STAGE}/git-credential-helper.sh" "${APP}/"
# BOT_USER_ID keeps bot-user-id.sh offline (no lookup, no cache).
cat > "${APP}/app.env" <<'EOF'
APP_SLUG=conahcnuj
BOT_USER_ID=331119074
BASH_EXE=/usr/bin/bash
EOF

# The fake git reads the per-case `mode` file:
#   dubious - rev-parse fails like a work tree owned by another user until the
#             repo appears in safe.directory;
#   none    - there is no repository at all;
#   normal  - an ordinary repository the current user owns.
# CONFIG writes are recorded so the test can assert the chosen scope.
cat > "${WORK}/fake-git.bash" <<'EOF'
git() {
  local repo="${FAKE_GIT_REPO:?}" state="${FAKE_GIT_STATE:?}" mode trusted
  mode="$(cat "${state}/mode" 2>/dev/null || echo dubious)"
  trusted=0
  if [[ -f "${state}/safe" ]] && grep -Fxq -- "${repo}" "${state}/safe"; then
    trusted=1
  fi
  if [[ "${1:-}" == "-c" && "${2:-}" == "safe.directory=*" ]]; then
    shift 2
    if [[ "${1:-}" == "rev-parse" && "${2:-}" == "--show-toplevel" && "${mode}" != "none" ]]; then
      printf '%s\n' "${repo}"
      return 0
    fi
    return 128
  fi
  case "${1:-}" in
    rev-parse)
      if [[ "${2:-}" == "--git-dir" ]]; then
        if [[ "${mode}" == "dubious" && "${trusted}" != "1" ]]; then
          printf "fatal: detected dubious ownership in repository at '%s'\n" "${repo}" >&2
          return 128
        fi
        if [[ "${mode}" == "none" ]]; then
          printf 'fatal: not a git repository (or any of the parent directories): .git\n' >&2
          return 128
        fi
        printf '.git\n'
        return 0
      fi
      ;;
    config)
      case "${2:-}" in
        --global)
          if [[ "${3:-}" == "--get-all" && "${4:-}" == "safe.directory" ]]; then
            if [[ -f "${state}/safe" ]]; then cat "${state}/safe"; fi
            return 0
          fi
          if [[ "${3:-}" == "--add" && "${4:-}" == "safe.directory" ]]; then
            printf '%s\n' "${5:-}" >> "${state}/safe"
            return 0
          fi
          printf '%s\n' "$*" >> "${state}/global"
          return 0
          ;;
        --local)
          printf '%s\n' "$*" >> "${state}/local"
          return 0
          ;;
      esac
      ;;
  esac
  printf 'unexpected git invocation: %s\n' "$*" >&2
  return 2
}
EOF

new_case() {
  local mode="${1}" dir
  dir="${WORK}/case-${mode}"
  mkdir -p "${dir}/repo/.git" "${dir}/state"
  printf '%s\n' "${mode}" > "${dir}/state/mode"
  printf '%s\n' "${dir}"
}

run_setup() {
  local dir="${1}"
  (
    cd "${dir}/repo" || exit 1
    BASH_ENV="${WORK}/fake-git.bash" \
      FAKE_GIT_REPO="${dir}/repo" \
      FAKE_GIT_STATE="${dir}/state" \
      bash "${APP}/setup-git.sh" 2>&1
  )
}

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# 1. Dubious ownership: trust the work tree, then configure it locally.
CASE="$(new_case dubious)"
OUT="$(run_setup "${CASE}")" || fail "setup-git.sh exited non-zero in a dubious-ownership work tree: ${OUT}"
printf '%s\n' "${OUT}" | grep -Fq "added it to safe.directory" ||
  fail "missing the safe.directory WARNING: ${OUT}"
grep -Fxq -- "${CASE}/repo" "${CASE}/state/safe" ||
  fail "the work tree was not added to safe.directory"
for setting in \
  "user.name conahcnuj[bot]" \
  "user.email 331119074+conahcnuj[bot]@users.noreply.github.com" \
  "credential.helper" \
  "commit.gpgsign false" \
  "alias.vc"; do
  grep -Fq -- "--local ${setting}" "${CASE}/state/local" ||
    fail "missing local setting '${setting}'"
done
echo "PASS setup-git.sh trusts a dubious-ownership work tree and stays --local"

# A second run must not append the same safe.directory entry again.
OUT="$(run_setup "${CASE}")" || fail "second setup-git.sh run failed: ${OUT}"
[[ "$(wc -l < "${CASE}/state/safe")" -eq 1 ]] || fail "safe.directory was duplicated"
if printf '%s\n' "${OUT}" | grep -Fq "added it to safe.directory"; then
  fail "the second run re-added safe.directory"
fi
echo "PASS setup-git.sh adds safe.directory once"

# 2. Outside a repository: keep the documented --global fallback.
CASE="$(new_case none)"
OUT="$(run_setup "${CASE}")" || fail "setup-git.sh exited non-zero outside a repository: ${OUT}"
printf '%s\n' "${OUT}" | grep -Fq "not inside a git repository" ||
  fail "missing the --global fallback WARNING: ${OUT}"
grep -Fq -- "--global user.name conahcnuj[bot]" "${CASE}/state/global" ||
  fail "settings were not written globally outside a repository"
[[ ! -f "${CASE}/state/local" ]] || fail "local config written outside a repository"
echo "PASS setup-git.sh falls back to --global outside a repository"

# 3. An ordinary repository: local scope, no warning, no safe.directory.
CASE="$(new_case normal)"
OUT="$(run_setup "${CASE}")" || fail "setup-git.sh exited non-zero in a normal repository: ${OUT}"
[[ -z "${OUT}" ]] || fail "a normal repository should be quiet, got: ${OUT}"
[[ ! -f "${CASE}/state/safe" ]] || fail "safe.directory written for a normal repository"
[[ ! -f "${CASE}/state/global" ]] || fail "global config written for a normal repository"
grep -Fq -- "--local user.name conahcnuj[bot]" "${CASE}/state/local" ||
  fail "settings were not written locally in a normal repository"
echo "PASS setup-git.sh uses --local in a normal repository"
