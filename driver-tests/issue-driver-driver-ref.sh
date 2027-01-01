#!/usr/bin/env bash
# Issue auto-drive container and driver source ref test (offline).
#
# The attempt job runs in the published container image, which already bundles
# opencode, the driver (`bin/`), `lib/` and `gh-app/`. For a run on the driver's
# own repository, the target checkout is both the target and the driver source,
# pinned to this workflow file's own immutable commit SHA
# (`job.workflow_repository` at `job.workflow_sha`), never to a caller-supplied
# input or a mutable ref (code scanning alert #43), so a change under test uses
# its own driver code. A cross-repository call checks out only the target and
# runs the driver from the selected image: the published image bundles it under
# /opt/conahcnuj, and a custom container_image may have it installed by
# install.ps1 (<prefix>/bin/conahcnuj with gh-app and lib beside it). No
# `driver/` checkout, PowerShell bootstrap, `install.ps1` deployment or
# opencode install step should remain in the workflow.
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

# The container image supplies opencode and the driver.
grep -qF "image: \${{ inputs.container_image || 'ghcr.io/conahcnuj/conahcnuj:latest' }}" "${WORKFLOW}" \
  || fail "attempt job does not run in the bundled container image"

# Steps made redundant by the container image must be gone.
for gone in 'name: Check out the driver source' 'path: driver' \
            'uses: conahcnuj/conahcnuj/.github/actions/install-opencode@' \
            'name: Install the driver' 'driver/install.ps1' \
            'apt-get install -y powershell' 'command -v pwsh'; do
  if grep -qF "${gone}" "${WORKFLOW}"; then
    fail "workflow still has a redundant ${gone} step"
  fi
done

# Extract a named step body for assertions.
step_body() {
  local name="${1}"
  awk -v want="      - name: ${name}" '
    $0 == want {in_step=1; print; next}
    in_step && /^      - name: / {exit}
    in_step && /^ [^ ]/ {exit}
    in_step {print}
  ' "${WORKFLOW}"
}

SAME="$(step_body 'Check out the target repository (same repository)')"
CROSS="$(step_body 'Check out the target repository (cross-repository)')"
STAGE="$(step_body 'Stage App private key and app.env')"
RUN="$(step_body 'Run the conahcnuj driver')"
[[ -n "${SAME}" ]] || fail "could not find the same-repository target checkout"
[[ -n "${CROSS}" ]] || fail "could not find the cross-repository target checkout"
[[ -n "${STAGE}" ]] || fail "could not find the app.env staging step"
[[ -n "${RUN}" ]] || fail "could not find the driver run step"

grep -qF "repository: \${{ job.workflow_repository }}" <<<"${SAME}" \
  || fail "same-repository checkout does not use the workflow's repository"
grep -qF "ref: \${{ job.workflow_sha }}" <<<"${SAME}" \
  || fail "same-repository checkout does not use the workflow's immutable SHA"
grep -qF "repository: \${{ inputs.repository || github.repository }}" <<<"${CROSS}" \
  || fail "cross-repository checkout does not use the target repository"

grep -qF '/opt/conahcnuj/gh-app' <<<"${STAGE}" \
  || fail "app.env is not staged next to the container's bundled driver"
grep -qF 'command -v conahcnuj' <<<"${STAGE}" \
  || fail "custom images cannot resolve a PATH-installed conahcnuj driver"
grep -qF "\${HOME}/.local/bin/conahcnuj" <<<"${STAGE}" \
  || fail "custom images cannot resolve an install.ps1 driver under ~/.local"
grep -qF 'CONAHCNUJ_DRIVER_BIN' <<<"${STAGE}" \
  || fail "the stage step does not pass the resolved driver to the run step"
grep -qF 'CONAHCNUJ_DRIVER_BIN:-/opt/conahcnuj/bin/conahcnuj.sh' <<<"${RUN}" \
  || fail "cross-repository run does not use the resolved container driver"

# The caller template must not pass a driver ref either.
grep -qF 'uses: conahcnuj/conahcnuj/.github/workflows/issue-driver.yml@' "${TEMPLATE}" \
  || fail "the caller template does not reference issue-driver.yml"
if grep -qF 'driver_ref' "${TEMPLATE}"; then
  fail "the caller template still mentions driver_ref"
fi

echo "container image supplies the driver; same-repo checkout is pinned to the workflow SHA: passed"
echo "Issue auto-drive driver-ref wiring passed"
