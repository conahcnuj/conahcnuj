#!/usr/bin/env bash
# Issue auto-drive driver source ref test (offline).
#
# A reusable workflow is commonly called with a full-length SHA. Cross-repository
# runs checkout the driver (`bin/`, `lib/`, `gh-app/`, `install.ps1`) from the
# `driver_ref` input. The default must be immutable (github.sha) to avoid
# untrusted-checkout TOCTOU on privileged runs (code scanning alert #41).
# Same-repository runs keep using the SHA that started the run so a change under
# test uses its own driver code.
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

# workflow_call must expose the ref with an immutable default.
CALL_INPUTS="$(awk '
  /^  workflow_call:/ {in_call=1; next}
  in_call && /^    secrets:/ {exit}
  in_call {print}
' "${WORKFLOW}")"
[[ -n "${CALL_INPUTS}" ]] || fail "could not find the workflow_call inputs in ${WORKFLOW}"
grep -qE '^      driver_ref:$' <<<"${CALL_INPUTS}" || fail "workflow_call has no driver_ref input"
grep -qF "default: \${{ github.sha }}" <<<"${CALL_INPUTS}" || fail "driver_ref does not default to github.sha"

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

grep -qF "ref: \${{ job.workflow_sha }}" <<<"${SAME}" || fail "same-repository checkout no longer uses the run's SHA"
grep -qF "ref: \${{ inputs.driver_ref }}" <<<"${CROSS}" || fail "cross-repository checkout does not use driver_ref"
if grep -qF "ref: \${{ job.workflow_sha }}" <<<"${CROSS}"; then
  fail "cross-repository driver source is still frozen by the workflow SHA"
fi
if grep -qF "inputs.driver_ref || 'main'" <<<"${CROSS}"; then
  fail "cross-repository checkout still falls back to mutable main"
fi
grep -qF 'path: driver' <<<"${CROSS}" || fail "cross-repository driver checkout no longer lands in driver/"

# The caller template documents the decoupled ref.
grep -qF 'driver_ref' "${TEMPLATE}" || fail "the caller template does not mention driver_ref"

echo "cross-repository driver source follows driver_ref: passed"
echo "Issue auto-drive driver-ref wiring passed"
