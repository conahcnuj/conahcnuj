#!/usr/bin/env bash
# These tests intentionally exercise the piped (no-argument) form of the
# dual-mode gh_api_unb64 helper as well as the "$1" form.
# shellcheck disable=SC2119
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="${HERE}/../lib/gh-api.sh"

# shellcheck source=lib/gh-api.sh
. "${LIB}"

export GH_API_TEST_MODE=1

MOCK_ISSUE='{"number": 10, "title": "issue駆動自律開発", "body": "# 背景\n\nGitHub Appsによってエージェント自身にコミット・PR作成・レビュー対応をさせられるようになった。\nイシューから始めてPRのレビューコメントを通して作業を進められるようにしたい。", "labels": [{"name": "enhancement"}, {"name": "automation"}], "state": "open", "html_url": "https://github.com/conahcnuj/conahcnuj/issues/10"}'

MOCK_PR_AS_ISSUE='{"number": 15, "title": "Fix something", "body": "Closes #10", "pull_request": {}}'

MOCK_REPO='{"data":{"repository":{"defaultBranchRef":{"name":"main","target":{"oid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}}}}'

MOCK_PR_STATE='{"data":{"repository":{"pullRequest":{"number":15,"state":"OPEN","title":"Fix something","body":"Closes #10","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","reviewDecision":"CHANGES_REQUESTED","headRefName":"feature/fix-10","baseRefName":"main","headRefOid":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","closingIssuesReferences":{"nodes":[{"number":10}]}}}}}'

MOCK_CONDITIONS_OK='{"data":{"repository":{"pullRequest":{"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"SUCCESS"}}}]}}}}}}'

MOCK_CONDITIONS_FAIL='{"data":{"repository":{"pullRequest":{"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"FAILURE"}}}]}}}}}}'

MOCK_CONDITIONS_NOCHECKS='{"data":{"repository":{"pullRequest":{"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","commits":{"nodes":[]}}}}}}'

# Payloads that enumerate the check contexts, so the driver's own
# workflow run can be told apart from real CI. Each CheckRun names the
# workflow it belongs to through checkSuite.workflowRun.workflow.
MOCK_CONDITIONS_CONTEXTS='{"data":{"repository":{"pullRequest":{"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"PENDING","contexts":{"nodes":[{"__typename":"CheckRun","name":"Attempt to resolve issue","status":"IN_PROGRESS","conclusion":null,"checkSuite":{"workflowRun":{"workflow":{"name":"Issue auto-drive"}}}},{"__typename":"CheckRun","name":"Lint shell scripts (ubuntu-latest)","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},{"__typename":"CheckRun","name":"enable / enable","status":"COMPLETED","conclusion":"SKIPPED","checkSuite":{"workflowRun":{"workflow":{"name":"Owner-approved auto-merge"}}}}],"pageInfo":{"hasNextPage":false}}}}}]}}}}}'

# A reusable workflow run (the driver called from another repository, or via
# workflow_call): the check run name is prefixed with the caller's job name and
# the workflow attribution is the caller's workflow, so the workflow-name filter
# alone cannot see that this is the driver's own run. The called job name
# ("Attempt to resolve issue") is stable, so it must still be excluded.
MOCK_CONDITIONS_CROSS_REPO='{"data":{"repository":{"pullRequest":{"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"PENDING","contexts":{"nodes":[{"__typename":"CheckRun","name":"drive / Attempt to resolve issue","status":"IN_PROGRESS","conclusion":null,"checkSuite":{"workflowRun":{"workflow":{"name":"Caller auto-drive"}}}},{"__typename":"CheckRun","name":"Lint shell scripts (ubuntu-latest)","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}}],"pageInfo":{"hasNextPage":false}}}}}]}}}}}'

# The driver's own run failed (a maintainer cancelled it, or it timed
# out): no code change can ever fix that, so it must not count as a
# constraint the driver tries to "fix" in a loop.
MOCK_CONDITIONS_OWN_FAILED='{"data":{"repository":{"pullRequest":{"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"FAILURE","contexts":{"nodes":[{"__typename":"CheckRun","name":"Attempt to resolve issue","status":"COMPLETED","conclusion":"CANCELLED","checkSuite":{"workflowRun":{"workflow":{"name":"Issue auto-drive"}}}},{"__typename":"CheckRun","name":"Lint shell scripts (ubuntu-latest)","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}}],"pageInfo":{"hasNextPage":false}}}}}]}}}}}'

# Real CI is still running: the driver must keep waiting for it.
MOCK_CONDITIONS_CI_PENDING='{"data":{"repository":{"pullRequest":{"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"PENDING","contexts":{"nodes":[{"__typename":"CheckRun","name":"Attempt to resolve issue","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"Issue auto-drive"}}}},{"__typename":"CheckRun","name":"Lint shell scripts (ubuntu-latest)","status":"IN_PROGRESS","conclusion":null,"checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}}],"pageInfo":{"hasNextPage":false}}}}}]}}}}}'

# The auto-merge job waits for the driver's own check run before it merges, so
# waiting for it here deadlocks the two: the driver's check cannot finish until
# the driver exits, and the merge job cannot finish until it does. Its check is
# left out of the aggregate, whether it is still pending or already failed.
MOCK_CONDITIONS_AUTOMERGE_PENDING='{"data":{"repository":{"pullRequest":{"mergeable":"MERGEABLE","mergeStateStatus":"BLOCKED","state":"OPEN","commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"PENDING","contexts":{"nodes":[{"__typename":"CheckRun","name":"Attempt to resolve issue","status":"IN_PROGRESS","conclusion":null,"checkSuite":{"workflowRun":{"workflow":{"name":"Issue auto-drive"}}}},{"__typename":"CheckRun","name":"enable / enable","status":"IN_PROGRESS","conclusion":null,"checkSuite":{"workflowRun":{"workflow":{"name":"Owner-approved auto-merge"}}}},{"__typename":"CheckRun","name":"Mock tests (no secrets / no network) (ubuntu-latest)","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}}],"pageInfo":{"hasNextPage":false}}}}}]}}}}}'

# Real CI failed: the driver must fix it.
MOCK_CONDITIONS_CI_FAILED='{"data":{"repository":{"pullRequest":{"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"FAILURE","contexts":{"nodes":[{"__typename":"CheckRun","name":"Attempt to resolve issue","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"Issue auto-drive"}}}},{"__typename":"CheckRun","name":"Lint shell scripts (ubuntu-latest)","status":"COMPLETED","conclusion":"FAILURE","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}}],"pageInfo":{"hasNextPage":false}}}}}]}}}}}'

# A legacy StatusContext (not a CheckRun) that is still expected.
MOCK_CONDITIONS_STATUS_PENDING='{"data":{"repository":{"pullRequest":{"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"PENDING","contexts":{"nodes":[{"__typename":"StatusContext","context":"continuous-integration/jenkins","state":"PENDING"}],"pageInfo":{"hasNextPage":false}}}}}]}}}}}'

# A CheckRun with no checkSuite (created outside a workflow run) cannot
# be attributed to a workflow, so it is never skipped.
MOCK_CONDITIONS_NO_SUITE='{"data":{"repository":{"pullRequest":{"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"FAILURE","contexts":{"nodes":[{"__typename":"CheckRun","name":"external linter","status":"COMPLETED","conclusion":"FAILURE","checkSuite":null}],"pageInfo":{"hasNextPage":false}}}}}]}}}}}'

# More contexts than one page holds: a filtered aggregate would be
# computed from an incomplete list, so the rollup's own state wins.
MOCK_CONDITIONS_PAGINATED='{"data":{"repository":{"pullRequest":{"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"FAILURE","contexts":{"nodes":[{"__typename":"CheckRun","name":"Attempt to resolve issue","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"Issue auto-drive"}}}}],"pageInfo":{"hasNextPage":true}}}}}]}}}}}'

# The statusCheckRollup the API really returned for PR #113's head commit
# during the driver run reported in issue #115, replayed verbatim: the
# driver's own run sits there as CANCELLED (that run was still polling when
# the log was captured), every other workflow is green, and the rollup's own
# aggregate state is FAILURE. Kept as one payload so the exclusion is checked
# against real data, not only hand-written mocks.
MOCK_CONDITIONS_REAL='{"data":{"repository":{"pullRequest":{"mergeable":"MERGEABLE","mergeStateStatus":"BLOCKED","commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"FAILURE","contexts":{"nodes":[{"__typename":"CheckRun","name":"Attempt to resolve issue","status":"COMPLETED","conclusion":"CANCELLED","checkSuite":{"workflowRun":{"workflow":{"name":"Issue auto-drive"}}}},{"__typename":"CheckRun","name":"enable / enable","status":"COMPLETED","conclusion":"SKIPPED","checkSuite":{"workflowRun":{"workflow":{"name":"Owner-approved auto-merge"}}}},{"__typename":"CheckRun","name":"Lint shell scripts (ubuntu-latest)","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},{"__typename":"CheckRun","name":"Analyze (actions)","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CodeQL"}}}},{"__typename":"CheckRun","name":"Lint shell scripts (windows-latest)","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},{"__typename":"CheckRun","name":"Analyze (javascript-typescript)","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CodeQL"}}}},{"__typename":"CheckRun","name":"Check install.ps1 syntax","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},{"__typename":"CheckRun","name":"install.ps1 deployment test","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},{"__typename":"CheckRun","name":"Mock tests (no secrets / no network) (ubuntu-latest)","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},{"__typename":"CheckRun","name":"Mock tests (no secrets / no network) (windows-latest)","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},{"__typename":"CheckRun","name":"Typecheck opencode plugin","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},{"__typename":"CheckRun","name":"Plugin runtime smoke test (ubuntu-latest)","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},{"__typename":"CheckRun","name":"Plugin runtime smoke test (windows-latest)","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},{"__typename":"CheckRun","name":"E2E opencode run (opencode free model)","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},{"__typename":"CheckRun","name":"CodeQL","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":null}}],"pageInfo":{"hasNextPage":false}}}}}]}}}}}}'

# The statusCheckRollup the API really returned for PR #117's head commit while
# this run was fixing it (issue #115): the auto-merge job had timed out waiting
# for the driver's own check run, so its check sits there as FAILURE, the
# driver's run is still IN_PROGRESS, and all of CI is green. Neither the failed
# auto-merge check nor the driver's own run may become a constraint, or the
# driver waits for the merge that only it can unblock.
MOCK_CONDITIONS_DEADLOCK='{"data":{"repository":{"pullRequest":{"mergeable":"MERGEABLE","mergeStateStatus":"BLOCKED","state":"OPEN","commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"FAILURE","contexts":{"nodes":[{"__typename":"CheckRun","name":"enable / enable","status":"COMPLETED","conclusion":"FAILURE","checkSuite":{"workflowRun":{"workflow":{"name":"Owner-approved auto-merge"}}}},{"__typename":"CheckRun","name":"CodeQL","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":null},{"__typename":"CheckRun","name":"Lint shell scripts (windows-latest)","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},{"__typename":"CheckRun","name":"Check install.ps1 syntax","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},{"__typename":"CheckRun","name":"Mock tests (no secrets / no network) (ubuntu-latest)","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},{"__typename":"CheckRun","name":"Plugin runtime smoke test (windows-latest)","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},{"__typename":"CheckRun","name":"E2E opencode run (opencode free model)","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},{"__typename":"CheckRun","name":"Typecheck opencode plugin","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},{"__typename":"CheckRun","name":"Plugin runtime smoke test (ubuntu-latest)","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},{"__typename":"CheckRun","name":"Mock tests (no secrets / no network) (windows-latest)","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},{"__typename":"CheckRun","name":"Lint shell scripts (ubuntu-latest)","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},{"__typename":"CheckRun","name":"install.ps1 deployment test","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},{"__typename":"CheckRun","name":"Attempt to resolve issue","status":"IN_PROGRESS","conclusion":null,"checkSuite":{"workflowRun":{"workflow":{"name":"Issue auto-drive"}}}},{"__typename":"CheckRun","name":"Analyze (actions)","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CodeQL"}}}},{"__typename":"CheckRun","name":"Analyze (javascript-typescript)","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"workflowRun":{"workflow":{"name":"CodeQL"}}}}],"pageInfo":{"hasNextPage":false}}}}}]}}}}}'

MOCK_REVIEWS='{"data":{"repository":{"pullRequest":{"reviewDecision":"CHANGES_REQUESTED","reviews":{"nodes":[{"state":"CHANGES_REQUESTED","body":"Please fix the typo","author":{"login":"reviewer"}}]},"comments":{"nodes":[{"body":"Nice work so far!","author":{"login":"reviewer"}}]},"reviewThreads":{"nodes":[{"isResolved":false,"comments":{"nodes":[{"body":"Inline note on line 10"}]}},{"isResolved":true,"comments":{"nodes":[{"body":"Resolved thread"}]}}]}}}}}'
MOCK_REVIEWS_NULL='{"data":{"repository":{"pullRequest":{"reviewDecision":null,"reviews":{"nodes":[]},"comments":{"nodes":[]},"reviewThreads":{"nodes":[{"isResolved":false,"comments":{"nodes":[{"databaseId":101,"body":"Inline note on line 10","author":{"login":"reviewer"}}]}}]}}}}}'

MOCK_PR_BY_HEAD_EMPTY='{"data":{"repository":{"pullRequests":{"nodes":[]}}}}'

MOCK_PR_BY_HEAD_FOUND='{"data":{"repository":{"pullRequests":{"nodes":[{"number":42}]}}}}'

MOCK_REPO_ID='{"data":{"repository":{"id":"R_kgDOXmplR3p"}}}'

MOCK_CREATE_PR='{"data":{"createPullRequest":{"pullRequest":{"number":123}}}}'

MOCK_COMMENT='{"id":777}'

test_fetch_issue() {
  local out title body labels is_pr
  out="$(printf '%s\n' "${MOCK_ISSUE}" | gh_api_fetch_issue "conahcnuj" "conahcnuj" 10)"
  title="$(printf '%s' "${out}" | cut -d'|' -f1 | gh_api_unb64)"
  body="$(printf '%s' "${out}" | cut -d'|' -f2 | gh_api_unb64)"
  labels="$(printf '%s' "${out}" | cut -d'|' -f3 | gh_api_unb64)"
  is_pr="$(printf '%s' "${out}" | cut -d'|' -f4)"
  [[ "${title}" == "issue駆動自律開発" ]]
  [[ "${body}" == *"GitHub Appsによって"* ]]
  [[ "${labels}" == *"enhancement"* ]]
  [[ "${labels}" == *"automation"* ]]
  [[ "${is_pr}" == "false" ]]
}

test_fetch_issue_is_pr() {
  local out is_pr
  out="$(printf '%s\n' "${MOCK_PR_AS_ISSUE}" | gh_api_fetch_issue "conahcnuj" "conahcnuj" 15)"
  is_pr="$(printf '%s' "${out}" | cut -d'|' -f4)"
  [[ "${is_pr}" == "true" ]]
}

# Issue #1101: a quote inside title/body arrives as \" in JSON and must not cut
# the value short (title became "`\" and an <img width="640"> body stopped at
# `<img width=\`). Strings come back decoded; escaped \\n stays literal \n.
test_fetch_issue_embedded_quotes() {
  local out title body
  # shellcheck disable=SC2016 # literal JSON / backtick fixtures, not expansions
  out="$(printf '%s\n' '{"number":1101,"title":"`\"`の扱いを修正","body":"<img width=\"640\" alt=\"a\">\n後続テキスト"}' | gh_api_fetch_issue "conahcnuj" "conahcnuj" 1101)"
  title="$(printf '%s' "${out}" | cut -d'|' -f1 | gh_api_unb64)"
  body="$(printf '%s' "${out}" | cut -d'|' -f2 | gh_api_unb64)"
  # shellcheck disable=SC2016
  [[ "${title}" == '`"`の扱いを修正' ]] || { echo "FAIL: quoted title was '${title}'" >&2; exit 1; }
  [[ "${body}" == "$(printf '<img width="640" alt="a">\n後続テキスト')" ]] || { echo "FAIL: quoted body was '${body}'" >&2; exit 1; }
  [[ "$(gh_api_json_str '{"b":"a\\nb"}' b)" == 'a\nb' ]] || { echo 'FAIL: literal backslash-n became a newline' >&2; exit 1; }
  [[ -z "$(gh_api_json_str '{"b":""}' b)" ]] || { echo "FAIL: empty string was not empty" >&2; exit 1; }
}

test_get_repo() {
  local out branch oid
  out="$(printf '%s\n' "${MOCK_REPO}" | gh_api_get_repo "conahcnuj" "conahcnuj")"
  branch="$(printf '%s' "${out}" | cut -d'|' -f1)"
  oid="$(printf '%s' "${out}" | cut -d'|' -f2)"
  [[ "${branch}" == "main" ]]
  [[ "${oid}" == "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ]]
}

test_fetch_pr_state() {
  local out state title head base closes mergeable decision
  out="$(printf '%s\n' "${MOCK_PR_STATE}" | gh_api_fetch_pr_state "conahcnuj" "conahcnuj" 15)"
  state="$(printf '%s' "${out}" | cut -d'|' -f2)"
  title="$(printf '%s' "${out}" | cut -d'|' -f3 | gh_api_unb64)"
  mergeable="$(printf '%s' "${out}" | cut -d'|' -f6)"
  decision="$(printf '%s' "${out}" | cut -d'|' -f8)"
  head="$(printf '%s' "${out}" | cut -d'|' -f9)"
  base="$(printf '%s' "${out}" | cut -d'|' -f10)"
  closes="$(printf '%s' "${out}" | cut -d'|' -f12)"
  [[ "${state}" == "OPEN" ]]
  [[ "${title}" == "Fix something" ]]
  [[ "${mergeable}" == "MERGEABLE" ]]
  [[ "${decision}" == "CHANGES_REQUESTED" ]]
  [[ "${head}" == "feature/fix-10" ]]
  [[ "${base}" == "main" ]]
  [[ "${closes}" == "10" ]]
}

test_fetch_pr_conditions() {
  local out state mergeable pr_state
  out="$(printf '%s\n' "${MOCK_CONDITIONS_OK}" | gh_api_fetch_pr_conditions "conahcnuj" "conahcnuj" 15)"
  state="$(printf '%s' "${out}" | cut -d'|' -f1)"
  mergeable="$(printf '%s' "${out}" | cut -d'|' -f2)"
  [[ "${state}" == "SUCCESS" ]]
  [[ "${mergeable}" == "MERGEABLE" ]]

  out="$(printf '%s\n' "${MOCK_CONDITIONS_FAIL}" | gh_api_fetch_pr_conditions "conahcnuj" "conahcnuj" 15)"
  state="$(printf '%s' "${out}" | cut -d'|' -f1)"
  [[ "${state}" == "FAILURE" ]]

  # No status checks at all => SUCCESS (nothing to wait on).
  out="$(printf '%s\n' "${MOCK_CONDITIONS_NOCHECKS}" | gh_api_fetch_pr_conditions "conahcnuj" "conahcnuj" 15)"
  state="$(printf '%s' "${out}" | cut -d'|' -f1)"
  [[ "${state}" == "SUCCESS" ]]

  # The driver's own workflow run is excluded from the aggregate:
  # a pending or failed "Issue auto-drive" check must not become a
  # constraint the driver would loop over (issue #115).
  out="$(printf '%s\n' "${MOCK_CONDITIONS_CONTEXTS}" | gh_api_fetch_pr_conditions "conahcnuj" "conahcnuj" 15)"
  state="$(printf '%s' "${out}" | cut -d'|' -f1)"
  [[ "${state}" == "SUCCESS" ]]

  out="$(printf '%s\n' "${MOCK_CONDITIONS_OWN_FAILED}" | gh_api_fetch_pr_conditions "conahcnuj" "conahcnuj" 15)"
  state="$(printf '%s' "${out}" | cut -d'|' -f1)"
  [[ "${state}" == "SUCCESS" ]]

  # A reusable workflow reports the check under the caller's workflow name and
  # prefixes the job name with the caller's job. The driver's own run must not
  # become a constraint in that case either (issue #492).
  out="$(printf '%s\n' "${MOCK_CONDITIONS_CROSS_REPO}" | gh_api_fetch_pr_conditions "conahcnuj" "conahcnuj" 15)"
  state="$(printf '%s' "${out}" | cut -d'|' -f1)"
  [[ "${state}" == "SUCCESS" ]]

  # Turning the exclusion off also turns off the job-name exclusion.
  out="$(
    CONAHCNUJ_OWN_WORKFLOWS=""
    export CONAHCNUJ_OWN_WORKFLOWS
    printf '%s\n' "${MOCK_CONDITIONS_CROSS_REPO}" | gh_api_fetch_pr_conditions "conahcnuj" "conahcnuj" 15
  )"
  state="$(printf '%s' "${out}" | cut -d'|' -f1)"
  [[ "${state}" == "PENDING" ]]

  # The auto-merge job's own check is excluded the same way: it waits for the
  # driver's check run, so the driver waiting for it would deadlock the pair.
  out="$(printf '%s\n' "${MOCK_CONDITIONS_AUTOMERGE_PENDING}" | gh_api_fetch_pr_conditions "conahcnuj" "conahcnuj" 117)"
  state="$(printf '%s' "${out}" | cut -d'|' -f1)"
  [[ "${state}" == "SUCCESS" ]]
  pr_state="$(printf '%s' "${out}" | cut -d'|' -f4)"
  [[ "${pr_state}" == "OPEN" ]]

  # Real CI still running or failing is still a real constraint.
  out="$(printf '%s\n' "${MOCK_CONDITIONS_CI_PENDING}" | gh_api_fetch_pr_conditions "conahcnuj" "conahcnuj" 15)"
  state="$(printf '%s' "${out}" | cut -d'|' -f1)"
  [[ "${state}" == "PENDING" ]]

  out="$(printf '%s\n' "${MOCK_CONDITIONS_CI_FAILED}" | gh_api_fetch_pr_conditions "conahcnuj" "conahcnuj" 15)"
  state="$(printf '%s' "${out}" | cut -d'|' -f1)"
  [[ "${state}" == "FAILURE" ]]

  # Legacy status contexts and unattributed check runs still count.
  out="$(printf '%s\n' "${MOCK_CONDITIONS_STATUS_PENDING}" | gh_api_fetch_pr_conditions "conahcnuj" "conahcnuj" 15)"
  state="$(printf '%s' "${out}" | cut -d'|' -f1)"
  [[ "${state}" == "PENDING" ]]

  out="$(printf '%s\n' "${MOCK_CONDITIONS_NO_SUITE}" | gh_api_fetch_pr_conditions "conahcnuj" "conahcnuj" 15)"
  state="$(printf '%s' "${out}" | cut -d'|' -f1)"
  [[ "${state}" == "FAILURE" ]]

  # A paginated context list cannot be filtered reliably, so the
  # rollup's own aggregate state is trusted instead.
  out="$(printf '%s\n' "${MOCK_CONDITIONS_PAGINATED}" | gh_api_fetch_pr_conditions "conahcnuj" "conahcnuj" 15)"
  state="$(printf '%s' "${out}" | cut -d'|' -f1)"
  [[ "${state}" == "FAILURE" ]]

  # The exclusion is configurable; disabling it restores the
  # unfiltered behaviour.
  out="$(
    CONAHCNUJ_OWN_WORKFLOWS=""
    export CONAHCNUJ_OWN_WORKFLOWS
    printf '%s\n' "${MOCK_CONDITIONS_CONTEXTS}" | gh_api_fetch_pr_conditions "conahcnuj" "conahcnuj" 15
  )"
  state="$(printf '%s' "${out}" | cut -d'|' -f1)"
  [[ "${state}" == "PENDING" ]]

  # Replaying the payload the API really returned for PR #113 in the run
  # from issue #115: the cancelled own run must not keep the driver
  # polling, so the aggregate FAILURE has to come out as SUCCESS.
  out="$(printf '%s\n' "${MOCK_CONDITIONS_REAL}" | gh_api_fetch_pr_conditions "conahcnuj" "conahcnuj" 113)"
  state="$(printf '%s' "${out}" | cut -d'|' -f1)"
  [[ "${state}" == "SUCCESS" ]]

  # The very same payload without the exclusion is the FAILURE that run
  # kept looping on.
  out="$(
    CONAHCNUJ_OWN_WORKFLOWS=""
    export CONAHCNUJ_OWN_WORKFLOWS
    printf '%s\n' "${MOCK_CONDITIONS_REAL}" | gh_api_fetch_pr_conditions "conahcnuj" "conahcnuj" 113
  )"
  state="$(printf '%s' "${out}" | cut -d'|' -f1)"
  [[ "${state}" == "FAILURE" ]]

  # An empty value coming from the environment (a workflow env block, for
  # instance) has to disable the exclusion too, not fall back to the
  # default: re-sourced here so the default assignment sees it.
  out="$(
    CONAHCNUJ_OWN_WORKFLOWS=""
    export CONAHCNUJ_OWN_WORKFLOWS
    # shellcheck source=lib/gh-api.sh
    . "${LIB}"
    printf '%s\n' "${MOCK_CONDITIONS_REAL}" | gh_api_fetch_pr_conditions "conahcnuj" "conahcnuj" 113
  )"
  state="$(printf '%s' "${out}" | cut -d'|' -f1)"
  [[ "${state}" == "FAILURE" ]]

  # The same payload PR #117 handed the driver in the run that reported issue
  # #115: with the auto-merge check excluded the aggregate is SUCCESS, without
  # it the driver sees the FAILURE it could never have fixed by changing code.
  out="$(printf '%s\n' "${MOCK_CONDITIONS_DEADLOCK}" | gh_api_fetch_pr_conditions "conahcnuj" "conahcnuj" 117)"
  state="$(printf '%s' "${out}" | cut -d'|' -f1)"
  [[ "${state}" == "SUCCESS" ]]

  out="$(
    CONAHCNUJ_OWN_WORKFLOWS=""
    export CONAHCNUJ_OWN_WORKFLOWS
    printf '%s\n' "${MOCK_CONDITIONS_DEADLOCK}" | gh_api_fetch_pr_conditions "conahcnuj" "conahcnuj" 117
  )"
  state="$(printf '%s' "${out}" | cut -d'|' -f1)"
  [[ "${state}" == "FAILURE" ]]

}

test_fetch_reviews() {
  local out decision payload
  out="$(printf '%s\n' "${MOCK_REVIEWS}" | gh_api_fetch_reviews "conahcnuj" "conahcnuj" 15)"
  decision="$(printf '%s' "${out}" | cut -d'|' -f1)"
  payload="$(printf '%s' "${out}" | cut -d'|' -f2 | gh_api_unb64)"
  [[ "${decision}" == "CHANGES_REQUESTED" ]]
  # Payload survives the base64 round trip unchanged.
  [[ "${payload}" == "${MOCK_REVIEWS}" ]]
}

test_review_summary() {
  local summary
  summary="$(printf '%s\n' "${MOCK_REVIEWS}" | gh_api_review_summary)"
  [[ "${summary}" == *"reviewDecision: CHANGES_REQUESTED"* ]]
  [[ "${summary}" == *"REVIEW THREADS (unresolved):"* ]]
  [[ "${summary}" == *"Inline note on line 10"* ]]
  # Resolved threads and stale review/comment bodies are excluded.
  [[ "${summary}" != *"Resolved thread"* ]]
  [[ "${summary}" != *"Please fix the typo"* ]]
  [[ "${summary}" != *"Nice work so far!"* ]]
}

test_review_summary_null() {
  local summary
  summary="$(printf '%s\n' "${MOCK_REVIEWS_NULL}" | gh_api_review_summary)"
  # A null review decision no longer suppresses unresolved conversations:
  # existing reviews' open threads are still surfaced (issue #989).
  [[ "${summary}" == *"reviewDecision: NONE"* ]]
  [[ "${summary}" == *"REVIEW THREADS (unresolved):"* ]]
  [[ "${summary}" == *"Inline note on line 10"* ]]
}

test_find_pr_by_head() {
  local out
  out="$(printf '%s\n' "${MOCK_PR_BY_HEAD_EMPTY}" | gh_api_find_pr_by_head "conahcnuj" "conahcnuj" "conahcnuj/10-x")"
  [[ -z "${out}" ]]
  out="$(printf '%s\n' "${MOCK_PR_BY_HEAD_FOUND}" | gh_api_find_pr_by_head "conahcnuj" "conahcnuj" "feature/fix-10")"
  [[ "${out}" == "42" ]]
}

test_create_pr() {
  local out
  out="$(printf '%s\n' "${MOCK_REPO_ID}" "${MOCK_CREATE_PR}" | gh_api_create_pr "conahcnuj" "conahcnuj" "New PR" "Body" "branch" "main")"
  [[ "${out}" == "123" ]]
}

test_update_pr() {
  local out
  out="$(printf '%s\n' '{}' | gh_api_update_pr "conahcnuj" "conahcnuj" 15 "Closes #10

# 背景

書き換え済みの本文です。")"
  # gh_api_update_pr discards the response (must not leak into stdout).
  [[ -z "${out}" ]]
}

test_request_review() {
  local out
  out="$(printf '%s\n' '{}' | gh_api_request_review "conahcnuj" "conahcnuj" 15)"
  [[ "${out}" == '{}' ]]
  # With a reviewer login the request names it; without one it stays a plain
  # ask-for-review. The stubbed gh_api_call reports the request body.
  local body
  body="$(
    gh_api_call() { printf '%s' "${3}"; }
    gh_api_request_review "conahcnuj" "conahcnuj" 15 "conahcnuj"
  )"
  [[ "${body}" == '{"reviewers":["conahcnuj"]}' ]]
  body="$(
    gh_api_call() { printf '%s' "${3}"; }
    gh_api_request_review "conahcnuj" "conahcnuj" 15
  )"
  [[ "${body}" == '{"reviewers":[]}' ]]
}

test_http_status() {
  local dump
  dump="$(mktemp)"
  # A plain single-block response.
  printf 'HTTP/2 201\r\ncontent-type: application/json\r\n\r\n' > "${dump}"
  [[ "$(gh_api_http_status "${dump}")" == "201" ]]
  # A reason phrase after the code, and a status from an HTTP/1.1 response.
  printf 'HTTP/1.1 422 Unprocessable Entity\r\nx: y\r\n\r\n' > "${dump}"
  [[ "$(gh_api_http_status "${dump}")" == "422" ]]
  # curl records one block per response, so the answer is the LAST status line:
  # a proxy CONNECT reply or an informational 1xx in front of it must not be
  # mistaken for the response (issue #134).
  printf 'HTTP/1.1 200 Connection established\r\n\r\nHTTP/2 201\r\nx: y\r\n\r\n' > "${dump}"
  [[ "$(gh_api_http_status "${dump}")" == "201" ]]
  printf 'HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 403 rate limit exceeded\r\n\r\n' > "${dump}"
  [[ "$(gh_api_http_status "${dump}")" == "403" ]]
  # A header that merely mentions HTTP is not a status line, and no response at
  # all yields nothing rather than a bogus code.
  printf 'via: HTTP/1.1 200 proxy\r\nx-ratelimit-remaining: 4999\r\n\r\n' > "${dump}"
  [[ -z "$(gh_api_http_status "${dump}")" ]]
  : > "${dump}"
  [[ -z "$(gh_api_http_status "${dump}")" ]]
  rm -f "${dump}"
}

# A GraphQL response that came back 201 (Created) is a successful POST, not a
# transport error. Rejecting it threw the payload away, and the conditions
# caller then read the empty body as "no checks, no merge problem" (issue
# #253). gh_api_call is stubbed so the status can be set directly.
test_graphql_http_status() {
  local out
  # gh_api_graphql reads the status gh_api_call leaves in GH_API_LAST_HTTP_CODE,
  # not the test-mode flag, so no test-mode toggle is needed here: the stub
  # below is the whole seam.
  out="$(
    gh_api_call() { GH_API_LAST_HTTP_CODE=201; printf '%s' '{"data":{"ok":true}}'; }
    gh_api_graphql "query { viewer { login } }"
  )"
  [[ "${out}" == '{"data":{"ok":true}}' ]] || { echo "FAIL: a 201 GraphQL response was rejected"; exit 1; }
  out="$(
    gh_api_call() { GH_API_LAST_HTTP_CODE=500; printf '%s' 'boom'; }
    gh_api_graphql "query { viewer { login } }" 2>/dev/null || printf 'failed'
  )"
  [[ "${out}" == "failed" ]] || { echo "FAIL: a 500 GraphQL response was accepted"; exit 1; }
}

# A transport failure with no HTTP response (curl exit 6 from a DNS outage)
# must propagate out of gh_api_graphql instead of returning an empty successful
# GraphQL reply: that empty reply made resume_pr read an OPEN PR with no head
# and check out an empty branch (issue #867).
test_graphql_transport_failure() {
  local out
  out="$(
    gh_api_call() { GH_API_LAST_HTTP_CODE=""; return 1; }
    GH_API_TEST_MODE=0 gh_api_graphql "query { viewer { login } }" 2>/dev/null || printf 'failed'
  )"
  [[ "${out}" == "failed" ]] || { echo "FAIL: a transport-level GraphQL failure was accepted"; exit 1; }
}

# A conditions read that fails must be reported as a failure, never as an empty
# (passing) PR payload: the driver retries instead of assuming the constraints
# were satisfied (issue #253).
test_fetch_pr_conditions_read_failure() {
  local out
  # GH_API_TEST_MODE is set as a command prefix (not exported inside the
  # substitution) so the real gh_api_graphql branch runs without a persistent
  # subshell assignment that shellcheck would flag as SC2030/SC2031.
  out="$(
    gh_api_graphql() { return 1; }
    GH_API_TEST_MODE=0 gh_api_fetch_pr_conditions "conahcnuj" "conahcnuj" 15 2>/dev/null || printf 'failed'
  )"
  [[ "${out}" == "failed" ]] || { echo "FAIL: a failed conditions read was not propagated"; exit 1; }
}

test_requested_reviewers() {
  local out
  # What the read-back reports for a PR somebody was asked to look at.
  out="$(printf '%s\n' '{"users":[{"login":"conahcnuj","id":1}],"teams":[]}' | gh_api_requested_reviewers "conahcnuj" "conahcnuj" 15)"
  [[ "${out}" == "conahcnuj" ]]
  # The shape GitHub really sends: the REST API answers pretty-printed, so the
  # login is written "login": "x", with a space after the colon. Matching the
  # compact spelling only made the read-back report nobody as asked on a PR
  # GitHub had already recorded a request on, which killed the run's hand-off
  # with "could not request review" (issue #136).
  out="$(printf '%s\n' '{"users": [{"login": "conahcnuj", "id": 1}], "teams": []}' | gh_api_requested_reviewers "conahcnuj" "conahcnuj" 15)"
  [[ "${out}" == "conahcnuj" ]]
  # Nobody asked: the answer is empty, not an error (the caller reads it as
  # "the hand-off really is lost" only when it is non-empty).
  out="$(printf '%s\n' '{"users":[],"teams":[]}' | gh_api_requested_reviewers "conahcnuj" "conahcnuj" 15)"
  [[ -z "${out}" ]]
  # A team is a reviewer too: it carries a slug instead of a login, and a
  # team-only request read as "nobody was asked" would fail a run on a PR
  # GitHub had already asked. Both are reported, the team prefixed.
  out="$(printf '%s\n' '{"users":[{"login":"conahcnuj[bot]","id":2}],"teams":[{"slug":"reviewers","id":3}]}' | gh_api_requested_reviewers "conahcnuj" "conahcnuj" 15)"
  [[ "${out}" == "conahcnuj[bot]
team:reviewers" ]]
  out="$(printf '%s\n' '{"users":[],"teams":[{"slug":"reviewers","id":3}]}' | gh_api_requested_reviewers "conahcnuj" "conahcnuj" 15)"
  [[ "${out}" == "team:reviewers" ]]
}

# The same read-back against a response spread over several lines, which is what
# the REST API sends and what the one-line mock tape cannot express. gh_api_call
# is the only seam that can hand back a multi-line body, so it is stubbed here;
# without the whitespace tolerance of the parser the run's hand-off would be
# reported as lost on a real response (issue #136). The second read uses a
# gh_api_call that fails: a read that failed is reported as a failure, never as
# an empty answer, because only an answer that lists nobody proves a hand-off
# was lost (issue #139).
test_requested_reviewers_pretty() {
  local out
  out="$(
    # shellcheck disable=SC2031
    export GH_API_TEST_MODE=0
    gh_api_call() {
      if [[ "${READ_FAILS:-false}" == "true" ]]; then
        return 1
      fi
      printf '%s' '{
  "users": [
    {
      "login": "conahcnuj",
      "id": 2093896,
      "type": "User"
    }
  ],
  "teams": []
}'
    }
    gh_api_requested_reviewers "conahcnuj" "conahcnuj" 15
    READ_FAILS=true
    gh_api_requested_reviewers "conahcnuj" "conahcnuj" 15 || printf 'unreadable\n'
  )"
  [[ "${out}" == "conahcnuj
unreadable" ]]
}

test_post_comment() {
  local out
  out="$(printf '%s\n' "${MOCK_COMMENT}" | gh_api_post_comment "conahcnuj" "conahcnuj" 15 "Addressed feedback")"
  [[ "${out}" == "777" ]]
}

test_create_issue() {
  local out
  out="$(printf '%s\n' '{"number":25}' | gh_api_create_issue "conahcnuj" "conahcnuj" "Bug report" "details")"
  [[ "${out}" == "25" ]]
}

# Bug report issues are filed as drafts so an abnormal-exit report does not land
# as a published issue before a maintainer reviews it. The draft flag must reach
# the payload, and omitting it must not add the field.
test_create_issue_draft() {
  local payload_file payload
  payload_file="$(mktemp)"
  (
    gh_api_call() {
      printf '%s' "${3}" > "${payload_file}"
      printf '{"number":25}'
    }
    gh_api_create_issue "conahcnuj" "conahcnuj" "Bug report" "details" "bug,os/ubuntu" "true"
  ) >/dev/null
  payload="$(cat "${payload_file}")"
  rm -f "${payload_file}"
  [[ "${payload}" == '{"title":"Bug report","body":"details","labels":["bug","os/ubuntu"],"draft":true}' ]] || {
    echo "FAIL: draft create-issue payload: '${payload}'" >&2
    exit 1
  }

  payload_file="$(mktemp)"
  (
    gh_api_call() {
      printf '%s' "${3}" > "${payload_file}"
      printf '{"number":25}'
    }
    gh_api_create_issue "conahcnuj" "conahcnuj" "Bug report" "details" "bug"
  ) >/dev/null
  payload="$(cat "${payload_file}")"
  rm -f "${payload_file}"
  [[ "${payload}" == '{"title":"Bug report","body":"details","labels":["bug"]}' ]] || {
    echo "FAIL: non-draft create-issue payload: '${payload}'" >&2
    exit 1
  }
}

# A JSON string may not carry a raw control byte, so gh_api_escape turns every
# one of them (tab, CR, ESC, BEL, DEL, ...) into a \u00XX escape on top of the
# backslash / quote / line-break handling. GitHub enforces the rule by
# rejecting the whole request with 400 "Problems parsing JSON" (issue #156:
# the bug report for #155 is built from the run log, whose decoded tab and
# carriage-return bytes reached the payload and made the report itself lost).
test_escape_control_chars() {
  local out
  out="$(gh_api_escape "$(printf 'col1\tcol2\rname\033[31mred\033[0m\007\177')")"
  [[ "${out}" == 'col1\u0009col2\u000dname\u001b[31mred\u001b[0m\u0007\u007f' ]] || {
    echo "FAIL: gh_api_escape control characters: '${out}'" >&2
    exit 1
  }
  if printf '%s' "${out}" | grep -q '[[:cntrl:]]'; then
    echo "FAIL: a raw control byte survived gh_api_escape" >&2
    exit 1
  fi
  # The escapes that were already there must not change: line breaks join into
  # \n, quotes and backslashes stay escaped, and text passes through byte for
  # byte (multibyte included).
  out="$(gh_api_escape 'say "hi" \ 日本語')"
  [[ "${out}" == 'say \"hi\" \\ 日本語' ]] || {
    echo "FAIL: gh_api_escape quote/backslash/multibyte: '${out}'" >&2
    exit 1
  }
  out="$(gh_api_escape "first
second")"
  [[ "${out}" == 'first\nsecond' ]] || {
    echo "FAIL: gh_api_escape line break: '${out}'" >&2
    exit 1
  }
  [[ -z "$(gh_api_escape "")" ]] || {
    echo "FAIL: gh_api_escape of an empty string is not empty" >&2
    exit 1
  }
}

# The same rule end to end through the real gh_api_create_issue: gh_api_call is
# stubbed to report the payload it would POST, so a body carrying the run log's
# control bytes has to leave this function as a payload GitHub can parse.
test_create_issue_control_chars() {
  # gh_api_create_issue swallows gh_api_call's stdout (it parses it for the
  # issue number), so the stub writes the payload it would POST to a file.
  local payload_file payload
  payload_file="$(mktemp)"
  (
    gh_api_call() {
      printf '%s' "${3}" > "${payload_file}"
      printf '{"number":25}'
    }
    gh_api_create_issue "conahcnuj" "conahcnuj" "Bug report" "$(printf 'line1\tline2\rline3\033[31m')"
  ) >/dev/null
  payload="$(cat "${payload_file}")"
  rm -f "${payload_file}"
  [[ "${payload}" == '{"title":"Bug report","body":"line1\u0009line2\u000dline3\u001b[31m"}' ]] || {
    echo "FAIL: create-issue payload: '${payload}'" >&2
    exit 1
  }
  if printf '%s' "${payload}" | grep -q '[[:cntrl:]]'; then
    echo "FAIL: a raw control byte reached the create-issue payload" >&2
    exit 1
  fi
}


test_repo_admins_compact() {
  local out
  # Compact JSON: one login per collaborator, in order.
  out="$(printf '%s\n' '[{"login":"nahcnuj","permissions":{"admin":true}},{"login":"second"}]' | gh_api_repo_admins "conahcnuj" "conahcnuj")"
  [[ "${out}" == "nahcnuj
second" ]] || { echo "FAIL: compact repo admins: '${out}'" >&2; exit 1; }
}

test_repo_admins_pretty() {
  local out
  # Pretty-printed JSON (the shape GitHub really sends) must parse too.
  out="$(printf '%s\n' '[ { "login" : "nahcnuj" } , { "login" : "second" } ]' | gh_api_repo_admins "conahcnuj" "conahcnuj")"
  [[ "${out}" == "nahcnuj
second" ]] || { echo "FAIL: pretty repo admins: '${out}'" >&2; exit 1; }
}

test_repo_admins_empty() {
  local out
  # No admins: empty output, not an error (the caller falls back to the owner).
  out="$(printf '%s\n' '[]' | gh_api_repo_admins "conahcnuj" "conahcnuj")"
  [[ -z "${out}" ]] || { echo "FAIL: empty repo admins: '${out}'" >&2; exit 1; }
}

test_repo_admins_single() {
  local out
  # A single collaborator comes back on one line.
  out="$(printf '%s\n' '[{"login":"only-one"}]' | gh_api_repo_admins "conahcnuj" "conahcnuj")"
  [[ "${out}" == "only-one" ]] || { echo "FAIL: single repo admin: '${out}'" >&2; exit 1; }
}

test_merge_pr() {
  gh_api_merge_pr "conahcnuj" "conahcnuj" 15 < <(printf '%s\n' '{}' '{}')
}

# A failed PR-state read used to produce a full line of empty fields, which
# resume_pr accepted as an OPEN PR with an empty head and then handed to git
# checkout (git fetch origin "" fetched HEAD; git checkout -B "" "origin/" died
# with exit 128, issue #867). The helper must fail instead.
test_fetch_pr_state_read_failure() {
  local out
  out="$(
    gh_api_graphql() { return 1; }
    GH_API_TEST_MODE=0 gh_api_fetch_pr_state "conahcnuj" "conahcnuj" 867 2>/dev/null || printf 'failed'
  )"
  [[ "${out}" == "failed" ]] || { echo "FAIL: a failed PR-state read produced '${out}'"; exit 1; }
}

test_fetch_pr_state_empty_payload() {
  local out
  out="$(printf '\n' | gh_api_fetch_pr_state "conahcnuj" "conahcnuj" 867 2>/dev/null || printf 'failed')"
  [[ "${out}" == "failed" ]] || { echo "FAIL: an empty PR-state payload produced '${out}'"; exit 1; }
}

# The issue/PR auto-detection GET must propagate a transport failure too,
# instead of making main treat the input as a non-PR with empty title/body.
test_fetch_issue_call_failure() {
  local out
  out="$(
    gh_api_call() { return 1; }
    GH_API_TEST_MODE=0 gh_api_fetch_issue "conahcnuj" "conahcnuj" 867 2>/dev/null || printf 'failed'
  )"
  [[ "${out}" == "failed" ]] || { echo "FAIL: a failed issue read produced '${out}'"; exit 1; }
}

# A transient DNS outage (curl exit 6, no HTTP response) is retried instead of
# killing the run on the first hiccup; a persistent outage still fails with
# curl's diagnostics on stderr and does not leak a stale status/body.
test_api_call_transient_retry() {
  local bindir errfile calls status count
  bindir="$(mktemp -d)"
  errfile="$(mktemp)"
  calls="${bindir}/calls"
  : > "${calls}"
  # The stub records each curl invocation in ${MOCK_CURL_CALLS}; a first-attempt
  # failure or an always-failing transport produces curl exit 6 with no headers.
  cat > "${bindir}/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${MOCK_CURL_CALLS}"
attempt="$(wc -l < "${MOCK_CURL_CALLS}")"
if [[ "${MOCK_CURL_FAIL_FIRST:-0}" == "1" && "${attempt}" -eq 1 ]] || [[ "${MOCK_CURL_ALWAYS_FAIL:-0}" == "1" ]]; then
  echo "curl: (6) Could not resolve host: api.github.com" >&2
  exit 6
fi
headerfile="" bodyfile="" prev=""
for arg in "$@"; do
  case "${prev}" in
    -D) headerfile="${arg}" ;;
    -o) bodyfile="${arg}" ;;
  esac
  prev="${arg}"
done
printf 'HTTP/2 200\r\ncontent-type: application/json\r\n\r\n' > "${headerfile}"
printf '{"ok":true}' > "${bodyfile}"
EOF
  chmod +x "${bindir}/curl"

  status=0
  (
    export PATH="${bindir}:${PATH}"
    export MOCK_CURL_CALLS="${calls}" CONAHCNUJ_API_RETRY_PAUSE=0
    gh_api_get_token() { printf 'test-token\n'; }

    export MOCK_CURL_FAIL_FIRST=1 MOCK_CURL_ALWAYS_FAIL=0
    out="$(GH_API_TEST_MODE=0 gh_api_call GET "https://api.github.com/repos/conahcnuj/conahcnuj/issues/867" 2>"${errfile}")"
    [[ "${out}" == '{"ok":true}' ]] || { echo "FAIL: transient curl failure was not retried: '${out}'" >&2; cat "${errfile}" >&2; exit 1; }
    count="$(wc -l < "${calls}")"
    [[ "${count}" -eq 2 ]] || { echo "FAIL: expected 2 curl attempts, got ${count}" >&2; exit 1; }

    : > "${calls}"
    export MOCK_CURL_FAIL_FIRST=0 MOCK_CURL_ALWAYS_FAIL=1
    output="$(mktemp)"
    if GH_API_TEST_MODE=0 gh_api_call GET "https://api.github.com/repos/conahcnuj/conahcnuj/issues/867" > "${output}" 2>"${errfile}"; then
      echo "FAIL: a persistent curl outage was reported as success" >&2
      rm -f "${output}"
      exit 1
    fi
    [[ ! -s "${output}" ]] || { echo "FAIL: a failed call leaked a body: '$(cat "${output}")'" >&2; rm -f "${output}"; exit 1; }
    rm -f "${output}"
    count="$(wc -l < "${calls}")"
    [[ "${count}" -eq 3 ]] || { echo "FAIL: expected 3 curl attempts, got ${count}" >&2; exit 1; }
    grep -q "no response, curl exit 6" "${errfile}" || { echo "FAIL: curl diagnostics missing: $(cat "${errfile}")" >&2; exit 1; }
  ) || status=$?
  [[ ${status} -eq 0 ]] || { cat "${errfile}"; exit 1; }
  rm -rf "${bindir}" "${errfile}"
}

test_fetch_issue
test_fetch_issue_is_pr
test_fetch_issue_embedded_quotes
test_get_repo
test_fetch_pr_state
test_fetch_pr_conditions
test_fetch_reviews
test_review_summary
test_review_summary_null
test_find_pr_by_head
test_create_pr
test_update_pr
test_request_review
test_http_status
test_graphql_http_status
test_graphql_transport_failure
test_fetch_pr_conditions_read_failure
test_requested_reviewers
test_requested_reviewers_pretty
test_post_comment
test_create_issue
test_create_issue_draft
test_escape_control_chars
test_create_issue_control_chars
test_repo_admins_compact
test_repo_admins_pretty
test_repo_admins_empty
test_repo_admins_single
test_merge_pr
test_fetch_pr_state_read_failure
test_fetch_pr_state_empty_payload
test_fetch_issue_call_failure
test_api_call_transient_retry

echo "All gh-api tests passed"
# Reproduction for issue #940: an early-closing consumer must not make a helper
# leak "printf: write error: Broken pipe" or fail under `set -o pipefail`.
test_sigpipe_early_close() {
  local json errfile status
  json="$(python3 -c 'import json; print(json.dumps([{"login":"u%d"%i} for i in range(2000)]))')"
  errfile="$(mktemp)"
  set +e
  printf '%s\n' "${json}" | gh_api_repo_admins conahcnuj conahcnuj 2>"${errfile}" | true
  status=${PIPESTATUS[0]}
  set -e
  [[ ${status} -eq 0 ]] || { echo "FAIL: exit ${status}"; cat "${errfile}"; rm -f "${errfile}"; exit 1; }
  if grep -q "Broken pipe" "${errfile}"; then
    echo "FAIL: Broken pipe leaked"; cat "${errfile}"; rm -f "${errfile}"; exit 1
  fi
  rm -f "${errfile}"
}

test_sigpipe_early_close
