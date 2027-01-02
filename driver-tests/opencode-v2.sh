#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="${HERE}/../lib/opencode.sh"

# shellcheck source=lib/opencode.sh
. "${LIB}"

# v2 (1.x/2.x) opencode 向けのテスト。--auto --format json --print-logs
# --thinking --log-level --variant など v2 専用フラグが出力されることを
# 検証する。

test_opencode_get_models() {
  export OPENCODE_TEST_MODE=1
  export MOCK_OPENCODE_MODELS
  MOCK_OPENCODE_MODELS="$(printf 'opencode/mimo-v2.5-free\nopencode/other-model\n')"
  local out
  out="$(opencode_get_models)"
  [[ "${out}" == *"opencode/mimo-v2.5-free"* ]]
  [[ "${out}" == *"opencode/other-model"* ]]
  local count
  count="$(printf '%s\n' "${out}" | sed '/^$/d' | wc -l)"
  [[ "${count}" == "2" ]]
  unset OPENCODE_TEST_MODE MOCK_OPENCODE_MODELS
  echo "opencode_get_models passed"
}

# opencode_version: opencode --version からメジャーバージョンを検出。
# 見つからなければ v2（この環境で配布されている opencode は 1.x 系）。
# CI で OPENCODE_VERSION を上書きすることもあるが、ここでは
# デフォルトのプローブ結果（v2）を検証するため一時的に unset する。
test_opencode_version() {
  local saved="${OPENCODE_VERSION:-}"
  unset OPENCODE_VERSION
  OPENCODE_VERSION_CACHE=""
  local version
  version="$(opencode_version)"
  [[ "${version}" == "v2" ]] || { echo "FAIL: opencode_version should be v2, got ${version}"; exit 1; }
  # Caching: a second call returns the same value without re-probing.
  local again
  again="$(opencode_version)"
  [[ "${again}" == "v2" ]] || { echo "FAIL: version cache broke, got ${again}"; exit 1; }
  if [[ -n "${saved}" ]]; then
    export OPENCODE_VERSION="${saved}"
  else
    unset OPENCODE_VERSION
  fi
  unset OPENCODE_VERSION_CACHE
  echo "opencode_version passed"
}

# opencode_run_args: v2 keeps the full flag set (--auto --format json --model
# contiguous, plus --print-logs --thinking --variant --session|--title
# --log-level).
test_opencode_run_args_v2() {
  export OPENCODE_TEST_MODE=1
  local args
  opencode_run_args "opencode/mimo-v2.5-free" "ses_abc" "max" "v2"
  args="$(printf ' %s' "${OPENCODE_RUN_ARGS[@]}")"
  [[ "${args}" == *" --auto --format json --model opencode/mimo-v2.5-free"* ]] || { echo "FAIL: v2 args missing --auto --format json --model contiguous: ${args}"; exit 1; }
  [[ "${args}" == *" --print-logs --thinking"* ]] || { echo "FAIL: v2 args missing --print-logs --thinking: ${args}"; exit 1; }
  [[ "${args}" == *" --model opencode/mimo-v2.5-free#max"* ]] || { echo "FAIL: v2 args missing variant in model id: ${args}"; exit 1; }
  [[ "${args}" != *" --variant "* ]] || { echo "FAIL: v2 args should not include --variant: ${args}"; exit 1; }
  [[ "${args}" == *" --session ses_abc"* ]] || { echo "FAIL: v2 args missing --session: ${args}"; exit 1; }
  [[ "${args}" == *" --log-level warn"* ]] || { echo "FAIL: v2 args missing --log-level warn: ${args}"; exit 1; }
  # No --title when a session id is present.
  [[ "${args}" != *" --title "* ]] || { echo "FAIL: v2 args should not include --title with --session: ${args}"; exit 1; }
  unset OPENCODE_TEST_MODE OPENCODE_VERSION_CACHE OPENCODE_RUN_ARGS
  echo "opencode_run_args_v2 passed"
}

# opencode_run_args: v1 omits v2-only flags (--auto --format json
# --print-logs --thinking --log-level --variant) but keeps --model and
# --session|--title.
test_opencode_run_args_v1() {
  local args
  opencode_run_args "opencode/mimo-v2.5-free" "ses_abc" "" "v1"
  args="$(printf ' %s' "${OPENCODE_RUN_ARGS[@]}")"
  [[ "${args}" == *" --model opencode/mimo-v2.5-free"* ]] || { echo "FAIL: v1 args missing --model: ${args}"; exit 1; }
  [[ "${args}" != *" --auto "* ]] || { echo "FAIL: v1 args should not include --auto: ${args}"; exit 1; }
  [[ "${args}" != *" --format json "* ]] || { echo "FAIL: v1 args should not include --format json: ${args}"; exit 1; }
  [[ "${args}" != *" --print-logs "* ]] || { echo "FAIL: v1 args should not include --print-logs: ${args}"; exit 1; }
  [[ "${args}" != *" --thinking "* ]] || { echo "FAIL: v1 args should not include --thinking: ${args}"; exit 1; }
  [[ "${args}" != *" --variant "* ]] || { echo "FAIL: v1 args should not include --variant: ${args}"; exit 1; }
  [[ "${args}" != *" --log-level "* ]] || { echo "FAIL: v1 args should not include --log-level: ${args}"; exit 1; }
  [[ "${args}" == *" --session ses_abc"* ]] || { echo "FAIL: v1 args missing --session: ${args}"; exit 1; }
  unset OPENCODE_RUN_ARGS
  echo "opencode_run_args_v1 passed"
}

# opencode_run_args: without a session id it uses --title conahcnuj instead.
test_opencode_run_args_title() {
  local args
  opencode_run_args "opencode/mimo-v2.5-free" "" "" "v2"
  args="$(printf ' %s' "${OPENCODE_RUN_ARGS[@]}")"
  [[ "${args}" == *" --title conahcnuj"* ]] || { echo "FAIL: v2 args missing --title conahcnuj: ${args}"; exit 1; }
  [[ "${args}" != *" --session "* ]] || { echo "FAIL: v2 args should not include --session without session id: ${args}"; exit 1; }
  unset OPENCODE_RUN_ARGS OPENCODE_VERSION_CACHE
  echo "opencode_run_args_title passed"
}

test_opencode_build_prompt() {
  local prompt
  prompt="$(opencode_build_prompt "Issue title" "Issue body" "extra ctx")"
  [[ "${prompt}" == *"Issue: Issue title"* ]]
  [[ "${prompt}" == *"Issue body"* ]]
  [[ "${prompt}" == *"extra ctx"* ]]
  [[ "${prompt}" == *"Commit your changes with \`git vc\`"* ]]
  [[ "${prompt}" == *".commit-msg"* ]]
  # .commit-msg is for uncommitted leftovers only; the agent commits with
  # `git vc` first (owner feedback on #489).
  [[ "${prompt}" == *"If you leave any changes uncommitted"* ]] || { echo "FAIL: .commit-msg is not tied to uncommitted changes"; exit 1; }
  [[ "${prompt}" != *"When you are done, write a short, descriptive commit message"* ]] || { echo "FAIL: the prompt still asks for a message-only round"; exit 1; }
  # Follow-up rounds keep the existing branch: no branch-name instruction.
  [[ "${prompt}" != *".branch-name"* ]]
  # Every round says the same short thing: the point of the run and who does
  # what. Kept to one paragraph on purpose - a model once read a long list of
  # instructions (banned commands, warnings about what is not a deliverable) as
  # the task itself and answered with a commit message instead of code.
  [[ "${prompt}" == *"to the owner's approval"* ]] || { echo "FAIL: the prompt does not state what the run is for"; exit 1; }
  [[ "${prompt}" == *"Your part is the change in the working tree"* ]] || { echo "FAIL: the prompt does not name the working-tree change as the agent's part"; exit 1; }
  [[ "${prompt}" == *"The driver names the branch, creates the pull request and the review request"* ]] || { echo "FAIL: the prompt does not say the driver owns everything that needs GitHub"; exit 1; }
  [[ "${prompt}" == *"end your turn with a short final message and no tool calls"* ]] || { echo "FAIL: the prompt does not say how to finish a round (#1136)"; exit 1; }
  [[ "${prompt}" == *"gh pr create"* ]] && { echo "FAIL: the prompt enumerates commands the agent must not run"; exit 1; }
  [[ "${prompt}" == *"counts as no work"* ]] && { echo "FAIL: the prompt lectures the agent about what it may not answer with"; exit 1; }
  echo "opencode_build_prompt passed"
}

test_opencode_build_prompt_fresh() {
  local prompt
  prompt="$(opencode_build_prompt "Issue title" "Issue body")"
  # A fresh implementation round lets the agent choose the feature branch.
  [[ "${prompt}" == *".branch-name"* ]] || { echo "FAIL: the branch-name offer is missing"; exit 1; }
  echo "opencode_build_prompt (fresh round, branch-name offered) passed"
}

test_opencode_build_prompt_collected() {
  local prompt
  # Deterministically collected material rides along as data. It must not
  # turn the round into a "follow-up" one: a fresh round still offers the
  # branch name, only extra_context (an already-named branch) suppresses it.
  prompt="$(opencode_build_prompt "Issue title" "Issue body" "" "README.md:
# Fixture README")"
  [[ "${prompt}" == *"Issue: Issue title"* ]]
  [[ "${prompt}" == *"Collected context:"* ]] || { echo "FAIL: collected context is not labelled"; exit 1; }
  [[ "${prompt}" == *"# Fixture README"* ]] || { echo "FAIL: the collected context is missing"; exit 1; }
  [[ "${prompt}" == *".branch-name"* ]] || { echo "FAIL: collected context suppressed the branch-name offer"; exit 1; }
  # A follow-up round carries both blocks and keeps its existing branch.
  prompt="$(opencode_build_prompt "Issue title" "Issue body" "extra ctx" "README.md:
# Fixture README")"
  [[ "${prompt}" == *"extra ctx"* ]]
  [[ "${prompt}" == *"# Fixture README"* ]]
  [[ "${prompt}" != *".branch-name"* ]]
  # Collected context is data, not a second layer of instructions: the one
  # short contract is still everything the prompt says about how to work.
  [[ "${prompt}" == *"to the owner's approval"* ]] || { echo "FAIL: collected context displaced the contract"; exit 1; }
  [[ "${prompt}" == *"gh pr create"* ]] && { echo "FAIL: the prompt enumerates commands the agent must not run"; exit 1; }
  echo "opencode_build_prompt (collected context) passed"
}

test_opencode_build_handoff_prompt() {
  local prompt
  prompt="$(opencode_build_handoff_prompt "opencode/dead-model")"
  [[ "${prompt}" == *"taking over unfinished work from model opencode/dead-model"* ]]
  [[ "${prompt}" == *"Continue this same session"* ]]
  [[ "${prompt}" == *"preserve all work already present"* ]]
  [[ "${prompt}" == *".commit-msg"* ]]
  # The handoff carries the same short statement of the division of labour.
  [[ "${prompt}" == *"Your part is the change in the working tree"* ]] || { echo "FAIL: the handoff prompt does not name the working-tree change as the agent's part"; exit 1; }
  [[ "${prompt}" == *"The driver names the branch, creates the pull request and the review request"* ]] || { echo "FAIL: the handoff prompt does not say the driver owns everything that needs GitHub"; exit 1; }
  echo "opencode_build_handoff_prompt passed"
}

test_opencode_run_commits() {
  export OPENCODE_TEST_MODE=1
  local tmp message body old_commit_model="${CONAHCNUJ_COMMIT_MODEL-}"
  unset CONAHCNUJ_COMMIT_MODEL
  tmp="$(mktemp -d)"
  git -C "${tmp}" init -q
  git -C "${tmp}" config user.email "test@example.com"
  git -C "${tmp}" config user.name "test"
  git -C "${tmp}" config commit.gpgsign false
  # The mock agent runs `git vc` (overridden in the offline repo to a local
  # commit), so the branch already has the implementation when the round ends.
  opencode_run "Issue" "Body" "${tmp}" "opencode/worker" >/dev/null 2>&1
  message="$(git -C "${tmp}" log -1 --format=%s 2>/dev/null || true)"
  [[ "${message}" == "mock commit from opencode/worker" ]] || { echo "FAIL: the mock agent did not commit"; exit 1; }
  body="$(git -C "${tmp}" log -1 --format=%B)"
  [[ "${body}" == *"Co-Authored-By: opencode (worker)"* ]] || { echo "FAIL: the mock commit lost the model trailer"; exit 1; }
  [[ -z "${old_commit_model}" ]] || export CONAHCNUJ_COMMIT_MODEL="${old_commit_model}"
  rm -rf "${tmp}"
  unset OPENCODE_TEST_MODE
  echo "opencode_run (mock agent commits with git vc) passed"
}

test_opencode_run_message_only() {
  export OPENCODE_TEST_MODE=1
  export MOCK_OPENCODE_MESSAGE_ONLY="opencode/talker"
  local tmp log out
  tmp="$(mktemp -d)"
  log="$(mktemp)"
  # A model that answered with a message instead of doing the work.
  opencode_run "Issue" "Body" "${tmp}" "opencode/talker" >/dev/null 2>"${log}"
  [[ -s "${tmp}/.commit-msg" ]] || { echo "FAIL: the mock message-only round wrote no message"; cat "${log}" >&2; exit 1; }
  [[ ! -e "${tmp}/conahcnuj.mock" ]] || { echo "FAIL: the mock message-only round touched the tree"; exit 1; }
  # The next model is handed the same session and asked to finish the work.
  out="$(opencode_run "Issue" "Body" "${tmp}" "opencode/second" "" "${OPENCODE_SESSION_ID}" "opencode/talker")"
  [[ "${out}" == *"--session ses_mock"* ]] || { echo "FAIL: v2 mock should use --session: ${out}"; exit 1; }
  [[ "${out}" == *"Your part is the change in the working tree"* ]] || { echo "FAIL: the handoff prompt lost the division of labour"; exit 1; }
  [[ "${out}" == *"because it could not complete the task"* ]] || { echo "FAIL: the takeover prompt does not say why the previous round stopped"; exit 1; }
  [[ -f "${tmp}/conahcnuj.mock" ]]
  [[ "$(cat "${tmp}/.commit-msg")" == "mock commit from opencode/second" ]] || { echo "FAIL: the second model's message did not replace the first"; exit 1; }
  rm -f "${log}"
  rm -rf "${tmp}"
  unset OPENCODE_TEST_MODE MOCK_OPENCODE_MESSAGE_ONLY OPENCODE_SESSION_ID
  echo "opencode_run (message-only round) passed"
}

test_opencode_run() {
  export OPENCODE_TEST_MODE=1
  local tmp
  tmp="$(mktemp -d)"
  local out
  out="$(opencode_run "Test Issue" "Test body" "${tmp}" "opencode/mimo-v2.5-free" "more ctx")"
  # v2 emits --auto --format json --model ... --print-logs --thinking --log-level warn --session|--title
  [[ "${out}" == *"opencode run --auto --format json --model opencode/mimo-v2.5-free --print-logs --thinking --log-level warn --title conahcnuj"* ]] || { echo "FAIL: v2 mock output unexpected: ${out}"; exit 1; }
  [[ "${out}" == *"Test Issue"* ]]
  [[ "${out}" == *"more ctx"* ]]
  # A mock change file is written (the driver relies on working-tree changes),
  # and the mock honours the .commit-msg contract.
  [[ -f "${tmp}/conahcnuj.mock" ]]
  [[ -f "${tmp}/.commit-msg" ]]
  # The collected context reaches the prompt through the run itself.
  out="$(opencode_run "Test Issue" "Test body" "${tmp}" "opencode/mimo-v2.5-free" "" "" "" "collected ctx")"
  [[ "${out}" == *"Collected context:"* ]] || { echo "FAIL: opencode_run dropped the collected context"; exit 1; }
  [[ "${out}" == *"collected ctx"* ]] || { echo "FAIL: the collected context is missing from the run prompt"; exit 1; }
  rm -rf "${tmp}"
  unset OPENCODE_TEST_MODE
  echo "opencode_run passed"
}

test_opencode_run_noop_models() {
  export OPENCODE_TEST_MODE=1
  export MOCK_OPENCODE_NOOP="opencode/dead-model"
  local tmp
  tmp="$(mktemp -d)"
  opencode_run "Issue" "Body" "${tmp}" "opencode/dead-model" >/dev/null
  [[ "${OPENCODE_SESSION_ID}" == "ses_mock" ]]
  [[ ! -f "${tmp}/conahcnuj.mock" ]]
  [[ ! -f "${tmp}/.commit-msg" ]]
  local out
  out="$(opencode_run "Issue" "Body" "${tmp}" "opencode/live-model" "" "${OPENCODE_SESSION_ID}" "opencode/dead-model")"
  [[ "${out}" == *"--session ses_mock"* ]] || { echo "FAIL: v2 mock should use --session: ${out}"; exit 1; }
  [[ "${out}" == *"taking over unfinished work from model opencode/dead-model"* ]]
  [[ -f "${tmp}/conahcnuj.mock" ]]
  [[ -f "${tmp}/.commit-msg" ]]
  rm -rf "${tmp}"
  unset OPENCODE_TEST_MODE MOCK_OPENCODE_NOOP OPENCODE_SESSION_ID
  echo "opencode_run (no-op model) passed"
}

test_opencode_run_session_handoff() {
  local tmp old_path rc args
  tmp="$(mktemp -d)"
  old_path="${PATH}"
  mkdir -p "${tmp}/bin"
  cat > "${tmp}/bin/opencode" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "--version" ]]; then
  printf '1.19.5\n'
  exit 0
fi
printf '{"type":"step_start","sessionID":"ses_parsed"}\n'
printf '%s\n' "$*" > "${OPENCODE_ARGS_FILE}"
exit "${FAKE_OPENCODE_EXIT:-0}"
EOF
  chmod +x "${tmp}/bin/opencode"
  PATH="${tmp}/bin:${PATH}"
  export PATH
  OPENCODE_ARGS_FILE="${tmp}/args.txt"
  export OPENCODE_ARGS_FILE
  unset OPENCODE_VERSION_CACHE OPENCODE_COMMAND_DONE OPENCODE_COMMAND_PATH
  # shellcheck disable=SC2034
  OPENCODE_COMMAND_DONE=1
  # shellcheck disable=SC2034
  OPENCODE_COMMAND_PATH="${tmp}/bin/opencode"
  FAKE_OPENCODE_EXIT=7
  export FAKE_OPENCODE_EXIT
  rc=0
  opencode_run "Issue" "Body" "${tmp}" "opencode/first" >/dev/null || rc=$?
  [[ "${rc}" -eq 7 ]]
  [[ "${OPENCODE_SESSION_ID:-}" == "ses_parsed" ]]
  args="$(cat "${OPENCODE_ARGS_FILE}")"
  [[ "${args}" == *"--model opencode/first"* ]]
  [[ "${args}" == *"--auto --format json"* ]] || { echo "FAIL: v2 session handoff should include --auto --format json: ${args}"; exit 1; }
  [[ "${args}" == *"--print-logs --thinking"* ]] || { echo "FAIL: v2 session handoff should include --print-logs --thinking: ${args}"; exit 1; }
  [[ "${args}" == *"--log-level WARN"* ]] || { echo "FAIL: 1.x session handoff should include --log-level WARN: ${args}"; exit 1; }
  PATH="${old_path}"
  rm -rf "${tmp}"
  unset OPENCODE_ARGS_FILE FAKE_OPENCODE_EXIT OPENCODE_SESSION_ID OPENCODE_VERSION_CACHE OPENCODE_COMMAND_DONE OPENCODE_COMMAND_PATH
  echo "opencode_run (session handoff) passed"
}

# opencode_run: v2 (1.x.x) opencode では v2 専用フラグをすべて付ける。
# fake opencode が --version で 1.x.x を返すと、opencode_run は --auto
# / --format json / --print-logs / --thinking --log-level を出力する。
test_opencode_run_v2_flags() {
  local tmp old_path rc args
  tmp="$(mktemp -d)"
  old_path="${PATH}"
  mkdir -p "${tmp}/bin"
  cat > "${tmp}/bin/opencode" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "--version" ]]; then
  printf '1.19.5\n'
  exit 0
fi
printf '%s\n' "$*" > "${OPENCODE_ARGS_FILE}"
exit "${FAKE_OPENCODE_EXIT:-0}"
EOF
  chmod +x "${tmp}/bin/opencode"
  PATH="${tmp}/bin:${PATH}"
  export PATH
  OPENCODE_ARGS_FILE="${tmp}/args.txt"
  export OPENCODE_ARGS_FILE
  unset OPENCODE_VERSION_CACHE
  FAKE_OPENCODE_EXIT=7
  export FAKE_OPENCODE_EXIT
  rc=0
  opencode_run "Issue" "Body" "${tmp}" "opencode/first" >/dev/null || rc=$?
  [[ "${rc}" -eq 7 ]]
  args="$(cat "${OPENCODE_ARGS_FILE}")"
  [[ "${args}" == *"--auto --format json --model opencode/first"* ]] || { echo "FAIL: v2 args missing --auto --format json --model: ${args}"; exit 1; }
  [[ "${args}" == *"--print-logs --thinking"* ]] || { echo "FAIL: v2 args missing --print-logs --thinking: ${args}"; exit 1; }
  [[ "${args}" == *"--log-level WARN"* ]] || { echo "FAIL: 1.x args missing --log-level WARN: ${args}"; exit 1; }
  [[ "${args}" == *"--title conahcnuj"* ]] || { echo "FAIL: v2 args missing --title conahcnuj: ${args}"; exit 1; }
  PATH="${old_path}"
  rm -rf "${tmp}"
  unset OPENCODE_ARGS_FILE FAKE_OPENCODE_EXIT OPENCODE_SESSION_ID OPENCODE_VERSION_CACHE
  echo "opencode_run (v2 flags) passed"
}

test_opencode_run_prompt_via_stdin() {
  local tmp old_path rc
  tmp="$(mktemp -d)"
  old_path="${PATH}"
  mkdir -p "${tmp}/bin"
  # Record both argv and stdin so the test can tell where the prompt went.
  cat > "${tmp}/bin/opencode" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > "${OPENCODE_ARGS_FILE}"
cat > "${OPENCODE_STDIN_FILE}"
EOF
  chmod +x "${tmp}/bin/opencode"
  PATH="${tmp}/bin:${PATH}"
  export PATH
  OPENCODE_ARGS_FILE="${tmp}/args.txt"
  OPENCODE_STDIN_FILE="${tmp}/stdin.txt"
  export OPENCODE_ARGS_FILE OPENCODE_STDIN_FILE
  # A prompt larger than the per-argument limit (MAX_ARG_STRLEN, 128 KiB on
  # Linux) used to fail exec with E2BIG ("Argument list too long"). It must ride
  # on stdin now, so the round succeeds and the whole prompt arrives intact.
  local big
  big="$(awk 'BEGIN{for(i=0;i<200000;i++)printf "x"}')"
  rc=0
  opencode_run "Issue" "Body ${big}" "${tmp}" "opencode/big" >/dev/null 2>&1 || rc=$?
  [[ "${rc}" -eq 0 ]] || { echo "FAIL: a large prompt did not survive the round (rc=${rc})"; exit 1; }
  local stdin_content args_content
  stdin_content="$(cat "${OPENCODE_STDIN_FILE}")"
  args_content="$(cat "${OPENCODE_ARGS_FILE}")"
  [[ "${stdin_content}" == "Issue: Issue"* ]] || { echo "FAIL: the prompt did not arrive on stdin"; exit 1; }
  [[ "${stdin_content}" == *"${big}"* ]] || { echo "FAIL: the large prompt was truncated on stdin"; exit 1; }
  [[ "${args_content}" != *"${big}"* ]] || { echo "FAIL: the prompt still rides in argv"; exit 1; }
  PATH="${old_path}"
  rm -rf "${tmp}"
  unset OPENCODE_ARGS_FILE OPENCODE_STDIN_FILE
  echo "opencode_run (prompt via stdin, large prompt) passed"
}

test_opencode_run_renders_log() {
  local tmp old_path log
  tmp="$(mktemp -d)"
  old_path="${PATH}"
  mkdir -p "${tmp}/bin"
  # A fake opencode that emits the event shapes a real run produces.
  cat > "${tmp}/bin/opencode" <<'EOF'
#!/usr/bin/env bash
cat <<'JSON'
{"type":"reasoning","part":{"type":"reasoning","text":"thinking about it"}}
{"type":"tool_use","part":{"type":"tool","tool":"bash","state":{"status":"completed","input":{"command":"make check"},"output":"ok\n","metadata":{"exit":0},"title":"make check"}}}
{"type":"tool_use","part":{"type":"tool","tool":"bash","state":{"status":"completed","input":{"command":"make broken"},"output":"nope\n","metadata":{"exit":2},"title":"make broken"}}}
{"type":"text","part":{"type":"text","text":"all done"}}
JSON
exit "${FAKE_OPENCODE_EXIT:-0}"
EOF
  chmod +x "${tmp}/bin/opencode"
  PATH="${tmp}/bin:${PATH}"
  export PATH
  # The rendered log goes to stderr; stdout stays empty.
  log="$(mktemp)"
  GITHUB_ACTIONS='' opencode_run "Issue" "Body" "${tmp}" "opencode/first" >"${tmp}/stdout" 2>"${log}"
  [[ ! -s "${tmp}/stdout" ]] || {
    cat "${tmp}/stdout" >&2
    echo "FAIL: the raw JSON stream must not reach stdout" >&2
    exit 1
  }
  local out
  out="$(cat "${log}")"
  [[ "${out}" == *"opencode/first@"* ]] || { echo "FAIL: no model header"; echo "${out}" >&2; exit 1; }
  [[ "${out}" == *"🤖 ⎨ thinking about it"* ]] || { echo "FAIL: reasoning not rendered"; echo "${out}" >&2; exit 1; }
  [[ "${out}" == *'$ make check'* ]] || { echo "FAIL: command not rendered"; echo "${out}" >&2; exit 1; }
  [[ "${out}" == *'exit 2'* ]] || { echo "FAIL: failure verdict missing"; echo "${out}" >&2; exit 1; }
  [[ "${out}" == *"  all done"* ]] || { echo "FAIL: final text not rendered"; echo "${out}" >&2; exit 1; }
  # The raw stream is still kept well enough to recover the session id.
  [[ "${OPENCODE_SESSION_ID:-}" =~ ^ses_ ]] || echo "note: no session id in the fake stream"
  rm -f "${log}"
  PATH="${old_path}"
  rm -rf "${tmp}"
  unset FAKE_OPENCODE_EXIT
  echo "opencode_run renders the log passed"
}

test_opencode_run_timeout() {
  local tmp old_path rc
  tmp="$(mktemp -d)"
  old_path="${PATH}"
  mkdir -p "${tmp}/bin"
  cat > "${tmp}/bin/opencode" <<'EOF'
#!/usr/bin/env bash
sleep 1
EOF
  chmod +x "${tmp}/bin/opencode"
  PATH="${tmp}/bin:${PATH}"
  export PATH
  rc=0
  CONAHCNUJ_RUN_TIMEOUT_SECONDS=0.1 opencode_run "Issue" "Body" "${tmp}" "opencode/hanging" >/dev/null 2>&1 || rc=$?
  [[ "${rc}" -eq 124 ]]
  PATH="${old_path}"
  rm -rf "${tmp}"
  echo "opencode_run timeout passed"
}

test_opencode_round_is_rate_limited() {
  local dir out err
  dir="$(mktemp -d)"
  out="${dir}/out.jsonl"
  err="${dir}/err.log"
  # The error event opencode finally emits after its retries give up.
  printf '%s\n' '{"type":"error","error":{"name":"APIError","data":{"message":"Rate limit exceeded. Please try again later."}}}' > "${out}"
  : > "${err}"
  opencode_round_is_rate_limited "${out}" "${err}" || { echo "FAIL: stdout error event not classified"; exit 1; }
  # opencode's own stderr carries the retry diagnostics (--print-logs) while
  # the JSON stream still prints nothing -- this is the tell the watchdog needs.
  : > "${out}"
  printf 'retrying in 2s (attempt #1) message="Rate limit exceeded. Please try again later."\n' > "${err}"
  opencode_round_is_rate_limited "${out}" "${err}" || { echo "FAIL: stderr retry not classified"; exit 1; }
  # A provider's 429 wording counts too.
  printf '%s\n' '{"type":"error","error":{"data":{"message":"Too Many Requests"}}}' > "${out}"
  : > "${err}"
  opencode_round_is_rate_limited "${out}" "${err}" || { echo "FAIL: 429 wording not classified"; exit 1; }
  # A model that writes the words in its answer is not a rate limit.
  printf '%s\n' '{"type":"text","part":{"type":"text","text":"I am rate limited, please wait"}}' > "${out}"
  printf 'booted provider x\n' > "${err}"
  opencode_round_is_rate_limited "${out}" "${err}" && { echo "FAIL: model text classified as rate limit"; exit 1; }
  # An unrelated error event is not a rate limit either.
  printf '%s\n' '{"type":"error","error":{"message":"model not found"}}' > "${out}"
  opencode_round_is_rate_limited "${out}" "${err}" && { echo "FAIL: unrelated error classified as rate limit"; exit 1; }
  : > "${out}"
  : > "${err}"
  opencode_round_is_rate_limited "${out}" "${err}" && { echo "FAIL: empty stream classified as rate limit"; exit 1; }
  rm -rf "${dir}"
  echo "opencode_round_is_rate_limited passed"
}

test_opencode_round_is_quota_exhausted() {
  local dir out err
  dir="$(mktemp -d)"
  out="${dir}/out.jsonl"
  err="${dir}/err.log"
  # The xAI spending-limit error from issue #276: account-level, so no other
  # model of the same provider can succeed.
  printf '%s\n' '{"type":"error","error":{"name":"AI_APICallError","data":{"message":"AI_APICallError: personal-team-blocked:spending-limit: You have run out of credits or need a Grok subscription."}}}' > "${out}"
  : > "${err}"
  opencode_round_is_quota_exhausted "${out}" "${err}" || { echo "FAIL: spending-limit not classified as quota exhaustion"; exit 1; }
  # The same signal on opencode's own stderr counts too.
  : > "${out}"
  printf '%s\n' 'timestamp=2026-10-11T14:33:52.325Z level=ERROR run=c82bc528 message="stream error" error.error="AI_APICallError: personal-team-blocked:spending-limit: You have run out of credits."' > "${err}"
  opencode_round_is_quota_exhausted "${out}" "${err}" || { echo "FAIL: stderr spending-limit not classified"; exit 1; }
  # An OpenAI-style billing error counts as well.
  printf '%s\n' '{"type":"error","error":{"data":{"message":"You exceeded your current quota, please check your plan and billing details."}}}' > "${out}"
  : > "${err}"
  opencode_round_is_quota_exhausted "${out}" "${err}" || { echo "FAIL: billing-details error not classified"; exit 1; }
  # A transient quota rate limit stays a rate limit, not billing exhaustion.
  printf '%s\n' '{"type":"error","error":{"message":"Rate limit exceeded. Please try again later."}}' > "${out}"
  : > "${err}"
  opencode_round_is_quota_exhausted "${out}" "${err}" && { echo "FAIL: transient rate limit classified as quota exhaustion"; exit 1; }
  # Quota exhaustion is its own bucket: neither environment nor rate limit.
  printf '%s\n' '{"type":"error","error":{"data":{"message":"personal-team-blocked:spending-limit: You have run out of credits."}}}' > "${out}"
  printf '%s\n' 'level=ERROR message="stream error" error.error="spending-limit: You have run out of credits."' > "${err}"
  opencode_round_is_environment "${out}" "${err}" && { echo "FAIL: spending-limit classified as environment"; exit 1; }
  opencode_round_is_rate_limited "${out}" "${err}" && { echo "FAIL: spending-limit classified as rate limit"; exit 1; }
  # A model that writes the words in its answer is not quota-exhausted.
  printf '%s\n' '{"type":"text","part":{"type":"text","text":"we ran out of credits, please top up billing"}}' > "${out}"
  printf 'booted provider x\n' > "${err}"
  opencode_round_is_quota_exhausted "${out}" "${err}" && { echo "FAIL: model text classified as quota exhaustion"; exit 1; }
  : > "${out}"
  : > "${err}"
  opencode_round_is_quota_exhausted "${out}" "${err}" && { echo "FAIL: empty stream classified as quota exhaustion"; exit 1; }
  rm -rf "${dir}"
  echo "opencode_round_is_quota_exhausted passed"
}

test_opencode_round_is_time_budget_exhausted() {
  local dir out err
  dir="$(mktemp -d)"
  out="${dir}/out.jsonl"
  err="${dir}/err.log"
  # The driver's own message when opencode is killed by the per-round timeout.
  printf '%s\n' 'opencode exceeded the remaining driver time budget; stopping this model.' > "${out}"
  : > "${err}"
  opencode_round_is_time_budget_exhausted "${out}" "${err}" || { echo "FAIL: stdout message not classified"; exit 1; }
  # The same message on opencode's own stderr counts too.
  : > "${out}"
  printf '%s\n' 'opencode exceeded the remaining driver time budget; stopping this model.' > "${err}"
  opencode_round_is_time_budget_exhausted "${out}" "${err}" || { echo "FAIL: stderr message not classified"; exit 1; }
  # A model that writes the words in its answer is not time-budget-exhausted.
  printf '%s\n' '{"type":"text","part":{"type":"text","text":"opencode exceeded the remaining driver time budget; stopping this model."}}' > "${out}"
  printf 'booted provider x\n' > "${err}"
  opencode_round_is_time_budget_exhausted "${out}" "${err}" && { echo "FAIL: model text classified as time budget exhausted"; exit 1; }
  : > "${out}"
  : > "${err}"
  opencode_round_is_time_budget_exhausted "${out}" "${err}" && { echo "FAIL: empty stream classified as time budget exhausted"; exit 1; }
  rm -rf "${dir}"
}

test_opencode_run_rate_limit() {
  export OPENCODE_TEST_MODE=1
  export MOCK_OPENCODE_RATE_LIMIT="opencode/limited opencode/also-limited"
  local tmp log rc
  tmp="$(mktemp -d)"
  log="$(mktemp)"
  rc=0
  opencode_run "Issue" "Body" "${tmp}" "opencode/limited" >/dev/null 2>"${log}" || rc=$?
  [[ "${rc}" -eq 1 ]]
  [[ "${OPENCODE_ROUND_RATE_LIMITED}" == "true" ]]
  [[ "${OPENCODE_ROUND_ENVIRONMENT}" == "false" ]]
  [[ -s "${tmp}/conahcnuj.mock" ]]
  [[ ! -e "${tmp}/.commit-msg" ]]
  grep -q "opencode: mock rate limit for opencode/limited" "${log}" || { echo "FAIL: no mock rate-limit trace"; cat "${log}" >&2; exit 1; }
  # The next model resets the flag and can finish the work.
  opencode_run "Issue" "Body" "${tmp}" "opencode/ok" >/dev/null 2>&1
  [[ "${OPENCODE_ROUND_RATE_LIMITED}" == "false" ]]
  [[ "${OPENCODE_ROUND_ENVIRONMENT}" == "false" ]]
  [[ -e "${tmp}/.commit-msg" ]]
  rm -f "${log}"
  rm -rf "${tmp}"
  unset OPENCODE_TEST_MODE MOCK_OPENCODE_RATE_LIMIT OPENCODE_SESSION_ID
  echo "opencode_run (rate limit) passed"
}

test_opencode_run_quota() {
  export OPENCODE_TEST_MODE=1
  export MOCK_OPENCODE_QUOTA="xai/broke"
  local tmp log rc
  tmp="$(mktemp -d)"
  log="$(mktemp)"
  rc=0
  opencode_run "Issue" "Body" "${tmp}" "xai/broke" >/dev/null 2>"${log}" || rc=$?
  [[ "${rc}" -eq 1 ]]
  [[ "${OPENCODE_ROUND_QUOTA_EXHAUSTED}" == "true" ]]
  [[ "${OPENCODE_ROUND_ENVIRONMENT}" == "false" ]]
  [[ "${OPENCODE_ROUND_RATE_LIMITED}" == "false" ]]
  [[ -s "${tmp}/conahcnuj.mock" ]]
  [[ ! -e "${tmp}/.commit-msg" ]]
  grep -q "opencode: mock quota/billing exhaustion for xai/broke" "${log}" || { echo "FAIL: no mock quota trace"; cat "${log}" >&2; exit 1; }
  # The next model resets the flag and can finish the work.
  opencode_run "Issue" "Body" "${tmp}" "xai/rich" >/dev/null 2>&1
  [[ "${OPENCODE_ROUND_QUOTA_EXHAUSTED}" == "false" ]]
  [[ -e "${tmp}/.commit-msg" ]]
  rm -f "${log}"
  rm -rf "${tmp}"
  unset OPENCODE_TEST_MODE MOCK_OPENCODE_QUOTA OPENCODE_SESSION_ID
  echo "opencode_run (quota exhaustion) passed"
}

test_opencode_get_models
test_opencode_version
test_opencode_run_args_v2
test_opencode_run_args_v1
test_opencode_run_args_title
test_opencode_build_prompt
test_opencode_build_prompt_fresh
test_opencode_build_prompt_collected
test_opencode_build_handoff_prompt
test_opencode_run
test_opencode_run_commits
test_opencode_run_message_only
test_opencode_run_noop_models
test_opencode_run_session_handoff
test_opencode_run_v2_flags
test_opencode_run_prompt_via_stdin
test_opencode_run_renders_log
test_opencode_run_timeout
test_opencode_round_is_rate_limited
test_opencode_round_is_quota_exhausted
test_opencode_round_is_time_budget_exhausted
test_opencode_run_rate_limit
test_opencode_run_quota

# The yargs CLI in opencode 1.x (e.g. 1.19.5) accepts only UPPERCASE
# --log-level values; 2.x accepts only lowercase. Sending the wrong case
# makes yargs print opencode's help instead of running (#1043). Verify the
# driver adapts to the detected backend rather than always sending "warn".
test_opencode_log_level_case() {
  local tmp old_path old_home saved_version saved_cache saved_upper args
  saved_version="${OPENCODE_VERSION:-}"
  saved_cache="${OPENCODE_VERSION_CACHE:-}"
  saved_upper="${OPENCODE_LOG_LEVEL_UPPER:-}"
  old_home="${HOME:-}"
  unset OPENCODE_VERSION OPENCODE_VERSION_CACHE OPENCODE_LOG_LEVEL_UPPER
  old_path="${PATH}"
  tmp="$(mktemp -d)"
  mkdir -p "${tmp}/bin"

  # opencode 1.19.5 -> uppercase log level.
  cat > "${tmp}/bin/opencode" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "--version" ]]; then
  printf '1.19.5\n'
  exit 0
fi
printf '%s\n' "$*" > "${OPENCODE_ARGS_FILE}"
exit 0
EOF
  chmod +x "${tmp}/bin/opencode"
  PATH="${tmp}/bin:${PATH}"
  export PATH
  OPENCODE_ARGS_FILE="${tmp}/args.txt"
  export OPENCODE_ARGS_FILE
  opencode_version >/dev/null || true
  [[ "${OPENCODE_VERSION_CACHE}" == "v2" ]] || { echo "FAIL: 1.x should be labelled v2"; exit 1; }
  [[ "${OPENCODE_LOG_LEVEL_UPPER:-}" == "true" ]] || { echo "FAIL: 1.x needs uppercase log level"; exit 1; }
  opencode_run "Issue" "Body" "${tmp}" "opencode/m" >/dev/null 2>&1 || true
  args="$(cat "${OPENCODE_ARGS_FILE}")"
  [[ "${args}" == *"--log-level WARN"* ]] || { echo "FAIL: 1.x args missing uppercase WARN: ${args}"; exit 1; }
  [[ "${args}" != *"--log-level warn"* ]] || { echo "FAIL: 1.x got lowercase warn: ${args}"; exit 1; }

  # A user override is uppercased too, so DEBUG/WARN/ERROR all work on 1.x.
  OPENCODE_LOG_LEVEL_UPPER=""
  OPENCODE_VERSION_CACHE=""
  export CONAHCNUJ_OPENCODE_LOG_LEVEL="debug"
  opencode_run "Issue" "Body" "${tmp}" "opencode/m" >/dev/null 2>&1 || true
  args="$(cat "${OPENCODE_ARGS_FILE}")"
  [[ "${args}" == *"--log-level DEBUG"* ]] || { echo "FAIL: 1.x override not uppercased: ${args}"; exit 1; }
  unset CONAHCNUJ_OPENCODE_LOG_LEVEL

  # opencode 2.4.1 -> lowercase log level (the current CLI).
  cat > "${tmp}/bin/opencode" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "--version" ]]; then
  printf '2.4.1\n'
  exit 0
fi
printf '%s\n' "$*" > "${OPENCODE_ARGS_FILE}"
exit 0
EOF
  chmod +x "${tmp}/bin/opencode"
  OPENCODE_LOG_LEVEL_UPPER=""
  OPENCODE_VERSION_CACHE=""
  opencode_version >/dev/null || true
  [[ "${OPENCODE_VERSION_CACHE}" == "v2" ]] || { echo "FAIL: 2.x should be labelled v2"; exit 1; }
  [[ "${OPENCODE_LOG_LEVEL_UPPER:-}" == "false" ]] || { echo "FAIL: 2.x needs lowercase log level"; exit 1; }
  opencode_run "Issue" "Body" "${tmp}" "opencode/m" >/dev/null 2>&1 || true
  args="$(cat "${OPENCODE_ARGS_FILE}")"
  [[ "${args}" == *"--log-level warn"* ]] || { echo "FAIL: 2.x args missing lowercase warn: ${args}"; exit 1; }
  [[ "${args}" != *"--log-level WARN"* ]] || { echo "FAIL: 2.x got uppercase WARN: ${args}"; exit 1; }

  # A 1.x install reachable only through opencode_command()'s fallback paths
  # (e.g. ~/.opencode/bin on Windows/WSL) must be probed too. Otherwise the
  # driver assumes 2.x and sends lowercase, and yargs shows help again.
  mkdir -p "${tmp}/home/.opencode/bin"
  cat > "${tmp}/home/.opencode/bin/opencode" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "--version" ]]; then
  printf '1.19.5\n'
  exit 0
fi
printf '%s\n' "$*" > "${OPENCODE_ARGS_FILE}"
exit 0
EOF
  chmod +x "${tmp}/home/.opencode/bin/opencode"
  HOME="${tmp}/home"
  export HOME
  PATH="/usr/bin:/bin"
  export PATH
  OPENCODE_LOG_LEVEL_UPPER=""
  OPENCODE_VERSION_CACHE=""
  opencode_version >/dev/null || true
  [[ "${OPENCODE_LOG_LEVEL_UPPER:-}" == "true" ]] || { echo "FAIL: 1.x fallback install needs uppercase log level"; exit 1; }
  opencode_run "Issue" "Body" "${tmp}" "opencode/m" >/dev/null 2>&1 || true
  args="$(cat "${OPENCODE_ARGS_FILE}")"
  [[ "${args}" == *"--log-level WARN"* ]] || { echo "FAIL: 1.x fallback args missing uppercase WARN: ${args}"; exit 1; }

  PATH="${old_path}"
  HOME="${old_home}"
  export PATH HOME
  rm -rf "${tmp}"
  unset OPENCODE_ARGS_FILE OPENCODE_VERSION OPENCODE_VERSION_CACHE OPENCODE_LOG_LEVEL_UPPER
  if [[ -n "${saved_version}" ]]; then export OPENCODE_VERSION="${saved_version}"; fi
  if [[ -n "${saved_cache}" ]]; then export OPENCODE_VERSION_CACHE="${saved_cache}"; fi
  if [[ -n "${saved_upper}" ]]; then export OPENCODE_LOG_LEVEL_UPPER="${saved_upper}"; fi
  echo "opencode log-level case (1.x uppercase / 2.x lowercase) passed"
}

test_opencode_log_level_case

echo "All opencode tests passed"
