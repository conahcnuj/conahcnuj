#!/usr/bin/env bash
# Finishing-a-round behaviour test (offline, issue #1136).
#
# A model that finishes its work sometimes loses sight of how to end a
# non-interactive `opencode run --auto` session and spins on `true`, burning
# quota until the free usage limit kills the round. The driver's answer is an
# instruction (end the turn with a short final message and no tool calls), not
# a loop detector that kills rounds.
#
# These tests exercise the runtime behaviour with a fake `opencode` process on
# PATH (OPENCODE_TEST_MODE=0, so real process execution, stdin delivery, event
# stream parsing and watchdog ticks all run):
#   1. A model that runs repeated no-op `true` commands and then ends with a
#      short final message and no tool calls is allowed to exit on its own:
#      no watchdog kills it, no error flag is set, and implement() stops after
#      that single round instead of handing off or looping over models.
#   2. The prompt that actually reaches the opencode child process on stdin
#      carries the finishing instruction in every round shape: fresh, review
#      follow-up (extra_context) and session handoff.
#   3. A model that gets stuck and fails mid-round still hands its session to
#      the next model once, and the driver stops as soon as that model finishes
#      with a final message.
#
# No secrets, no network, no real opencode needed.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/.." && pwd)"

ROOT="$(mktemp -d)"
trap 'rm -rf "${ROOT}"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

mkdir -p "${ROOT}/fakebin" "${ROOT}/work" "${ROOT}/state"
WORK="${ROOT}/work"

git -C "${WORK}" init -q
git -C "${WORK}" config user.email "test@example.com"
git -C "${WORK}" config user.name "test"
git -C "${WORK}" config commit.gpgsign false
printf 'base\n' > "${WORK}/file.txt"
git -C "${WORK}" add -A
git -C "${WORK}" commit -qm init >/dev/null

# Fake opencode backend. Handles the version/models probes and `opencode run`,
# recording stdin/argv per round and emitting JSON event streams like the real
# CLI (compact JSON, with sessionID on each event).
cat > "${ROOT}/fakebin/opencode" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--version" ]]; then
  printf '2.7.0\n'
  exit 0
fi
if [[ "${1:-}" == "models" ]]; then
  printf '%s\n' "${FAKE_OC_MODELS:-prov/first prov/second}" | tr ' ' '\n'
  exit 0
fi

model=""
prev=""
for a in "$@"; do
  if [[ "${prev}" == "--model" ]]; then model="${a}"; break; fi
  prev="${a}"
done

state="${FAKE_OC_STATE:?}"
n=0
[[ -f "${state}/round-count" ]] && n="$(cat "${state}/round-count")"
n=$((n + 1))
printf '%s' "${n}" > "${state}/round-count"

cat > "${state}/stdin-${n}.txt"
printf '%s\n' "$*" > "${state}/argv-${n}.txt"
printf '%s\n' "${model}" > "${state}/model-${n}.txt"

# No-op commands (`true`), streamed slowly enough that the driver's rate-limit
# watchdog ticks several times while they arrive.
emit_noop_true() {
  local sid="${1}" i
  for i in 1 2 3 4 5; do
    printf '{"type":"tool_use","sessionID":"%s","part":{"type":"tool","tool":"bash","state":{"status":"completed","input":{"command":"true"},"output":"","metadata":{"exit":0},"title":"true"}}}\n' "${sid}"
    sleep 0.2
  done
}

case "${FAKE_OC_SCENARIO:-clean}" in
  clean)
    emit_noop_true "ses_clean_${n}"
    printf 'implemented by %s (round %s)\n' "${model}" "${n}" >> file.txt
    printf 'Implement the requested change\n' > .commit-msg
    printf '{"type":"text","sessionID":"ses_clean_%s","part":{"type":"text","text":"Implemented the change."}}\n' "${n}"
    # Written only if the process reaches its own exit (not killed mid-round).
    printf 'exited-0\n' > "${state}/natural-exit-${n}"
    exit 0
    ;;
  handoff)
    if [[ "${model}" == "prov/first" ]]; then
      emit_noop_true "ses_handoff_1"
      printf 'partial work from first model\n' >> file.txt
      # Neither environment nor rate-limit nor quota: a model-level stall that
      # ends the round non-zero and triggers a session handoff.
      printf '{"type":"error","sessionID":"ses_handoff_1","error":{"name":"UnknownError","data":{"message":"model stream ended unexpectedly"}}}\n'
      exit 1
    fi
    emit_noop_true "ses_handoff_1"
    printf 'finished by %s\n' "${model}" >> file.txt
    printf 'Finish the handed-off work\n' > .commit-msg
    printf '{"type":"text","sessionID":"ses_handoff_1","part":{"type":"text","text":"Done."}}\n'
    printf 'exited-0\n' > "${state}/natural-exit-${n}"
    exit 0
    ;;
esac
exit 0
EOF
chmod +x "${ROOT}/fakebin/opencode"

: > "${ROOT}/missing-models"
export CONAHCNUJ_MISSING_MODELS_FILE="${ROOT}/missing-models"
export GH_API_TEST_MODE=1
export OPENCODE_TEST_MODE=0
export CONAHCNUJ_MAX_SECONDS=120
export CONAHCNUJ_RATE_LIMIT_WATCH_SECONDS=0.1
export FAKE_OC_STATE="${ROOT}/state"
export PATH="${ROOT}/fakebin:${PATH}"
unset OPENCODE_VERSION OPENCODE_VERSION_CACHE OPENCODE_LOG_LEVEL_UPPER

# shellcheck source=bin/conahcnuj.sh
CONAHCNUJ_IMPORT=1 source "${REPO}/bin/conahcnuj.sh"
# Keep the finishing instruction explicit in assertions on what children receive.
FINISH_SENTENCE="end your turn with a short final message and no tool calls"

cd "${WORK}"

# --- 1. No-op `true` loop followed by a final message finishes cleanly -------
export FAKE_OC_SCENARIO=clean
rc=0
implement "Issue title" "Issue body" "" "" >/dev/null 2>"${ROOT}/run1.err" || rc=$?
[[ "${rc}" -eq 0 ]] || { cat "${ROOT}/run1.err" >&2; fail "clean round failed (rc=${rc})"; }

[[ "$(cat "${ROOT}/state/round-count")" == "1" ]] || fail "implement ran more than one round after a clean finish"
[[ "${OPENCODE_USED_MODELS}" == "prov/first " ]] || fail "unexpected used models: ${OPENCODE_USED_MODELS}"
[[ -z "${OPENCODE_HANDOFFS}" ]] || fail "unexpected handoff after clean finish: ${OPENCODE_HANDOFFS}"
[[ -f "${ROOT}/state/natural-exit-1" ]] || fail "opencode was killed before finishing its turn (loop detector still active?)"
for flag in OPENCODE_ROUND_ENVIRONMENT OPENCODE_ROUND_MODEL_GONE OPENCODE_ROUND_QUOTA_EXHAUSTED \
  OPENCODE_ROUND_RATE_LIMITED OPENCODE_ROUND_TIME_BUDGET_EXHAUSTED OPENCODE_ROUND_INPUT_CANCELLED \
  OPENCODE_ROUND_SIGNAL_KILLED; do
  [[ "${!flag}" == "false" ]] || fail "${flag} set on a clean final-message round"
done
[[ "${OPENCODE_SESSION_ID}" == "ses_clean_1" ]] || fail "session id not captured: ${OPENCODE_SESSION_ID:-unset}"
[[ "$(cat .commit-msg)" == "Implement the requested change" ]] || fail "agent's .commit-msg was not preserved"

stdin1="$(cat "${ROOT}/state/stdin-1.txt")"
[[ "${stdin1}" == *"Issue: Issue title"* && "${stdin1}" == *"Issue body"* ]] || fail "child did not receive the issue on stdin"
[[ "${stdin1}" == *"${FINISH_SENTENCE}"* ]] || fail "fresh round prompt reaching opencode lacks the finishing instruction"
echo "PASS: no-op true commands followed by a final message end the round cleanly (1 model, no watchdog kill)"

# --- 2. Review follow-up round (extra_context) also tells the child how to end -
rm -rf "${ROOT}/state"
mkdir -p "${ROOT}/state"
rc=0
opencode_run "Issue title" "Issue body" "${WORK}" "prov/first" "Address the review feedback" \
  >/dev/null 2>"${ROOT}/run2.err" || rc=$?
[[ "${rc}" -eq 0 ]] || { cat "${ROOT}/run2.err" >&2; fail "follow-up opencode_run failed (rc=${rc})"; }
[[ -f "${ROOT}/state/natural-exit-1" ]] || fail "follow-up round process did not exit on its own"
stdin_followup="$(cat "${ROOT}/state/stdin-1.txt")"
[[ "${stdin_followup}" == *"Address the review feedback"* ]] || fail "follow-up context missing from child stdin"
[[ "${stdin_followup}" == *"${FINISH_SENTENCE}"* ]] || fail "follow-up round prompt reaching opencode lacks the finishing instruction"
echo "PASS: follow-up round delivers the finishing instruction to the opencode process"

# --- 3. Stalled round hands off its session once, then stops on final message -
# Reset the tree between scenarios so the previous change does not leak in.
git -C "${WORK}" checkout -- file.txt
rm -f "${WORK}/.commit-msg"
rm -rf "${ROOT}/state"
mkdir -p "${ROOT}/state"
export FAKE_OC_SCENARIO=handoff
rc=0
implement "Issue title" "Issue body" "" "" >/dev/null 2>"${ROOT}/run3.err" || rc=$?
[[ "${rc}" -eq 0 ]] || { cat "${ROOT}/run3.err" >&2; fail "handoff scenario failed (rc=${rc})"; }

[[ "$(cat "${ROOT}/state/round-count")" == "2" ]] || fail "expected exactly two rounds (failed + handoff), got $(cat "${ROOT}/state/round-count")"
[[ "${OPENCODE_USED_MODELS}" == "prov/first prov/second " ]] || fail "unexpected models used in handoff: ${OPENCODE_USED_MODELS}"
[[ "${OPENCODE_HANDOFFS}" == "prov/first->prov/second " ]] || fail "session handoff not recorded: ${OPENCODE_HANDOFFS}"
[[ -f "${ROOT}/state/natural-exit-2" ]] || fail "second model was killed before finishing its turn"
argv2="$(cat "${ROOT}/state/argv-2.txt")"
[[ "${argv2}" == *"--session ses_handoff_1"* ]] || fail "second round did not resume the session: ${argv2}"

stdin2="$(cat "${ROOT}/state/stdin-2.txt")"
[[ "${stdin2}" == *"taking over unfinished work from model prov/first"* ]] || fail "handoff prompt missing takeover notice"
[[ "${stdin2}" == *"${FINISH_SENTENCE}"* ]] || fail "handoff prompt reaching opencode lacks the finishing instruction"
echo "PASS: stalled round hands off its session once with the finishing instruction, then stops"

echo "finish-round-behavior passed"
