#!/usr/bin/env bash
# PR resume with an unreadable PR state must stop cleanly (offline).
#
# Regression for issue #867: a transient DNS failure made gh_api_fetch_pr_state
# return a line of empty fields, which resume_pr accepted as an OPEN PR with an
# empty head. checkout_branch_head "" then ran `git fetch origin ""` (which
# fetches HEAD) and `git checkout -B "" "origin/"`, dying with exit 128 and a
# bogus "'origin/' is not a commit" log. The run must instead stop with a clear
# error, never hand an empty branch name to git, and still file its bug report.
#
# No secrets, no network.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/.." && pwd)"
DRIVER="${REPO}/bin/conahcnuj.sh"

ROOT="$(mktemp -d)"
WORK="${ROOT}/repo"
trap 'rm -rf "${ROOT}"' EXIT
mkdir -p "${WORK}"

git -C "${WORK}" init -q
git -C "${WORK}" config user.email "test@example.com"
git -C "${WORK}" config user.name "test"
git -C "${WORK}" config commit.gpgsign false
printf 'base\n' > "${WORK}/file.txt"
git -C "${WORK}" add -A
git -C "${WORK}" commit -qm init
HEAD_BEFORE="$(git -C "${WORK}" rev-parse HEAD)"

# Mocked response tape, in call order:
#   repo_admins (reviewer resolution), fetch_issue (auto-detects PR #867),
#   fetch_pr_state (empty: failed GraphQL read), create_issue (the abnormal-exit
#   bug report).
TAPE="${ROOT}/tape.txt"
cat > "${TAPE}" <<'EOF'
[{"login":"conahcnuj"}]
{"title":"Fix something","body":"stub","labels":[],"pull_request":{}}

{"number": 25}
EOF

export GH_API_TEST_MODE=1
export OPENCODE_TEST_MODE=1
export MOCK_OPENCODE_MODELS="opencode/first"
export CONAHCNUJ_REPO="conahcnuj/conahcnuj"

LOG="${ROOT}/run.log"
RC=0
(
  cd "${WORK}"
  CONAHCNUJ_MAX_SECONDS=120 bash "${DRIVER}" 867 < "${TAPE}"
) > "${LOG}" 2>&1 || RC=$?

[[ ${RC} -eq 1 ]] || { echo "FAIL: driver exited ${RC} (expected 1, not a git checkout crash)"; cat "${LOG}"; exit 1; }
grep -q "Input #867 is a pull request; resuming it in place" "${LOG}" || { echo "FAIL: PR input was not auto-detected"; cat "${LOG}"; exit 1; }
grep -q "ERROR: could not read PR #867 state" "${LOG}" || { echo "FAIL: no clear error for the failed PR-state read"; cat "${LOG}"; exit 1; }
grep -q "Bug report issue #25 created" "${LOG}" || { echo "FAIL: the abnormal exit did not file a bug report"; cat "${LOG}"; exit 1; }
if grep -q "Checking out PR head branch" "${LOG}" || grep -q "'origin/' is not a commit" "${LOG}"; then
  echo "FAIL: the driver still tried to check out an empty PR head"; cat "${LOG}"; exit 1
fi
[[ "$(git -C "${WORK}" rev-parse HEAD)" == "${HEAD_BEFORE}" ]] || { echo "FAIL: HEAD changed on a failed resume"; exit 1; }

# --- unit: empty branch/head names never reach git ---------------------------
export CONAHCNUJ_IMPORT=1
# shellcheck source=bin/conahcnuj.sh
. "${DRIVER}"

for fn in checkout_branch_head ensure_pr_branch_head; do
  rc=0
  (
    cd "${WORK}"
    if [[ "${fn}" == "ensure_pr_branch_head" ]]; then
      "${fn}" "conahcnuj" "conahcnuj" ""
    else
      "${fn}" ""
    fi
  ) >/dev/null 2>"${ROOT}/${fn}.log" || rc=$?
  [[ ${rc} -ne 0 ]] || { echo "FAIL: ${fn} accepted an empty branch"; exit 1; }
  grep -q "empty" "${ROOT}/${fn}.log" || { echo "FAIL: ${fn} did not explain the empty branch"; exit 1; }
done
[[ "$(git -C "${WORK}" rev-parse HEAD)" == "${HEAD_BEFORE}" ]] || { echo "FAIL: HEAD changed on an empty branch check"; exit 1; }

# --- unit: resume_pr aborts when gh_api_fetch_pr_state fails -----------------
rc=0
(
  gh_api_fetch_pr_state() { return 1; }
  ensure_pr_branch_head() { echo "FAIL: ensure_pr_branch_head was called" >&2; return 1; }
  resume_pr "conahcnuj" "conahcnuj" 867
) >"${ROOT}/resume.log" 2>&1 || rc=$?
[[ ${rc} -eq 1 ]] || { echo "FAIL: resume_pr exited ${rc} on a failed state read"; cat "${ROOT}/resume.log"; exit 1; }
grep -q "ERROR: could not read PR #867 state" "${ROOT}/resume.log" || { echo "FAIL: resume_pr logged no error"; cat "${ROOT}/resume.log"; exit 1; }

echo "conahcnuj PR-state failure handling passed"
