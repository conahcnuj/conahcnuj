#!/usr/bin/env bash
# Issue auto-drive driver source ref test (offline).
#
# Privileged runs execute the checked-out driver (`bin/`, `lib/`, `gh-app/`,
# `install.ps1`), so both same-repository and cross-repository runs must check
# it out from the workflow file's own immutable commit SHA
# (`job.workflow_repository` at `job.workflow_sha`), never from a caller-
# supplied input or a mutable ref (code scanning alert #43).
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

# No caller-controlled driver ref input may remain.
CALL_INPUTS="$(awk '
  /^  workflow_call:/ {in_call=1; next}
  in_call && /^    secrets:/ {exit}
  in_call {print}
' "${WORKFLOW}")"
[[ -n "${CALL_INPUTS}" ]] || fail "could not find the workflow_call inputs in ${WORKFLOW}"
if grep -qE '^      driver_ref:$' <<<"${CALL_INPUTS}"; then
  fail "workflow_call still exposes a caller-controlled driver_ref input"
fi
if grep -qF 'inputs.driver_ref' "${WORKFLOW}"; then
  fail "workflow still reads inputs.driver_ref"
fi

# Extract the two driver-source checkout steps and check their refs.
checkout_step() {
  local name="${1}"
  awk -v want="${name}" '
    $0 == "      - name: " want {in_step=1; print; next}
    in_step && /^      - name: / {exit}
    in_step && /^        #/ {next}
    in_step && /^ [^ ]/ {exit}
    in_step {print}
  ' "${WORKFLOW}"
}

SAME="$(checkout_step 'Check out the driver source (same repository)')"
CROSS="$(checkout_step 'Check out the driver source (cross-repository)')"
[[ -n "${SAME}" ]] || fail "could not find the same-repository driver checkout"
[[ -n "${CROSS}" ]] || fail "could not find the cross-repository driver checkout"

for step in "${SAME}" "${CROSS}"; do
  grep -qF "repository: \${{ job.workflow_repository }}" <<<"${step}" || fail "driver checkout does not use the workflow's repository"
  grep -qF "ref: \${{ job.workflow_sha }}" <<<"${step}" || fail "driver checkout does not use the workflow's immutable SHA"
done
grep -qF 'path: driver' <<<"${CROSS}" || fail "cross-repository driver checkout no longer lands in driver/"

# The caller template must not pass a driver ref either.
grep -qF 'uses: conahcnuj/conahcnuj/.github/workflows/issue-driver.yml@' "${TEMPLATE}" || fail "the caller template does not reference issue-driver.yml"
if grep -qF 'driver_ref' "${TEMPLATE}"; then
  fail "the caller template still mentions driver_ref"
fi

echo "cross-repository driver source is pinned to the workflow SHA: passed"
echo "Issue auto-drive driver-ref wiring passed"
