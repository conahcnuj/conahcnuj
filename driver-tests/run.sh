#!/usr/bin/env bash
# Runs every driver test in this directory (offline: no secrets, no network).
# The opencode version is detected once and only the matching test file
# (opencode.sh for v1, opencode-v2.sh for v2) is executed — the other is
# skipped because its expectations (CLI flags, mock output) are specific to
# the other backend.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Detect the opencode major version so only the test file matching the
# installed backend runs. The CI harness exports OPENCODE_VERSION=v1|v2;
# otherwise fall back to probing the real binary (defaulting to v2, the
# currently shipping CLI).
if [[ -z "${OPENCODE_VERSION:-}" ]]; then
  OPENCODE_VERSION="v2"
  if oc="$(command -v opencode 2>/dev/null || command -v opencode.exe 2>/dev/null || echo "")" && [[ -n "${oc}" ]]; then
    ver="$("${oc}" --version 2>/dev/null | tr -d '\r' | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+' | head -1)" || true
    if [[ -n "${ver}" ]]; then
      major="${ver%%.*}"
      if [[ "${major}" -eq 0 ]]; then
        OPENCODE_VERSION="v1"
      fi
    fi
  fi
fi
export OPENCODE_VERSION

# Pick the test file matching the detected opencode major version.
if [[ "${OPENCODE_VERSION}" == "v1" ]]; then
  TEST_FILE="${HERE}/opencode.sh"
else
  TEST_FILE="${HERE}/opencode-v2.sh"
fi

echo "Running: $(basename "${TEST_FILE}") (OPENCODE_VERSION=${OPENCODE_VERSION})"
bash "${TEST_FILE}"
echo "PASS: $(basename "${TEST_FILE}")"

echo "Running: review-checkpoint.sh"
bash "${HERE}/review-checkpoint.sh"
echo "PASS: review-checkpoint.sh"

echo "Running: issue-driver-worktree-trust.sh"
bash "${HERE}/issue-driver-worktree-trust.sh"
echo "PASS: issue-driver-worktree-trust.sh"

# Regression test for code scanning alert #43: cross-repository runs check out
# the driver source from the workflow's own immutable SHA, not a caller input.
echo "Running: issue-driver-driver-ref.sh"
bash "${HERE}/issue-driver-driver-ref.sh"
echo "PASS: issue-driver-driver-ref.sh"

echo "Running: issue-driver-stale-image.sh"
bash "${HERE}/issue-driver-stale-image.sh"
echo "PASS: issue-driver-stale-image.sh"

# Regression test for issue #1069: a reopened issue whose change already merged
# must end cleanly instead of exhausting every model and filing a bug report.
echo "Running: conahcnuj-already-resolved.sh"
bash "${HERE}/conahcnuj-already-resolved.sh"
echo "PASS: conahcnuj-already-resolved.sh"

# Regression test for issue #1072: OpenCode's free-tier usage limit is
# account-level, so the provider must be dropped after the first round instead
# of burning the whole free list and blaming the driver.
echo "Running: conahcnuj-free-usage-limit.sh"
bash "${HERE}/conahcnuj-free-usage-limit.sh"
echo "PASS: conahcnuj-free-usage-limit.sh"

# Regression test for issue #1079: a CI run must hand the PR to the reviewer
# and exit even when reviewDecision is null (no review submitted yet), instead
# of waiting for a human until the job timeout.
echo "Running: conahcnuj-ci-mode.sh"
bash "${HERE}/conahcnuj-ci-mode.sh"
echo "PASS: conahcnuj-ci-mode.sh"

# Regression test for issue #867: a failed PR-state read must stop cleanly
# instead of checking out an empty head branch and dying with exit 128.
echo "Running: conahcnuj-pr-state-failure.sh"
bash "${HERE}/conahcnuj-pr-state-failure.sh"
echo "PASS: conahcnuj-pr-state-failure.sh"

# Regression test for issue #1101: embedded quotes (\" in JSON) must neither
# end an issue/PR title or body early nor corrupt escape decoding.
echo "Running: gh-api-quotes.sh"
bash "${HERE}/gh-api-quotes.sh"
echo "PASS: gh-api-quotes.sh"

# Regression test for issue #1112: a clean model round that concludes no code
# change is needed (e.g. a transient health alert already remediated by the
# repo's own automation) must exit 0 and close the empty early draft PR, not
# exit 1 and file a driver bug report.
echo "Running: conahcnuj-no-change-needed.sh"
bash "${HERE}/conahcnuj-no-change-needed.sh"
echo "PASS: conahcnuj-no-change-needed.sh"

# Regression test for issue #1130: a stale local origin/<default_branch> ref
# must not turn a clean no-op round into "produced no complete work" / exit 1.
echo "Running: conahcnuj-no-change-needed-stale-base.sh"
bash "${HERE}/conahcnuj-no-change-needed-stale-base.sh"
echo "PASS: conahcnuj-no-change-needed-stale-base.sh"

# Regression test for issue #1128: a chain of cancelled input, a geo-blocked
# model and quota exhaustion must be diagnosed as an environment failure, not
# a driver bug.
echo "Running: conahcnuj-unusable-model-chain.sh"
bash "${HERE}/conahcnuj-unusable-model-chain.sh"
echo "PASS: conahcnuj-unusable-model-chain.sh"

# Regression test for issue #1136: rounds end by instruction (a final message
# without tool calls reaches the agent and lets the round finish naturally),
# not by a loop detector killing rounds that repeat `true`.
echo "Running: finish-round-behavior.sh"
bash "${HERE}/finish-round-behavior.sh"
echo "PASS: finish-round-behavior.sh"

# Regression test for issue #1144: when earlier rate-limit or unclassified
# rounds happen on a provider that then exhausts its quota (leaving no other
# provider with untried models), the run must be diagnosed as an
# environment/quota exhaustion rather than a driver bug.
echo "Running: conahcnuj-exhausted-provider-pool.sh"
bash "${HERE}/conahcnuj-exhausted-provider-pool.sh"
echo "PASS: conahcnuj-exhausted-provider-pool.sh"

# Regression test for issue #1158: a model calling Web Search must not trip
# opencode's non-interactive provider-selection form (which cancels the input
# request and fails the whole round after real work is done). Rounds get
# websearch.provider=random via child-scoped OPENCODE_CONFIG_CONTENT without
# growing the agent's prompt.
echo "Running: opencode-websearch-config.sh"
bash "${HERE}/opencode-websearch-config.sh"
echo "PASS: opencode-websearch-config.sh"

# Regression test for the PR #1137 CI failure: the Windows install workflow
# must treat a shared free-model service's usage-limit refusal as inconclusive
# rather than blocking the PR (mirroring e2e-opencode in ci.yml).
echo "Running: windows-install-free-limit.sh"
bash "${HERE}/windows-install-free-limit.sh"
echo "PASS: windows-install-free-limit.sh"

echo "All tests passed"
