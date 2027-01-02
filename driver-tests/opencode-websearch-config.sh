#!/usr/bin/env bash
# Non-interactive Web Search provider-selection regression test (#1158).
#
# In opencode's non-interactive `run`, --auto auto-approves permission prompts,
# but a `form.created` event whose kind is not "question" is cancelled AND fails
# the whole session ("Cancelled a request for input this run cannot answer: Web
# Search", exit 1) even when the model went on to write a final answer. The
# websearch tool opens exactly that form whenever no search provider is selected
# (every fresh CI container), so a model that worked for 22 minutes and then
# searched the web loses its round after leaving uncommitted work in the tree.
#
# The driver prevents that form from opening by passing
# `websearch: {provider: "random"}` to opencode v2 (1.x/2.x) children through
# OPENCODE_CONFIG_CONTENT (an overlay merged after global and project config),
# scoped to the child environment and merged with any caller-supplied
# OPENCODE_CONFIG_CONTENT. It does NOT put new instructions into the prompt.
#
# Offline: uses a fake `opencode` executable on PATH that records the config
# env var it received. No secrets, no network, no real opencode needed.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="${HERE}/../lib/opencode.sh"

# shellcheck source=lib/opencode.sh
. "${LIB}"

ROOT="$(mktemp -d)"
trap 'rm -rf "${ROOT}"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# 1. Prompt contract must NOT grow web-search instructions: the fix belongs in
#    opencode configuration, not in the agent's instructions (AGENTS.md rule).
contract="$(opencode_agent_contract)"
prompt="$(opencode_build_prompt "Title" "Body")"
for text in "${contract}" "${prompt}"; do
  if printf '%s' "${text}" | grep -Eiq 'web ?search|websearch'; then
    fail "agent prompt mentions web search (instructions must not grow to fix this)"
  fi
done

# 2. opencode_websearch_config_content unit behaviour.
out="$(opencode_websearch_config_content)"
[[ "${out}" == '{"websearch":{"provider":"random"}}' ]] || fail "default input gave ${out}"

out="$(OPENCODE_CONFIG_CONTENT='' opencode_websearch_config_content)"
[[ "${out}" == '{"websearch":{"provider":"random"}}' ]] || fail "empty env gave ${out}"

out="$(OPENCODE_CONFIG_CONTENT='   ' opencode_websearch_config_content)"
[[ "${out}" == '{"websearch":{"provider":"random"}}' ]] || fail "whitespace input gave ${out}"

# Existing keys survive and websearch is added.
out="$(OPENCODE_CONFIG_CONTENT='{"model":"prov/m","plugin":["a"],"nested":{"k":[1,2]}}' opencode_websearch_config_content)"
node -e '
  const o = JSON.parse(process.argv[1]);
  if (o.model !== "prov/m" || o.plugin[0] !== "a" || o.nested.k[1] !== 2 ||
      !o.websearch || o.websearch.provider !== "random") process.exit(1);
' "${out}" || fail "merge lost existing keys or wrong websearch: ${out}"

# An explicit websearch key supplied by the caller in OPENCODE_CONFIG_CONTENT
# wins over the default (both false and a named provider).
out="$(OPENCODE_CONFIG_CONTENT='{"websearch":false,"model":"prov/m"}' opencode_websearch_config_content)"
node -e '
  const o = JSON.parse(process.argv[1]);
  if (o.websearch !== false || o.model !== "prov/m") process.exit(1);
' "${out}" || fail "explicit websearch:false was clobbered: ${out}"

out="$(OPENCODE_CONFIG_CONTENT='{"websearch":{"provider":"exa"}}' opencode_websearch_config_content)"
node -e '
  const o = JSON.parse(process.argv[1]);
  if (!o.websearch || o.websearch.provider !== "exa") process.exit(1);
' "${out}" || fail "explicit websearch provider was clobbered: ${out}"

# JSONC (comments / trailing commas, which node JSON.parse rejects) goes through
# opencode_websearch_config_fallback and gets websearch inserted without losing
# comments or trailing commas.
jsonc=$'{\n  // keep my comment\n  "model": "custom/m",\n}'
out="$(OPENCODE_CONFIG_CONTENT="${jsonc}" opencode_websearch_config_content)"
[[ "${out}" == '{"websearch":{"provider":"random"},'* ]] || fail "JSONC insert did not start after opening brace: ${out}"
[[ "${out}" == *"// keep my comment"* && "${out}" == *'"model": "custom/m"'* ]] || fail "JSONC insert lost content: ${out}"

# Direct fallback cases (also what runs when node is not installed).
out="$(opencode_websearch_config_fallback '{"a":1}')"
node -e '
  const o = JSON.parse(process.argv[1]);
  if (o.a !== 1 || !o.websearch || o.websearch.provider !== "random") process.exit(1);
' "${out}" || fail "shell fallback on object failed: ${out}"

out="$(opencode_websearch_config_fallback '{}')"
[[ "${out}" == '{"websearch":{"provider":"random"}}' ]] || fail "shell fallback on {} failed: ${out}"

out="$(opencode_websearch_config_fallback '{ "websearch" : false }')"
[[ "${out}" == '{ "websearch" : false }' ]] || fail "shell fallback clobbered explicit websearch: ${out}"

out="$(opencode_websearch_config_fallback 'not json at all')"
[[ "${out}" == 'not json at all' ]] || fail "shell fallback mangled non-object text: ${out}"

# 3. opencode_run hands OPENCODE_CONFIG_CONTENT to the opencode child only.
mkdir -p "${ROOT}/fakebin"
cat > "${ROOT}/fakebin/opencode" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--version" ]]; then
  printf '%s\n' "${FAKE_OC_VERSION:-2.7.0}"
  exit 0
fi
if [[ -n "${FAKE_OC_CAPTURE:-}" ]]; then
  if [[ "${OPENCODE_CONFIG_CONTENT+x}" == "x" ]]; then
    printf '%s' "${OPENCODE_CONFIG_CONTENT}" > "${FAKE_OC_CAPTURE}"
  else
    printf '%s' '__UNSET__' > "${FAKE_OC_CAPTURE}"
  fi
fi
cat >/dev/null
printf '%s\n' '{"type":"text","sessionID":"ses_wstest123","part":{"sessionID":"ses_wstest123","type":"text","text":"round finished"}}'
EOF
chmod +x "${ROOT}/fakebin/opencode"

export PATH="${ROOT}/fakebin:${PATH}"
export OPENCODE_TEST_MODE=0

# Runs one fake round with function-local env for version flags and the capture
# file. OPENCODE_CONFIG_CONTENT is passed through from the caller's environment
# (either set via `OPENCODE_CONFIG_CONTENT=... run_fake_round ...` or unset in a
# wrapping subshell). Args: version_label capture_file version_line model.
run_fake_round() {
  local -x OPENCODE_VERSION="${1}"
  local -x OPENCODE_VERSION_CACHE=""
  local -x OPENCODE_LOG_LEVEL_UPPER=""
  local -x FAKE_OC_CAPTURE="${2}"
  local -x FAKE_OC_VERSION="${3}"
  local model="${4}" rc=0
  opencode_run "Title" "Body" "${ROOT}" "${model}" >/dev/null 2>&1 || rc=$?
  [[ "${rc}" == "0" ]] || fail "fake round failed (rc=${rc}, capture=${FAKE_OC_CAPTURE})"
  [[ "${OPENCODE_ROUND_INPUT_CANCELLED}" == "false" ]] || fail "round falsely marked input-cancelled"
  [[ "${OPENCODE_SESSION_ID}" == "ses_wstest123" ]] || fail "session id not extracted: ${OPENCODE_SESSION_ID:-unset}"
}

# Fresh v2 child gets websearch.provider=random; surrounding shell env is
# not left with OPENCODE_CONFIG_CONTENT set.
(
  unset OPENCODE_CONFIG_CONTENT
  run_fake_round "v2" "${ROOT}/capture-v2.json" "2.7.0" "prov/model"
  [[ -z "${OPENCODE_CONFIG_CONTENT+x}" ]] || fail "OPENCODE_CONFIG_CONTENT leaked into shell env"
)
cap="$(cat "${ROOT}/capture-v2.json")"
node -e '
  const o = JSON.parse(process.argv[1]);
  if (!o.websearch || o.websearch.provider !== "random") process.exit(1);
' "${cap}" || fail "v2 child did not receive websearch random config: ${cap}"

# Explicit websearch in caller OPENCODE_CONFIG_CONTENT is respected alongside
# other caller keys.
OPENCODE_CONFIG_CONTENT='{"model":"custom/m","websearch":false}' \
  run_fake_round "v2" "${ROOT}/capture-caller.json" "2.7.0" "prov/model"
cap="$(cat "${ROOT}/capture-caller.json")"
node -e '
  const o = JSON.parse(process.argv[1]);
  if (o.model !== "custom/m" || o.websearch !== false) process.exit(1);
' "${cap}" || fail "caller keys/websearch not preserved in child env: ${cap}"

# Other caller OPENCODE_CONFIG_CONTENT keys are merged with websearch.
OPENCODE_CONFIG_CONTENT='{"provider":{"p":{"options":{"baseURL":"http://127.0.0.1:1/v1"}}}}' \
  run_fake_round "v2" "${ROOT}/capture-merge.json" "2.7.0" "p/m"
cap="$(cat "${ROOT}/capture-merge.json")"
node -e '
  const o = JSON.parse(process.argv[1]);
  if (o.provider.p.options.baseURL !== "http://127.0.0.1:1/v1" ||
      !o.websearch || o.websearch.provider !== "random") process.exit(1);
' "${cap}" || fail "child env did not merge provider config with websearch: ${cap}"

# 0.x ("v1") rounds are not given the new config key.
(
  unset OPENCODE_CONFIG_CONTENT
  run_fake_round "v1" "${ROOT}/capture-v1.json" "0.9.0" "prov/model"
)
cap="$(cat "${ROOT}/capture-v1.json")"
[[ "${cap}" == '__UNSET__' ]] || fail "v1 child unexpectedly received OPENCODE_CONFIG_CONTENT: ${cap}"

echo "opencode websearch config passed"
