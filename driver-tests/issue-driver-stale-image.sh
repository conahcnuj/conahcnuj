#!/usr/bin/env bash
# issue-driver.yml must not run the driver bundled in the container image.
#
# The published `:latest` image can lag behind main. A cross-repository run
# used the image's driver, so an old driver kept running after the fix was on
# main and filed bogus bug reports for environment/quota failures (#1150; see
# also the stale-image diagnosis in #1118). Cross-repository runs check out the
# driver source from `job.workflow_repository` at `job.workflow_sha` outside the
# target work tree, install it to ~/.local with install.ps1, and run that.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/.." && pwd)"
WF="${REPO}/.github/workflows/issue-driver.yml"

[[ -f "${WF}" ]] || { echo "FAIL: missing ${WF}"; exit 1; }

# The image-bundled driver path must be gone.
if grep -qF '/opt/conahcnuj' "${WF}"; then
  echo "FAIL: issue-driver.yml still runs the container image's bundled driver"
  exit 1
fi

# Cross-repo runs check out the driver source pinned to the workflow SHA and
# deploy it with install.ps1 before staging app.env.
driver_line="$(grep -n 'name: Check out the driver source' "${WF}" | head -1 | cut -d: -f1)"
install_line="$(grep -n 'name: Install the driver' "${WF}" | head -1 | cut -d: -f1)"
stage_line="$(grep -n 'name: Stage App private key and app.env' "${WF}" | head -1 | cut -d: -f1)"
run_line="$(grep -n 'name: Run the conahcnuj driver' "${WF}" | head -1 | cut -d: -f1)"
[[ -n "${driver_line}" ]] || { echo "FAIL: missing driver source checkout"; exit 1; }
[[ -n "${install_line}" ]] || { echo "FAIL: missing driver install step"; exit 1; }
[[ -n "${stage_line}" ]] || { echo "FAIL: missing app.env staging step"; exit 1; }
[[ -n "${run_line}" ]] || { echo "FAIL: missing driver run step"; exit 1; }
(( driver_line < install_line && install_line < stage_line && stage_line < run_line )) \
  || { echo "FAIL: driver source -> install -> stage -> run order is broken"; exit 1; }

# The cross-repo stage must place app.env in the installed driver's gh-app
# tree, not in an image path.
# shellcheck disable=SC2016 # literal workflow expression, not an expansion
grep -Fq '${HOME}/.local/gh-app' "${WF}" \
  || { echo "FAIL: cross-repo app.env is not staged beside the installed driver"; exit 1; }

echo "issue-driver uses the workflow-pinned driver source instead of the image: passed"
