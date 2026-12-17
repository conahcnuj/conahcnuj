#!/usr/bin/env bash
# conahcnuj CI-mode flow test (offline).
#
# In GitHub Actions, waiting for a human reviewer's approval is not realistic:
# the run must end as soon as the PR has been handed to the owner (the reviewer
# assignment / review request), and the pull_request_review trigger starts the
# next run for any feedback. This drives the real bin/conahcnuj.sh state
# machine with GITHUB_ACTIONS=true against mocked API tapes that never answer
# with an approval: a driver that still polls for the verdict would hang or
# exhaust its budget, so the test proves the run ends at the review request.
#
# Both reviewDecision values seen on a fresh PR are covered: REVIEW_REQUIRED
# and null (no review submitted yet). A null decision with no review threads
# used to be read as "a reviewer is still composing", which put even a CI run
# into the human-wait loop and left the Actions job running with no review
# request ever sent (issue #1079).
#
# No secrets, no network.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/.." && pwd)"
DRIVER="${REPO}/bin/conahcnuj.sh"

ROOT="$(mktemp -d)"
trap 'rm -rf "${ROOT}"' EXIT

export GH_API_TEST_MODE=1
export OPENCODE_TEST_MODE=1
export MOCK_OPENCODE_MODELS="opencode/first"
export CONAHCNUJ_REPO="conahcnuj/conahcnuj"

unset CONAHCNUJ_COMMIT_MODEL CONAHCNUJ_MODEL_LABEL_FILE CONAHCNUJ_SESSION_MODEL \
  CONAHCNUJ_RUN_TIMEOUT_SECONDS OPENCODE_LAST_MODEL

run_case() {
  local label="${1}" decision_value="${2}"
  local case_root="${ROOT}/${label}"
  local work="${case_root}/repo"
  mkdir -p "${work}"

  git -C "${work}" init -q
  git -C "${work}" config user.email "test@example.com"
  git -C "${work}" config user.name "test"
  git -C "${work}" config commit.gpgsign false
  printf 'base\n' > "${work}/file.txt"
  printf '# Guide\nCI fixture README\n' > "${work}/README.md"
  git -C "${work}" add -A
  git -C "${work}" commit -qm init

  # The tape has no APPROVED review: the run must not need one. It ends at the
  # request_review call (the `{}` after the successful conditions poll).
  local tape="${case_root}/tape.txt"
  cat > "${tape}" <<EOF
[{"login":"conahcnuj"}]
{"number": 10, "title": "CI mode", "body": "End at the review request.", "labels": [], "state": "open"}
{"data":{"repository":{"defaultBranchRef":{"name":"main","target":{"oid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}}}}
{"data":{"repository":{"pullRequests":{"nodes":[]}}}}
{"data":{"repository":{"pullRequests":{"nodes":[]}}}}
{"data":{"repository":{"id":"R_kgDOXmplR3p"}}}
{"data":{"createPullRequest":{"pullRequest":{"number":123}}}}
{}
{"data":{"repository":{"pullRequest":{"reviewDecision":${decision_value},"reviews":{"nodes":[]},"comments":{"nodes":[]},"reviewThreads":{"nodes":[]}}}}}
{"data":{"repository":{"pullRequest":{"mergeable":"MERGEABLE","mergeStateStatus":"BLOCKED","commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"PENDING"}}}]}}}}}
{"data":{"repository":{"pullRequest":{"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"SUCCESS"}}}]}}}}}
{}
EOF

  local log="${case_root}/run.log"
  local rc=0
  # GITHUB_ACTIONS=true is what the runner provides: the driver must end at the
  # review request. A short budget keeps a regression from hanging for long.
  (
    cd "${work}"
    GITHUB_ACTIONS=true CONAHCNUJ_MAX_SECONDS=10 bash "${DRIVER}" 10 < "${tape}"
  ) > "${log}" 2>&1 || rc=$?

  if [[ ${rc} -ne 0 ]]; then
    echo "----- conahcnuj CI-mode run log (${label}) -----"
    cat "${log}"
    echo "-----------------------------------------------"
  fi

  [[ ${rc} -eq 0 ]] || { echo "FAIL (${label}): driver exited ${rc} (expected 0)"; exit 1; }

  grep -q "Assigned conahcnuj as reviewer on PR #123" "${log}" || { echo "FAIL (${label}): the owner was not assigned as reviewer"; exit 1; }
  grep -q "Review requested on PR #123 (reviewer: conahcnuj): https://github.com/conahcnuj/conahcnuj/pull/123" "${log}" || { echo "FAIL (${label}): the PR was not handed to the owner"; exit 1; }
  # The review request is the end of a CI run: no polling for an approval, and
  # no claim that a human approved.
  grep -q "waiting for the reviewer's decision" "${log}" && { echo "FAIL (${label}): the CI run kept waiting for the reviewer"; exit 1; }
  grep -q "Ready to merge" "${log}" && { echo "FAIL (${label}): the CI run waited for an approval it never got"; exit 1; }
  ! grep -q "time budget is exhausted" "${log}" || { echo "FAIL (${label}): the CI run burned its budget waiting"; exit 1; }

  echo "conahcnuj CI-mode (${label}) review-request completion passed"
}

run_case required '"REVIEW_REQUIRED"'
run_case null 'null'

echo "All conahcnuj CI-mode tests passed"
