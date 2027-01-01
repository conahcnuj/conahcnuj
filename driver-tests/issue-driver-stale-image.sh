#!/usr/bin/env bash
# issue-driver.yml must fail with a clear error when a cross-repository run uses
# a container image that does not contain /opt/conahcnuj/gh-app.
#
# Cross-repo runs stage the App secrets into the image's gh-app dir and run the
# image's driver. The reusable workflow is consumed from @main but the default
# container image tag (:latest) can lag behind until it is published; writing
# app.env into a missing directory then fails with a bare "No such file or
# directory" that does not explain the mismatch (#1118). The staging step must
# detect the missing dir and name the remedy (publish a current image, or set
# container_image).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/.." && pwd)"
WF="${REPO}/.github/workflows/issue-driver.yml"

[[ -f "${WF}" ]] || { echo "FAIL: missing ${WF}"; exit 1; }

# The cross-repo branch must guard the image path before writing app.env.
# shellcheck disable=SC2016 # matching literal ${ghapp} in the workflow YAML
grep -Fq 'if [[ ! -d "${ghapp}" ]]; then' "${WF}" \
  || { echo "FAIL: issue-driver.yml does not guard a missing cross-repo gh-app dir"; exit 1; }
grep -Fq 'The image is stale' "${WF}" \
  || { echo "FAIL: missing stale-image diagnosis in issue-driver.yml"; exit 1; }
grep -Fq 'container_image' "${WF}" \
  || { echo "FAIL: stale-image diagnosis must mention the container_image override"; exit 1; }

# The guard must sit after the cross-repo path is selected and before the
# app.env write.
guard_line="$(grep -n 'The image is stale' "${WF}" | head -1 | cut -d: -f1)"
# shellcheck disable=SC2016 # matching literal ${ghapp} in the workflow YAML
write_line="$(grep -n 'cat > "${ghapp}/app.env" <<EOF' "${WF}" | head -1 | cut -d: -f1)"
[[ -n "${guard_line}" ]] || { echo "FAIL: missing stale-image guard"; exit 1; }
[[ -n "${write_line}" ]] || { echo "FAIL: missing app.env write"; exit 1; }
(( guard_line < write_line )) \
  || { echo "FAIL: stale-image guard must run before writing app.env"; exit 1; }

echo "issue-driver stale-image guard test passed"
