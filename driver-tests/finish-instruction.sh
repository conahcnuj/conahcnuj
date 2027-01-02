#!/usr/bin/env bash
# conahcnuj finishing instruction test (offline).
#
# Issue #1136: a model that finished its task sometimes loses sight of how to
# end a non-interactive `opencode run --auto` session and spins on no-op
# commands (`true`, ...) until the account's free usage limit runs out.
# The fix is an instruction: tell the agent that a short final message without
# tool calls ends the round and hands it back to the driver, and make the
# global "finish quietly" rule agree with that. No loop detection / watchdog
# in the driver.
#
# No secrets, no network.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/.." && pwd)"
# shellcheck source=lib/opencode.sh
source "${REPO}/lib/opencode.sh"

FINISH_SENTENCE="end your turn with a short final message and no tool calls"

contract="$(opencode_agent_contract)"
[[ "${contract}" == *"${FINISH_SENTENCE}"* ]] || { echo "FAIL: the contract does not say how to end a round"; exit 1; }
# Still one short paragraph: no prohibition list or "counts as no work" lecture
# that a model could mistake for the task itself.
[[ "${contract}" != *$'\n'* ]] || { echo "FAIL: the contract grew beyond one paragraph"; exit 1; }
[[ "${contract}" != *"counts as no work"* ]] || { echo "FAIL: the contract lectures the agent about no-work answers"; exit 1; }
[[ "${contract}" == *"to the owner's approval"* ]] || { echo "FAIL: the contract lost the point of the run"; exit 1; }
[[ "${contract}" == *"The driver names the branch, creates the pull request and the review request"* ]] || { echo "FAIL: the contract lost the division of labour"; exit 1; }

# Every round carries the instruction: implementation (fresh/follow-up),
# handoff and collected-context rounds all go through the same contract.
for prompt in \
  "$(opencode_build_prompt "Title" "Body")" \
  "$(opencode_build_prompt "Title" "Body" "extra ctx")" \
  "$(opencode_build_prompt "Title" "Body" "" "AGENTS.md: fixture")" \
  "$(opencode_build_handoff_prompt "prev/model")"; do
  [[ "${prompt}" == *"${FINISH_SENTENCE}"* ]] || { echo "FAIL: a round prompt lacks the finishing instruction"; exit 1; }
done

# The global rules must not contradict the contract by telling the agent to
# emit literally nothing or to keep running commands to end quietly.
for doc in "${REPO}/AGENTS.md" "${REPO}/opencode/AGENTS.md"; do
  grep -q "正常終了時には何も出力しない" "${doc}" && { echo "FAIL: ${doc} still says to output nothing on success"; exit 1; }
  grep -q "ツール呼び出しを伴わない.*最終応答" "${doc}" || { echo "FAIL: ${doc} does not explain how an --auto session ends"; exit 1; }
done
# The repo's rule about keeping the contract short must allow the finishing
# sentence so a later cleanup does not remove the #1136 instruction as "extra".
grep -q 'opencode_agent_contract.*ツール呼び出しを伴わない短い最終応答' "${REPO}/AGENTS.md" || {
  echo "FAIL: AGENTS.md does not allow the finishing instruction in the contract"
  exit 1
}

# The fix is the instruction, not a detector/watchdog in the driver.
for file in "${REPO}/bin/conahcnuj.sh" "${REPO}/lib/opencode.sh"; do
  if grep -Eq 'OPENCODE_ROUND_STUCK_LOOP|OPENCODE_ROUND_COMMITTED_STOP|CONAHCNUJ_LOOP_REPEAT_LIMIT|CONAHCNUJ_COMMIT_GRACE_SECONDS|opencode_round_is_stuck_loop' "${file}"; then
    echo "FAIL: ${file} still contains loop detection"
    exit 1
  fi
done

echo "conahcnuj finishing instruction passed"
