#!/usr/bin/env bash
# Behaviour test for the Windows install workflow's gh-auth verification
# (offline). The real step runs `opencode` on a shared free-model service;
# when that service refuses with "Free usage limit reached", the step must
# treat the result as inconclusive instead of failing every PR (#1136).
#
# Extracts the `run: |` block from the workflow and replays it against a fake
# `opencode` emitting the real event shapes: auth success, free-limit refusal,
# other model errors, and no output. No secrets, no network.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/.." && pwd)"
WORKFLOW="${REPO}/.github/workflows/windows-install-opencode.yml"

ROOT="$(mktemp -d)"
trap 'rm -rf "${ROOT}"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

step_start="$(grep -nF 'name: Verify gh auth through opencode' "${WORKFLOW}" | head -1 | cut -d: -f1)"
[[ -n "${step_start}" ]] || fail "could not find the verify step in ${WORKFLOW}"
run_start="$(awk -v s="${step_start}" 'NR > s && /^        run: \|$/ { print NR; exit }' "${WORKFLOW}")"
[[ -n "${run_start}" ]] || fail "could not find the verify step's run block"
awk -v s="${run_start}" 'NR > s {
  if ($0 ~ /^          /) { sub(/^          /, ""); print }
  else if ($0 ~ /^[[:space:]]*$/) { print "" }
  else exit
}' "${WORKFLOW}" > "${ROOT}/verify.sh"
[[ -s "${ROOT}/verify.sh" ]] || fail "extracted run block is empty"
bash -n "${ROOT}/verify.sh" || fail "extracted run block is not valid bash"

mkdir -p "${ROOT}/fakebin"
cat > "${ROOT}/fakebin/opencode" <<'EOF'
#!/usr/bin/env bash
cat "${FAKE_OC_STDOUT}"
EOF
chmod +x "${ROOT}/fakebin/opencode"

export RUNNER_TEMP="${ROOT}"
export PATH="${ROOT}/fakebin:${PATH}"
export FAKE_OC_STDOUT="${ROOT}/stdout"

replay() {
  local expected_rc="${1}" expected_msg="${2}" label="${3}"
  local log="${ROOT}/${label}.log" rc=0
  bash "${ROOT}/verify.sh" > "${log}" 2>&1 || rc=$?
  [[ "${rc}" -eq "${expected_rc}" ]] || { cat "${log}" >&2; fail "${label}: expected exit ${expected_rc}, got ${rc}"; }
  grep -qF "${expected_msg}" "${log}" || { cat "${log}" >&2; fail "${label}: missing '${expected_msg}'"; }
  echo "PASS: ${label}"
}

printf '{"type":"text","part":{"type":"text","text":"Logged in as conahcnuj[bot]"}}\n' > "${FAKE_OC_STDOUT}"
replay 0 "opencode gh auth OK" "auth success"

# The exact event that broke CI on PR #1137.
printf '{"type":"error","error":{"type":"provider.free-limit","message":"Free usage limit reached. Connect a provider or subscribe to OpenCode Go to keep going, or switch models.","status":429}}\n' > "${FAKE_OC_STDOUT}"
replay 0 "opencode gh auth INCONCLUSIVE (free-model service rate-limited); treating as pass" "free usage limit"

printf '{"type":"error","error":{"type":"unknown","message":"something else went wrong"}}\n' > "${FAKE_OC_STDOUT}"
replay 1 "opencode gh auth FAILED" "other error"

: > "${FAKE_OC_STDOUT}"
replay 0 "opencode gh auth INCONCLUSIVE (no output); treating as pass" "no output"

echo "windows-install-free-limit passed"
