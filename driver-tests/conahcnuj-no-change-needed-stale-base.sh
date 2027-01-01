#!/usr/bin/env bash
# conahcnuj "no code change needed" with a stale base ref (offline). Issue #1130.
#
# Reproduction from nahcnuj/makamujo#1938: a health-alert issue needed no code
# change, and the model left the working tree clean with no commit and no
# .commit-msg. The local origin/<default_branch> ref lagged the live default
# branch tip returned by the API (or the initial TODO.jsonl-only commit was
# mistaken for an implementation), so branch_has_commits compared HEAD against
# the wrong base and reported "branch already carries commits". implement() then
# logged "Model ... produced no complete work." twice, failed with "no available
# model completed the work", exited 1 and filed a bogus bug report.
#
# Helper calls that know only the base branch name must compare against the live
# default-branch OID resolved at run start, and a clean no-op round on a branch
# without a real diff must exit cleanly and close the empty early draft PR.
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
git -C "${WORK}" init -q -b main
git -C "${WORK}" config user.email "test@example.com"
git -C "${WORK}" config user.name "test"
git -C "${WORK}" config commit.gpgsign false
printf 'base\n' > "${WORK}/file.txt"
git -C "${WORK}" add -A
git -C "${WORK}" commit -qm init
OLD_OID="$(git -C "${WORK}" rev-parse HEAD)"

# The default branch advances on GitHub after the runner's checkout; the local
# remote-tracking ref stays at OLD_OID while the API reports NEW_OID.
printf 'newer default branch\n' > "${WORK}/newer.txt"
git -C "${WORK}" add -A
git -C "${WORK}" commit -qm "newer default commit"
NEW_OID="$(git -C "${WORK}" rev-parse HEAD)"
git -C "${WORK}" branch -f "origin/main" "${OLD_OID}"

# The driver creates the fresh feature branch off the live default-branch OID
# and commits only the initial TODO.jsonl placeholder.
git -C "${WORK}" checkout -q -b "conahcnuj/1938-health" "${NEW_OID}"
printf '{"task":"Implement issue #1938: [Health] stream unhealthy"}\n' > "${WORK}/TODO.jsonl"
git -C "${WORK}" add -A
git -C "${WORK}" commit -qm "Initial commit"

TAPE="${ROOT}/tape.txt"
sed "s/OID_PLACEHOLDER/${NEW_OID}/" > "${TAPE}" <<'EOF'
[{"login":"conahcnuj"}]
{"number": 1938, "title": "[Health] stream unhealthy", "body": "The stream is unhealthy.", "labels": [], "state": "open"}
{"data":{"repository":{"defaultBranchRef":{"name":"main","target":{"oid":"OID_PLACEHOLDER"}}}}}
{"data":{"repository":{"pullRequests":{"nodes":[]}}}}
{"data":{"repository":{"pullRequests":{"nodes":[]}}}}
{"data":{"repository":{"id":"R_kgDOXmplR3p"}}}
{"data":{"createPullRequest":{"pullRequest":{"number":124}}}}
{"number":124,"state":"closed"}
EOF

export GH_API_TEST_MODE=1
export OPENCODE_TEST_MODE=1
export CONAHCNUJ_REPO="conahcnuj/conahcnuj"
export MOCK_OPENCODE_MODELS="opencode/first"
export MOCK_OPENCODE_NOOP="opencode/first"
unset GITHUB_ACTIONS CONAHCNUJ_GITHUB_ACTIONS CONAHCNUJ_CI

LOG="${ROOT}/run.log"
RC=0
(
  cd "${WORK}"
  CONAHCNUJ_MAX_SECONDS=120 bash "${DRIVER}" 1938 < "${TAPE}"
) > "${LOG}" 2>&1 || RC=$?

if [[ ${RC} -ne 0 ]]; then
  echo "----- scenario run log -----"
  cat "${LOG}"
  echo "----------------------------"
fi

[[ ${RC} -eq 0 ]] || { echo "FAIL: driver exited ${RC} (expected 0)"; exit 1; }
grep -q "Models finished cleanly without code changes; treating the issue as needing no code change." "${LOG}" || { echo "FAIL: clean no-op outcome not recognized"; exit 1; }
grep -q "No code change is needed to resolve this issue; exiting cleanly." "${LOG}" || { echo "FAIL: did not exit cleanly"; exit 1; }
grep -q "Closing PR #124: the branch carries no code changes" "${LOG}" || { echo "FAIL: did not close the empty early draft PR"; exit 1; }
grep -q "produced no complete work" "${LOG}" && { echo "FAIL: treated a clean no-op as incomplete work"; exit 1; }
grep -q "found the branch already implemented" "${LOG}" && { echo "FAIL: mistook the stale base for an implemented branch"; exit 1; }
grep -q "ERROR: no available model completed the work" "${LOG}" && { echo "FAIL: logged a no-model-completed error"; exit 1; }
grep -q "filing a bug report issue" "${LOG}" && { echo "FAIL: filed a bogus bug report"; exit 1; }

# Unit check: with DEFAULT_BRANCH_OID set to the live default tip, the helpers
# ignore the stale origin/main ref and see only the initial TODO.jsonl commit.
export CONAHCNUJ_IMPORT=1
(
  # shellcheck source=bin/conahcnuj.sh
  source "${DRIVER}"
  cd "${WORK}"
  DEFAULT_BRANCH_OID="${NEW_OID}"
  if branch_has_commits "" "main"; then
    echo "FAIL: branch_has_commits returned true for a TODO.jsonl-only branch"
    exit 1
  fi
  if branch_has_real_diff "" "main"; then
    echo "FAIL: branch_has_real_diff returned true for a TODO.jsonl-only branch"
    exit 1
  fi
  printf 'real fix\n' >> "${WORK}/file.txt"
  git -C "${WORK}" add -A
  git -C "${WORK}" -c commit.gpgsign=false commit -qm "real fix"
  if ! branch_has_commits "" "main"; then
    echo "FAIL: branch_has_commits returned false for a branch with a real change"
    exit 1
  fi
  if ! branch_has_real_diff "" "main"; then
    echo "FAIL: branch_has_real_diff returned false for a branch with a real change"
    exit 1
  fi
)

echo "conahcnuj no-change-needed stale-base passed"
