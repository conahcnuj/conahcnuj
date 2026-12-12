#!/usr/bin/env bash
# Issue auto-drive "Bot reviews do not start a run" wiring test (offline).
#
# The driver that is already running picks new review feedback up at its
# checkpoints (#1070), so a Bot review (CodeQL etc.) must not start another run:
# the started run would cancel the running one and restart from scratch. The
# reusable workflow is called with `number` on every event, so a job `if` that
# begins with `inputs.number ||` bypasses the review filters for every caller.
# These checks pin the semantics that matter:
#
#   - `inputs.number` is only accepted for issues / dispatch (and generic
#     callers), never for `pull_request_review` / `workflow_run`;
#   - the `pull_request_review` branch still keeps Bot and approved reviews out
#     while allowing a human's comments / requested changes on an open PR;
#   - the caller template carries the same Bot/approved guard as defense in
#     depth for callers pinned to an older revision of the reusable workflow.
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

# The attempt job's `if: >-` block (the folded scalar's 6-space lines).
IF_BLOCK="$(awk '
  /^  attempt:/ {in_job=1; next}
  in_job && /^    if: >-/ {in_if=1; next}
  in_if && $0 !~ /^      / && $0 !~ /^$/ {exit}
  in_if {print}
' "${WORKFLOW}")"

[[ -n "${IF_BLOCK}" ]] || fail "could not find the attempt job's if block in ${WORKFLOW}"

grep -qF "github.event_name == 'pull_request_review'" <<<"${IF_BLOCK}" || fail "the attempt if does not handle pull_request_review"
grep -qF "github.event.review.user.type != 'Bot'" <<<"${IF_BLOCK}" || fail "the attempt if does not skip Bot reviews"
grep -qF "github.event.review.state != 'approved'" <<<"${IF_BLOCK}" || fail "the attempt if does not skip approved reviews"
grep -qF "github.event.pull_request.state == 'open'" <<<"${IF_BLOCK}" || fail "the attempt if does not require an open PR"
grep -qF 'github.event.pull_request.head.repo.full_name == github.repository' <<<"${IF_BLOCK}" || fail "the attempt if does not keep fork reviews out"

# `inputs.number` must not short-circuit the review filters: it has to sit in a
# branch guarded against pull_request_review / workflow_run events.
GUARD_LINE="$(grep -nF "github.event_name != 'pull_request_review'" <<<"${IF_BLOCK}" | cut -d: -f1)"
NUMBER_LINE="$(grep -nF 'inputs.number' <<<"${IF_BLOCK}" | cut -d: -f1)"
[[ -n "${GUARD_LINE}" ]] || fail "the attempt if has no guard excluding pull_request_review from inputs.number"
[[ -n "${NUMBER_LINE}" ]] || fail "the attempt if does not accept inputs.number"
[[ "${NUMBER_LINE}" -gt "${GUARD_LINE}" ]] || fail "inputs.number can still short-circuit the pull_request_review filter"
echo "attempt if filters Bot reviews even when a caller passes number: passed"

# Concurrency must be on the attempt job, not the workflow: a workflow-level
# group is entered before the job `if` is evaluated, so a skipped Bot-review
# run would still cancel the driver that is already running (#1070).
if grep -qE '^concurrency:' "${WORKFLOW}"; then
  fail "workflow-level concurrency still cancels a run whose attempt job is skipped"
fi
grep -qE '^    concurrency:' "${WORKFLOW}" || fail "the attempt job has no concurrency group"
grep -qF "github.event_name == 'workflow_run' && github.event.workflow_run.pull_requests[0].number" "${WORKFLOW}" || fail "the job concurrency no longer maps the workflow_run pull request number"
echo "concurrency lives on the attempt job: passed"

# The caller template must not start a run for a Bot or approved review.
TEMPLATE_IF="$(awk '
  /^  auto-drive:/ {in_job=1; next}
  in_job && /^    if: >-/ {in_if=1; next}
  in_if && $0 !~ /^      / && $0 !~ /^$/ {exit}
  in_if {print}
' "${TEMPLATE}")"
[[ -n "${TEMPLATE_IF}" ]] || fail "the template job has no if guard"
grep -qF "github.event_name != 'pull_request_review'" <<<"${TEMPLATE_IF}" || fail "the template guard does not special-case pull_request_review"
grep -qF "github.event.review.user.type != 'Bot'" <<<"${TEMPLATE_IF}" || fail "the template guard does not skip Bot reviews"
grep -qF "github.event.review.state != 'approved'" <<<"${TEMPLATE_IF}" || fail "the template guard does not skip approved reviews"
grep -qF 'uses: conahcnuj/conahcnuj/.github/workflows/issue-driver.yml@main' "${TEMPLATE}" || fail "the template no longer calls the reusable workflow"
echo "template job skips Bot reviews: passed"

echo "Issue auto-drive Bot-review wiring passed"
