#!/usr/bin/env bash
# Review-feedback checkpoint tests (offline).
#
# The driver re-reads a PR's reviews while it is already running -- during the
# constraints (CI / mergeable) poll and right before a review hand-off -- and
# turns new feedback into another feedback round instead of leaving it to a new
# workflow run (which would cancel and restart the driver). These tests pin the
# two pieces that make that safe:
#
#   - review_state_actionable() classifies a review payload the way the driver
#     always has (requested changes / commented / unresolved threads are work;
#     APPROVED or an empty payload is not);
#   - review_feedback_arrived() reports only feedback whose fingerprint differs
#     from the one this run already handled, so the bot's own thread replies do
#     not loop, while another bot's review (CodeQL) does count as feedback;
#   - poll_conditions() returns 2 (not a constraint failure) when the
#     checkpoint sees new feedback, so the caller goes straight back to the
#     feedback phase.
#
# No secrets, no network.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/.." && pwd)"

export GH_API_TEST_MODE=1
export CONAHCNUJ_IMPORT=1
# shellcheck source=bin/conahcnuj.sh
. "${REPO}/bin/conahcnuj.sh"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "$*: passed"; }

# --- review_state_actionable ------------------------------------------------

review_state_actionable "CHANGES_REQUESTED" "" || fail "CHANGES_REQUESTED must be actionable"
review_state_actionable "COMMENTED" "" || fail "COMMENTED must be actionable"
review_state_actionable "REVIEW_REQUIRED" "" || fail "REVIEW_REQUIRED must be actionable"
review_state_actionable "null" "a thread line" || fail "null decision with an unresolved thread must be actionable"
review_state_actionable "" "a thread line" || fail "empty decision with an unresolved thread must be actionable"
if review_state_actionable "APPROVED" "a thread line"; then
  fail "APPROVED must not be actionable even with an unresolved thread"
fi
if review_state_actionable "null" ""; then
  fail "an empty payload must not be actionable"
fi
pass "review_state_actionable classifies feedback"

# --- review_feedback_arrived ------------------------------------------------

# The helper reads one reviews payload through gh_api_fetch_reviews(); mock that
# call so the test supplies the payload directly and never reaches GitHub.
MOCK_REVIEWS_JSON=''
MOCK_REVIEWS_DECISION=''
gh_api_fetch_reviews() {
  printf '%s|%s\n' "${MOCK_REVIEWS_DECISION}" "$(gh_api_b64 "${MOCK_REVIEWS_JSON}")"
}

set_reviews() {
  MOCK_REVIEWS_DECISION="$1"
  MOCK_REVIEWS_JSON="$2"
}

# A payload reviewer (human) left a comment review on.
HUMAN_FEEDBACK='{"data":{"repository":{"pullRequest":{"reviewDecision":"COMMENTED","reviews":{"nodes":[{"state":"COMMENTED","body":"Please add a test","author":{"login":"reviewer"}}]},"comments":{"nodes":[]},"reviewThreads":{"nodes":[]}}}}}'

# The same review with a different body: the fingerprint must change.
HUMAN_FEEDBACK_2='{"data":{"repository":{"pullRequest":{"reviewDecision":"COMMENTED","reviews":{"nodes":[{"state":"COMMENTED","body":"Please add two tests","author":{"login":"reviewer"}}]},"comments":{"nodes":[]},"reviewThreads":{"nodes":[]}}}}}'

# CodeQL (another bot) leaves a review; the driver must act on it too.
CODEQL_FEEDBACK='{"data":{"repository":{"pullRequest":{"reviewDecision":"COMMENTED","reviews":{"nodes":[{"state":"COMMENTED","body":"Potential injection","author":{"login":"github-advanced-security[bot]"}}]},"comments":{"nodes":[]},"reviewThreads":{"nodes":[]}}}}}'

# The PR is approved: even a body is not feedback to act on.
APPROVED='{"data":{"repository":{"pullRequest":{"reviewDecision":"APPROVED","reviews":{"nodes":[{"state":"APPROVED","body":"LGTM","author":{"login":"reviewer"}}]},"comments":{"nodes":[]},"reviewThreads":{"nodes":[]}}}}}'

# Only the driver bot answered a thread (null decision, no reviewer comment):
# its own reply must not look like fresh feedback, or the driver would answer
# itself forever.
BOT_REPLY_ONLY='{"data":{"repository":{"pullRequest":{"reviewDecision":null,"reviews":{"nodes":[]},"comments":{"nodes":[]},"reviewThreads":{"nodes":[{"isResolved":false,"comments":{"nodes":[{"databaseId":9,"body":"Fixed in the latest commit","author":{"login":"conahcnuj[bot]"}}]}}]}}}}}'

set_reviews "COMMENTED" "${HUMAN_FEEDBACK}"
review_feedback_arrived "o" "r" "1" "" || fail "new human review feedback must be detected"
pass "new human review feedback is detected"

human_sig="$(gh_api_review_fingerprint "${HUMAN_FEEDBACK}")"
set_reviews "COMMENTED" "${HUMAN_FEEDBACK}"
if review_feedback_arrived "o" "r" "1" "${human_sig}"; then
  fail "already-handled feedback must not be detected again"
fi
pass "already-handled feedback is not detected again"

set_reviews "COMMENTED" "${HUMAN_FEEDBACK_2}"
review_feedback_arrived "o" "r" "1" "${human_sig}" || fail "changed feedback must be detected even when the decision is unchanged"
pass "changed feedback is detected"

set_reviews "COMMENTED" "${CODEQL_FEEDBACK}"
review_feedback_arrived "o" "r" "1" "" || fail "another bot's review (CodeQL) must be picked up"
pass "another bot's review is picked up"

set_reviews "APPROVED" "${APPROVED}"
if review_feedback_arrived "o" "r" "1" ""; then
  fail "an approved review must not start a feedback round"
fi
pass "an approved review is not feedback"

set_reviews "null" "${BOT_REPLY_ONLY}"
if review_feedback_arrived "o" "r" "1" ""; then
  fail "the bot's own thread reply must not be detected as feedback"
fi
pass "the bot's own reply is not feedback"

# --- poll_conditions checkpoint ---------------------------------------------

# The checkpoint runs when the constraints are still pending, before the poll
# sleeps. Return 2 so the caller returns to the feedback phase instead of
# mistaking the new review for a constraint failure.
gh_api_fetch_pr_conditions() { printf '%s\n' "PENDING|UNKNOWN|UNKNOWN|OPEN"; }

set_reviews "COMMENTED" "${HUMAN_FEEDBACK}"
rc=0
poll_conditions "o" "r" "1" "main" "" 2>/dev/null || rc=$?
[[ "${rc}" -eq 2 ]] || fail "poll_conditions must return 2 when new feedback arrives while pending (got ${rc})"
pass "poll_conditions reports feedback while constraints are pending"

# With the same fingerprint (already handled) the poll keeps waiting instead of
# firing a spurious feedback round; the next conditions read passes. The mock
# runs in a command substitution, so its call count lives in a file.
COUNTER="$(mktemp)"
printf '0\n' > "${COUNTER}"
gh_api_fetch_pr_conditions() {
  local calls
  calls="$(cat "${COUNTER}")"
  calls=$((calls + 1))
  printf '%s\n' "${calls}" > "${COUNTER}"
  if [[ "${calls}" -lt 2 ]]; then
    printf '%s\n' "PENDING|UNKNOWN|UNKNOWN|OPEN"
  else
    printf '%s\n' "SUCCESS|MERGEABLE|CLEAN|OPEN"
  fi
}
rc=0
poll_conditions "o" "r" "1" "main" "${human_sig}" 2>/dev/null || rc=$?
rm -f "${COUNTER}"
[[ "${rc}" -eq 0 ]] || fail "poll_conditions must keep polling past already-handled feedback (got ${rc})"
pass "already-handled feedback does not interrupt the poll"

echo "All review-checkpoint tests passed"
