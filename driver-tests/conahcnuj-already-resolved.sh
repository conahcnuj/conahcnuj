#!/usr/bin/env bash
# conahcnuj "issue already resolved by a merged PR" flow test (offline).
#
# A fix can land and the issue be reopened afterwards (for example the owner
# asking about deployment). A new branch would be identical to the default
# branch, every model would correctly do nothing, and the driver used to
# exhaust its models and exit 1, filing a bug report (issue #1069). When a
# merged pull request already resolved the issue on the default branch, the
# driver must end cleanly without creating a branch or a pull request.
#
# No secrets, no network.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/.." && pwd)"
DRIVER="${REPO}/bin/conahcnuj.sh"

# The helper itself is exercised directly as well: only a merged PR whose base
# is the default branch counts, while open references and merges into other
# branches do not.
# shellcheck source=lib/gh-api.sh
. "${REPO}/lib/gh-api.sh"
export GH_API_TEST_MODE=1

MERGED_MAIN='{"data":{"repository":{"issue":{"closedByPullRequestsReferences":{"nodes":[{"number":1740,"merged":false,"baseRefName":"main"},{"number":1739,"merged":true,"baseRefName":"main"}]}}}}}'
MERGED_OTHER='{"data":{"repository":{"issue":{"closedByPullRequestsReferences":{"nodes":[{"number":1739,"merged":true,"baseRefName":"develop"}]}}}}}'
OPEN_ONLY='{"data":{"repository":{"issue":{"closedByPullRequestsReferences":{"nodes":[{"number":1740,"merged":false,"baseRefName":"main"}]}}}}}'

[[ "$(printf '%s\n' "${MERGED_MAIN}" | gh_api_issue_merged_pr nahcnuj makamujo 1738 main)" == "1739" ]] || { echo "FAIL: the merged PR on the default branch was not found"; exit 1; }
[[ -z "$(printf '%s\n' "${MERGED_OTHER}" | gh_api_issue_merged_pr nahcnuj makamujo 1738 main)" ]] || { echo "FAIL: a merge into another branch was treated as resolving the issue"; exit 1; }
[[ -z "$(printf '%s\n' "${OPEN_ONLY}" | gh_api_issue_merged_pr nahcnuj makamujo 1738 main)" ]] || { echo "FAIL: an open reference was treated as resolving the issue"; exit 1; }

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
git -C "${WORK}" branch -M main

# Mocked response tape, in call order:
#   reviewer lookup, fetch_issue (reopened), get_repo, issue_merged_pr
#   (already merged on main). The driver must stop there: no branch, no model
#   round, no PR, and above all no bug report.
TAPE="${ROOT}/tape.txt"
cat > "${TAPE}" <<'EOF'
[{"login":"conahcnuj"}]
{"number": 30, "title": "docs: generate the design from the source", "body": "The change already merged", "labels": [], "state": "open", "state_reason": "reopened"}
{"data":{"repository":{"defaultBranchRef":{"name":"main","target":{"oid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}}}}
{"data":{"repository":{"issue":{"closedByPullRequestsReferences":{"nodes":[{"number":1739,"merged":true,"baseRefName":"main"}]}}}}}
EOF

export OPENCODE_TEST_MODE=1
export MOCK_OPENCODE_MODELS="opencode/first"
export CONAHCNUJ_REPO="conahcnuj/conahcnuj"

LOG="${ROOT}/run.log"
RC=0
(
  cd "${WORK}"
  CONAHCNUJ_MAX_SECONDS=120 bash "${DRIVER}" 30 < "${TAPE}"
) > "${LOG}" 2>&1 || RC=$?

if [[ ${RC} -ne 0 ]]; then
  echo "----- conahcnuj run log -----"
  cat "${LOG}"
  echo "-----------------------------"
fi

[[ ${RC} -eq 0 ]] || { echo "FAIL: driver exited ${RC} (expected 0)"; exit 1; }

grep -q "already resolved by merged PR #1739" "${LOG}" || { echo "FAIL: the merged resolution was not recognised"; exit 1; }
grep -q "Feature branch:" "${LOG}" && { echo "FAIL: a feature branch was created for an already resolved issue"; exit 1; }
grep -q "Implementing with available models" "${LOG}" && { echo "FAIL: the model fall-through ran for an already resolved issue"; exit 1; }
grep -q "Creating an initial commit" "${LOG}" && { echo "FAIL: an initial commit was created for an already resolved issue"; exit 1; }
grep -q "Driver exited abnormally" "${LOG}" && { echo "FAIL: a bug report was filed for an already resolved issue"; exit 1; }

[[ "$(git -C "${WORK}" branch --show-current)" == "main" ]] || { echo "FAIL: the working tree moved off the default branch"; exit 1; }
[[ "$(git -C "${WORK}" rev-list --count HEAD)" == "1" ]] || { echo "FAIL: a commit was created for an already resolved issue"; exit 1; }
[[ ! -e "${WORK}/TODO.jsonl" ]] || { echo "FAIL: TODO.jsonl was created for an already resolved issue"; exit 1; }

echo "conahcnuj already-resolved issue handling passed"
