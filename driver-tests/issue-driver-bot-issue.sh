#!/usr/bin/env bash
# Issue auto-drive "Bot issues do not start a run" wiring test (offline).
#
# The driver files bug-report issues as the GitHub App bot. With `issues:
# opened` active, running the driver on those reports recurses: the failed run
# files another bot issue, whose event starts yet another run (#1120). The
# attempt job must skip bot-authored issues while keeping the labelled
# `self-improvement` findings issue (the weekly loop's own entry point) as the
# only exception.
#
# The guard has to sit before `inputs.number`: a reusable caller passes the
# issue number on `issues` events too, and passing it must not bypass the bot
# filter. The caller template carries the same guard as defense in depth for
# callers pinned to an older revision of the reusable workflow.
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

grep -qF "github.event.issue.user.type != 'Bot'" <<<"${IF_BLOCK}" \
  || fail "the attempt if does not skip Bot-authored issues"
grep -qF "contains(github.event.issue.labels.*.name, 'self-improvement')" <<<"${IF_BLOCK}" \
  || fail "the attempt if has no self-improvement label exception for Bot issues"

# `inputs.number` must not short-circuit the issues filter. The guard must be
# evaluated for issues events before the generic `inputs.number` fallback;
# `inputs.number` itself has to sit behind an `event_name != 'issues'` check.
ISSUE_LINE="$(grep -nF "github.event.issue.user.type != 'Bot'" <<<"${IF_BLOCK}" | head -n1 | cut -d: -f1)"
GUARD_LINE="$(grep -nF "github.event_name != 'issues'" <<<"${IF_BLOCK}" | head -n1 | cut -d: -f1)"
NUMBER_LINE="$(grep -nF 'inputs.number' <<<"${IF_BLOCK}" | head -n1 | cut -d: -f1)"
[[ -n "${ISSUE_LINE}" ]] || fail "could not locate the Bot-issue guard in the attempt if"
[[ -n "${GUARD_LINE}" ]] || fail "the attempt if does not exclude issues from inputs.number"
[[ -n "${NUMBER_LINE}" ]] || fail "the attempt if does not accept inputs.number"
[[ "${ISSUE_LINE}" -lt "${NUMBER_LINE}" ]] \
  || fail "inputs.number can short-circuit the Bot-issue filter"
[[ "${GUARD_LINE}" -lt "${NUMBER_LINE}" ]] \
  || fail "inputs.number can run for issues events without the Bot filter"
echo "attempt if skips Bot issues (keeping self-improvement findings) before inputs.number: passed"

# The caller template must not start a run for a Bot-authored issue either,
# except the labelled self-improvement findings issue.
TEMPLATE_IF="$(awk '
  /^  auto-drive:/ {in_job=1; next}
  in_job && /^    if: >-/ {in_if=1; next}
  in_if && $0 !~ /^      / && $0 !~ /^$/ {exit}
  in_if {print}
' "${TEMPLATE}")"
[[ -n "${TEMPLATE_IF}" ]] || fail "the template job has no if guard"
grep -qF "github.event.issue.user.type != 'Bot'" <<<"${TEMPLATE_IF}" \
  || fail "the template guard does not skip Bot issues"
grep -qF "contains(github.event.issue.labels.*.name, 'self-improvement')" <<<"${TEMPLATE_IF}" \
  || fail "the template guard has no self-improvement label exception"
echo "template skips Bot issues (keeping self-improvement findings): passed"

echo "Issue auto-drive Bot-issue wiring passed"
