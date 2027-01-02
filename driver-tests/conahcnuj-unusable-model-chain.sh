#!/usr/bin/env bash
# conahcnuj unusable-model chain test (offline, regression for #1128 / #1934).
#
# A run can lose every model without any of the rounds being a driver defect:
#   1. a model asks for input the non-interactive run cannot answer (Web Search)
#   2. the next model is not available in the driver's country/region
#   3. the next model dies on account-level free-tier quota exhaustion
# Round 1 and round 2 are benign model-level conditions; round 3 is a
# provider-level quota failure. The driver must classify the geo-blocked model
# as gone (remembering it in the missing-models list, not dropping the whole
# provider), and must diagnose the environment/quota failure instead of filing a
# "driver bug" report when at least one environment/quota failure happened and
# every other round was benign. Benign failures alone, without an environment/
# quota failure, must still file a generic bug report (#1934's #1128 report).
#
# No secrets, no network.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/.." && pwd)"
DRIVER="${REPO}/bin/conahcnuj.sh"

ROOT="$(mktemp -d)"
WORK="${ROOT}/repo"
WORK2="${ROOT}/repo2"
MISSING="${ROOT}/missing-models"
MISSING2="${ROOT}/missing-models2"
trap 'rm -rf "${ROOT}"' EXIT
mkdir -p "${WORK}" "${WORK2}"

for _dir in "${WORK}" "${WORK2}"; do
  git -C "${_dir}" init -q
  git -C "${_dir}" config user.email "test@example.com"
  git -C "${_dir}" config user.name "test"
  git -C "${_dir}" config commit.gpgsign false
  printf 'base\n' > "${_dir}/file.txt"
  git -C "${_dir}" add -A
  git -C "${_dir}" commit -qm init
done
unset _dir

TAPE="${ROOT}/tape.txt"
cat > "${TAPE}" <<'EOF'
[{"login":"conahcnuj"}]
{"number": 1934, "title": "unusable model chain", "body": "dummy body", "labels": [], "state": "open"}
{"data":{"repository":{"defaultBranchRef":{"name":"main","target":{"oid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}}}}
{"data":{"repository":{"pullRequests":{"nodes":[]}}}}
{"data":{"repository":{"pullRequests":{"nodes":[]}}}}
{"data":{"repository":{"id":"R_kgDOXmplR3p"}}}
{"data":{"createPullRequest":{"pullRequest":{"number":124}}}}
{"number": 25}
EOF

printf '# known dead\n' > "${MISSING}"

export GH_API_TEST_MODE=1
export OPENCODE_TEST_MODE=1
export CONAHCNUJ_REPO="conahcnuj/conahcnuj"
export CONAHCNUJ_MISSING_MODELS_FILE="${MISSING}"
MOCK_OPENCODE_MODELS="$(printf '%s\n' opencode/input-a opencode/geo-b opencode/quota-c opencode/unreached-d)"
export MOCK_OPENCODE_MODELS

LOG1="${ROOT}/run1.log"
RC1=0
(
  cd "${WORK}"
  CONAHCNUJ_MAX_SECONDS=120 \
    MOCK_OPENCODE_INPUT_CANCELLED="opencode/input-a" \
    MOCK_OPENCODE_DEPRECATED="opencode/geo-b" \
    MOCK_OPENCODE_QUOTA="opencode/quota-c" \
    bash "${DRIVER}" 1934 < "${TAPE}"
) > "${LOG1}" 2>&1 || RC1=$?

echo "----- scenario 1: cancelled input -> geo-blocked model -> quota exhaustion -----"
cat "${LOG1}"
echo "------------------------------------------------------------------------------"

[[ ${RC1} -eq 1 ]] || { echo "FAIL: scenario 1 exited ${RC1} (expected 1)"; exit 1; }
grep -q "Model opencode/input-a failed before completing the work: cancelled a request for input this run cannot answer" "${LOG1}" || { echo "FAIL: input cancellation not diagnosed"; exit 1; }
grep -q "Model opencode/geo-b failed before completing the work: the model itself is gone" "${LOG1}" || { echo "FAIL: geo-blocked model not diagnosed as gone"; exit 1; }
grep -qxF "opencode/geo-b" "${MISSING}" || { echo "FAIL: geo-blocked model was not persisted to the missing-models list"; exit 1; }
grep -q "Model opencode/quota-c failed before completing the work: provider quota/billing exhausted" "${LOG1}" || { echo "FAIL: quota exhaustion not diagnosed"; exit 1; }
grep -q "Skipping opencode/unreached-d: provider opencode already exhausted its quota/billing" "${LOG1}" || { echo "FAIL: rest of the exhausted provider was not skipped"; exit 1; }
grep -q "every model round died on an environment error" "${LOG1}" || { echo "FAIL: no environment diagnosis in the log"; exit 1; }
grep -q "Environment/quota unavailable (exit 1); not filing a bug report" "${LOG1}" || { echo "FAIL: environment/quota chain was reported as a driver bug"; exit 1; }
grep -q "Bug report issue #25 created" "${LOG1}" && { echo "FAIL: environment/quota chain filed a bug report"; exit 1; }

printf '# known dead\n' > "${MISSING2}"
LOG2="${ROOT}/run2.log"
RC2=0
(
  cd "${WORK2}"
  CONAHCNUJ_MAX_SECONDS=120 \
    MOCK_OPENCODE_MODELS="$(printf '%s\n' opencode/input-a opencode/geo-b opencode/geo-c)" \
    MOCK_OPENCODE_INPUT_CANCELLED="opencode/input-a" \
    MOCK_OPENCODE_DEPRECATED="opencode/geo-b opencode/geo-c" \
    bash "${DRIVER}" 1934 < "${TAPE}"
) > "${LOG2}" 2>&1 || RC2=$?

echo "----- scenario 2: benign failures alone still file a generic bug report -----"
cat "${LOG2}"
echo "----------------------------------------------------------------------------"

[[ ${RC2} -eq 1 ]] || { echo "FAIL: scenario 2 exited ${RC2} (expected 1)"; exit 1; }
grep -q "every model round died on an environment error" "${LOG2}" && { echo "FAIL: environment diagnosis printed without an environment/quota failure"; exit 1; }
grep -q "Bug report issue #25 created" "${LOG2}" || { echo "FAIL: no generic bug report was filed"; exit 1; }

# ---------------------------------------------------------------------------
# Unit: the geo-block error event classifies as a gone model, not an
# environment failure, and words in a model's text do not count.
# ---------------------------------------------------------------------------
# shellcheck source=lib/opencode.sh
source "${REPO}/lib/opencode.sh"

F="${ROOT}/events.jsonl"
printf '%s\n' '{"type":"error","error":{"name":"APIError","data":{"message":"This model is not available in your country"}}}' > "${F}"
opencode_round_is_model_gone "${F}" || { echo "FAIL: a geo-blocked model was not classified as gone"; exit 1; }
opencode_round_is_environment "${F}" && { echo "FAIL: a geo-blocked model was classified as environment"; exit 1; }

printf '%s\n' '{"type":"error","error":{"name":"APIError","data":{"message":"This model is not supported in your region"}}}' > "${F}"
opencode_round_is_model_gone "${F}" || { echo "FAIL: a region-blocked model was not classified as gone"; exit 1; }
opencode_round_is_environment "${F}" && { echo "FAIL: a region-blocked model was classified as environment"; exit 1; }

printf '%s\n' '{"type":"error","error":{"name":"APIError","data":{"message":"AI_APICallError: Cannot connect to API: Unable to connect"}}}' > "${F}"
opencode_round_is_model_gone "${F}" && { echo "FAIL: a connection failure was classified as a gone model"; exit 1; }

printf '%s\n' '{"type":"text","part":{"type":"text","text":"This model is not available in your country"}}' > "${F}"
opencode_round_is_model_gone "${F}" && { echo "FAIL: text events were classified as a gone model"; exit 1; }

echo "conahcnuj unusable-model chain handling passed"
