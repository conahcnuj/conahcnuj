#!/usr/bin/env bash
# ensure_pr body-derivation test (offline).
#
# Regression test for the "malformed Closes #" bug: a resumed PR with no linked
# issue must keep its body verbatim and must not be PATCHed. A PR that closes an
# issue gets the "Closes #<n>\n\n<issue body>" body.
#
# Sources bin/conahcnuj.sh via CONAHCNUJ_IMPORT=1 (main() must not run) and
# stubs gh_api_update_pr / gh_api_find_pr_by_head / gh_api_create_pr so the
# derived body is observable without any network I/O. ensure_pr runs in a
# command-substitution subshell (an in-subshell variable set would vanish), so
# the stubs append their reports to a file outside the subshell.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/.." && pwd)"

export CONAHCNUJ_IMPORT=1
# shellcheck source=bin/conahcnuj.sh
. "${REPO}/bin/conahcnuj.sh"

REPORT="$(mktemp)"
trap 'rm -f "${REPORT}"' EXIT

# Stub of gh_api_update_pr that reports the number and body instead of the API.
gh_api_update_pr() {
  printf 'UPDATE|%s|%s\n' "${3}" "${4}" >> "${REPORT}"
}

# ensure_pr syncs the body at most once per driver process (PR_BODY_SYNCED_FILE)
# and the report file accumulates otherwise, so reset both between scenarios.
reset_body_marker() {
  rm -f "${PR_BODY_SYNCED_FILE}"
  : > "${REPORT}"
}

# With a linked issue, the body is derived and synced once.
reset_body_marker
out="$(ensure_pr "conahcnuj" "conahcnuj" "15" "feature/fix-10" "main" "Fix something" "real issue body

more" "10")"
[[ "${out}" == "15" ]] || { echo "FAIL: ensure_pr output was '${out}' (expected 15)"; exit 1; }
[[ "$(grep -c '^UPDATE|' "${REPORT}")" == "1" ]] || { echo "FAIL: linked-issue body sync must issue exactly one PATCH"; exit 1; }
grep -q "^UPDATE|15|Closes #10" "${REPORT}" || { echo "FAIL: linked-issue body was not derived"; exit 1; }
echo "ensure_pr links issue -> Closes #n body: passed"

# Reuse path over an existing PR also derives the body.
reset_body_marker
# shellcheck disable=SC2329
# shellcheck disable=SC2317
gh_api_find_pr_by_head() { printf '%s\n' "42"; }
out="$(ensure_pr "conahcnuj" "conahcnuj" "" "conahcnuj/10-x" "main" "Fix something" "issue body" "10")"
[[ "${out}" == "42" ]] || { echo "FAIL: reuse output was '${out}' (expected 42)"; exit 1; }
[[ "$(grep -c '^UPDATE|' "${REPORT}")" == "1" ]] || { echo "FAIL: reuse path must sync the body exactly once"; exit 1; }
grep -q "^UPDATE|42|Closes #10" "${REPORT}" || { echo "FAIL: reuse path did not derive the Closes #n body"; exit 1; }
echo "ensure_pr reuses existing PR and syncs body: passed"

# Regression test for #143: closing-reference lines already present in the issue
# body are dropped so the PR body has exactly one "Closes #<n>".
reset_body_marker
out="$(ensure_pr "conahcnuj" "conahcnuj" "15" "feature/fix-10" "main" "Fix something" "real issue body

Closes #10

Closes #11, #12

Fixes #9

Resolves #8

trailing text" "10")"
[[ "${out}" == "15" ]] || { echo "FAIL: ensure_pr output was '${out}' (expected 15)"; exit 1; }
[[ "$(grep -c '^UPDATE|' "${REPORT}")" == "1" ]] || { echo "FAIL: dedup body sync must issue exactly one PATCH"; exit 1; }
# The body spans multiple lines, so take everything from the UPDATE line on.
updated="$(awk '/^UPDATE\|/{flag=1} flag{print}' "${REPORT}")"
[[ "${updated}" == "UPDATE|15|Closes #10

real issue body

trailing text" ]] || { echo "FAIL: closing references were not deduplicated, got: '${updated}'"; exit 1; }
[[ "$(printf '%s' "${updated}" | grep -c 'Closes #')" == "1" ]] || { echo "FAIL: PR body must contain exactly one 'Closes #' line"; exit 1; }
echo "ensure_pr keeps exactly one Closes #n even when the issue body has more: passed"

# No linked issue: body must stay verbatim and NO PATCH may be issued.
reset_body_marker
# shellcheck disable=SC2329
# shellcheck disable=SC2317
gh_api_find_pr_by_head() { printf '%s\n' ""; }
# shellcheck disable=SC2329
gh_api_create_pr() { printf '%s\n' "77"; }
out="$(ensure_pr "conahcnuj" "conahcnuj" "" "conahcnuj/10-x" "main" "Fix something" "hand-written body" "")"
[[ "${out}" == "77" ]] || { echo "FAIL: no-issue create output was '${out}' (expected 77)"; exit 1; }
[[ "$(grep -c '^UPDATE|' "${REPORT}")" == "0" ]] || { echo "FAIL: no-issue path must not PATCH the PR body"; exit 1; }

reset_body_marker
out="$(ensure_pr "conahcnuj" "conahcnuj" "15" "feature/fix-10" "main" "Fix something" "hand-written body" "")"
[[ "${out}" == "15" ]] || { echo "FAIL: no-issue resume output was '${out}' (expected 15)"; exit 1; }
[[ "$(grep -c '^UPDATE|' "${REPORT}")" == "0" ]] || { echo "FAIL: no-issue resume must not PATCH the PR body"; exit 1; }
echo "ensure_pr keeps no-issue PR body verbatim (no bogus 'Closes #'): passed"

# Regression test for #1101: an issue body containing quotes (escaped \" in the
# GitHub JSON response) must reach the PR body complete, not truncated at the
# first quote (e.g. `<img width=\`). start_issue decodes title/body via
# gh_api_unb64 only (gh_api_fetch_issue returns decoded strings), so this runs
# the real fetch_issue -> ensure_pr path with gh_api_create_pr capturing body.
reset_body_marker
# shellcheck disable=SC2016
fetched="$(printf '%s\n' '{"number":1101,"title":"`\"`の扱いを修正","body":"#141 ですが以下修正してください。\n\n<img width=\"640\" alt=\"top\">\n後続テキスト"}' | GH_API_TEST_MODE=1 gh_api_fetch_issue "conahcnuj" "conahcnuj" 1101)"
issue_title="$(printf '%s' "${fetched}" | cut -d'|' -f1 | gh_api_unb64)"
issue_body="$(printf '%s' "${fetched}" | cut -d'|' -f2 | gh_api_unb64)"
out="$(ensure_pr "conahcnuj" "conahcnuj" "15" "conahcnuj/1101-x" "main" "${issue_title}" "${issue_body}" "1101")"
[[ "${out}" == "15" ]] || { echo "FAIL: quoted issue ensure_pr output was '${out}'"; exit 1; }
# The stub writes raw multi-line bodies after UPDATE|<n>|, so read to EOF.
updated="$(awk '/^UPDATE\|/{sub(/^UPDATE\|[^|]*\|/, ""); flag=1} flag{print}' "${REPORT}")"
expected_pr_body=$(printf 'Closes #1101\n\n#141 ですが以下修正してください。\n\n<img width="640" alt="top">\n後続テキスト')
[[ "${updated}" == "${expected_pr_body}" ]] || { echo "FAIL: quoted issue body was truncated/mangled: '${updated}'"; exit 1; }
echo "ensure_pr keeps quotes in issue body verbatim (#1101): passed"

echo "All ensure_pr body tests passed"
