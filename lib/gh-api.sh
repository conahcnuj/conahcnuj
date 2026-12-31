#!/usr/bin/env bash
# GitHub API helpers for conahcnuj
#
# Functions talk to the GitHub REST / GraphQL APIs using the GitHub App
# installation token (gh-app/get-token.sh). Output follows one convention:
# a single line of pipe-separated fields. Fields that may contain newlines,
# quotes or control characters (titles, bodies, comments, labels, review
# feedback, raw payloads) are base64 encoded and carry a `_b64` suffix;
# decode with gh_api_unb64().
#
# Offline tests: set GH_API_TEST_MODE=1. Every function then reads exactly
# one mocked response line from stdin and performs no network I/O. The
# caller supplies one JSON document per API call, in call order.

set -euo pipefail
# Ignore SIGPIPE so a closed consumer (e.g. head) cannot kill this
# shell or print "printf: write error: Broken pipe"; failed writes are
# handled by the `2>/dev/null || true` guards on each printf.
trap '' PIPE

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GH_APP_DIR="${GH_APP_DIR:-${HERE}/../gh-app}"

# Login of this driver's bot account (e.g. "conahcnuj[bot]"), used to tell the
# bot's own in-thread replies apart from feedback posted by anyone else (a
# human reviewer or another bot). Resolved from CONAHCNUJ_BOT_LOGIN, then
# APP_SLUG (env or gh-app/app.env), then a default matching this repository.
gh_api_self_bot_login() {
  local login="${CONAHCNUJ_BOT_LOGIN:-}"
  if [[ -z "${login}" ]]; then
    local slug="${APP_SLUG:-}"
    if [[ -z "${slug}" ]]; then
      local env_file="${GH_APP_DIR}/app.env"
      if [[ -f "${env_file}" ]]; then
        slug="$(sed -n 's/^[[:space:]]*APP_SLUG[[:space:]]*=[[:space:]]*"\([^"]*\)"[[:space:]]*$/\1/p' "${env_file}" | head -1)"
      fi
    fi
    if [[ -z "${slug}" ]]; then
      slug="conahcnuj"
    fi
    login="${slug}[bot]"
  fi
  printf '%s\n' "${login}"
}

# shellcheck source=lib/rate-limit.sh
. "${HERE}/../lib/rate-limit.sh"

# Accept the value either as $1 or on stdin (so both `gh_api_unb64 "$x"` and
# `printf '%s' "$x" | gh_api_unb64` work under `shopt -u nounset`-safe use).
gh_api_b64() {
  if [[ $# -ge 1 ]]; then
    printf '%s' "${1}" 2>/dev/null | base64 | tr -d '\n' || true
  else
    base64 | tr -d '\n'
  fi
}
gh_api_unb64() {
  if [[ $# -ge 1 ]]; then
    printf '%s' "${1}" 2>/dev/null | base64 -d 2>/dev/null || true
  else
    base64 -d 2>/dev/null || true
  fi
}

# POSIX-awk helpers shared by gh_api_unescape and gh_api_json_str. Run under
# LC_ALL=C so every substr()/length() index is a byte index: JSON delimiters
# and backslashes are ASCII bytes that never occur inside a UTF-8 multibyte
# sequence, and non-ASCII text passes through byte-for-byte unchanged.
GH_API_JSON_AWK_LIB='
function gh_hex2dec(h,    i, c, d, n) {
  n = 0
  for (i = 1; i <= length(h); i++) {
    c = substr(h, i, 1)
    if (c >= "0" && c <= "9") d = index("0123456789", c) - 1
    else if (c >= "a" && c <= "f") d = index("abcdef", c) - 1 + 10
    else if (c >= "A" && c <= "F") d = index("ABCDEF", c) - 1 + 10
    else return -1
    n = n * 16 + d
  }
  return n
}

function gh_utf8(cp) {
  if (cp <= 0) return ""
  if (cp < 128) return sprintf("%c", cp)
  if (cp < 2048) return sprintf("%c%c", 192 + int(cp / 64), 128 + (cp % 64))
  if (cp < 65536) return sprintf("%c%c%c", 224 + int(cp / 4096), 128 + (int(cp / 64) % 64), 128 + (cp % 64))
  return sprintf("%c%c%c%c", 240 + int(cp / 262144), 128 + (int(cp / 4096) % 64), 128 + (int(cp / 64) % 64), 128 + (cp % 64))
}

# Decode JSON escape sequences in one left-to-right pass. Doing one pass (not
# sequential substitutions) is what makes \\n decode to a literal backslash
# plus n instead of a backslash plus a newline, and keeps trailing \\ intact.
function gh_unescape_json(raw,    out, i, n, c, e, cp, lo) {
  out = ""
  i = 1
  n = length(raw)
  while (i <= n) {
    c = substr(raw, i, 1)
    if (c != "\\") {
      out = out c
      i++
      continue
    }
    if (i + 1 > n) {
      out = out "\\"
      i++
      continue
    }
    e = substr(raw, i + 1, 1)
    if (e == "\"" || e == "\\" || e == "/") {
      out = out e
      i += 2
    } else if (e == "n") {
      out = out "\n"
      i += 2
    } else if (e == "t") {
      out = out "\t"
      i += 2
    } else if (e == "r") {
      out = out sprintf("%c", 13)
      i += 2
    } else if (e == "b") {
      out = out sprintf("%c", 8)
      i += 2
    } else if (e == "f") {
      out = out sprintf("%c", 12)
      i += 2
    } else if (e == "u" && i + 5 <= n) {
      cp = gh_hex2dec(substr(raw, i + 2, 4))
      if (cp < 0) {
        out = out "\\u"
        i += 2
        continue
      }
      if (cp >= 55296 && cp <= 56319 && i + 11 <= n && substr(raw, i + 6, 2) == "\\u") {
        lo = gh_hex2dec(substr(raw, i + 8, 4))
        if (lo >= 56320 && lo <= 57343) {
          cp = 65536 + (cp - 55296) * 1024 + (lo - 56320)
          out = out gh_utf8(cp)
          i += 12
          continue
        }
      }
      out = out gh_utf8(cp)
      i += 6
    } else {
      out = out "\\" e
      i += 2
    }
  }
  return out
}
'

# Decode JSON string escape sequences (\" \\ \/ \n \r \t \b \f \uXXXX) in a
# string of JSON-escaped text. gh_api_json_str already decodes string values;
# this helper is for callers that hold a raw JSON string fragment.
gh_api_unescape() {
  local s="${1:-}"
  printf '%s' "${s}" | LC_ALL=C awk "${GH_API_JSON_AWK_LIB}"'
  {
    s = s (NR > 1 ? "\n" : "") $0
  }
  END {
    printf("%s", gh_unescape_json(s))
  }' 2>/dev/null || true
}

# JSON-escape a string for embedding inside a GraphQL query string or a JSON
# body. Escapes backslashes and quotes; converts literal line breaks into \n
# sequences (raw newlines are invalid inside GraphQL string literals, and
# multi-line title/body/comment text is the norm). Every other control byte
# (tab, CR, ESC, BEL, ...) becomes a \u00XX escape, DEL included for the same
# reason: a raw control byte inside a JSON string makes GitHub refuse the whole
# request with 400 "Problems parsing JSON" and the caller loses the call. Such
# bytes do reach this function - the bug report body is the tail of the run
# log, and the renderer decodes opencode's \t / \r escapes into real tab and
# carriage-return bytes before printing them (issue #156: the bug report for
# #155 was rejected on exactly that, so the report itself was lost).
gh_api_escape() {
  sed 's/\\/\\\\/g; s/"/\\"/g' <<<"${1}" |
    awk '
      BEGIN {
        # NUL (0) is included too: an embedded null byte must never reach a
        # JSON string raw, even when the value survived into a variable.
        ctl[""] = 0
        for (i = 1; i < 32; i++) ctl[sprintf("%c", i)] = i
        ctl[sprintf("%c", 127)] = 127
      }
      NR > 1 { printf "\\n" }
      {
        n = length($0)
        for (i = 1; i <= n; i++) {
          c = substr($0, i, 1)
          if (c in ctl) printf "\\u%04x", ctl[c]
          else printf "%s", c
        }
      }' 2>/dev/null || true
}

# Read a single line from stdin (used by every test-mode function so that a
# caller can "feed a tape" of one JSON response per API call).
gh_api_read_line() {
  local line=""
  IFS= read -r line || true
  printf '%s\n' "${line}" 2>/dev/null || true
}

# App installation token. Test mode returns a dummy without any network I/O.
gh_api_get_token() {
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    printf '%s\n' "test-token" 2>/dev/null || true
    return 0
  fi
  bash "${GH_APP_DIR}/get-token.sh"
}

# The HTTP status of a response curl recorded with -D. curl writes one header
# block per response, so the answer is the LAST status line in the dump: reading
# only the first line mistakes a proxy's "HTTP/1.1 200 Connection established"
# (or any informational 1xx block) for the response itself and silently turns a
# real API answer into the wrong verdict. Prints nothing when there is none.
gh_api_http_status() {
  tr -d '\r' < "${1}" 2>/dev/null |
    sed -n 's#^HTTP/[0-9.]* \([0-9][0-9][0-9]\).*$#\1#p' |
    tail -n 1 2>/dev/null || true
}

# HTTP layer. Args: method url [request-body]
# Real mode: performs the call; on 403/429 waits for the rate limit using
# Retry-After / X-RateLimit-Reset headers and retries (max 5 tries). A transport
# failure that produced no HTTP response at all (e.g. a brief DNS outage,
# curl exit 6) is retried up to 3 times with a short pause
# (CONAHCNUJ_API_RETRY_PAUSE, default 2 s; 0 disables the pause) so a momentary
# network hiccup does not abort an otherwise healthy run.
# Test mode: echoes the single stdin "response" line unchanged.
# A call that ends up without a 2xx says so on stderr: callers routinely throw
# this function's stdout away and the response body is the only place GitHub
# states why, so a failure that reached nothing but the exit status would leave
# a bug report with no clue at all (issue #134).
gh_api_call() {
  local method="${1:-GET}"
  local url="${2}"
  local data="${3:-}"

  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    gh_api_read_line
    return 0
  fi

  local token headers body code attempt transport_attempt curl_status detail
  local retry_pause="${CONAHCNUJ_API_RETRY_PAUSE:-2}"
  token="$(gh_api_get_token)"
  headers="$(mktemp)"
  body="$(mktemp)"
  # The payload goes to a file and is sent with --data-binary. Passing it as
  # `-d "${data}"` routes it through the command-line argument encoding, which
  # on Windows Git Bash converts non-ASCII bytes (UTF-8) to the system codepage
  # and corrupts them, making GitHub reject the request ("Problems parsing
  # JSON"). Reading from a file keeps the bytes intact on every platform.
  local datafile=""
  if [[ -n "${data}" ]]; then
    datafile="$(mktemp)"
    printf '%s' "${data}" > "${datafile}" 2>/dev/null || true
  fi
  attempt=0
  transport_attempt=0
  while [[ ${attempt} -lt 5 ]]; do
    attempt=$((attempt + 1))
    curl_status=0
    # Each attempt starts with clean header/body files: a failed retry that
    # wrote nothing must not leave the previous attempt's status or body behind.
    : > "${headers}"
    : > "${body}"
    local -a args=(
      -sS -D "${headers}" -o "${body}" -X "${method}"
      -H "Authorization: Bearer ${token}"
      -H "Accept: application/vnd.github+json"
    )
    if [[ -n "${data}" ]]; then
      args+=(-H "Content-Type: application/json" --data-binary "@${datafile}")
    fi
    curl "${args[@]}" "${url}" || curl_status=$?
    code="$(gh_api_http_status "${headers}")"
    if [[ "${code}" == "403" || "${code}" == "429" ]]; then
      rate_limit_wait "$(tr -d '\r' < "${headers}")"
      continue
    fi
    if [[ "${curl_status}" -ne 0 && -z "${code}" && ${transport_attempt} -lt 2 ]]; then
      transport_attempt=$((transport_attempt + 1))
      if [[ "${retry_pause}" -gt 0 ]]; then
        sleep "${retry_pause}"
      fi
      continue
    fi
    break
  done
  GH_API_LAST_HTTP_CODE="${code}"
  rm -f "${headers}" "${datafile}"
  if [[ "${code}" != "200" && "${code}" != "201" ]]; then
    detail="${code:-no response}"
    if [[ "${curl_status}" -ne 0 ]]; then
      detail="${detail}, curl exit ${curl_status}"
    fi
    echo "ERROR: ${method} ${url} -> ${detail}: $(head -c 300 "${body}" | tr -d '\r\n')" >&2
  fi
  cat "${body}" 2>/dev/null || true
  rm -f "${body}"
  case "${code}" in
    200|201) return 0 ;;
    *) return 1 ;;
  esac
}

gh_api_graphql() {
  local query="${1}"
  shift
  local -a var_keys=() var_vals=()
  while [[ $# -gt 0 ]]; do
    case "${1}" in
      -F)
        var_keys+=("${2%%=*}")
        var_vals+=("${2#*=}")
        shift 2
        ;;
      *) break ;;
    esac
  done
  local vars_json="{}"
  if [[ ${#var_keys[@]} -gt 0 ]]; then
    local parts=()
    local i
    local value
    for i in "${!var_keys[@]}"; do
      value="${var_vals[i]}"
      # Match `gh api -F` typing: numbers, booleans and null go unquoted, the
      # rest as JSON strings. GraphQL declares Int!/Boolean! variables, and a
      # quoted value is rejected ("Variable $number of type Int! was provided
      # invalid value"), so a number passed on the command line has to arrive
      # as a JSON number.
      if [[ "${value}" =~ ^-?[0-9]+$ || "${value}" == "true" || "${value}" == "false" || "${value}" == "null" ]]; then
        parts+=("$(printf '"%s":%s' "$(gh_api_escape "${var_keys[i]}")" "${value}")") 2>/dev/null || true
      else
        parts+=("$(printf '"%s":"%s"' "$(gh_api_escape "${var_keys[i]}")" "$(gh_api_escape "${value}")")") 2>/dev/null || true
      fi
    done
    local IFS=,
    vars_json="{${parts[*]}}"
  fi
  local payload
  payload="$(printf '{"query":"%s","variables":%s}' "$(gh_api_escape "${query}")" "${vars_json}")" 2>/dev/null || true
  # Run gh_api_call in this shell (its stdout goes to a file) rather than in a
  # command substitution: a command substitution is a subshell, so the
  # GH_API_LAST_HTTP_CODE gh_api_call sets would be lost and this function would
  # read whatever status an earlier REST call left in the parent (creating a
  # branch or a PR sets 201). The stale 201 then looked like a GraphQL HTTP
  # error and a perfectly good payload was discarded, which is how a live PR
  # ended up reported as passing (issue #253).
  local json http_code bodyfile call_status
  bodyfile="$(mktemp)"
  call_status=0
  gh_api_call POST "${GH_APP_API_BASE:-https://api.github.com}/graphql" "${payload}" > "${bodyfile}" || call_status=1
  json="$(cat "${bodyfile}")"
  rm -f "${bodyfile}"
  http_code="${GH_API_LAST_HTTP_CODE:-}"
  # A transport failure with no HTTP response at all (e.g. curl exit 6 from a
  # DNS outage) leaves http_code empty and the body blank. Propagate that as a
  # failure instead of an empty successful GraphQL reply: that empty reply is
  # what let resume_pr read a PR with no head and check out an empty branch
  # (issue #867). gh_api_call already printed curl's diagnostics on stderr.
  if [[ ${call_status} -ne 0 && -z "${http_code}" ]]; then
    echo "GraphQL call failed with no HTTP response." >&2
    return 1
  fi
  # Only 2xx responses carry a GraphQL payload; anything else is a transport or
  # gateway error and its body is not a JSON document. 201 is accepted for the
  # same reason gh_api_call accepts it: a POST that came back "Created" is still
  # a successful response.
  if [[ -n "${http_code}" && "${http_code}" != "200" && "${http_code}" != "201" ]]; then
    echo "GraphQL HTTP error ${http_code}: ${json}" >&2
    return 1
  fi
  # Check for GraphQL errors (returned with HTTP 200 but have errors field)
  local errors
  errors="$(sed -n 's/.*"errors"[[:space:]]*:[[:space:]]*\(\[[^]]*\]\).*/\1/p' <<<"${json}")"
  if [[ -n "${errors}" && "${errors}" != "[]" ]]; then
    echo "GraphQL error: ${errors}" >&2
    return 1
  fi
  # Check for GitHub API error responses (e.g., {"message":"Bad credentials"})
  local message
  message="$(sed -n 's/.*"message"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' <<<"${json}")"
  if [[ -n "${message}" ]]; then
    echo "GitHub API error: ${message}" >&2
    return 1
  fi
  printf '%s\n' "${json}" 2>/dev/null || true
}

# --- JSON field extraction (single-line, compact JSON best) ----------------

# String field value. Also handles unquoted values (bool, null, number, enum).
# Quoted strings are decoded with JSON rules (\" -> ", \\ -> \, \n -> newline,
# \uXXXX -> UTF-8, ...): an escaped quote inside a value never ends the match,
# and an empty "" returns empty rather than two literal quote characters. Only
# real object keys are matched (a "key": snippet inside another string value is
# skipped with that string), the first match wins, and whitespace (including
# line breaks in pretty-printed REST responses) around the colon is allowed.
gh_api_json_str() {
  local json="${1:-}" key="${2:-}"
  GH_API_JSON_KEY="${key}" LC_ALL=C awk "${GH_API_JSON_AWK_LIB}"'
function gh_str_end(s, start,    i, n, c) {
  n = length(s)
  i = start + 1
  while (i <= n) {
    c = substr(s, i, 1)
    if (c == "\\") { i += 2; continue }
    if (c == "\"") return i
    i++
  }
  return 0
}
function gh_is_ws(ch) { return index(" \t\r\n", ch) > 0 }
{
  s = s (NR > 1 ? "\n" : "") $0
}
END {
  key = ENVIRON["GH_API_JSON_KEY"]
  n = length(s)
  i = 1
  while (i <= n) {
    if (substr(s, i, 1) != "\"") { i++; continue }
    j = gh_str_end(s, i)
    if (j == 0) exit 0
    if (substr(s, i + 1, j - i - 1) == key) {
      k = j + 1
      while (k <= n && gh_is_ws(substr(s, k, 1))) k++
      if (k <= n && substr(s, k, 1) == ":") {
        k++
        while (k <= n && gh_is_ws(substr(s, k, 1))) k++
        if (k > n) exit 0
        if (substr(s, k, 1) == "\"") {
          j2 = gh_str_end(s, k)
          if (j2 == 0) exit 0
          printf("%s\n", gh_unescape_json(substr(s, k + 1, j2 - k - 1)))
          exit 0
        }
        out = ""
        while (k <= n) {
          c = substr(s, k, 1)
          if (c == "," || c == "}" || c == "]" || gh_is_ws(c)) break
          out = out c
          k++
        }
        printf("%s\n", out)
        exit 0
      }
    }
    i = j + 1
  }
}' <<<"${json}" 2>/dev/null || true
}

# Numeric field value.
gh_api_json_num() {
  local json="${1}" key="${2}"
  local out
  out="$(sed -n "s/.*\"${key}\"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p" <<<"${json}")"
  printf '%s\n' "${out%%$'\n'*}" 2>/dev/null || true
}

# --- Issues / PRs -----------------------------------------------------------

# Fetch an issue (PRs are issues too).
# Output: title_b64|body_b64|labels_b64|is_pr|state_reason
# title_b64 / body_b64 encode the JSON-decoded strings (real newlines, quotes
# and backslashes; no gh_api_unescape call needed at the receiving end).
# state_reason is the REST issue field ("reopened", "completed", "not_planned",
# or empty / "null" when GitHub has none), used to recognise an issue that was
# reopened after its resolution had already merged.
gh_api_fetch_issue() {
  local owner="${1}" repo="${2}" number="${3}" json
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    json="$(gh_api_read_line)"
  else
    json="$(gh_api_call GET "https://api.github.com/repos/${owner}/${repo}/issues/${number}")" || return 1
  fi

  local title body labels state_reason is_pr="false"
  title="$(gh_api_json_str "${json}" "title")"
  body="$(gh_api_json_str "${json}" "body")"
  labels="$(sed -n 's/.*"labels"[[:space:]]*:[[:space:]]*\(\[[^]]*\]\).*/\1/p' <<<"${json}")"
  state_reason="$(gh_api_json_str "${json}" "state_reason")"
  [[ "${state_reason}" == "null" ]] && state_reason=""
  if grep '"pull_request"' <<<"${json}" >/dev/null; then
    is_pr="true"
  fi

  printf '%s|%s|%s|%s|%s\n' "$(gh_api_b64 "${title}")" "$(gh_api_b64 "${body}")" "$(gh_api_b64 "${labels}")" "${is_pr}" "${state_reason}" 2>/dev/null || true
}

# Number of a merged pull request that already resolved this issue on the
# repository's default branch, else empty. GitHub keeps the closing pull
# requests linked after an issue is reopened, so a reopened issue can be told
# apart from one that still needs work: its change is already in the base
# branch. `closedByPullRequestsReferences` also lists open PRs that merely
# reference the issue, so only merged nodes whose base is the default branch
# count. Args: owner repo number default_branch
gh_api_issue_merged_pr() {
  local owner="${1}" repo="${2}" number="${3}" default_branch="${4:-}"
  local query json
  query="query(\$owner: String!, \$repo: String!, \$number: Int!) { repository(owner: \$owner, name: \$repo) { issue(number: \$number) { closedByPullRequestsReferences(first: 20) { nodes { number merged baseRefName } } } } }"
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    json="$(gh_api_read_line)"
  else
    json="$(gh_api_graphql "${query}" -F owner="${owner}" -F repo="${repo}" -F number="${number}")" || return 0
  fi
  # Nodes are flat objects ({number, merged, baseRefName}), so a brace-bounded
  # match cannot cross into a sibling node. Field order is not assumed.
  BASE_REF="${default_branch}" perl -0777 -ne '
    while (/\{([^{}]*)\}/g) {
      my $node = $1;
      next unless $node =~ /"merged"\s*:\s*true/;
      next unless $node =~ /"number"\s*:\s*(\d+)/;
      my $number = $1;
      if ($ENV{BASE_REF} ne "") {
        next unless $node =~ /"baseRefName"\s*:\s*"([^"]*)"/ && $1 eq $ENV{BASE_REF};
      }
      print "$number\n";
      last;
    }
  ' <<<"${json}" 2>/dev/null || true
}

# Repo default branch info. Output: default_branch|default_oid
gh_api_get_repo() {
  local owner="${1}" repo="${2}" json
  local query="query(\$owner: String!, \$repo: String!) { repository(owner: \$owner, name: \$repo) { defaultBranchRef { name, target { oid } } } }"
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    json="$(gh_api_read_line)"
  else
    json="$(gh_api_graphql "${query}" -F owner="${owner}" -F repo="${repo}")"
  fi

  local branch oid
  branch="$(gh_api_json_str "${json}" "name")"
  oid="$(gh_api_json_str "${json}" "oid")"
  printf '%s|%s\n' "${branch}" "${oid}" 2>/dev/null || true
}

# PR state summary for resume.
# Output: number|state|title_b64|body_b64|isDraft|mergeable|mergeStateStatus|reviewDecision|head|base|headRefOid|linkedIssue
# (title_b64 / body_b64 hold JSON-decoded text, just like gh_api_fetch_issue.)
gh_api_fetch_pr_state() {
  local owner="${1}" repo="${2}" number="${3}" json
  local query
  query="query { repository(owner: \"$(gh_api_escape "${owner}")\", name: \"$(gh_api_escape "${repo}")\") { pullRequest(number: ${number}) { number, state, title, body, isDraft, mergeable, mergeStateStatus, reviewDecision, headRefName, baseRefName, headRefOid, closingIssuesReferences(first: 5) { nodes { number } } } } }"
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    json="$(gh_api_read_line)"
  else
    json="$(gh_api_graphql "${query}")" || return 1
  fi

  local state title body is_draft mergeable mss decision head base head_oid linked
  state="$(gh_api_json_str "${json}" "state")"
  title="$(gh_api_json_str "${json}" "title")"
  body="$(gh_api_json_str "${json}" "body")"
  is_draft="$(sed -n 's/.*"isDraft"[[:space:]]*:[[:space:]]*\(true\|false\).*/\1/p' <<<"${json}")"
  is_draft="${is_draft%%$'\n'*}"
  mergeable="$(gh_api_json_str "${json}" "mergeable")"
  mss="$(gh_api_json_str "${json}" "mergeStateStatus")"
  decision="$(gh_api_json_str "${json}" "reviewDecision")"
  head="$(gh_api_json_str "${json}" "headRefName")"
  base="$(gh_api_json_str "${json}" "baseRefName")"
  head_oid="$(gh_api_json_str "${json}" "headRefOid")"
  # Only count numbers inside closingIssuesReferences' nodes, never the PR itself.
  local refs_part
  refs_part="$(sed -n 's/.*"closingIssuesReferences".*"nodes":[[:space:]]*\(\[[^]]*\]\).*/\1/p' <<<"${json}")"
  linked="$(gh_api_json_num "${refs_part}" "number")"

  # A failed or empty API response used to produce a full line of blank fields,
  # which resume_pr read as an OPEN PR with an empty head and then tried to
  # check out (git fetch origin "" fetched HEAD, git checkout -B "" "origin/"
  # died with exit 128). Refuse to report a PR state without its essential
  # fields so callers can stop with a clear error instead.
  if [[ -z "${state}" || -z "${head}" ]]; then
    echo "ERROR: PR #${number} state is unreadable (state='${state}', head='${head}')." >&2
    return 1
  fi

  printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
    "${number}" "${state}" "$(gh_api_b64 "${title}")" "$(gh_api_b64 "${body}")" \
    "${is_draft}" "${mergeable}" "${mss}" "${decision}" "${head}" "${base}" "${head_oid}" "${linked}" 2>/dev/null || true
}

# Workflows whose checks the driver must not treat as a constraint. Both of
# them attach a check run to the PR head commit while they are still running,
# and neither can finish while this driver run is alive:
#   - "Issue auto-drive" is the driver's own run: counting it makes the driver
#     wait for itself before it can do anything.
#   - "Owner-approved auto-merge" merges the PR only once every other check on
#     the approved head commit is green - this driver's run included - so
#     counting it here deadlocks the two against each other. Neither check can
#     ever pass, the driver burns its whole time budget in poll_conditions and
#     the merge job fails on its own check timeout (issue #115). Each side
#     waits for CI only: the merge job skips the driver by workflow name the
#     same way the driver skips the merge job here.
# A run a maintainer cancelled (or that timed out) also stays on the head commit
# as a failure no code change can ever fix, so both are left out of the
# aggregate entirely. Comma separated; empty disables the filter.
# `-` (not `:-`) so an explicitly empty value really disables the filter: the
# caller has to be able to turn it off from the environment alone.
CONAHCNUJ_OWN_WORKFLOWS="${CONAHCNUJ_OWN_WORKFLOWS-Issue auto-drive,Owner-approved auto-merge}"

# Aggregate a statusCheckRollup payload (stdin) into SUCCESS / PENDING /
# FAILURE, leaving out the checks that belong to the workflows named in $1 and
# the issue driver's own job (see below).
# Precedence follows GitHub's own rollup: a failing check beats a pending one,
# and NEUTRAL / SKIPPED count as success.
# A payload that carries no context list (an older response, or one that could
# not be enumerated) cannot be filtered, so its own aggregate "state" is trusted
# as-is; an empty result means "no checks at all", which the caller reads as
# SUCCESS.
gh_api_rollup_state() {
  local skip="${1:-}" json contexts node type state status conclusion workflow check_name result="" pending="false"

  json="$(gh_api_read_line)"
  if [[ "${json}" != *'"contexts"'* ]]; then
    gh_api_json_str "${json}" "state"
    return 0
  fi
  # More contexts than one page holds: the aggregate would be computed from an
  # incomplete list, so trust the rollup's own state instead of guessing.
  if grep '"contexts":{"nodes":\[.*\],"pageInfo":{"hasNextPage":true}' <<<"${json}" >/dev/null; then
    gh_api_json_str "${json}" "state"
    return 0
  fi
  # Every context is a flat object, so the only "},{" inside the array separates
  # two of them: splitting there yields one context per line.
  contexts="$(sed -n 's/.*"contexts":{"nodes":[[:space:]]*\(\[[^]]*\]\).*/\1/p' <<<"${json}")"
  while IFS= read -r node; do
    [[ -n "${node}" ]] || continue
    type="$(gh_api_json_str "${node}" "__typename")"
    case "${type}" in
      StatusContext)
        state="$(gh_api_json_str "${node}" "state")"
        case "${state}" in
          SUCCESS) ;;
          PENDING|EXPECTED) pending="true" ;;
          "") pending="true" ;;
          *) result="FAILURE" ;;
        esac
        ;;
      CheckRun)
        # A check run that belongs to one of the skipped workflows is left out of
        # the aggregate entirely: neither its pending nor its failed state may
        # gate the run that is doing the polling.
        workflow="$(sed -n 's/.*"workflow":{"name":"\([^"]*\)".*/\1/p' <<<"${node}")"
        # The issue driver keeps the same job name ("Attempt to resolve issue")
        # whether it runs in this repository or as a reusable workflow called by
        # another repository. A reusable workflow's check run is reported under
        # the caller's workflow name, though, so the workflow-name filter below
        # misses it (or the run has no workflow attribution at all: checkSuite
        # null). Exclude it by job name too so a cross-repo run does not wait
        # for itself. Only the fields before checkSuite hold the check's own
        # name; matching the whole node would pick up the nested workflow name
        # instead. Gated on a non-empty skip list so an explicitly disabled
        # filter stays disabled.
        if [[ -n "${skip}" ]]; then
          check_name="$(gh_api_json_str "${node%%\"checkSuite\"*}" "name")"
          case "${check_name}" in
            *"Attempt to resolve issue"*) continue ;;
            # The auto-merge job keeps the same called job name ("enable")
            # whether it runs in this repository or as a reusable workflow
            # called by another repository. Its check run is reported under the
            # caller's workflow name and prefixed with the caller's job name, so
            # the workflow-name filter below misses it. Exclude it by job name
            # too, so a cross-repo run does not wait for the merge job that is
            # itself waiting for this run (issue #574).
            *enable) continue ;;
          esac
        fi
        if [[ -n "${workflow}" && ",${skip}," == *",${workflow},"* ]]; then
          continue
        fi
        status="$(gh_api_json_str "${node}" "status")"
        if [[ "${status}" != "COMPLETED" ]]; then
          pending="true"
          continue
        fi
        conclusion="$(gh_api_json_str "${node}" "conclusion")"
        case "${conclusion}" in
          SUCCESS|NEUTRAL|SKIPPED) ;;
          "") pending="true" ;;
          null) pending="true" ;;
          *) result="FAILURE" ;;
        esac
        ;;
      *)
        # Not a member we know how to read: wait rather than call it green.
        pending="true"
        ;;
    esac
  done < <(printf '%s\n' "${contexts}" 2>/dev/null | sed 's/},{/}\n{/g' || true)

  if [[ "${result}" == "FAILURE" ]]; then
    printf '%s\n' "FAILURE" 2>/dev/null || true
  elif [[ "${pending}" == "true" ]]; then
    printf '%s\n' "PENDING" 2>/dev/null || true
  else
    printf '%s\n' "SUCCESS" 2>/dev/null || true
  fi
}

# Non-reviewer merge constraints. Output: checks_state|mergeable|mergeStateStatus|state
# checks_state is SUCCESS when there is no status check on the head commit, and
# the checks of the workflows in CONAHCNUJ_OWN_WORKFLOWS (the driver's own run
# and the merge job that waits for it) never count against the run that is
# polling. state is the PR state, so the caller can tell "still open" from
# "merged/closed while we waited"; it is empty when the payload does not carry
# it, which the caller reads as unknown (keep polling).
# Exits non-zero when the conditions could not be read at all, so the caller
# retries instead of mistaking a failed call for an empty (passing) PR.
gh_api_fetch_pr_conditions() {
  local owner="${1}" repo="${2}" number="${3}" json
  local query
  query="query { repository(owner: \"$(gh_api_escape "${owner}")\", name: \"$(gh_api_escape "${repo}")\") { pullRequest(number: ${number}) { mergeable, mergeStateStatus, state, commits(last: 1) { nodes { commit { statusCheckRollup { state, contexts(first: 100) { nodes { __typename, ... on CheckRun { name, status, conclusion, checkSuite { workflowRun { workflow { name } } } }, ... on StatusContext { context, state } }, pageInfo { hasNextPage } } } } } } } } }"
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    json="$(gh_api_read_line)"
    # An exhausted/empty mock line stands for a failed read the same way an
    # empty real response would: report it, do not hand back an empty payload.
    if [[ -z "${json}" ]]; then
      echo "ERROR: could not read the merge conditions of PR #${number}." >&2
      return 1
    fi
  elif ! json="$(gh_api_graphql "${query}")"; then
    # A failed read is not an empty PR: the caller must be able to tell a
    # transient API error (retry) from a payload that truly says "no checks"
    # (SUCCESS). Returning an empty value here let poll_conditions coerce the
    # failure to SUCCESS and assume MERGEABLE, so a run whose conditions call
    # had just errored reported the constraints as passing (issue #253).
    echo "ERROR: could not read the merge conditions of PR #${number}." >&2
    return 1
  fi

  local state mergeable mss pr_state
  state="$(gh_api_rollup_state "${CONAHCNUJ_OWN_WORKFLOWS}" <<<"${json}")"
  if [[ -z "${state}" ]]; then
    state="SUCCESS"
  fi
  mergeable="$(gh_api_json_str "${json}" "mergeable")"
  mss="$(gh_api_json_str "${json}" "mergeStateStatus")"
  # The PR's own state, anchored to the field right after mergeStateStatus:
  # statusCheckRollup has a "state" of its own and a bare key match would pick
  # up that aggregate instead (fields come back in query order).
  pr_state="$(sed -n 's/.*"mergeStateStatus"[[:space:]]*:[[:space:]]*"[^"]*",[[:space:]]*"state"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' <<<"${json}")"
  pr_state="${pr_state%%$'\n'*}"
  printf '%s|%s|%s|%s\n' "${state}" "${mergeable}" "${mss}" "${pr_state}" 2>/dev/null || true
}

# Review status + raw payload.
# Output: decision|payload_b64  (payload = raw GraphQL response; feed it to
# gh_api_review_summary to turn it into readable feedback text).
gh_api_fetch_reviews() {
  local owner="${1}" repo="${2}" number="${3}" json
  local query
  query="query { repository(owner: \"$(gh_api_escape "${owner}")\", name: \"$(gh_api_escape "${repo}")\") { pullRequest(number: ${number}) { reviewDecision, reviews(last: 25) { nodes { state, body, author { login } } }, comments(last: 25) { nodes { body, author { login } } }, reviewThreads(first: 50) { nodes { isResolved, comments(first: 10) { nodes { databaseId, body, author { login } } } } } } } }"
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    json="$(gh_api_read_line)"
  else
    json="$(gh_api_graphql "${query}")"
  fi

  local decision
  decision="$(gh_api_json_str "${json}" "reviewDecision")"
  printf '%s|%s\n' "${decision}" "$(gh_api_b64 "${json}")" 2>/dev/null || true
}

# Turn a raw reviews GraphQL payload (stdin) into readable feedback text.
# Only unresolved review threads are passed: resolved conversations and stale
# review/comment bodies are noise that confuse the agent, so they are dropped
# here. The fingerprint still uses the full payload to detect new feedback.
gh_api_review_summary() {
  local json
  json="$(cat)"

  if command -v node >/dev/null 2>&1; then
    node -e '
      let data = "";
      process.stdin.on("data", c => data += c);
      process.stdin.on("end", () => {
        try {
          const obj = JSON.parse(data);
          const pr = (obj && obj.data && obj.data.repository && obj.data.repository.pullRequest) || {};
          const decision = pr.reviewDecision;
          console.log("reviewDecision: " + (decision == null ? "NONE" : decision));
          const threads = (pr.reviewThreads && pr.reviewThreads.nodes) || [];
          const unresolved = threads.filter(t => !t.isResolved);
          let printedHeader = false;
          for (const t of unresolved) {
            const comments = (t.comments && t.comments.nodes) || [];
            // Surface every unresolved thread, including ones the bot has
            // already answered: instead of posting a duplicate reply there, the
            // bot edits its latest comment. The last comment author tells the
            // agent which action applies.
            if (!printedHeader) { console.log("REVIEW THREADS (unresolved):"); printedHeader = true; }
            for (const c of comments) {
              const id = c.databaseId;
              const author = (c.author && c.author.login) || "unknown";
              let body = c.body;
              if (body === undefined || body === null || body === "") body = "(no body)";

              const esc = JSON.stringify(String(body)).slice(1, -1);
              if (id !== undefined && id !== null) {
                console.log("- [comment " + id + " by " + author + "] " + esc);
              } else {
                console.log("- " + esc);
              }
            }
          }
          const resolvedCount = threads.filter(t => t.isResolved).length;
          if (resolvedCount > 0) {
            console.log("Hidden (resolved) conversations: " + resolvedCount + " — already settled; hidden conversations are resolved (treat hidden conversations as resolved).");
          }
        } catch (e) {
        }
      });
    ' <<<"${json}" 2>/dev/null || true
    return 0
  fi

  local decision
  decision="$(gh_api_json_str "${json}" "reviewDecision")"
  # Mirror the node path's representation of a missing decision so the two
  # code paths agree regardless of whether node is available.
  if [[ "${decision}" == "null" || -z "${decision}" ]]; then
    printf 'reviewDecision: NONE\n' 2>/dev/null || true
  else
    printf 'reviewDecision: %s\n' "${decision}" 2>/dev/null || true
  fi

  local fmt
  fmt="$(gh_api_format_unresolved_threads "${json}")"
  if [[ -n "${fmt}" ]]; then
    echo "REVIEW THREADS (unresolved):" 2>/dev/null || true
    printf '%s\n' "${fmt}" 2>/dev/null || true
  fi
  local resolved_count
  resolved_count="$(printf '%s' "${json}" | grep -oE '"isResolved"[[:space:]]*:[[:space:]]*true' | wc -l | tr -d '[:space:]')" || true
  resolved_count="${resolved_count:-0}"
  [[ "${resolved_count}" =~ ^[0-9]+$ ]] || resolved_count=0
  if [[ "${resolved_count}" -gt 0 ]]; then
    printf 'Hidden (resolved) conversations: %s — already settled; hidden conversations are resolved (treat hidden conversations as resolved).\n' "${resolved_count}" 2>/dev/null || true
  fi
}
gh_api_unresolved_threads() {
  local json
  json="$(cat)"
  gh_api_format_unresolved_threads "${json}"
}

# Shared formatter for the two callers above: walk each unresolved thread and
# print every comment with the numeric id a reply would target. Comments that
# carry no id (an older/parsed-down payload) still print their body.
gh_api_format_unresolved_threads() {
  local json="${1}"
  local decision
  decision="$(gh_api_json_str "${json}" "reviewDecision")"
  if command -v node >/dev/null 2>&1; then
    node -e '
      let data = "";
      process.stdin.on("data", c => data += c);
      process.stdin.on("end", () => {
        try {
          const obj = JSON.parse(data);
          const pr = (((obj || {}).data || {}).repository || {}).pullRequest || {};
          const nodes = (pr.reviewThreads && pr.reviewThreads.nodes) || [];
          for (const t of nodes) {
            if (t.isResolved) continue;
            const comments = (t.comments && t.comments.nodes) || [];
            // Surface every unresolved thread, including ones the bot has
            // already answered (the bot edits its latest comment instead of
            // posting a duplicate reply).
            for (const c of comments) {
              const id = c.databaseId;
              const author = (c.author && c.author.login) || "unknown";
              let body = c.body;
              if (body === undefined || body === null || body === "") body = "(no body)";
              const esc = JSON.stringify(String(body)).slice(1, -1);
              if (id !== undefined && id !== null) {
                console.log("- [comment " + id + " by " + author + "] " + esc);
              } else {
                console.log("- " + esc);
              }
            }
          }
        } catch (e) {
        }
      });
    ' <<<"${json}" 2>/dev/null || true
    return 0
  fi

  local threads_part tn
  threads_part="$(sed -n 's/.*"reviewThreads"[[:space:]]*:[[:space:]]*{"nodes"[[:space:]]*:[[:space:]]*\(.*\)/\1/p' <<<"${json}")"

  while IFS= read -r tn; do
    [[ -z "${tn}" ]] && continue
    local cn cid ca cb printed="false"
    while IFS= read -r cn; do
      [[ -z "${cn}" ]] && continue
      cid="$(gh_api_json_num "${cn}" "databaseId")"
      ca="$(gh_api_json_str "${cn}" "login")"
      cb="$(gh_api_json_str "${cn}" "body")"
      [[ -n "${cb}" ]] || cb="(no body)"
      printed="true"
      if [[ -n "${cid}" ]]; then
        printf -- '- [comment %s by %s] %s\n' "${cid}" "${ca:-unknown}" "${cb}" 2>/dev/null || break
      else
        printf -- '- %s\n' "${cb}" 2>/dev/null || break
      fi
    done < <(grep -oE '\{[[:space:]]*"databaseId"[[:space:]]*:[[:space:]]*[0-9]+[[:space:]]*,[[:space:]]*"body"[[:space:]]*:[[:space:]]*"[^"]*"[[:space:]]*,[[:space:]]*"author"[[:space:]]*:[[:space:]]*\{[[:space:]]*"login"[[:space:]]*:[[:space:]]*"[^"]*"[[:space:]]*\}[[:space:]]*\}' <<<"${tn}" || true)
    if [[ "${printed}" != "true" ]]; then
      local bn
      while IFS= read -r bn; do
        [[ -z "${bn}" ]] && continue
        printf -- '- %s\n' "${bn}" 2>/dev/null || break
      done < <(grep -oE '"body":"[^"]*"' <<<"${tn}" 2>/dev/null | sed 's/"body":"//; s/"$//' 2>/dev/null || true)
    fi
  done < <(
    if command -v perl >/dev/null 2>&1; then
      perl -0777 -ne 'while (/\{"isResolved"\s*:\s*false\s*,\s*"comments"\s*:\s*\{"nodes"\s*:\s*\[.*?\]\}\}/gs) { print "$&\n" }' <<<"${threads_part}" 2>/dev/null || true
    else
      grep -oE '\{"isResolved"[[:space:]]*:[[:space:]]*false[[:space:]]*,[[:space:]]*"comments"[[:space:]]*:[[:space:]]*\{"nodes"[[:space:]]*:[[:space:]]*\[[^]]*\]' <<<"${threads_part}" 2>/dev/null || true
    fi
  )
}
gh_api_review_fingerprint() {
  local raw="${1}" matches="" decision=""
  decision="$(gh_api_json_str "${raw}" "reviewDecision")"
  # Resolution state itself is not feedback: a thread being marked resolved
  # must not look like new reviewer input, so drop the isResolved tokens. The
  # thread's comments still hash, which keeps a later resolution from
  # changing the fingerprint (no spurious round).
  local self_bot
  self_bot="$(gh_api_self_bot_login)"
  matches="$(grep -oE '\{"state":"[^"]*","body":"[^"]*","author":\{"login":"[^"]*"\}|\{"databaseId":[0-9]+,"body":"[^"]*","author":\{"login":"[^"]*"\}|\{"body":"[^"]*","author":\{"login":"[^"]*"\}|\{"body":"[^"]*"' <<<"${raw}" 2>/dev/null | grep -vF "\"login\":\"${self_bot}\"" 2>/dev/null || true)"
  if [[ -z "${matches}" ]]; then
    # Only a decision that means "do work now" counts as feedback on its own;
    # REVIEW_REQUIRED / empty just mean "waiting for reviewers".
    if [[ "${decision}" != "CHANGES_REQUESTED" && "${decision}" != "COMMENTED" ]]; then
      return 0
    fi
  fi
  local hash
  hash="$(printf '%s%s' "${matches}" "${decision}" 2>/dev/null | sort -u 2>/dev/null | cksum 2>/dev/null | cut -d' ' -f1 2>/dev/null || true)"
  printf '%s\n' "${hash}" 2>/dev/null || true
}

# Find the open PR whose head is <branch>. Output: PR number (empty if none).
gh_api_find_pr_by_head() {
  local owner="${1}" repo="${2}" branch="${3}" json
  local query="query(\$owner: String!, \$repo: String!, \$branch: String!) { repository(owner: \$owner, name: \$repo) { pullRequests(headRefName: \$branch, states: [OPEN], first: 1) { nodes { number } } } }"
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    json="$(gh_api_read_line)"
  else
    json="$(gh_api_graphql "${query}" -F owner="${owner}" -F repo="${repo}" -F branch="${branch}")"
  fi
  gh_api_json_num "${json}" "number"
}

# Find any PR (open/closed/merged) whose head is <branch>.
# Output: "<number>|<state>" (empty if none). Used to avoid head-branch collisions.
gh_api_find_pr_by_head_any() {
  local owner="${1}" repo="${2}" branch="${3}" json
  local query="query(\$owner: String!, \$repo: String!, \$branch: String!) { repository(owner: \$owner, name: \$repo) { pullRequests(headRefName: \$branch, first: 10) { nodes { number state } } } }"
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    json="$(gh_api_read_line)"
  else
    json="$(gh_api_graphql "${query}" -F owner="${owner}" -F repo="${repo}" -F branch="${branch}")"
  fi
  local num state
  num="$(gh_api_json_num "${json}" "number")"
  state="$(gh_api_json_str "${json}" "state")"
  if [[ -n "${num}" && -n "${state}" ]]; then
    printf '%s|%s\n' "${num}" "${state}" 2>/dev/null || true
  fi
}

# Whether the App installation behind the current token can reach a repository.
# An installation token only sees the repositories selected for the installation;
# for any other repository every write (branch ref, commit, pull request) comes
# back FORBIDDEN, so a run that targets one cannot succeed no matter which model
# works on it. Prints "yes", "no", or "unknown" (the API could not be read), so
# the caller can treat only a definite "no" as fatal. The list is paginated:
# "all repositories" installations can expose many pages. Args: owner repo
gh_api_installation_repo_access() {
  local owner="${1}" repo="${2}"
  local full="${owner}/${repo}"
  local page=1 per_page=100 total json
  while :; do
    if ! json="$(gh_api_call GET "${GH_APP_API_BASE:-https://api.github.com}/installation/repositories?per_page=${per_page}&page=${page}")"; then
      printf 'unknown\n' 2>/dev/null || true
      return 0
    fi
    if grep -F "\"${full}\"" <<<"${json}" >/dev/null; then
      printf 'yes\n' 2>/dev/null || true
      return 0
    fi
    total="$(gh_api_json_num "${json}" "total_count")"
    if [[ -z "${total}" ]]; then
      printf 'unknown\n' 2>/dev/null || true
      return 0
    fi
    if (( page * per_page >= total )); then
      printf 'no\n' 2>/dev/null || true
      return 0
    fi
    page=$((page + 1))
    if (( page > 100 )); then
      printf 'unknown\n' 2>/dev/null || true
      return 0
    fi
  done
}

# Create a branch ref from a base OID. Args: owner repo branch base_oid
gh_api_create_branch() {
  local owner="${1}" repo="${2}" branch="${3}" base_oid="${4}"
  local body
  body="{\"ref\":\"refs/heads/$(gh_api_escape "${branch}")\",\"sha\":\"$(gh_api_escape "${base_oid}")\"}"
  gh_api_call POST "https://api.github.com/repos/${owner}/${repo}/git/refs" "${body}"
}

# Create a PR. Output: PR number. Args: owner repo title body head base [draft]
# draft=true opens the PR as a draft, which is how the driver keeps an
# unfinished issue from being presented as ready: while the coding agent's
# per-issue TODO.jsonl still has an unfinished task line, the PR is created as a
# draft and only marked ready once the file has no line (see bin/conahcnuj.sh).
# The createPullRequest mutation requires the repository node id (it rejects
# repositoryNameWithOwner), so this first resolves the id with one extra
# GraphQL query. In test mode that consumes one extra mock line.
gh_api_create_pr() {
  local owner="${1}" repo="${2}" title="${3}" body="${4}" head="${5}" base="${6}" draft="${7:-false}"
  local draft_field=""
  if [[ "${draft}" == "true" ]]; then
    draft_field=", draft: true"
  fi

  local id_query="query(\$owner: String!, \$repo: String!) { repository(owner: \$owner, name: \$repo) { id } }"
  local id_json
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    id_json="$(gh_api_read_line)"
  else
    id_json="$(gh_api_graphql "${id_query}" -F owner="${owner}" -F repo="${repo}")"
  fi
  local repo_id
  repo_id="$(gh_api_json_str "${id_json}" "id")"
  if [[ -z "${repo_id}" ]]; then
    echo "ERROR: could not resolve the repository id for ${owner}/${repo}." >&2
    return 1
  fi

  local query
  query="mutation { createPullRequest(input: { repositoryId: \"$(gh_api_escape "${repo_id}")\", headRefName: \"$(gh_api_escape "${head}")\", baseRefName: \"$(gh_api_escape "${base}")\", title: \"$(gh_api_escape "${title}")\", body: \"$(gh_api_escape "${body}")\"${draft_field} }) { pullRequest { number } } }"

  local json
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    json="$(gh_api_read_line)"
  else
    json="$(gh_api_graphql "${query}")"
  fi
  gh_api_json_num "${json}" "number"
}

# Mark a draft PR ready for review, the undo of creating it as a draft. The REST
# endpoint (POST /repos/{owner}/{repo}/pulls/{number}/ready_for_review) returns
# 404 for installation (GitHub App) tokens, so this goes through the
# markPullRequestReadyForReview GraphQL mutation, which needs the PR node id
# (resolved with one extra query). Args: owner repo pr
gh_api_ready_pr() {
  local owner="${1}" repo="${2}" number="${3}" id_json pr_id query
  local id_query
  id_query="query { repository(owner: \"$(gh_api_escape "${owner}")\", name: \"$(gh_api_escape "${repo}")\") { pullRequest(number: ${number}) { id } } }"
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    id_json="$(gh_api_read_line)"
  else
    id_json="$(gh_api_graphql "${id_query}")"
  fi
  pr_id="$(gh_api_json_str "${id_json}" "id")"
  if [[ -z "${pr_id}" ]]; then
    echo "ERROR: could not resolve the node id of PR #${number} to mark it ready for review." >&2
    return 1
  fi
  query="mutation { markPullRequestReadyForReview(input: {pullRequestId: \"$(gh_api_escape "${pr_id}")\"}) { pullRequest { isDraft } } }"
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    gh_api_read_line >/dev/null
  else
    gh_api_graphql "${query}" >/dev/null
  fi
}

# Convert a PR back to draft. There is no REST endpoint for this, so it goes
# through the convertPullRequestToDraft GraphQL mutation, which needs the PR
# node id (resolved with one extra query). Args: owner repo pr
gh_api_convert_pr_to_draft() {
  local owner="${1}" repo="${2}" number="${3}" id_json pr_id query
  local id_query
  id_query="query { repository(owner: \"$(gh_api_escape "${owner}")\", name: \"$(gh_api_escape "${repo}")\") { pullRequest(number: ${number}) { id } } }"
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    id_json="$(gh_api_read_line)"
  else
    id_json="$(gh_api_graphql "${id_query}")"
  fi
  pr_id="$(gh_api_json_str "${id_json}" "id")"
  if [[ -z "${pr_id}" ]]; then
    echo "ERROR: could not resolve the node id of PR #${number} to convert it to a draft." >&2
    return 1
  fi
  query="mutation { convertPullRequestToDraft(input: {pullRequestId: \"$(gh_api_escape "${pr_id}")\"}) { pullRequest { isDraft } } }"
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    gh_api_read_line >/dev/null
  else
    gh_api_graphql "${query}" >/dev/null
  fi
}

# Update a PR's body so it stays in sync with the linked issue. Args: owner repo pr body
# (Discards the updated PR JSON; the response must not leak into the caller's stdout.)
gh_api_update_pr() {
  local owner="${1}" repo="${2}" number="${3}" body="${4}"
  local payload
  payload="{\"body\":\"$(gh_api_escape "${body}")\"}"
  gh_api_call PATCH "https://api.github.com/repos/${owner}/${repo}/pulls/${number}" "${payload}" >/dev/null
}

# Close a pull request without merging it (used when the run ends because no
# code change is needed, so an empty early draft PR must not stay open).
# Args: owner repo pr
gh_api_close_pr() {
  local owner="${1}" repo="${2}" number="${3}"
  gh_api_call PATCH "https://api.github.com/repos/${owner}/${repo}/pulls/${number}" '{"state":"closed"}' >/dev/null
}

# Request review on a PR. Args: owner repo pr [reviewer]
# A named reviewer assigns the request to that account; omitting it asks for
# review without naming anyone.
gh_api_request_review() {
  local owner="${1}" repo="${2}" number="${3}" reviewer="${4:-}"
  local body
  if [[ -n "${reviewer}" ]]; then
    body="{\"reviewers\":[\"$(gh_api_escape "${reviewer}")\"]}"
  else
    body='{"reviewers":[]}'
  fi
  gh_api_call POST "https://api.github.com/repos/${owner}/${repo}/pulls/${number}/requested_reviewers" "${body}"
}

# The reviewers GitHub currently has requested on a PR, one per line (nothing
# when nobody is asked; a team slug is written "team:<slug>"). Non-zero exit when
# the PR could not be read at all, so the caller can tell "GitHub says nobody is
# asked" from "I could not look" — only the first is proof that a hand-off was
# lost. The request endpoint answers with a status alone, and a status is not
# proof: a transport error or a 5xx that arrives after GitHub has already
# recorded the request reads exactly like a refusal (issue #134, where the driver
# died with "could not request review" on a PR that did carry a
# review_requested event). Reading the PR back tells the two apart, so a
# hand-off GitHub accepted is never retried into a duplicate or reported as lost.
gh_api_requested_reviewers() {
  local owner="${1}" repo="${2}" number="${3}" json logins teams
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    json="$(gh_api_read_line)"
  else
    json="$(gh_api_call GET "https://api.github.com/repos/${owner}/${repo}/pulls/${number}/requested_reviewers")" || return 1
  fi
  # The payload is {"users":[…],"teams":[…]}: a user object carries a "login" and
  # a team object a "slug". Both are a hand-off to a human, so both are reported;
  # a team-only request read as "nobody was asked" would fail a run on a PR
  # GitHub had already asked. This is the one REST payload in this file, so the
  # separator has to be read the way REST actually answers: pretty-printed, with
  # a space after the colon ("login": "x"), unlike the compact GraphQL payloads
  # and the one-line mock tape. A compact-only pattern finds nothing in a real
  # response, so the read-back reported "nobody was asked" on a PR GitHub had
  # already recorded a request on and the driver kept dying on the hand-off
  # (issue #136: PR #687 carried reviewRequests=[conahcnuj] and the run still
  # exited 1 with "could not request review").
  logins="$(grep -oE '"login"[[:space:]]*:[[:space:]]*"[^"]*"' <<<"${json}" 2>/dev/null |
    sed 's/^"login"[[:space:]]*:[[:space:]]*"//; s/"$//' 2>/dev/null || true)"
  teams="$(grep -oE '"slug"[[:space:]]*:[[:space:]]*"[^"]*"' <<<"${json}" 2>/dev/null |
    sed 's/^"slug"[[:space:]]*:[[:space:]]*"//; s/"$//; s/^/team:/' 2>/dev/null || true)"
  if [[ -n "${logins}" ]]; then
    printf '%s\n' "${logins}" 2>/dev/null || true
  fi
  if [[ -n "${teams}" ]]; then
    printf '%s\n' "${teams}" 2>/dev/null || true
  fi
  return 0
}

# Administrators (collaborators with admin permission) of a repository, one login
# per line. Used to pick a human reviewer for repositories whose owner is not a
# user (e.g. an organisation), where requesting review from the owner itself
# fails with "Reviews may only be requested from collaborators". Args: owner repo
gh_api_repo_admins() {
  local owner="${1}" repo="${2}" json
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    json="$(gh_api_read_line)"
  else
    json="$(gh_api_call GET "https://api.github.com/repos/${owner}/${repo}/collaborators?permission=admin")" || return 1
  fi
  grep -oE '"login"[[:space:]]*:[[:space:]]*"[^"]*"' <<<"${json}" 2>/dev/null |
    sed 's/^"login"[[:space:]]*:[[:space:]]*"//; s/"$//' 2>/dev/null || true
}

# Post a PR/issue comment. Args: owner repo number body  (output: comment id)
gh_api_post_comment() {
  local owner="${1}" repo="${2}" number="${3}" body="${4}"
  local payload
  payload="{\"body\":\"$(gh_api_escape "${body}")\"}"
  local json
  json="$(gh_api_call POST "https://api.github.com/repos/${owner}/${repo}/issues/${number}/comments" "${payload}")"
  gh_api_json_num "${json}" "id"
}

# Build a JSON array of label strings from a comma-separated list.
gh_api_labels_json() {
  local input="${1}" IFS=,
  local -a parts=()
  read -ra parts <<< "${input}"
  local out="["
  local first=1 p
  for p in "${parts[@]}"; do
    p="$(sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' <<<"${p}")"
    [[ -z "${p}" ]] && continue
    if [[ "${first}" == "1" ]]; then
      first=0
    else
      out="${out},"
    fi
    out="${out}\"$(gh_api_escape "${p}")\""
  done
  out="${out}]"
  printf '%s' "${out}" 2>/dev/null || true
}

# Create an issue. Args: owner repo title body [labels] [draft].
# draft=true creates the issue as a draft (GitHub issue draft). Used for
# driver bug reports so a failure report does not land as a published issue.
gh_api_create_issue() {
  local owner="${1}" repo="${2}" title="${3}" body="${4}"
  shift 4 2>/dev/null || true
  local labels_input="" draft="false"
  local arg
  for arg in "$@"; do
    if [[ "${arg}" == "true" || "${arg}" == "false" ]]; then
      # A bare boolean is the draft flag (labels are never just true/false).
      draft="${arg}"
    elif [[ -n "${arg}" ]]; then
      if [[ -z "${labels_input}" ]]; then
        labels_input="${arg}"
      else
        labels_input="${labels_input},${arg}"
      fi
    fi
  done
  local draft_field=""
  if [[ "${draft}" == "true" ]]; then
    draft_field=",\"draft\":true"
  fi
  local payload
  if [[ -n "${labels_input}" ]]; then
    local labels_json
    if [[ "${labels_input}" == \[* ]]; then
      labels_json="${labels_input}"
    else
      labels_json="$(gh_api_labels_json "${labels_input}")"
    fi
    payload="{\"title\":\"$(gh_api_escape "${title}")\",\"body\":\"$(gh_api_escape "${body}")\",\"labels\":${labels_json}${draft_field}}"
  else
    payload="{\"title\":\"$(gh_api_escape "${title}")\",\"body\":\"$(gh_api_escape "${body}")\"${draft_field}}"
  fi
  local json
  json="$(gh_api_call POST "https://api.github.com/repos/${owner}/${repo}/issues" "${payload}")"
  local num
  num="$(gh_api_json_num "${json}" "number")"
  # If the API rejected a draft issue (repo issues do not support draft), retry
  # without the draft field so the bug report is never lost over an unsupported
  # field.
  if [[ -z "${num}" && "${draft}" == "true" ]]; then
    local payload_no_draft
    if [[ -n "${labels_input}" ]]; then
      local labels_json
      if [[ "${labels_input}" == \[* ]]; then
        labels_json="${labels_input}"
      else
        labels_json="$(gh_api_labels_json "${labels_input}")"
      fi
      payload_no_draft="{\"title\":\"$(gh_api_escape "${title}")\",\"body\":\"$(gh_api_escape "${body}")\",\"labels\":${labels_json}}"
    else
      payload_no_draft="{\"title\":\"$(gh_api_escape "${title}")\",\"body\":\"$(gh_api_escape "${body}")\"}"
    fi
    json="$(gh_api_call POST "https://api.github.com/repos/${owner}/${repo}/issues" "${payload_no_draft}")"
    num="$(gh_api_json_num "${json}" "number")"
  fi
  printf '%s\n' "${num}" 2>/dev/null || true
}

# Merge a PR (SQUASH). Args: owner repo pr  (output: true/false)
gh_api_merge_pr() {
  local owner="${1}" repo="${2}" pr_number="${3}"
  local id_query="query(\$owner: String!, \$repo: String!, \$number: Int!) { repository(owner: \$owner, name: \$repo) { pullRequest(number: \$number) { id } } }"
  local pr_id
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    pr_id="PR_ID_PLACEHOLDER"
    gh_api_read_line >/dev/null || true
  else
    local id_json
    id_json="$(gh_api_graphql "${id_query}" -F owner="${owner}" -F repo="${repo}" -F number="${pr_number}")"
    pr_id="$(gh_api_json_str "${id_json}" "id")"
  fi

  local query
  query="mutation { mergePullRequest(input: { pullRequestId: \"$(gh_api_escape "${pr_id}")\", mergeMethod: SQUASH }) { pullRequest { merged } } }"
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    gh_api_read_line >/dev/null || true
  else
    gh_api_graphql "${query}" >/dev/null
  fi
}
# Ask GitHub to merge the base branch into a PR's head branch, creating a
# verified merge commit on the remote (PUT /repos/{owner}/{repo}/pulls/{pr}/
# update-branch). Used to clear phantom conflicts that git reports as clean
# locally but GitHub reports as CONFLICTING. Output: none. Return 0 on success.
gh_api_update_pr_branch() {
  local owner="${1}" repo="${2}" pr_number="${3}"
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    gh_api_read_line >/dev/null || true
    return 0
  fi
  local url="https://api.github.com/repos/${owner}/${repo}/pulls/${pr_number}/update-branch"
  local code
  gh_api_call PUT "${url}" '{}' >/dev/null 2>&1 || true
  code="${GH_API_LAST_HTTP_CODE:-}"
  case "${code}" in
    200|201|202|204) return 0 ;;
    *) return 1 ;;
  esac
}
