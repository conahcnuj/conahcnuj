#!/usr/bin/env bash
# Issue auto-drive driver source ref test (offline).
#
# The attempt job runs in the published container image, which provides
# opencode and the runtime tools, but the driver itself must always come from
# the workflow file's own immutable commit SHA (`job.workflow_repository` at
# `job.workflow_sha`), never from a mutable image tag or a caller-supplied ref
# (code scanning alert #43). A stale `:latest` image used to run old driver
# code on cross-repository calls and filed bogus bug reports for environment
# failures (#1150).
#
# For a run on the driver's own repository, the target checkout is both the
# target and the driver source. A cross-repository call checks out the target
# at the workspace root and the driver source separately, outside the work
# tree, then deploys it to ~/.local with install.ps1. No `driver/` checkout
# inside the work tree, and no image-bundled driver, may remain.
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

# The container image still supplies opencode (and its runtime tools).
grep -qF "image: \${{ inputs.container_image || 'ghcr.io/conahcnuj/conahcnuj:latest' }}" "${WORKFLOW}" \
  || fail "attempt job does not run in the bundled container image"

# The image-bundled driver must not be used, so its stale-image fallback is
# gone as well.
if grep -qF '/opt/conahcnuj' "${WORKFLOW}"; then
  fail "workflow still relies on the container image's bundled driver"
fi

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
DRIVER="$(step_body 'Check out the driver source')"
INSTALL="$(step_body 'Install the driver')"
STAGE="$(step_body 'Stage App private key and app.env')"
RUN="$(step_body 'Run the conahcnuj driver')"
[[ -n "${SAME}" ]] || fail "could not find the same-repository target checkout"
[[ -n "${CROSS}" ]] || fail "could not find the cross-repository target checkout"
[[ -n "${DRIVER}" ]] || fail "could not find the cross-repository driver source checkout"
[[ -n "${INSTALL}" ]] || fail "could not find the driver install step"
[[ -n "${STAGE}" ]] || fail "could not find the app.env staging step"
[[ -n "${RUN}" ]] || fail "could not find the driver run step"

grep -qF "repository: \${{ job.workflow_repository }}" <<<"${SAME}" \
  || fail "same-repository checkout does not use the workflow's repository"
grep -qF "ref: \${{ job.workflow_sha }}" <<<"${SAME}" \
  || fail "same-repository checkout does not use the workflow's immutable SHA"
grep -qF "repository: \${{ inputs.repository || github.repository }}" <<<"${CROSS}" \
  || fail "cross-repository checkout does not use the target repository"

grep -qF "repository: \${{ job.workflow_repository }}" <<<"${DRIVER}" \
  || fail "driver source checkout does not use the workflow's repository"
grep -qF "ref: \${{ job.workflow_sha }}" <<<"${DRIVER}" \
  || fail "driver source checkout does not use the workflow's immutable SHA"
if grep -qE '^          path: driver$' <<<"${DRIVER}"; then
  fail "driver source must not be checked out into the target work tree"
fi
grep -qF 'runner.temp' <<<"${DRIVER}" \
  || fail "driver source checkout must be outside the target work tree"
grep -qF 'install.ps1' <<<"${INSTALL}" \
  || fail "driver install step does not run install.ps1"
grep -qF '.local' <<<"${INSTALL}" \
  || fail "driver install step does not deploy under ~/.local"

# shellcheck disable=SC2016 # matching literal ${HOME} in workflow text
grep -qF '${HOME}/.local/bin/conahcnuj' <<<"${STAGE}" \
  || fail "cross-repository run does not resolve the ~/.local driver"
# shellcheck disable=SC2016 # matching literal ${HOME} in workflow text
grep -qF '${HOME}/.local/gh-app' <<<"${STAGE}" \
  || fail "cross-repository run does not stage app.env beside the ~/.local gh-app"
grep -qF 'CONAHCNUJ_DRIVER_BIN' <<<"${STAGE}" \
  || fail "the stage step does not pass the resolved driver to the run step"
grep -qF 'CONAHCNUJ_DRIVER_BIN' <<<"${RUN}" \
  || fail "cross-repository run does not use the resolved driver"
grep -qF '.local/bin/conahcnuj' <<<"${RUN}" \
  || fail "cross-repository run does not default to the ~/.local driver"

# The caller template must not pass a driver ref either.
grep -qF 'uses: conahcnuj/conahcnuj/.github/workflows/issue-driver.yml@' "${TEMPLATE}" \
  || fail "the caller template does not reference issue-driver.yml"
if grep -qF 'driver_ref' "${TEMPLATE}"; then
  fail "the caller template still mentions driver_ref"
fi

echo "workflow-pinned driver source (same-repo checkout / cross-repo install) wiring passed"
echo "Issue auto-drive driver-ref wiring passed"
