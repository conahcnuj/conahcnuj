#!/usr/bin/env bash
# conahcnuj free-tier usage-limit test (offline).
#
# OpenCode's free tier answers every model with the same
# "Free usage limit reached. ... subscribe to OpenCode Go" error once the
# account's free allowance is spent. That is account-level quota exhaustion,
# not a transient per-model rate limit: trying the rest of the free list can
# never succeed. The driver must give up on the provider after the first such
# round (instead of burning every model on it, as the run that filed #1072
# did) and end with the environment/quota diagnosis instead of a bogus
# driver-defect bug report.
#
# The message still matches the rate-limit watchdog, so the round is aborted
# immediately and #653's no-hang behaviour is preserved.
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

# fetch_issue, get_repo, find_pr_by_head_any (empty), find_pr_by_head
# (empty), repo id, create_pr, create_issue (the run cannot succeed).
TAPE="${ROOT}/tape.txt"
cat > "${TAPE}" <<'EOF'
[{"login":"conahcnuj"}]
{"number": 14, "title": "test issue, free tier exhausted", "body": "dummy body", "labels": [], "state": "open"}
{"data":{"repository":{"defaultBranchRef":{"name":"main","target":{"oid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}}}}
{"data":{"repository":{"pullRequests":{"nodes":[]}}}}
{"data":{"repository":{"pullRequests":{"nodes":[]}}}}
{"data":{"repository":{"id":"R_kgDOXmplR3p"}}}
{"data":{"createPullRequest":{"pullRequest":{"number":124}}}}
{"number": 25}
EOF

export GH_API_TEST_MODE=1
export OPENCODE_TEST_MODE=1
export CONAHCNUJ_REPO="conahcnuj/conahcnuj"

LOG="${ROOT}/run.log"
RC=0
(
  cd "${WORK}"
  CONAHCNUJ_MAX_SECONDS=120 \
    MOCK_OPENCODE_MODELS="$(printf '%s\n' free/a free/b free/c)" \
    MOCK_OPENCODE_FREE_USAGE_LIMIT="free/a free/b free/c" \
    bash "${DRIVER}" 14 < "${TAPE}"
) > "${LOG}" 2>&1 || RC=$?

echo "----- free-tier usage limit drops the provider -----"
cat "${LOG}"
echo "--------------------------------------------------"

[[ ${RC} -eq 1 ]] || { echo "FAIL: the run exited ${RC} (expected 1)"; exit 1; }

# The first free model names the account-level exhaustion...
grep -q "Model free/a failed before completing the work: provider quota/billing exhausted; giving up on provider free" "${LOG}" || { echo "FAIL: free/a was not diagnosed as quota/billing exhaustion"; exit 1; }
# ...and the rest of the provider is skipped without spending a round.
grep -q "Skipping free/b: provider free already exhausted its quota/billing" "${LOG}" || { echo "FAIL: free/b was not skipped"; exit 1; }
grep -q "Skipping free/c: provider free already exhausted its quota/billing" "${LOG}" || { echo "FAIL: free/c was not skipped"; exit 1; }
grep -q "opencode: trying model free/b" "${LOG}" && { echo "FAIL: free/b ran despite the exhausted account"; exit 1; }
grep -q "opencode: trying model free/c" "${LOG}" && { echo "FAIL: free/c ran despite the exhausted account"; exit 1; }
grep -q "partial change from free/b" "${WORK}/conahcnuj.mock" && { echo "FAIL: free/b left a partial change"; exit 1; }
# The run is reported as an exhausted environment, not a driver defect, and
# no bug report is filed (quota exhaustion is not a driver bug).
grep -q "every model round died on an environment error (provider unreachable, credentials rejected, or quota/billing exhausted" "${LOG}" || { echo "FAIL: no environment/quota diagnosis in the log"; exit 1; }
grep -q "Environment/quota unavailable (exit 1); not filing a bug report" "${LOG}" || { echo "FAIL: quota-exhausted run filed or attempted a bug report"; exit 1; }
grep -q "Bug report issue #25 created" "${LOG}" && { echo "FAIL: quota-exhausted run filed a bug report"; exit 1; }

# ---------------------------------------------------------------------------
# Unit: the free-tier message is quota-level (provider-wide) but still trips
# the rate-limit watchdog, so the round is not left hanging (#653).
# ---------------------------------------------------------------------------
# shellcheck source=lib/opencode.sh
source "${REPO}/lib/opencode.sh"

F="${ROOT}/events.jsonl"
printf '%s\n' '{"type":"error","error":{"name":"APIError","data":{"message":"AI_APICallError: Free usage limit reached. Connect a provider or subscribe to OpenCode Go to keep going, or switch models."}}}' > "${F}"
opencode_round_is_quota_exhausted "${F}" || { echo "FAIL: the free-tier usage limit was not classified as quota exhaustion"; exit 1; }
opencode_round_is_rate_limited "${F}" || { echo "FAIL: the watchdog no longer aborts the free-tier usage limit (#653 regression)"; exit 1; }
opencode_round_is_environment "${F}" && { echo "FAIL: the free-tier usage limit was classified as an environment error"; exit 1; }
opencode_round_is_model_gone "${F}" && { echo "FAIL: the free-tier usage limit was classified as a gone model"; exit 1; }

# It is matched on opencode's own stderr log too, where --print-logs puts the
# stream error the watchdog sees.
E="${ROOT}/opencode-stderr.log"
printf '%s\n' 'timestamp=2026-12-12T02:01:00.000Z level=ERROR run=abc message="stream error" providerID=opencode modelID=big-pickle error.error="AI_APICallError: Free usage limit reached."' > "${E}"
: > "${F}"
opencode_round_is_quota_exhausted "${F}" "${E}" || { echo "FAIL: the free-tier usage limit on stderr was not classified as quota exhaustion"; exit 1; }

# Spaced JSON (some serializers emit `"type": "error"`) must still be
# classified: missing it misreads quota exhaustion as a plain rate limit and
# burns the whole provider's model list (#1072).
printf '%s\n' '{"type": "error", "error": {"name": "APIError", "data": {"message": "Free usage limit reached. Connect a provider or subscribe to OpenCode Go to keep going, or switch models."}}}' > "${F}"
: > "${E}"
opencode_round_is_quota_exhausted "${F}" "${E}" || { echo "FAIL: spaced-json free-tier usage limit was not classified as quota exhaustion"; exit 1; }
opencode_round_is_rate_limited "${F}" "${E}" || { echo "FAIL: spaced-json free-tier usage limit no longer trips the rate-limit watchdog"; exit 1; }

# The shipping opencode 2.x event shape is `{"type":"error",...,"error":{"type":
# "provider.free-limit","message":"..."}}` -- no `name` / `data.message` nesting.
# Cover it explicitly: the old test shapes alone let a stale driver (the one
# pinned by the caller in #1081) misread quota exhaustion as a rate limit.
printf '%s\n' '{"type":"error","timestamp":1797507733974,"sessionID":"ses_d7c30a64dffeZ3rcwQAhFVb3sB","error":{"type":"provider.free-limit","message":"Free usage limit reached. Connect a provider or subscribe to OpenCode Go to keep going, or switch models."}}' > "${F}"
: > "${E}"
opencode_round_is_quota_exhausted "${F}" "${E}" || { echo "FAIL: the v2 provider.free-limit error event was not classified as quota exhaustion"; exit 1; }
opencode_round_is_rate_limited "${F}" "${E}" || { echo "FAIL: the v2 provider.free-limit error event no longer trips the rate-limit watchdog"; exit 1; }

# Words in a model's own text must not count: the classification keys off
# error events / error log lines only.
printf '%s\n' '{"type":"text","part":{"type":"text","text":"Free usage limit reached"}}' > "${F}"
: > "${E}"
opencode_round_is_quota_exhausted "${F}" "${E}" && { echo "FAIL: text events were classified as quota exhaustion"; exit 1; }

echo "conahcnuj free-tier usage-limit handling passed"
