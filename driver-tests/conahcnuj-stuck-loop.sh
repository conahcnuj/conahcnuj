#!/usr/bin/env bash
# conahcnuj no-progress loop handling test (offline).
#
# A model that has finished its task sometimes loses sight of how to end an
# --auto opencode session and spins on a no-op command (`true`, ...) until the
# account's free usage limit runs out (#1136). Two guards keep that from
# burning quota:
#
#   1. A watchdog stops a round that repeats the exact same tool call with no
#      progress, handing off to the next model (or accepting the round as
#      completed when a commit already landed).
#   2. Once a commit has landed, a short grace period lets the model emit its
#      final answer, then the round is stopped so a lost model cannot loop.
#
# No secrets, no network.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/.." && pwd)"
DRIVER="${REPO}/bin/conahcnuj.sh"

ROOT="$(mktemp -d)"
trap 'rm -rf "${ROOT}"' EXIT

# ---------------------------------------------------------------------------
# Unit: the event-stream repetition detector.
# ---------------------------------------------------------------------------
# shellcheck source=lib/opencode.sh
source "${REPO}/lib/opencode.sh"

F="${ROOT}/events.jsonl"
tool_event() {
  printf '{"type":"tool_use","part":{"type":"tool","tool":"%s","state":{"status":"%s","input":%s}}}\n' "$1" "$2" "$3" >> "${F}"
}

: > "${F}"
opencode_round_is_stuck_loop "${F}" 4 && { echo "FAIL: empty stream was classified as a loop"; exit 1; }
# Running snapshots of the same call must not be counted as separate calls.
for _ in 1 2 3 4 5 6; do
  tool_event bash running '{"command":"true"}'
done
opencode_round_is_stuck_loop "${F}" 4 && { echo "FAIL: running snapshots were counted as repeated calls"; exit 1; }
# Text / reasoning / step events between tool calls do not hide a streak.
for _ in 1 2 3; do
  printf '%s\n' '{"type":"reasoning","part":{"type":"reasoning","text":"This is a pathological loop; I must emit a final answer without tool_use."}}' >> "${F}"
  printf '%s\n' '{"type":"step_start","part":{"type":"step-start"}}' >> "${F}"
  tool_event bash completed '{"command":"true"}'
done
opencode_round_is_stuck_loop "${F}" 4 && { echo "FAIL: 3 identical calls tripped a limit of 4"; exit 1; }
tool_event bash completed '{"command":"true"}'
opencode_round_is_stuck_loop "${F}" 4 || { echo "FAIL: 4 identical calls with reasoning between them were not detected"; exit 1; }
# A different tool call breaks the streak.
: > "${F}"
tool_event bash completed '{"command":"true"}'
tool_event bash completed '{"command":"true"}'
tool_event bash completed '{"command":"git status --short"}'
opencode_round_is_stuck_loop "${F}" 3 && { echo "FAIL: a different command did not reset the streak"; exit 1; }
# Detection works for non-bash tools (identical read arguments) too.
: > "${F}"
for _ in 1 2 3; do
  tool_event read completed '{"filePath":"AGENTS.md"}'
done
opencode_round_is_stuck_loop "${F}" 3 || { echo "FAIL: repeated identical reads were not detected"; exit 1; }
# Escaped quotes in the command string do not break matching.
: > "${F}"
for _ in 1 2 3; do
  tool_event bash completed '{"command":"echo \"still looping\""}'
done
opencode_round_is_stuck_loop "${F}" 3 || { echo "FAIL: escaped quotes in the command broke detection"; exit 1; }
# A limit of 0 disables the guard.
opencode_round_is_stuck_loop "${F}" 0 && { echo "FAIL: a limit of 0 did not disable the guard"; exit 1; }

# ---------------------------------------------------------------------------
# Real FIFO watchdog with a fake opencode backend.
# ---------------------------------------------------------------------------
FAKE_BIN="${ROOT}/fake-bin"
mkdir -p "${FAKE_BIN}"
cat > "${FAKE_BIN}/opencode" <<'FAKE'
#!/usr/bin/env bash
set -u
if [[ "${1:-}" == "--version" ]]; then
  printf '1.2.3\n'
  exit 0
fi
# opencode_run launches the CLI in the driver's cwd; the fixture repo is
# pointed to by FAKE_OPENCODE_DIR so a committing fake never touches the
# checkout this test runs from.
cd "${FAKE_OPENCODE_DIR:?}" || exit 1
printf '{"type":"step_start","sessionID":"ses_fake","part":{"type":"step-start"}}\n'
emit_true() {
  printf '{"type":"tool_use","part":{"type":"tool","tool":"bash","state":{"status":"completed","input":{"command":"true"},"output":"(no output)","metadata":{"exit":0}}}}\n'
}
case "${FAKE_OPENCODE_MODE:-}" in
  commit-exit)
    printf 'work\n' > work.txt
    git add -A
    git -c commit.gpgsign=false commit -qm "fake agent commit"
    printf '{"type":"tool_use","part":{"type":"tool","tool":"bash","state":{"status":"completed","input":{"command":"git vc -m test"},"output":"","metadata":{"exit":0}}}}\n'
    printf '{"type":"text","part":{"type":"text","text":"Done."}}\n'
    ;;
  commit-loop)
    printf 'work\n' > work.txt
    git add -A
    git -c commit.gpgsign=false commit -qm "fake agent commit"
    printf '{"type":"tool_use","part":{"type":"tool","tool":"bash","state":{"status":"completed","input":{"command":"git vc -m test"},"output":"","metadata":{"exit":0}}}}\n'
    while :; do
      emit_true
      sleep 0.05
    done
    ;;
  *)
    while :; do
      emit_true
      sleep 0.05
    done
    ;;
esac
FAKE
chmod +x "${FAKE_BIN}/opencode"

make_repo() {
  local dir="${1}"
  mkdir -p "${dir}"
  git -C "${dir}" init -q
  git -C "${dir}" config user.email "test@example.com"
  git -C "${dir}" config user.name "test"
  git -C "${dir}" config commit.gpgsign false
  printf 'base\n' > "${dir}/file.txt"
  git -C "${dir}" add -A
  git -C "${dir}" commit -qm init
}

REPO_FIXTURE="${ROOT}/watch-repo"
make_repo "${REPO_FIXTURE}"
export PATH="${FAKE_BIN}:${PATH}"
unset GH_TOKEN GITHUB_TOKEN
export OPENCODE_TEST_MODE=0
export CONAHCNUJ_LOOP_REPEAT_LIMIT=4
export CONAHCNUJ_COMMIT_GRACE_SECONDS=1
export CONAHCNUJ_RATE_LIMIT_WATCH_SECONDS=0.2

LOG_LOOP="${ROOT}/watch-loop.log"
rc=0
FAKE_OPENCODE_DIR="${REPO_FIXTURE}" FAKE_OPENCODE_MODE=loop \
  opencode_run "Issue" "Body" "${REPO_FIXTURE}" "opencode/loop" >/dev/null 2>"${LOG_LOOP}" || rc=$?
[[ ${rc} -ne 0 ]] || { echo "FAIL: a stuck-loop round should end as failed"; exit 1; }
[[ "${OPENCODE_ROUND_STUCK_LOOP}" == "true" ]] || { echo "FAIL: stuck loop was not classified"; cat "${LOG_LOOP}" >&2; exit 1; }
[[ "${OPENCODE_ROUND_SIGNAL_KILLED}" != "true" ]] || { echo "FAIL: the watchdog's own TERM was reported as an external signal"; exit 1; }
grep -q "repeated the same tool call 4 times without progress" "${LOG_LOOP}" || { echo "FAIL: no stuck-loop diagnostic"; cat "${LOG_LOOP}" >&2; exit 1; }

LOG_COMMIT_LOOP="${ROOT}/watch-commit-loop.log"
rc=0
# Disable the repetition detector here so only the post-commit grace applies.
CONAHCNUJ_LOOP_REPEAT_LIMIT=0 FAKE_OPENCODE_DIR="${REPO_FIXTURE}" FAKE_OPENCODE_MODE=commit-loop \
  opencode_run "Issue" "Body" "${REPO_FIXTURE}" "opencode/commit-loop" >/dev/null 2>"${LOG_COMMIT_LOOP}" || rc=$?
[[ ${rc} -ne 0 ]] || { echo "FAIL: a watchdog-stopped round should end non-zero"; exit 1; }
[[ "${OPENCODE_ROUND_COMMITTED_STOP}" == "true" ]] || { echo "FAIL: the committed-but-not-finished session was not stopped"; cat "${LOG_COMMIT_LOOP}" >&2; exit 1; }
[[ "${OPENCODE_ROUND_SIGNAL_KILLED}" != "true" ]] || { echo "FAIL: the watchdog's own TERM was reported as an external signal"; exit 1; }
grep -q "committed the work but did not end its session" "${LOG_COMMIT_LOOP}" || { echo "FAIL: no commit-stop diagnostic"; cat "${LOG_COMMIT_LOOP}" >&2; exit 1; }
[[ "$(git -C "${REPO_FIXTURE}" log -1 --format=%s)" == "fake agent commit" ]] || { echo "FAIL: the agent's commit was lost"; exit 1; }

LOG_NORMAL="${ROOT}/watch-normal.log"
rc=0
FAKE_OPENCODE_DIR="${REPO_FIXTURE}" FAKE_OPENCODE_MODE=commit-exit \
  opencode_run "Issue" "Body" "${REPO_FIXTURE}" "opencode/normal" >/dev/null 2>"${LOG_NORMAL}" || rc=$?
[[ ${rc} -eq 0 ]] || { echo "FAIL: a normal committing round should succeed"; cat "${LOG_NORMAL}" >&2; exit 1; }
[[ "${OPENCODE_ROUND_STUCK_LOOP}" != "true" ]] || { echo "FAIL: a normal round was classified as a loop"; exit 1; }
[[ "${OPENCODE_ROUND_COMMITTED_STOP}" != "true" ]] || { echo "FAIL: a normal round was classified as commit-stopped"; exit 1; }

# ---------------------------------------------------------------------------
# Driver flow: one stuck model hands off cleanly to the next model.
# ---------------------------------------------------------------------------
WORK="${ROOT}/driver-repo"
make_repo "${WORK}"
TAPE="${ROOT}/tape.txt"
cat > "${TAPE}" <<'EOF'
[{"login":"conahcnuj"}]
{"number": 16, "title": "no-progress loop hands off", "body": "dummy body", "labels": [], "state": "open"}
{"data":{"repository":{"defaultBranchRef":{"name":"main","target":{"oid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}}}}
{"data":{"repository":{"pullRequests":{"nodes":[]}}}}
{"data":{"repository":{"pullRequests":{"nodes":[]}}}}
{"data":{"repository":{"id":"R_kgDOXmplR3p"}}}
{"data":{"createPullRequest":{"pullRequest":{"number":130}}}}
{}
{}
{"data":{"repository":{"pullRequest":{"reviewDecision":"REVIEW_REQUIRED","reviews":{"nodes":[]},"comments":{"nodes":[]},"reviewThreads":{"nodes":[]}}}}}
{"data":{"repository":{"pullRequest":{"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"SUCCESS"}}}]}}}}}
{}
{"data":{"repository":{"pullRequest":{"reviewDecision":"APPROVED","reviews":{"nodes":[{"state":"APPROVED","body":"LGTM","author":{"login":"conahcnuj"}}]},"comments":{"nodes":[]},"reviewThreads":{"nodes":[]}}}}}
EOF

LOG_FLOW="${ROOT}/flow.log"
rc=0
(
  cd "${WORK}"
  GH_API_TEST_MODE=1 OPENCODE_TEST_MODE=1 CONAHCNUJ_REPO="conahcnuj/conahcnuj" \
    CONAHCNUJ_MAX_SECONDS=120 \
    MOCK_OPENCODE_MODELS="$(printf '%s\n' loop/a loop/b)" \
    MOCK_OPENCODE_STUCK_LOOP="loop/a" \
    bash "${DRIVER}" 16 < "${TAPE}"
) > "${LOG_FLOW}" 2>&1 || rc=$?

[[ ${rc} -eq 0 ]] || { echo "FAIL: the driver flow exited ${rc}"; cat "${LOG_FLOW}" >&2; exit 1; }
grep -q "Model loop/a got stuck repeating the same tool call with no progress; handing off to the next model" "${LOG_FLOW}" || { echo "FAIL: the stuck model was not reported"; cat "${LOG_FLOW}" >&2; exit 1; }
grep -q "Handing off session ses_mock from loop/a to loop/b" "${LOG_FLOW}" || { echo "FAIL: the session was not handed to the next model"; cat "${LOG_FLOW}" >&2; exit 1; }
grep -q "Model loop/b completed the work" "${LOG_FLOW}" || { echo "FAIL: the second model was not adopted"; cat "${LOG_FLOW}" >&2; exit 1; }
grep -q "Review requested on PR #130" "${LOG_FLOW}" || { echo "FAIL: PR #130 was not handed to the owner"; cat "${LOG_FLOW}" >&2; exit 1; }
grep -q "environment error" "${LOG_FLOW}" && { echo "FAIL: a stuck loop was diagnosed as an environment error"; exit 1; }
grep -q "filing a bug report issue" "${LOG_FLOW}" && { echo "FAIL: a stuck loop must not file a bug report when a later model finishes"; exit 1; }

echo "conahcnuj stuck-loop handling passed"
