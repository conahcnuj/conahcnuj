#!/usr/bin/env bash
# Issue auto-drive bot recursion guard test (offline).
#
# The driver files its own failure reports as the App bot, and those reports
# are ordinary issues in the driver's repository. They must not start another
# driver run (which would recurse on every failure); only the weekly
# self-improvement findings issue, labelled `self-improvement`, is allowed
# through on `issues: opened`. Likewise a review authored by a Bot (CodeQL
# etc.) must not start a run even when it comes through workflow_call with a
# `number` input. The caller template keeps the same guard as defense in depth
# for callers pinned to an older reusable workflow.
#
# No secrets, no network.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/.." && pwd)"
WORKFLOW="${REPO}/.github/workflows/issue-driver.yml"
TEMPLATE="${REPO}/.github/workflow-templates/auto-drive.yml"

fail() { echo "FAIL: $*" >&2; exit 1; }

[[ -f "${WORKFLOW}" ]] || fail "${WORKFLOW} does not exist"
[[ -f "${TEMPLATE}" ]] || fail "${TEMPLATE} does not exist"

# The attempt job's `if:` block (four-space `if: >-` at job level).
IF_BLOCK="$(awk '
  /^    if: >-$/ {in_if=1; print; next}
  in_if && /^    [^ ]/ {exit}
  in_if {print}
' "${WORKFLOW}")"
[[ -n "${IF_BLOCK}" ]] || fail "could not find the attempt job if block in ${WORKFLOW}"

# A bot-authored issue is skipped unless it carries the self-improvement label.
grep -qF "github.event.issue.user.type != 'Bot'" <<<"${IF_BLOCK}" \
  || fail "the issue branch does not skip Bot-authored issues"
grep -qF "github.event.issue.labels.*.name, 'self-improvement'" <<<"${IF_BLOCK}" \
  || fail "the Bot-authored issue skip lacks the self-improvement label exception"

# A Bot review is skipped even through workflow_call with a number input.
grep -qF "github.event.review.user.type != 'Bot'" <<<"${IF_BLOCK}" \
  || fail "the pull_request_review branch does not skip Bot reviews"
grep -qF "github.event.review.state != 'approved'" <<<"${IF_BLOCK}" \
  || fail "the pull_request_review branch lost the approved guard"
grep -qF "github.event.pull_request.state == 'open'" <<<"${IF_BLOCK}" \
  || fail "the pull_request_review branch lost the open-PR guard"
grep -qF "github.event.pull_request.head.repo.full_name == github.repository" <<<"${IF_BLOCK}" \
  || fail "the pull_request_review branch lost the same-repo guard"
grep -qF "github.event_name != 'pull_request_review'" <<<"${IF_BLOCK}" \
  || fail "the number-input branch no longer excludes pull_request_review"
grep -qF "inputs.number" <<<"${IF_BLOCK}" \
  || fail "workflow_call with a number input no longer reaches the job"

# The caller template keeps the Bot/approved guard as defense in depth.
grep -qF "github.event.review.user.type != 'Bot'" "${TEMPLATE}" \
  || fail "the caller template does not skip Bot reviews"
grep -qF "github.event.review.state != 'approved'" "${TEMPLATE}" \
  || fail "the caller template lost the approved guard"

echo "Issue auto-drive bot recursion guard passed"
