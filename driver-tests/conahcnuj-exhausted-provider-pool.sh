#!/usr/bin/env bash
# conahcnuj exhausted-provider-pool test (offline, regression for #1144).
#
# When the model pool belongs to a single provider (e.g. only OpenCode's
# free models), a run can lose models in stages:
#   1. the first model is cut short by a provider rate limit (#155)
#   2. the second model exits non-zero with an unclassified error
#   3. the third model hits the account-level "Free usage limit reached"
#      (quota/billing exhaustion), so the driver gives up on provider
#      opencode and skips every remaining model on it
# Round 1 and round 2 are not counted in env_failed_rounds, quota_failed_rounds
# or benign_failed_rounds. Counting only those three buckets made the driver
# report ENVIRONMENT_DOWN=0 and file a "the driver bug can be fixed" report
# (and an actionable weekly self-improvement finding) for what was purely an
# exhausted provider account.
#
#   1. rate limit + generic error + free usage limit all on provider opencode
#      -> environment/quota diagnosis, no driver-defect blame
#   2. a generic error on a provider still usable for environment/quota
#      (never given up on) next to quota exhaustion on another provider
#      -> still blames the run/driver generically, not the environment
#   3. pure rate limits with no environment/quota failure at all
#      -> unchanged: no environment diagnosis
#
# No secrets, no network.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/.." && pwd)"
DRIVER="${REPO}/bin/conahcnuj.sh"

ROOT="$(mktemp -d)"
trap 'rm -rf "${ROOT}"' EXIT

# Mocked response tape: fetch_issue, get_repo, find_pr_by_head_any (empty),
# find_pr_by_head (empty), repo id, create_pr, create_issue (bug report 25).
make_tape() {
  cat <<'EOF'
[{"login":"conahcnuj"}]
{"number": 14, "title": "exhausted provider pool", "body": "dummy body", "labels": [], "state": "open"}
{"data":{"repository":{"defaultBranchRef":{"name":"main","target":{"oid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}}}}
{"data":{"repository":{"pullRequests":{"nodes":[]}}}}
{"data":{"repository":{"pullRequests":{"nodes":[]}}}}
{"data":{"repository":{"id":"R_kgDOXmplR3p"}}}
{"data":{"createPullRequest":{"pullRequest":{"number":124}}}}
{"number": 25}
EOF
}

export GH_API_TEST_MODE=1
export OPENCODE_TEST_MODE=1
export CONAHCNUJ_REPO="conahcnuj/conahcnuj"
export CONAHCNUJ_MISSING_MODELS_FILE="${ROOT}/missing-models"
printf '# known dead\n' > "${CONAHCNUJ_MISSING_MODELS_FILE}"

run_scenario() {
  local name="${1}" work="${ROOT}/${2}"
  shift 2
  mkdir -p "${work}"
  git -C "${work}" init -q
  git -C "${work}" config user.email "test@example.com"
  git -C "${work}" config user.name "test"
  git -C "${work}" config commit.gpgsign false
  printf 'base\n' > "${work}/file.txt"
  git -C "${work}" add -A
  git -C "${work}" commit -qm init

  local log="${ROOT}/${name}.log" rc=0
  (
    cd "${work}"
    env "$@" CONAHCNUJ_MAX_SECONDS=120 bash "${DRIVER}" 14 < <(make_tape)
  ) > "${log}" 2>&1 || rc=$?

  echo "----- ${name} (exit ${rc}) -----"
  cat "${log}"
  echo "--------------------------------"

  printf '%s' "${rc}" > "${ROOT}/${name}.rc"
  printf '%s' "${log}" > "${ROOT}/${name}.logpath"
}

# --- scenario 1: the #1144 chain on provider opencode -----------------------
S1=scenario1
run_scenario "${S1}" work1 \
  "MOCK_OPENCODE_MODELS=$(printf '%s\n' opencode/big-pickle opencode/crux-alpha-free opencode/deepseek-v4.1-flash-free opencode/flint-v1.1-free)" \
  "MOCK_OPENCODE_RATE_LIMIT=opencode/big-pickle" \
  "MOCK_OPENCODE_ERROR=opencode/crux-alpha-free" \
  "MOCK_OPENCODE_FREE_USAGE_LIMIT=opencode/deepseek-v4.1-flash-free"

RC1="$(cat "${ROOT}/${S1}.rc")"
LOG1="$(cat "${ROOT}/${S1}.logpath")"
[[ "${RC1}" -eq 1 ]] || { echo "FAIL: scenario 1 exited ${RC1} (expected 1)"; exit 1; }
grep -q "Model opencode/big-pickle hit a rate limit" "${LOG1}" || { echo "FAIL: big-pickle rate limit not logged"; exit 1; }
grep -q "Model opencode/crux-alpha-free failed before completing the work; handing off to the next model" "${LOG1}" || { echo "FAIL: crux-alpha-free generic failure not logged"; exit 1; }
grep -q "Model opencode/deepseek-v4.1-flash-free failed before completing the work: provider quota/billing exhausted" "${LOG1}" || { echo "FAIL: deepseek quota exhaustion not logged"; exit 1; }
grep -q "Skipping opencode/flint-v1.1-free: provider opencode already exhausted its quota/billing" "${LOG1}" || { echo "FAIL: remaining opencode models were not skipped"; exit 1; }
grep -q "every model round died on an environment error (provider unreachable, credentials rejected, or quota/billing exhausted" "${LOG1}" || { echo "FAIL: scenario 1 did not diagnose the exhausted environment/quota"; exit 1; }

REPORT1="$(bash "${REPO}/bin/auto-drive-report.sh" "${LOG1}")"
grep -q 'outcome: environment-down' <<<"${REPORT1}" || { echo "FAIL: weekly report did not classify scenario 1 as environment-down"; printf '%s\n' "${REPORT1}"; exit 1; }
grep -q '^| environment-down | 1 |$' <<<"${REPORT1}" || { echo "FAIL: weekly outcomes table did not count scenario 1 as environment-down"; printf '%s\n' "${REPORT1}"; exit 1; }

# --- scenario 2: an unexplained failure on a still-usable provider ----------
S2=scenario2
run_scenario "${S2}" work2 \
  "MOCK_OPENCODE_MODELS=$(printf '%s\n' plain/a free/a free/b)" \
  "MOCK_OPENCODE_ERROR=plain/a" \
  "MOCK_OPENCODE_FREE_USAGE_LIMIT=free/a"

RC2="$(cat "${ROOT}/${S2}.rc")"
LOG2="$(cat "${ROOT}/${S2}.logpath")"
[[ "${RC2}" -eq 1 ]] || { echo "FAIL: scenario 2 exited ${RC2} (expected 1)"; exit 1; }
grep -q "Model plain/a failed before completing the work; handing off to the next model" "${LOG2}" || { echo "FAIL: plain/a did not run and hand off"; exit 1; }
grep -q "Skipping free/b: provider free already exhausted its quota/billing" "${LOG2}" || { echo "FAIL: free/b was not skipped after free quota exhaustion"; exit 1; }
grep -q "every model round died on an environment error" "${LOG2}" && { echo "FAIL: scenario 2 blamed the environment although provider plain failed for an unexplained reason"; exit 1; }

# --- scenario 3: pure rate limits still do not become an environment error --
S3=scenario3
run_scenario "${S3}" work3 \
  "MOCK_OPENCODE_MODELS=$(printf '%s\n' rlx/a rlx/b)" \
  "MOCK_OPENCODE_RATE_LIMIT=rlx/a rlx/b"

RC3="$(cat "${ROOT}/${S3}.rc")"
LOG3="$(cat "${ROOT}/${S3}.logpath")"
[[ "${RC3}" -eq 1 ]] || { echo "FAIL: scenario 3 exited ${RC3} (expected 1)"; exit 1; }
grep -q "every model round died on an environment error" "${LOG3}" && { echo "FAIL: scenario 3 diagnosed pure rate limits as an environment error"; exit 1; }

# --- unit: the report body for scenario 1's diagnosis blames no driver bug --
export CONAHCNUJ_IMPORT=1
# shellcheck source=bin/conahcnuj.sh
source "${DRIVER}"

RUN_LOG_FILE="${LOG1}"
ENVIRONMENT_DOWN="1"
BODY_ENV="$(report_bug_body 1 "conahcnuj" "conahcnuj" "1944" "b" "150d349")"
grep -q "Nothing in the log below points at a driver defect" <<<"${BODY_ENV}" || { echo "FAIL: environment report body still blames a driver defect"; exit 1; }
grep -q "the driver bug can be fixed" <<<"${BODY_ENV}" && { echo "FAIL: environment report body asks for a driver bug fix"; exit 1; }

echo "conahcnuj exhausted-provider-pool handling passed"
