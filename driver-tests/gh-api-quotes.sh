#!/usr/bin/env bash
# Regression test for issue #1101 (`"`の扱いを修正): a double quote inside a
# JSON string value must not end the value or corrupt decoding.
#
# The driver used to cut issue/PR titles and bodies at the first \" (so a title
# like `` `"`の扱いを修正 `` arrived as a lone backtick + backslash, and an issue
# body containing <img width="640"> was truncated to "<img width=\" when the
# PR body was built). Strings returned by gh_api_json_str (and therefore by
# gh_api_fetch_issue / gh_api_fetch_pr_state) are decoded once, completely, and
# strings sent back out (PR bodies, GraphQL -F variables, TODO.jsonl) are
# escaped so the round trip is lossless.
#
# Offline (gh_api_call is stubbed / test mode), no node/python3 required.
# JSON fixtures and expected GraphQL text are literal strings (backticks, \", $owner).
# shellcheck disable=SC2016
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/.." && pwd)"

export CONAHCNUJ_IMPORT=1
# shellcheck source=bin/conahcnuj.sh
. "${REPO}/bin/conahcnuj.sh"

trap 'rm -f "${PR_BODY_SYNCED_FILE}"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# 1. Titles and bodies with embedded quotes (the exact shapes of issue #1101).
ISSUE_JSON='{"number":1101,"title":"`\"`の扱いを修正","body":"#141 ですが以下修正してください。\n\nファーストビューに収まっていない\nランキングにも使用している\n<img width=\"640\" alt=\"top\">後続テキスト\n\n最後の段落"}'

title="$(gh_api_json_str "${ISSUE_JSON}" title)"
[[ "${title}" == '`"`の扱いを修正' ]] || fail "title with \" decoded as '${title}'"

body="$(gh_api_json_str "${ISSUE_JSON}" body)"
expected_body=$(printf '#141 ですが以下修正してください。\n\nファーストビューに収まっていない\nランキングにも使用している\n<img width="640" alt="top">後続テキスト\n\n最後の段落')
[[ "${body}" == "${expected_body}" ]] || fail "body with \" decoded as '${body}'"

# 2. Escapes decode in one pass: literal \n stays literal \n, a backslash before
#    the closing quote stays a backslash, unicode (incl. surrogate pairs) and
#    the remaining JSON escapes are decoded, empty strings are empty (not "").
ESCAPED_JSON='{"literal_n":"a\\nb","win_path":"C:\\temp\\","quotes":"say \"hi\" then more","empty":"","all":"\b\f\n\r\t\/","uni":"\u65e5\u672c\ud83d\ude00"}'
[[ "$(gh_api_json_str "${ESCAPED_JSON}" literal_n)" == 'a\nb' ]] || fail 'literal \n was turned into a newline'
[[ "$(gh_api_json_str "${ESCAPED_JSON}" win_path)" == "C:\\temp\\" ]] || fail 'trailing backslash lost'
[[ "$(gh_api_json_str "${ESCAPED_JSON}" quotes)" == 'say "hi" then more' ]] || fail 'escaped quote truncated value'
[[ -z "$(gh_api_json_str "${ESCAPED_JSON}" empty)" ]] || fail 'empty string returned non-empty text'
expected_all=$(printf '\b\f\n\r\t/')
[[ "$(gh_api_json_str "${ESCAPED_JSON}" all)" == "${expected_all}" ]] || fail 'control/slash escapes wrong'
[[ "$(gh_api_json_str "${ESCAPED_JSON}" uni)" == '日本😀' ]] || fail '\uXXXX / surrogate pair decoding wrong'

# Unquoted values keep working (reviewDecision: null relies on "null").
[[ "$(gh_api_json_str '{"reviewDecision":null,"draft":true,"n":42}' reviewDecision)" == "null" ]] || fail 'null value changed'
[[ "$(gh_api_json_str '{"draft":true}' draft)" == "true" ]] || fail 'boolean value changed'
[[ "$(gh_api_json_str '{"n":42}' n)" == "42" ]] || fail 'number value changed'

# Only real keys match, first occurrence wins, whitespace/newlines allowed.
[[ "$(gh_api_json_str '{"body":"mentioning \"title\": \"fake\" here","title":"real \"one\""}' title)" == 'real "one"' ]] \
  || fail 'matched a key name inside another string value'
[[ "$(gh_api_json_str '{"title":"first","title":"second"}' title)" == "first" ]] || fail 'did not take first key'

# gh_api_unescape uses the same single-pass decoder (no \\n -> newline bug):
# \\n is a literal backslash plus n, and \\u65e5 stays a literal \u65e5.
bs="\\"
nl=$'\n'
[[ "$(gh_api_unescape 'x\\ny\n\"q\"\\u65e5')" == "x${bs}ny${nl}\"q\"${bs}u65e5" ]] || fail 'gh_api_unescape multi-pass corruption'
[[ "$(gh_api_unescape 'a\u65e5b')" == "a日b" ]] || fail 'gh_api_unescape \\uXXXX decoding wrong'

# Pretty-printed multi-line REST response (real gh_api_call seam, not test mode).
pretty_out="$(
  # shellcheck disable=SC2329
  gh_api_call() {
    cat <<'EOF'
{
  "number": 1101,
  "title": "`\"`の扱いを修正",
  "body": "line 1\n<img width=\"640\">\nline 3",
  "labels": [],
  "state": "open"
}
EOF
  }
  GH_API_TEST_MODE=0 gh_api_fetch_issue "conahcnuj" "conahcnuj" 1101
)"
pretty_title="$(printf '%s' "${pretty_out}" | cut -d'|' -f1 | gh_api_unb64)"
pretty_body="$(printf '%s' "${pretty_out}" | cut -d'|' -f2 | gh_api_unb64)"
[[ "${pretty_title}" == '`"`の扱いを修正' ]] || fail "pretty REST title was '${pretty_title}'"
[[ "${pretty_body}" == "$(printf 'line 1\n<img width="640">\nline 3')" ]] || fail "pretty REST body was '${pretty_body}'"

# 3. End to end: the body fetched for an issue (decoded as start_issue does,
#    with gh_api_unb64 only) must reach ensure_pr untruncated after the quote,
#    both for the create path and for the body-sync PATCH path.
REPORT="$(mktemp)"
trap 'rm -f "${PR_BODY_SYNCED_FILE}" "${REPORT}"' EXIT
# shellcheck disable=SC2317
gh_api_create_pr() {
  printf 'CREATE|%s|%s\n' "${3}" "$(gh_api_b64 "${4}")" >> "${REPORT}"
  printf '77\n'
}
# shellcheck disable=SC2317
gh_api_update_pr() {
  printf 'UPDATE|%s|%s\n' "${3}" "$(gh_api_b64 "${4}")" >> "${REPORT}"
}
# shellcheck disable=SC2317
gh_api_find_pr_by_head() {
  printf '\n'
}

fixture='{"number":143,"title":"`\"`の扱いを修正","body":"#141 ですが以下修正してください。\n\n<img width=\"640\" alt=\"top\">\nその後の本文も残る"}'
fetched="$(printf '%s\n' "${fixture}" | GH_API_TEST_MODE=1 gh_api_fetch_issue o r 143)"
f_title="$(printf '%s' "${fetched}" | cut -d'|' -f1 | gh_api_unb64)"
f_body="$(printf '%s' "${fetched}" | cut -d'|' -f2 | gh_api_unb64)"
[[ "${f_title}" == '`"`の扱いを修正' ]] || fail "fetch_issue title was '${f_title}'"

rm -f "${PR_BODY_SYNCED_FILE}"
out="$(ensure_pr "o" "r" "" "conahcnuj/143-x" "main" "${f_title}" "${f_body}" "143" "false")"
[[ "${out}" == "77" ]] || fail "ensure_pr create output was '${out}'"
created_body="$(sed -n 's/^CREATE|[^|]*|//p' "${REPORT}" | gh_api_unb64)"
expected_pr_body=$(printf 'Closes #143\n\n#141 ですが以下修正してください。\n\n<img width="640" alt="top">\nその後の本文も残る')
[[ "${created_body}" == "${expected_pr_body}" ]] || fail "PR body truncated or mangled: '${created_body}'"

rm -f "${PR_BODY_SYNCED_FILE}"
: > "${REPORT}"
out="$(ensure_pr "o" "r" "77" "conahcnuj/143-x" "main" "${f_title}" "${f_body}" "143" "false")"
updated_body="$(sed -n 's/^UPDATE|[^|]*|//p' "${REPORT}" | gh_api_unb64)"
[[ "${updated_body}" == "${expected_pr_body}" ]] || fail "synced PR body truncated or mangled: '${updated_body}'"

# The outgoing payloads (REST PATCH body, GraphQL -F variable, TODO.jsonl
# placeholder) must be valid JSON that decodes back to the exact string.
# Restore the real API functions (the stubs above replaced them).
# shellcheck source=lib/gh-api.sh
. "${REPO}/lib/gh-api.sh"
rest_payload_file="$(mktemp)"
# shellcheck disable=SC2329 # invoked indirectly by gh_api_update_pr
gh_api_call() { printf '%s' "${3}" > "${rest_payload_file}"; }
gh_api_update_pr "o" "r" 77 "${expected_pr_body}"
rest_payload="$(cat "${rest_payload_file}")"
rm -f "${rest_payload_file}"
# Decode the REST {"body": ...} payload with our own parser: exact round trip.
[[ "$(gh_api_json_str "${rest_payload}" body)" == "${expected_pr_body}" ]] || fail "REST update payload did not round-trip"

gql_payload_file="$(mktemp)"
(
  GH_API_LAST_HTTP_CODE=200
  gh_api_call() { printf '%s' "${3}" > "${gql_payload_file}"; GH_API_LAST_HTTP_CODE=200; printf '{"data":{}}'; }
  gh_api_graphql 'query($owner: String!, $number: Int!) { repository(owner: $owner, name: "x") { id } }' \
    -F 'owner=a"b\c' -F number=143 >/dev/null
)
gql_payload="$(cat "${gql_payload_file}")"
rm -f "${gql_payload_file}"
[[ "${gql_payload}" == '{"query":"query($owner: String!, $number: Int!) { repository(owner: $owner, name: \"x\") { id } }","variables":{"owner":"a\"b\\c","number":143}}' ]] \
  || fail "GraphQL payload variables not JSON-escaped: ${gql_payload}"

todo_line="$(printf '{"task":"Implement issue #%s: %s"}\n' 1101 "$(gh_api_escape "${f_title}")")"
[[ "$(gh_api_json_str "${todo_line}" task)" == 'Implement issue #1101: `"`の扱いを修正' ]] \
  || fail "TODO.jsonl placeholder is not valid JSON for a title with quotes: ${todo_line}"

echo "gh-api quote/escape handling (#1101): all tests passed"
