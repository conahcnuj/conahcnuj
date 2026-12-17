#!/usr/bin/env bash
# conahcnuj abnormal-exit bug-report test (offline).
#
# When the driver cannot resolve the issue it must not die silently: an
# abnormal exit (here: every model produces no changes, so implementation fails)
# triggers the EXIT trap, which files a bug report issue in the repository.
# The mocked API tape ends with the created issue's response. Asserts that the
# original exit code is preserved, the failure is logged, and the bug report
# issue was created.
#
# No secrets, no network.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/.." && pwd)"
DRIVER="${REPO}/bin/conahcnuj.sh"

ROOT="$(mktemp -d)"
WORK="${ROOT}/repo"
trap 'rm -rf "${ROOT}"' EXIT
mkdir -p "${WORK}"

git -C "${WORK}" init -q
git -C "${WORK}" config user.email "test@example.com"
git -C "${WORK}" config user.name "test"
git -C "${WORK}" config commit.gpgsign false
printf 'base\n' > "${WORK}/file.txt"
git -C "${WORK}" add -A
git -C "${WORK}" commit -qm init

# Mocked response tape, in call order:
#   fetch_issue, get_repo, find_pr_by_head_any (empty), create_issue (25).
# The mocked opencode is a no-op for every model, so implement produces no
# changes, start_issue exits 1, and the EXIT trap files the bug report (one
# extra API call reading the created issue's number).
TAPE="${ROOT}/tape.txt"
cat > "${TAPE}" <<'EOF'
[{"login":"conahcnuj"}]
{"number": 14, "title": "test issue that cannot be implemented", "body": "dummy body", "labels": [], "state": "open"}
{"data":{"repository":{"defaultBranchRef":{"name":"main","target":{"oid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}}}}
{"data":{"repository":{"pullRequests":{"nodes":[]}}}}
{"data":{"repository":{"pullRequests":{"nodes":[]}}}}
{"data":{"repository":{"id":"R_kgDOXmplR3p"}}}
{"data":{"createPullRequest":{"pullRequest":{"number":124}}}}
{"number": 25}
EOF

export GH_API_TEST_MODE=1
export OPENCODE_TEST_MODE=1
export MOCK_OPENCODE_MODELS="opencode/first"
export MOCK_OPENCODE_NOOP="opencode/first"
export CONAHCNUJ_REPO="conahcnuj/conahcnuj"

LOG="${ROOT}/run.log"
RC=0
(
  cd "${WORK}"
  CONAHCNUJ_MAX_SECONDS=120 bash "${DRIVER}" 14 < "${TAPE}"
) > "${LOG}" 2>&1 || RC=$?

if [[ ${RC} -ne 0 ]]; then
  echo "----- conahcnuj bugreport run log -----"
  cat "${LOG}"
  echo "----------------------------------------"
fi

[[ ${RC} -ne 0 ]] || { echo "FAIL: driver exited 0 (expected an abnormal exit)"; exit 1; }
[[ ${RC} -eq 1 ]] || { echo "FAIL: driver exit code ${RC} (expected 1)"; exit 1; }

grep -q "could not implement issue #14" "${LOG}" || { echo "FAIL: implementation failure was not logged"; exit 1; }
grep -q "filing a bug report issue in conahcnuj/conahcnuj" "${LOG}" || { echo "FAIL: no bug report filing message"; exit 1; }
grep -q "Bug report issue #25 created" "${LOG}" || { echo "FAIL: bug report issue #25 was not created"; exit 1; }
grep -q "https://github.com/conahcnuj/conahcnuj/issues/25" "${LOG}" || { echo "FAIL: bug report URL is missing"; exit 1; }

# Set once for the whole file: the unit blocks below source the driver, which
# would otherwise run main() on source.
export CONAHCNUJ_IMPORT=1

# --- unit: the bug report body carries a detailed error log -----------------
# Source the driver (CONAHCNUJ_IMPORT=1, so main() is not run) and stub
# gh_api_create_issue to capture the body it would send. Assert the report
# includes the tail of the run log and no longer repeats the self-evident
# repository name (reviewer: the report is filed in that very repository).
(
  unset CONAHCNUJ_REPO
  # Source the driver so its functions (plus our stub) run in one shell.
  # shellcheck source=bin/conahcnuj.sh
  source "${DRIVER}"
  gh_api_create_issue() {
    printf '%s\n' "${4}" > "${ROOT}/captured-body.txt"
    printf '99\n'
  }
  RUN_LOG_FILE="$(mktemp)"
  printf '%s\n' \
    "Issue #14: test issue that cannot be implemented" \
    "opencode: trying model opencode/first" \
    "ERROR: could not implement issue #14 with any available model." \
    > "${RUN_LOG_FILE}"
  BUG_REPORT_INPUT="14"
  BUG_REPORTED="0"
  report_bug_on_exit "1"
)

grep -q "## Error log" "${ROOT}/captured-body.txt" || { echo "FAIL: bug report has no error log section"; exit 1; }
grep -q "ERROR: could not implement issue #14 with any available model." "${ROOT}/captured-body.txt" || { echo "FAIL: the error log does not carry the failing message"; exit 1; }
grep -q "Exit code: 1" "${ROOT}/captured-body.txt" || { echo "FAIL: exit code is missing from the report"; exit 1; }
grep -q "Repository:" "${ROOT}/captured-body.txt" && { echo "FAIL: self-evident repository line is still in the report"; exit 1; }
# When the target is the driver's own repository the label names it.
grep -q "conahcnuj/conahcnuj#14" "${ROOT}/captured-body.txt" || { echo "FAIL: same-repo report does not label the item with the target repository"; exit 1; }

# --- unit: a cross-repository run labels the target item --------------------
# Bug reports are always filed in the driver's own repository, but a reusable
# cross-repository call drives an issue in another repository. The report's
# "Issue/PR" line must name the item actually worked on (BUG_REPORT_TARGET),
# not the repository the report lands in (issue #306).
(
  # shellcheck source=bin/conahcnuj.sh
  source "${DRIVER}"
  gh_api_create_issue() {
    printf '%s\n' "${4}" > "${ROOT}/captured-body-cross.txt"
    printf '99\n'
  }
  RUN_LOG_FILE="$(mktemp)"
  printf '%s\n' \
    "Repository: conahcnuj/makamujo" \
    "ERROR: could not implement issue #753 with any available model." \
    > "${RUN_LOG_FILE}"
  BUG_REPORT_INPUT="753"
  BUG_REPORT_TARGET="conahcnuj/makamujo"
  BUG_REPORTED="0"
  report_bug_on_exit "1"
)

grep -q "conahcnuj/makamujo#753" "${ROOT}/captured-body-cross.txt" || { echo "FAIL: cross-repo report does not label the target item"; exit 1; }
grep -q "conahcnuj/conahcnuj#753" "${ROOT}/captured-body-cross.txt" && { echo "FAIL: cross-repo report labels the report repository, not the target"; exit 1; }

# --- unit: control bytes in the run log cannot break the report payload ------
# The report body is the tail of the run log, and that log holds the decoded
# tab / carriage-return bytes opencode's escapes stand for (issue #156: GitHub
# answered 400 "Problems parsing JSON" to the bug report for #155, so the
# report itself was lost). Here the real gh_api_create_issue runs with only
# gh_api_call stubbed, so the payload it would POST can be inspected byte for
# byte: the raw bytes go in with the log and come out as \u00XX escapes.
(
  unset CONAHCNUJ_REPO
  # shellcheck source=bin/conahcnuj.sh
  source "${DRIVER}"
  gh_api_call() {
    printf '%s' "${3}" > "${ROOT}/payload.json"
    printf '{"number":25}'
  }
  RUN_LOG_FILE="$(mktemp)"
  printf 'tool output: col1\tcol2\rprogress\r\033[31mred\033[0m\n' > "${RUN_LOG_FILE}"
  BUG_REPORT_INPUT="14"
  BUG_REPORTED="0"
  report_bug_on_exit "1"
)

grep -q '\\u0009' "${ROOT}/payload.json" || { echo "FAIL: tab was not escaped in the bug-report payload"; exit 1; }
grep -q '\\u000d' "${ROOT}/payload.json" || { echo "FAIL: carriage return was not escaped in the bug-report payload"; exit 1; }
grep -q '\\u001b' "${ROOT}/payload.json" || { echo "FAIL: escape byte was not escaped in the bug-report payload"; exit 1; }
grep -q '"draft":true' "${ROOT}/payload.json" || { echo "FAIL: bug report issue was not created as a draft"; exit 1; }
grep -q '[[:cntrl:]]' "${ROOT}/payload.json" && { echo "FAIL: a raw control byte reached the bug-report payload"; exit 1; }

# --- unit: the rendered model log reaches the run log -----------------------
# The run log only captures stderr, so the renderer writes there. Assert that a
# tool block from a real opencode_run call lands in RUN_LOG_FILE: without this
# the bug report would show driver progress but nothing the model did.
(
  # shellcheck disable=SC2031
  export OPENCODE_TEST_MODE=0
  mkdir -p "${ROOT}/fakebin"
  # printf '%s' (not printf) so the \n inside the JSON string stays escaped and
  # the event arrives as the single line opencode actually writes.
  cat > "${ROOT}/fakebin/opencode" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '{"type":"tool_use","part":{"type":"tool","tool":"bash","state":{"status":"completed","input":{"command":"make check"},"output":"ok\n","metadata":{"exit":0},"title":"make check"}}}'
EOF
  chmod +x "${ROOT}/fakebin/opencode"
  PATH="${ROOT}/fakebin:${PATH}"
  export PATH
  # shellcheck source=bin/conahcnuj.sh
  source "${DRIVER}"
  run_log_start
  # Only stdout is sent to /dev/null: stderr must keep flowing into the FIFO
  # run_log_start installed, or there is nothing to capture.
  opencode_run "Issue" "Body" "${WORK}" "opencode/first" >/dev/null || true
  run_log_finalize
  cp "${RUN_LOG_FILE}" "${ROOT}/runlog-copy.txt"
  run_log_cleanup
)

grep -q 'make check' "${ROOT}/runlog-copy.txt" || {
  echo "FAIL: the rendered tool block is missing from the run log" >&2
  cat "${ROOT}/runlog-copy.txt" >&2
  exit 1
}
grep -q '{"type":"tool_use"' "${ROOT}/runlog-copy.txt" && {
  echo "FAIL: the raw JSON stream leaked into the run log" >&2
  exit 1
}

echo "conahcnuj abnormal-exit bug report passed"
