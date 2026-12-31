#!/usr/bin/env bash
# conahcnuj "no code change needed" clean-exit test (offline). Issue #1112.
#
# Reproduction from nahcnuj/makamujo#1888: a health alert issue had already been
# remediated by the repository's own health workflow before the driver ran. The
# model investigated, ran the relevant tests, correctly concluded there was no
# code change to make, and left the working tree clean with no commit and no
# .commit-msg. On a fresh branch whose only commit is the initial TODO.jsonl
# placeholder, branch_has_commits is false, so the driver treated clean no-op
# rounds as "produced no complete work", exited 1, and filed a bogus bug report
# issue (conahcnuj/conahcnuj#1112).
#
# Here clean no-op rounds must instead end the run normally (exit 0) and close
# the empty early draft PR (so no draft containing only TODO.jsonl is left open
# or handed to a reviewer), without filing a bug report. Scenarios:
#   1. fresh issue, early draft PR #124 opened, model no-ops -> close #124, exit 0
#   2. early draft PR creation refused (no diff), model no-ops -> no close, exit 0
#   3. unit: gh_api_close_pr PATCHes the pulls endpoint with {"state":"closed"}
#   4. unit: branch_has_real_diff ignores TODO.jsonl-only commits and sees code
#   5. unit: finish_no_work_needed closes only when the branch has no real diff
#
# No secrets, no network.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/.." && pwd)"
DRIVER="${REPO}/bin/conahcnuj.sh"

ROOT="$(mktemp -d)"
WORK="${ROOT}/repo"
trap 'rm -rf "${ROOT}"' EXIT

setup_repo() {
  local dir="${1}"
  mkdir -p "${dir}"
  git -C "${dir}" init -q -b main
  git -C "${dir}" config user.email "test@example.com"
  git -C "${dir}" config user.name "test"
  git -C "${dir}" config commit.gpgsign false
  printf 'base\n' > "${dir}/file.txt"
  git -C "${dir}" add -A
  git -C "${dir}" commit -qm init
}
setup_repo "${WORK}"
OID="$(git -C "${WORK}" rev-parse HEAD)"

export GH_API_TEST_MODE=1
export OPENCODE_TEST_MODE=1
export CONAHCNUJ_REPO="conahcnuj/conahcnuj"
unset GITHUB_ACTIONS CONAHCNUJ_GITHUB_ACTIONS CONAHCNUJ_CI

# --- scenario 1: early draft PR exists, model cleanly makes no changes -------
TAPE1="${ROOT}/tape1.txt"
sed "s/OID_PLACEHOLDER/${OID}/" > "${TAPE1}" <<'EOF'
[{"login":"conahcnuj"}]
{"number": 1888, "title": "[Health] service-down: app units are inactive", "body": "makamujo-obs.service inactive", "labels": [], "state": "open"}
{"data":{"repository":{"defaultBranchRef":{"name":"main","target":{"oid":"OID_PLACEHOLDER"}}}}}
{"data":{"repository":{"pullRequests":{"nodes":[]}}}}
{"data":{"repository":{"pullRequests":{"nodes":[]}}}}
{"data":{"repository":{"id":"R_kgDOXmplR3p"}}}
{"data":{"createPullRequest":{"pullRequest":{"number":124}}}}
{"number":124,"state":"closed"}
EOF

export MOCK_OPENCODE_MODELS="opencode/first"
export MOCK_OPENCODE_NOOP="opencode/first"

LOG1="${ROOT}/run1.log"
RC1=0
(
  cd "${WORK}"
  CONAHCNUJ_MAX_SECONDS=120 bash "${DRIVER}" 1888 < "${TAPE1}"
) > "${LOG1}" 2>&1 || RC1=$?

if [[ ${RC1} -ne 0 ]]; then
  echo "----- scenario 1 run log -----"
  cat "${LOG1}"
  echo "------------------------------"
fi

[[ ${RC1} -eq 0 ]] || { echo "FAIL: scenario 1 exited ${RC1} (expected 0)"; exit 1; }
grep -q "Models finished cleanly without code changes; treating the issue as needing no code change." "${LOG1}" || { echo "FAIL: scenario 1 did not recognize the clean no-change outcome"; exit 1; }
grep -q "ERROR: no available model completed the work" "${LOG1}" && { echo "FAIL: scenario 1 logged a no-model-completed error for a clean no-change run"; exit 1; }
grep -q "Closing PR #124: the branch carries no code changes" "${LOG1}" || { echo "FAIL: scenario 1 did not close the empty early draft PR"; exit 1; }
grep -q "No code change is needed to resolve this issue; exiting cleanly." "${LOG1}" || { echo "FAIL: scenario 1 did not log a clean exit"; exit 1; }
grep -q "could not implement issue" "${LOG1}" && { echo "FAIL: scenario 1 logged an implementation failure"; exit 1; }
grep -q "filing a bug report issue" "${LOG1}" && { echo "FAIL: scenario 1 filed a bug report for an issue needing no code change"; exit 1; }
grep -q "Driver exited abnormally" "${LOG1}" && { echo "FAIL: scenario 1 triggered abnormal-exit reporting"; exit 1; }
grep -q "marking PR #124 ready for review" "${LOG1}" && { echo "FAIL: scenario 1 marked an empty PR ready for review"; exit 1; }
grep -q "Assigned .* as reviewer" "${LOG1}" && { echo "FAIL: scenario 1 requested a review on an empty PR"; exit 1; }

# The branch must not have gained any TODO.jsonl-rewriting commits and no
# metadata files may be left lying around in the work tree.
[[ "$(git -C "${WORK}" log --oneline | wc -l)" == "2" ]] || { echo "FAIL: scenario 1 expected only init + initial commit on the branch"; exit 1; }
[[ ! -e "${WORK}/.commit-msg" && ! -e "${WORK}/.branch-name" ]] || { echo "FAIL: scenario 1 left metadata files behind"; exit 1; }

# --- scenario 2: no PR could be created (no diff), model still cleanly no-op --
WORK2="${ROOT}/repo2"
setup_repo "${WORK2}"

TAPE2="${ROOT}/tape2.txt"
sed "s/OID_PLACEHOLDER/${OID}/" > "${TAPE2}" <<'EOF'
[{"login":"conahcnuj"}]
{"number": 1888, "title": "[Health] service-down: app units are inactive", "body": "makamujo-obs.service inactive", "labels": [], "state": "open"}
{"data":{"repository":{"defaultBranchRef":{"name":"main","target":{"oid":"OID_PLACEHOLDER"}}}}}
{"data":{"repository":{"pullRequests":{"nodes":[]}}}}
{"data":{"repository":{"pullRequests":{"nodes":[]}}}}
{"data":{"repository":{"id":"R_kgDOXmplR3p"}}}
{"data":null,"errors":[{"type":"UNPROCESSABLE","path":["createPullRequest"],"message":"no commits between base and head"}]}
EOF

LOG2="${ROOT}/run2.log"
RC2=0
(
  cd "${WORK2}"
  CONAHCNUJ_MAX_SECONDS=120 bash "${DRIVER}" 1888 < "${TAPE2}"
) > "${LOG2}" 2>&1 || RC2=$?

if [[ ${RC2} -ne 0 ]]; then
  echo "----- scenario 2 run log -----"
  cat "${LOG2}"
  echo "------------------------------"
fi

[[ ${RC2} -eq 0 ]] || { echo "FAIL: scenario 2 exited ${RC2} (expected 0)"; exit 1; }
grep -q "No code change is needed to resolve this issue; exiting cleanly." "${LOG2}" || { echo "FAIL: scenario 2 did not exit cleanly on no-change-needed"; exit 1; }
grep -q "filing a bug report issue" "${LOG2}" && { echo "FAIL: scenario 2 filed a bug report"; exit 1; }

# --- unit checks (source driver without running main) ------------------------
export CONAHCNUJ_IMPORT=1

# 3. gh_api_close_pr sends PATCH {"state":"closed"} to the pulls endpoint.
(
  # shellcheck source=lib/gh-api.sh
  source "${REPO}/lib/gh-api.sh"
  gh_api_call() {
    printf '%s\n%s\n%s\n' "${1}" "${2}" "${3}" > "${ROOT}/close-call.txt"
  }
  gh_api_close_pr "o" "r" "124"
)
[[ "$(sed -n '1p' "${ROOT}/close-call.txt")" == "PATCH" ]] || { echo "FAIL: gh_api_close_pr did not use PATCH"; exit 1; }
[[ "$(sed -n '2p' "${ROOT}/close-call.txt")" == "https://api.github.com/repos/o/r/pulls/124" ]] || { echo "FAIL: gh_api_close_pr targeted the wrong URL"; exit 1; }
[[ "$(sed -n '3p' "${ROOT}/close-call.txt")" == '{"state":"closed"}' ]] || { echo "FAIL: gh_api_close_pr sent the wrong payload"; exit 1; }

# 4. branch_has_real_diff distinguishes TODO.jsonl-only commits from code.
(
  # shellcheck source=bin/conahcnuj.sh
  source "${DRIVER}"
  cd "${WORK}"
  # base ref resolved from OID; HEAD already has the initial TODO.jsonl commit
  # (created by scenario 1). A TODO-only commit on top must not count either.
  printf '{"task":"still working"}\n' > TODO.jsonl
  git add -- TODO.jsonl
  git -c commit.gpgsign=false commit -qm "update TODO"
  if branch_has_real_diff "${OID}" "main"; then
    echo "FAIL: branch_has_real_diff returned true for a TODO.jsonl-only branch"
    exit 1
  fi
  printf 'real fix\n' >> file.txt
  git add -- file.txt
  git -c commit.gpgsign=false commit -qm "real fix"
  if ! branch_has_real_diff "${OID}" "main"; then
    echo "FAIL: branch_has_real_diff returned false for a branch with a real change"
    exit 1
  fi
)

# 5. finish_no_work_needed exits 0 and never closes a PR that has real changes.
(
  # shellcheck source=bin/conahcnuj.sh
  source "${DRIVER}"
  cd "${ROOT}"
  branch_has_real_diff() { return 1; }
  gh_api_close_pr() { printf '%s %s %s\n' "${1}" "${2}" "${3}" >> "${ROOT}/finish-close.txt"; }
  finish_no_work_needed "o" "r" "124" "main"
)
rc5=$?
[[ ${rc5} -eq 0 ]] || { echo "FAIL: finish_no_work_needed did not exit 0 (got ${rc5})"; exit 1; }
[[ "$(cat "${ROOT}/finish-close.txt")" == "o r 124" ]] || { echo "FAIL: finish_no_work_needed did not close the empty PR exactly once"; exit 1; }

rm -f "${ROOT}/finish-close.txt"
(
  # shellcheck source=bin/conahcnuj.sh
  source "${DRIVER}"
  cd "${ROOT}"
  branch_has_real_diff() { return 0; }
  gh_api_close_pr() { printf '%s %s %s\n' "${1}" "${2}" "${3}" >> "${ROOT}/finish-close.txt"; }
  finish_no_work_needed "o" "r" "124" "main"
)
rc5=$?
[[ ${rc5} -eq 0 ]] || { echo "FAIL: finish_no_work_needed (real diff) did not exit 0"; exit 1; }
[[ ! -e "${ROOT}/finish-close.txt" ]] || { echo "FAIL: finish_no_work_needed closed a PR that has a real diff"; exit 1; }

echo "conahcnuj no-change-needed clean exit passed"
