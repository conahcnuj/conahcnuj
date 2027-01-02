#!/usr/bin/env bash
# conahcnuj - issue-driven autonomous development driver.
#
# Resolves a GitHub issue (or resumes a pull request) end-to-end. The coding
# agent's part is the change in the working tree and the answers it writes in
# review threads; the driver creates the branch, the commit, the push, the pull
# request and the review request. The agent labels its work: it writes the commit
# message (.commit-msg) and may choose the feature branch name (.branch-name;
# when the agent leaves none out, the driver picks one). A PR number given on
# the command line is detected and resumed automatically:
#   1. checks out the latest default branch and implements the issue with
#      opencode (handing the same session and working tree to another model
#      when one fails), committing only with the agent's .commit-msg
#   2. opens a PR, then verifies the non-reviewer constraints (mergeability
#      first, then CI checks) and fixes whatever fails. Only after they pass
#      does it ask the repository owner for review, so a human is handed a PR
#      whose branch already merges and whose CI is green, not one that might
#      still break. That hand-off to a human is the last thing a run owes the
#      PR, so the driver exits then; an already APPROVED PR exits earlier as
#      "ready to merge". Never auto-merges. The request is retried once, and
#      the PR is read back before a hand-off is called lost; only a PR that
#      GitHub says has nobody asked fails the run, while a hand-off that cannot
#      be verified at all ends the run with a warning (issues #134 / #139).
#   3. when the run was resumed with review feedback (comments / requested
#      changes / unresolved review threads), addresses it first, before waiting
#      on the non-reviewer constraints: a PR with open threads cannot reach
#      those constraints until the threads are answered, so polling first only
#      stalls (#219). It pushes a Verified commit, re-requests review (the agent
#      answers the reviewer in the thread itself, so the driver posts no reply
#      of its own), re-verifies the non-reviewer constraints and exits
#   4. on an abnormal exit (timeout, no model completed the work, unexpected
#      errors) automatically files a bug report issue in the repository so a
#      run the driver could not resolve is never silently lost. The report
#      carries the tail of the run's console output as a detailed error log.
#      A run in which every model round died on an environment/quota failure
#      is not a driver defect, so it exits non-zero without filing a report.
#
# Usage: conahcnuj <issue-or-pr-number>
#
# Environment overrides (all optional):
#   CONAHCNUJ_REPO           owner/repo when no origin remote is available
#   CONAHCNUJ_DRIVER_REPO    owner/repo where abnormal-exit bug reports are
#                            filed (default: conahcnuj/conahcnuj). Override
#                            only when the driver itself has moved.
#   CONAHCNUJ_MAX_SECONDS    overall time budget (default: 259200 = 72 h)
#   CONAHCNUJ_HANDOFF_RETRY_SECONDS  pause before the single review-request
#                            retry (default: 15 s; 0 disables the pause)
#   CONAHCNUJ_BRANCH_FETCH_RETRY_PAUSE  pause between the retries of a
#                            just-created branch's fetch (default: 2 s; 0
#                            disables the pause)
#   CONAHCNUJ_API_RETRY_PAUSE  pause between retries of a GitHub API call that
#                            failed at the transport layer with no HTTP
#                            response (default: 2 s; 0 disables the pause)
#   CONAHCNUJ_POLL_CONDITIONS_MIN/MAX  rate-limited poll window (default 15/60 s)
#   CONAHCNUJ_COMMIT_MODEL   Co-Authored-By trailer value; when unset, the
#                            driver uses the plugin label (provider
#                            (model/effort)) or builds the same shape from
#                            the model id it recorded
#   CONAHCNUJ_OPENCODE_LOG_LEVEL  opencode --log-level for the run
#                            (default: WARN; DEBUG to debug a failing model)
#   CONAHCNUJ_CONTEXT_FILES  space-separated checkout files whose contents are
#                            collected into the prompt alongside the issue
#                            (default: empty; sends none unless listed)
#   CONAHCNUJ_RATE_LIMIT_WATCH_SECONDS  poll interval of the rate-limit
#                            watchdog that stops a round when the provider
#                            reports a rate limit (default: 1 s)
#   CONAHCNUJ_LOOP_REPEAT_LIMIT  consecutive identical tool calls that stop a
#                            round stuck in a no-progress loop (default: 6;
#                            0 disables)
#   CONAHCNUJ_COMMIT_GRACE_SECONDS  seconds after the agent's commit lands
#                            before stopping a session that did not end on
#                            its own (default: 5; negative disables)
#
# Polling honours GitHub rate limits: API retries wait on Retry-After /
# X-RateLimit-Reset headers (lib/rate-limit.sh), and poll loops sleep with
# jitter within their configured windows.

# opencode's JSON events are formatted as they arrive (lib/opencode-render.sh,
# one context header per block) onto stderr, so the console output stays
# readable and the bug report above carries that text. The formatter clips
# nothing: every line the model wrote and every line a command printed reaches
# the log.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Offline runs mock each subsystem through that library's own test flag
# (GH_API_TEST_MODE for the GitHub API, OPENCODE_TEST_MODE for opencode); there
# is no driver-wide mode to switch on. When the API is mocked there is no remote
# to commit, branch or verify against, so those steps stay local and API retries
# are not waited on.
# In GitHub Actions (or with an explicit opt-in) the run ends as soon as the
# PR has been handed to the reviewer: waiting for a human approval is not
# realistic in CI, and the pull_request_review trigger starts the next run.
CI_MODE="false"
case "${GITHUB_ACTIONS:-}" in true|1) CI_MODE="true" ;; esac
case "${CONAHCNUJ_GITHUB_ACTIONS:-}" in true|1) CI_MODE="true" ;; esac
case "${CONAHCNUJ_CI:-}" in true|1) CI_MODE="true" ;; esac

MAX_DURATION="${CONAHCNUJ_MAX_SECONDS:-259200}"
POLL_CONDITIONS_MIN="${CONAHCNUJ_POLL_CONDITIONS_MIN:-15}"
POLL_CONDITIONS_MAX="${CONAHCNUJ_POLL_CONDITIONS_MAX:-60}"
START_TIME="$(date +%s)"
# Snapshot a caller-supplied trailer value. apply_driver_commit_model exports
# CONAHCNUJ_COMMIT_MODEL for api-commit.sh, so a later commit must not treat
# that export as a new explicit override.
USER_COMMIT_MODEL="${CONAHCNUJ_COMMIT_MODEL:-}"

# shellcheck source=lib/rate-limit.sh
. "${HERE}/../lib/rate-limit.sh"
# shellcheck source=lib/gh-api.sh
. "${HERE}/../lib/gh-api.sh"
# shellcheck source=lib/opencode.sh
. "${HERE}/../lib/opencode.sh"

# Export the App installation token as GH_TOKEN/GITHUB_TOKEN so `gh` (and any
# subprocess, including the coding agent) authenticates as the App instead of
# an ambient/stale token: that is what makes `gh auth status` succeed
# (issue #964). Drop any ambient value when no token can be issued, mirroring
# the plugin, so a stale token cannot survive.
_driver_token="$(gh_api_get_token 2>/dev/null || true)"
if [[ -n "${_driver_token}" ]]; then
  export GH_TOKEN="${_driver_token}"
  export GITHUB_TOKEN="${_driver_token}"
else
  unset GH_TOKEN GITHUB_TOKEN
fi
unset _driver_token

if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
  # Offline tests must not sleep.
  rate_limit_poll_sleep() { :; }
fi

# Marker file so the PR body sync below runs at most once per driver process.
# A file (not a shell variable) because ensure_pr runs in a command-substitution
# subshell whose variable assignments would not survive back to the caller.
# Lazy existence is not enough (mktemp creates an empty file), so the marker is
# a "1" written into the file. Lives outside the work tree so it is never picked
# up by `git add -A`.
PR_BODY_SYNCED_FILE="${PR_BODY_SYNCED_FILE:-$(mktemp)}"

# Whether the last request_review_from_owner call could confirm the reviewer
# assignment. log_review_handoff words its final line after it, so the run log
# never claims a review request the run could not verify.
REVIEW_HANDOFF_CONFIRMED="true"

# What collect_initial_context gathered for this run (unresolved review threads
# of a resumed PR, the orientation files of the checkout). The issue / PR body
# is always in the prompt by itself; this is the rest of the deterministically
# collectable material, set once per run after the branch checkout and handed
# to every fresh prompt through implement().
COLLECTED_CONTEXT=""

# Why the last poll_conditions call failed: "conflict" when the PR branch has a
# merge conflict with its base branch, "checks" for a failing CI check, empty
# when the constraints pass or are still being waited on. The constraints phase
# reads it to tell the agent what to fix: a conflict needs the base branch
# merged and resolved, not a generic "fix CI" round (#355).
CONSTRAINT_FAILURE=""

# Where the driver remembers models a round proved to be permanently gone
# (deprecated, removed, unavailable). The default is a file committed to the
# repository so the knowledge survives across runs -- including a fresh CI
# checkout that has none of the last run's process state. A run reads it before
# every round and appends to it when a round proves a model is gone, so a dead
# model is never tried (nor logged) again (#209). Overridable for tests and for
# a driver installed away from its repository.
MISSING_MODELS_FILE="${CONAHCNUJ_MISSING_MODELS_FILE:-${HERE}/../gh-app/missing-models}"

# Models a round has shown to be permanently gone, space-separated (loaded from
# MISSING_MODELS_FILE and extended at runtime). Consulted before every round.
OPENCODE_DEAD_MODELS=""

# True once the per-process PR body sync has already run.
pr_body_synced() {
  [[ "$(cat "${PR_BODY_SYNCED_FILE}" 2>/dev/null || true)" == "1" ]]
}
pr_body_mark_synced() {
  printf '1\n' > "${PR_BODY_SYNCED_FILE}"
}

# Login of this driver's bot account (e.g. "conahcnuj[bot]"), used to tell the
# bot's own in-thread replies apart from feedback posted by anyone else (a
# human reviewer or another bot). Resolved from CONAHCNUJ_BOT_LOGIN, then
# APP_SLUG (env or gh-app/app.env), then a default matching this repository.
conahcnuj_self_bot_login() {
  gh_api_self_bot_login
}

# --- Windows relaunch -------------------------------------------------------

# The configured Git Bash: environment override > gh-app/app.env > the
# committed app.env.example. A placeholder means "not configured", so fall
# back to the standard Git for Windows location, like setup-git.sh does.
driver_bash_exe() {
  local env_file line
  if [[ -n "${BASH_EXE:-}" ]]; then
    printf '%s\n' "${BASH_EXE}"
    return 0
  fi
  env_file="${GH_APP_DIR:-${HERE}/../gh-app}/app.env"
  if [[ ! -f "${env_file}" ]]; then
    env_file="${HERE}/../gh-app/app.env.example"
  fi
  if [[ -f "${env_file}" ]]; then
    line="$(sed -n 's/^[[:space:]]*BASH_EXE[[:space:]]*=[[:space:]]*"\([^"]*\)"[[:space:]]*$/\1/p' "${env_file}" | head -1)"
    if [[ -n "${line}" && "${line}" != "<your-bash-exe>" ]]; then
      printf '%s\n' "${line}"
      return 0
    fi
  fi
  printf '%s\n' "C:/Program Files/Git/bin/bash.exe"
}

# True when the driver must re-launch itself under the configured Git Bash.
# On Windows, `bash conahcnuj <n>` from PowerShell can resolve to WSL bash,
# where the MSYS-style PRIVATE_KEY_PATH (/c/Users/...) and the Windows git
# credential helper do not exist, so the driver cannot load the private key
# (issue #31). Skipped when already running Git Bash (MSYSTEM), when not under
# WSL, or when the configured bash cannot be reached from WSL.
driver_needs_relaunch() {
  [[ -z "${MSYSTEM:-}" ]] || return 1
  [[ -n "${WSL_DISTRO_NAME:-}" ]] || return 1
  command -v wslpath >/dev/null 2>&1 || return 1
  local bash_exe bash_mnt
  bash_exe="$(driver_bash_exe)"
  bash_mnt="$(wslpath -u "${bash_exe}" 2>/dev/null || true)"
  if [[ -z "${bash_mnt}" || ! -x "${bash_mnt}" ]]; then
    echo "WARNING: BASH_EXE ${bash_exe} is not reachable from WSL; continuing (paths may not resolve)." >&2
    return 1
  fi
  # Existence/executable-bit alone is not enough under WSL: a Windows binary
  # (Git Bash) may be present on a /mnt mount yet fail to run because WSL
  # interop is unavailable (Exec format error). Probe an actual invocation so
  # we fall back to running under WSL instead of crashing on relaunch.
  if ! "${bash_mnt}" -c 'exit 0' >/dev/null 2>&1; then
    echo "WARNING: BASH_EXE ${bash_exe} cannot be executed from WSL (interop unavailable); continuing under WSL." >&2
    return 1
  fi
  return 0
}

# Re-run the driver under the configured Git Bash so every helper (the
# /c/... private key path, the Windows credential helper, opencode) sees the
# path space it was written for. Passes the script back to Git Bash as a
# Windows path (wslpath -m) and keeps the original arguments.
#
# Git Bash runs as a child, not via exec: the Windows console delivers Ctrl-C
# to this WSL shell (the process PowerShell started), while an exec'd interop
# process no longer reliably receives that interrupt, so Ctrl-C looked
# ineffective (issue #203). Staying alive lets us pass the cancellation on.
# A non-interactive async child ignores SIGINT, so TERM is what stops it.
driver_relaunch() {
  local bash_exe bash_mnt self self_win child rc
  bash_exe="$(driver_bash_exe)"
  bash_mnt="$(wslpath -u "${bash_exe}")"
  self="${0}"
  if [[ "${self}" != /* && "${self}" != */* ]]; then
    self="$(command -v "${self}" 2>/dev/null || true)"
  fi
  if [[ -z "${self}" ]]; then
    echo "WARNING: could not resolve \$0 (${0}) to relaunch; continuing under WSL." >&2
    return 1
  fi
  self_win="$(wslpath -m "${self}" 2>/dev/null || true)"
  if [[ -z "${self_win}" ]]; then
    echo "WARNING: could not convert \${0} (${self}) to a Windows path; continuing under WSL." >&2
    return 1
  fi
  # Forward driver-relevant environment variables across the WSL -> Git Bash
  # boundary: WSL interop only passes variables listed in WSLENV, so without
  # this the re-launched process loses overrides like CONAHCNUJ_REPO (issue
  # #309-era env propagation).
  local wslenv_add=""
  local v
  for v in $(compgen -e); do
    case "${v}" in
      CONAHCNUJ_ORIG_PWD_WIN) continue ;;
      PATH|HOME|USER|SHELL|TERM|LANG|LC_*|PWD|OLDPWD|SHLVL|_) continue ;;
    esac
    if [[ -n "${!v:-}" ]]; then
      wslenv_add="${wslenv_add:+${wslenv_add}:}${v}"
    fi
  done
  # Preserve the caller's working directory across the WSL -> Git Bash boundary.
  local orig_pwd_win
  orig_pwd_win="$(wslpath -m "${PWD}")"
  export CONAHCNUJ_ORIG_PWD_WIN="${orig_pwd_win}"
  wslenv_add="${wslenv_add:+${wslenv_add}:}CONAHCNUJ_ORIG_PWD_WIN"
  if [[ -n "${wslenv_add}" ]]; then
    export WSLENV="${WSLENV:+${WSLENV}:}${wslenv_add}"
  fi
  echo "Re-launching under ${bash_exe} so the GitHub App paths resolve." >&2
  "${bash_mnt}" "${self_win}" "$@" &
  child=$!
  trap 'kill -TERM "${child}" 2>/dev/null || true' INT TERM
  rc=0
  wait "${child}" || rc=$?
  # The wait above may return early because it was interrupted by the signal
  # that triggered the trap, even though the child is still running its own
  # trap. Reap the child here so an interrupt actually waits for it to finish
  # (otherwise the caller can clean up (e.g. delete temp files) before the
  # child's trap has written its marker, racing the test/report).
  for ((i=0; i<100; i++)); do
    kill -0 "${child}" 2>/dev/null || break
    sleep 0.1
  done
  wait "${child}" 2>/dev/null || true
  trap - INT TERM
  exit "${rc}"
}

# --- helpers ----------------------------------------------------------------

repo_detect() {
  if [[ -n "${CONAHCNUJ_REPO:-}" ]]; then
    printf '%s\n' "${CONAHCNUJ_REPO}"
    return 0
  fi
  local url
  url="$(git remote get-url origin 2>/dev/null || true)"
  if [[ -z "${url}" ]]; then
    echo "ERROR: cannot auto-detect owner/repo. Run inside a git work tree with an 'origin' remote, or set CONAHCNUJ_REPO=owner/repo." >&2
    exit 1
  fi
  printf '%s' "${url}" | sed -E 's#.*github\.com[:/]##; s#\.git$##'
}

# Fail fast when the run's target repository (CONAHCNUJ_REPO) and the local
# origin remote point at different GitHub repositories. The feature branch is
# created through the API on the target, while fetches and Verified commits go
# through origin: when the two disagree, the fetch of the fresh branch fails
# ("couldn't find remote ref") or, worse, the commits land in origin's
# repository instead of the target's (issue #309's root cause). The reusable
# workflow aligns origin with the target for a cross-repository call by checking
# the target out separately; this guard catches a stale workflow pin or a
# hand-rolled CONAHCNUJ_REPO override before any work is lost. Non-GitHub
# origins (offline tests use local paths) are skipped. Args: target
verify_repo_alignment() {
  local target="${1}" url owner_repo
  [[ -n "${target}" ]] || return 0
  url="$(git remote get-url origin 2>/dev/null || true)"
  case "${url}" in
    *github.com*) ;;
    *) return 0 ;;
  esac
  owner_repo="$(printf '%s' "${url}" | sed -E 's#.*github\.com[:/]##; s#\.git$##')"
  if [[ "${owner_repo}" != "${target}" ]]; then
    echo "ERROR: origin points at ${owner_repo} but this run targets ${target}." >&2
    echo " The feature branch would be created on ${target} while fetches and" >&2
    echo "       Verified commits go through origin (${owner_repo}), acting on the" >&2
    echo "       wrong repository. Update the caller's workflow pin to a commit that" >&2
    echo "       checks the target out separately, or run the driver from a clone of" >&2
    echo "       ${target}." >&2
    exit 1
  fi
}

# Fail fast when the GitHub App installation cannot reach the target repository.
# An installation token only sees the repositories selected for the
# installation; for any other repository GitHub rejects branch and pull-request
# creation with FORBIDDEN. The run used to discover that only after creating the
# branch and the empty initial commit, then spend a whole implementation round
# and file a misleading "no model completed" bug report (#841). The installation
# is the source of truth, so this stops before the bug-report trap like the
# alignment guard: the clear error is the report. An unreadable answer is not
# fatal (the run may still work), so only a definite "not in the installation"
# stops it. Args: target (owner/repo)
verify_app_repo_access() {
  local target="${1}" owner repo access
  [[ -n "${target}" ]] || return 0
  owner="${target%%/*}"
  repo="${target#*/}"
  access="$(gh_api_installation_repo_access "${owner}" "${repo}")"
  case "${access}" in
    no)
      echo "ERROR: the GitHub App installation cannot access ${target}." >&2
      echo "       The App is installed on the account but not on this repository" >&2
      echo "       (or it was removed from the installation's selected repositories)," >&2
      echo "       so the feature branch and pull request cannot be created (GitHub" >&2
      echo "       answers FORBIDDEN). Install the App on ${target} with Contents and" >&2
      echo "       Pull requests write access, then re-run." >&2
      exit 1
      ;;
    unknown)
      echo "WARNING: could not confirm the App installation can access ${target}; continuing." >&2
      ;;
  esac
}

verify_opencode_environment() {
  if ! opencode_environment_ok; then
    echo "       The coding-agent backend (opencode) is not usable, so there is" >&2
    echo "       nothing for the driver to run. Install or repair opencode and" >&2
    echo "       confirm \`opencode models\` lists at least one model, then re-run." >&2
    exit 1
  fi
  return 0
}

# True when the overall time budget is exhausted. Split out from check_timeout
# so drive() can word the exhaustion differently once the PR is with the
# reviewer: running out of time while waiting for a human is not a driver
# failure, so that run ends cleanly instead of filing a bug report.
time_budget_exhausted() {
  local now elapsed
  now="$(date +%s)"
  elapsed=$((now - START_TIME))
  [[ ${elapsed} -ge ${MAX_DURATION} ]]
}

check_timeout() {
  if time_budget_exhausted; then
    echo "ERROR: time budget (${MAX_DURATION}s) exhausted while waiting. Exiting." >&2
    exit 1
  fi
}

# True when the working tree holds real changes. The coding agent's
# .commit-msg and .branch-name are metadata, not code changes, so they are
# ignored: a model that writes nothing but a commit message or a branch name
# must not count as having produced work.
workdir_changed() {
  local dir="${1}" changes
  changes="$(git -C "${dir}" status --porcelain 2>/dev/null | grep -v '\.commit-msg' | grep -v '\.branch-name' || true)"
  [[ -n "${changes}" ]]
}

# Whether the per-issue progress file TODO.jsonl still has outstanding tasks.
# The driver owns the file's lifecycle: it creates the initial placeholder
# (as the commit anchor for the early draft PR), keys the PR's draft state on
# it, removes the empty file (if the agent left one) before hand-off and requests review. The coding
# agent only keeps the task lines current -- it adds/removes entries and
# empties the file (removes every line) once the issue is resolved, but does
# not create or delete the file itself. Its
# lifetime is the issue's, so the driver keys the PR's draft state on it: while
# the file has any line the PR is a draft and is never handed to the reviewer,
# which is what keeps an unfinished issue from being presented as a non-draft
# (ready) pull request.
# True when TODO.jsonl carries at least one unfinished task line. Blank lines
# (and a file that does not exist) do not count as outstanding work: an empty
# or whitespace-only progress file is "done" and is removed before hand-off.
todo_task_count() {
  [[ -f "TODO.jsonl" ]] || { printf '0'; return 0; }
  local count
  count="$(grep -c '[^[:space:]]' "TODO.jsonl" 2>/dev/null)" || count=0
  printf '%s' "${count}"
}

todo_present() {
  [[ -f "TODO.jsonl" ]] || return 1
  [[ "$(todo_task_count)" -gt 0 ]] || return 1
  # The initial placeholder TODO.jsonl only keeps the PR a draft while no real
  # work has landed; once the branch carries a real change it is stale and no
  # longer blocks the hand-off (the agent may replace it with its own progress).
  if [[ -n "${INITIAL_COMMIT_OID:-}" ]] && [[ "$(git rev-parse HEAD 2>/dev/null)" != "${INITIAL_COMMIT_OID}" ]] && [[ -n "${INITIAL_TODO_CONTENT:-}" ]] && [[ "$(cat TODO.jsonl 2>/dev/null)" == "${INITIAL_TODO_CONTENT}" ]]; then
    return 1
  fi
  return 0
}

# Default-branch tip OID resolved for this run (set by start_issue / resume_pr).
# Used as a fallback when callers know only the base branch name: a stale local
# origin/<base> ref makes the diff look like the branch carries real changes
# (the base's own newer commits appear as "missing" from HEAD), which falsely
# trips the "branch already has commits" / "produced no complete work" paths
# (#1130).
DEFAULT_BRANCH_OID=""

# Resolve the base ref to compare the feature branch against. Shared by the
# commit-count helpers below so the empty-initial-commit guard and the
# skip-implement check agree on which base to use.
_branch_base_ref() {
  local default_oid="${1}" default_branch="${2}" ref
  ref="${default_oid}"
  if [[ -z "${ref}" && -n "${DEFAULT_BRANCH_OID:-}" ]]; then
    ref="${DEFAULT_BRANCH_OID}"
  fi
  if [[ -z "${ref}" ]] || ! git rev-parse --verify -q "${ref}^{commit}" >/dev/null 2>&1; then
    ref="${default_branch}"
    if [[ -n "${ref}" ]] && git rev-parse --verify -q "origin/${default_branch}" >/dev/null 2>&1; then
      ref="origin/${default_branch}"
    fi
  fi
  printf '%s' "${ref}"
}

# Number of commits on the feature branch on top of the base branch (including
# empty commits). Used to decide whether an empty initial commit is needed.
branch_commit_count() {
  local ref
  ref="$(_branch_base_ref "$@")"
  [[ -n "${ref}" ]] || { printf '0'; return 0; }
  git rev-list --count "${ref}..HEAD" 2>/dev/null || printf '0'
}

# True when the current branch already carries commits on top of the default
# branch, i.e. an earlier run already implemented the issue. Used to skip the
# model fall-through (which would otherwise keep asking every model to do work
# that is already committed) and go straight to opening the PR.
branch_has_commits() {
  local ref count
  ref="$(_branch_base_ref "$@")"
  if [[ -z "${ref}" ]]; then
    # No base to compare against: cannot tell whether HEAD already carries
    # work, so treat it as "no commits yet" (never accept a message-only
    # round on an unknown base).
    return 1
  fi
  count="$(git rev-list --count "${ref}..HEAD" 2>/dev/null || printf '0')"
  # An initial commit that only adds the TODO.jsonl progress file (no real
  # implementation) does not count as "implemented": it exists only to let a
  # draft PR be opened early, and must not make the driver skip the
  # implementation round.
  if [[ "${count}" -gt 0 ]]; then
    if ! git diff --name-only "${ref}" HEAD 2>/dev/null | grep -vE '^TODO(\..*)?$' | grep -q .; then
      return 1
    fi
    return 0
  fi
  return 1
}

# True when HEAD's diff against the base branch contains something other than
# TODO.jsonl, i.e. a real change a reviewer could review and merge. A branch
# whose commits only add/empty/remove TODO.jsonl has an empty net diff once the
# WIP progress file is removed, so there is nothing to hand to the owner.
branch_has_real_diff() {
  local ref
  ref="$(_branch_base_ref "$@")"
  [[ -n "${ref}" ]] || return 0
  # Fail open when the base ref is not a commit in this checkout (e.g. an
  # offline fixture without origin/<base>): a failed `git diff` produces no
  # output, which must never be mistaken for "branch has no code changes".
  if ! git rev-parse --verify -q "${ref}^{commit}" >/dev/null 2>&1; then
    return 0
  fi
  git diff --name-only "${ref}" HEAD 2>/dev/null | grep -vE '^TODO(\..*)?$' | grep -q .
}

# Shape a provider/model id like the plugin's label: `provider (model)`.
# Only the effort part is missing, which the driver never sees.
driver_model_value() {
  local id="${1}" provider rest
  provider="${id%%/*}"
  rest="${id#*/}"
  if [[ -n "${rest}" && "${rest}" != "${id}" ]]; then
    printf '%s (%s)' "${provider}" "${rest}"
  else
    printf '%s' "${id}"
  fi
}

# Pick the Co-Authored-By trailer value. An explicit CONAHCNUJ_COMMIT_MODEL
# wins. Otherwise use the label the OpenCode plugin wrote under os.tmpdir(), and
# fall back to the provider/model id that produced the working-tree change.
apply_driver_commit_model() {
  if [[ -n "${USER_COMMIT_MODEL}" ]]; then
    CONAHCNUJ_COMMIT_MODEL="${USER_COMMIT_MODEL}"
    export CONAHCNUJ_COMMIT_MODEL
    return 0
  fi
  CONAHCNUJ_COMMIT_MODEL=""
  if [[ -n "${CONAHCNUJ_MODEL_LABEL_FILE:-}" && -f "${CONAHCNUJ_MODEL_LABEL_FILE}" ]]; then
    local label
    label="$(head -n 1 "${CONAHCNUJ_MODEL_LABEL_FILE}" | tr -d '\r')"
    if [[ -n "${label}" ]]; then
      CONAHCNUJ_COMMIT_MODEL="${label}"
      export CONAHCNUJ_COMMIT_MODEL
      return 0
    fi
  fi
  if [[ -n "${OPENCODE_LAST_MODEL:-}" ]]; then
    CONAHCNUJ_COMMIT_MODEL="$(driver_model_value "${OPENCODE_LAST_MODEL}")"
    export CONAHCNUJ_COMMIT_MODEL
  fi
}

# Make an external text stream safe to hold in a bash variable and embed in a
# JSON string. NUL bytes are dropped (bash cannot keep them and silently drops
# them from command substitutions while corrupting the surrounding bytes), and
# invalid UTF-8 is removed too: a UTF-16 encoded file (a BOM plus NUL-separated
# ASCII) becomes invalid UTF-8 once the NULs are stripped, and a raw invalid
# byte in a title/body makes GitHub answer 400 "Problems parsing JSON", losing
# the whole API call. The same sanitizer runs for the agent's commit message
# and for the captured run log in the bug report.
sanitize_text() {
  if command -v iconv >/dev/null 2>&1; then
    iconv -c -f UTF-8 -t UTF-8 2>/dev/null || cat
  else
    # No iconv: keep ASCII and drop every other byte so the request still
    # parses. Losing non-ASCII text beats losing the API call.
    LC_ALL=C tr -d '\200-\377'
  fi
}

# Commit every working-tree change as a Verified commit, then sync the local
# branch to the remote head api-commit.sh created. The commit message always
# comes from the coding agent (.commit-msg); the driver never invents a fixed
# message, so when the agent left none out it refuses to commit. With the API
# mocked (GH_API_TEST_MODE=1) it makes a plain local commit (no network / no
# secret) so flows can be exercised offline. api-commit.sh appends the
# Co-Authored-By trailer from CONAHCNUJ_COMMIT_MODEL; the local commit adds the
# same trailer with a second -m paragraph.
commit_changes() {
  local message
  # .branch-name is metadata, never part of the implementation.
  rm -f .branch-name
  if [[ ! -f ".commit-msg" ]]; then
    echo "ERROR: the coding agent left no .commit-msg; refusing to commit with a fixed message." >&2
    return 1
  fi
  # Read the first line without letting an embedded NUL byte (which bash
  # cannot hold in a variable) trigger "ignored null byte in input" and
  # silently corrupt the surrounding UTF-8: strip NULs through a pipe, drop a
  # leading BOM, and coerce to valid UTF-8 so the message never reaches the
  # GitHub API as a malformed JSON string.
  message="$(head -n 1 .commit-msg | tr -d '\000' | sed '1s/^\xEF\xBB\xBF//' | sanitize_text)"
  message="${message%$'\r'}"
  rm -f .commit-msg
  if [[ -z "${message}" ]]; then
    echo "ERROR: .commit-msg is empty; the coding agent must write a commit message." >&2
    return 1
  fi
  echo "Using coding agent's commit message: ${message}" >&2
  git add -A
  apply_driver_commit_model
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    if [[ -n "${CONAHCNUJ_COMMIT_MODEL:-}" ]] && ! printf '%s\n' "${message}" | grep -qiE '^[[:space:]]*co-authored-by:'; then
      git -c commit.gpgsign=false commit -q -m "${message}" -m "Co-Authored-By: ${CONAHCNUJ_COMMIT_MODEL}" 2>/dev/null || echo "WARNING: nothing to commit (offline)" >&2
    else
      git -c commit.gpgsign=false commit -q -m "${message}" 2>/dev/null || echo "WARNING: nothing to commit (offline)" >&2
    fi
    return 0
  fi
  if ! bash "${HERE}/../gh-app/api-commit.sh" -m "${message}"; then
    echo "WARNING: verified commit failed; leaving changes uncommitted." >&2
    return 0
  fi
  local branch
  branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  git fetch origin "${branch}" >/dev/null 2>&1 || true
  git reset --hard "origin/${branch}" >/dev/null 2>&1 || true
}

# Remove an empty TODO.jsonl from the branch head. The progress file is
# WIP-only (issue #668): an agent that empties it but forgets to delete it must
# not merge it into main. The driver treats "no line" as done, so this is
# metadata cleanup, not implementation work, and it may use a fixed message.
remove_empty_todo() {
  [[ -f "TODO.jsonl" ]] || return 0
  # An empty / whitespace-only progress file (or the initial placeholder) is
  # WIP-only metadata: remove it so it never reaches main. An agent-managed
  # file that still carries unfinished task lines is left for the agent.
  if [[ "$(todo_task_count)" -gt 0 ]]; then
    if [[ -z "${INITIAL_TODO_CONTENT:-}" ]] || [[ "$(cat TODO.jsonl 2>/dev/null)" != "${INITIAL_TODO_CONTENT}" ]]; then
      return 0
    fi
  fi
  echo "Removing the empty TODO.jsonl so it never reaches main." >&2
  rm -f TODO.jsonl
  git add -A -- TODO.jsonl >/dev/null 2>&1 || true
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    git -c commit.gpgsign=false commit -q -m "Remove empty TODO.jsonl before hand-off" 2>/dev/null || true
    return 0
  fi
  bash "${HERE}/../gh-app/api-commit.sh" -m "Remove empty TODO.jsonl before hand-off" || echo "WARNING: could not remove the empty TODO.jsonl; continuing." >&2
}

# --- bug reporting ----------------------------------------------------------

# When the driver terminates abnormally it files a bug report issue in its own
# repository, labelled with the repository it was working on, so a failed run is
# never silently lost and the next driver invocation can pick the report up (the
# driver resolves issues).
# Best-effort only: the report must never change the exit code, never trigger
# an extra API call on a successful run, and must not recurse into another
# report (a failed report files nothing further).
BUG_REPORT_INPUT=""
# The repository the run is driving (owner/repo). Bug reports are always filed
# in the driver's own repository, but the report's "Issue/PR" line must name the
# item the run actually worked on, so a cross-repository run points at its
# target here. Set in main() once repo_detect has resolved it.
BUG_REPORT_TARGET=""
BUG_REPORTED="0"
# Set when implement() gave up because every model round died on an
# environment error (providers unreachable / credentials rejected). The bug
# report then words its opening and closing so the failure reads as the
# environment, not a driver defect (#149).
ENVIRONMENT_DOWN="0"
# Set by implement() when models finished cleanly (no failed rounds, no time
# budget exhaustion) and deliberately left the tree unchanged with no commit
# and no .commit-msg on a branch that has no implementation yet: the issue
# needs no code change, not a driver bug (#1112).
OPENCODE_NO_WORK_NEEDED="false"
# Exit code captured by the EXIT trap at runtime ($? is not preserved across a
# function call). Pre-declared so the trap string's reference is valid.
bug_exit_code=""
# Run-log capture. RUN_LOG_FILE receives a copy of the driver's stderr during
# the run so an abnormal exit can attach its tail to the bug report as a
# detailed error log; see run_log_start(). RUN_TEE_PID holds the background
# reader that copies the stream, so the EXIT trap can wait for a complete log.
RUN_LOG_FILE=""
RUN_TEE_PID=""

# Capture the driver's stderr into RUN_LOG_FILE while keeping it visible on the
# saved stderr (fd3). A FIFO feeds a background line-reader that appends each
# line to the log file synchronously; a plain `exec 2> >(tee ...)` could not
# guarantee the file is flushed by the time the EXIT trap reads it, because tee
# buffers its file output. run_log_finalize() closes the FIFO write end and
# waits for the reader so the report always sees a complete log;
# run_log_cleanup() removes the scratch files. Best-effort only: if the FIFO
# cannot be created the run continues without a capture.
run_log_start() {
  RUN_LOG_FILE="$(mktemp)"
  RUN_TEE_PID=""
  local pipe
  pipe="${RUN_LOG_FILE}.pipe"
  if ! mkfifo "${pipe}" 2>/dev/null; then
    echo "WARNING: could not create the run log FIFO; the bug report will carry no error log." >&2
    rm -f "${RUN_LOG_FILE}"
    RUN_LOG_FILE=""
    return 0
  fi
  exec 3>&2
  (
    exec 0<"${pipe}"
    while IFS= read -r line; do
      line="${line%$'\r'}"
      printf '%s\n' "${line}" >> "${RUN_LOG_FILE}" || true
      printf '%s\n' "${line}" >&3 || true
    done
  ) &
  RUN_TEE_PID=$!
  exec 2>"${pipe}"
}

# Make the captured log complete and reap the background reader: close the
# FIFO write end (fd2) so the reader sees EOF, wait for it to drain and exit,
# then restore fd2 from the saved fd3. Safe to call when no capture is active.
run_log_finalize() {
  if [[ -z "${RUN_TEE_PID:-}" ]]; then
    return 0
  fi
  exec 2>&-
  wait "${RUN_TEE_PID}" 2>/dev/null || true
  RUN_TEE_PID=""
  exec 2>&3
}

# Remove the run-log scratch files. Safe to call when no capture is active.
run_log_cleanup() {
  if [[ -n "${RUN_LOG_FILE:-}" ]]; then
    rm -f "${RUN_LOG_FILE}" "${RUN_LOG_FILE}.pipe" 2>/dev/null || true
    RUN_LOG_FILE=""
  fi
}

report_bug_title() {
  local code="${1}" input="${2:-}"
  if [[ -n "${input}" ]]; then
    printf 'conahcnuj: failed to resolve #%s (exit %s)\n' "${input}" "${code}"
  else
    printf 'conahcnuj: driver terminated abnormally (exit %s)\n' "${code}"
  fi
}

report_bug_body() {
  local code="${1}" owner="${2}" repo="${3}" input="${4:-}" branch="${5:-}" oid="${6:-}"
  local ended label log_tail log_block opener closing
  ended="$(date -u +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || true)"
  label=""
  if [[ -n "${input}" ]]; then
    # Fully-qualified so a report filed in one repository still points
    # unambiguously at the item being worked on in another one.
    label="${owner}/${repo}#${input} (invoked as \`conahcnuj ${input}\`)"
  else
    label="unknown (no issue/PR number was given; repository: ${owner}/${repo})"
  fi
  if [[ "${ENVIRONMENT_DOWN}" == "1" ]]; then
    opener="The conahcnuj driver stopped early on issue #${input}: every model round died on an environment error (provider unreachable, credentials rejected, or quota/billing exhausted), so no model ever got to work. This issue was filed automatically to record the failed run (re-run: conahcnuj ${input})."
    closing="Nothing in the log below points at a driver defect: the run's providers were unreachable, their credentials were rejected, or their quota/billing was exhausted for the whole run. Re-run the driver once its providers are usable again."
  else
    opener="The conahcnuj driver terminated abnormally and could not resolve the item it was working on. This issue was filed automatically so the driver bug can be fixed (re-run: conahcnuj ${input})."
    closing="The driver exits this way only when it is unable to finish the run; a maintainer should investigate and pick this report up."
  fi
  log_tail="$(tail -n 100 "${RUN_LOG_FILE}" 2>/dev/null | tr -d '\000' | sanitize_text)"
  if [[ -n "${log_tail}" ]]; then
    log_block="\`\`\`text
${log_tail}
\`\`\`"
  else
    log_block="_No driver output was captured before the exit._"
  fi
  cat <<EOF
${opener}

## Context

- Issue/PR: ${label}
- Branch: ${branch:-unknown}
- HEAD: ${oid:-unknown}
- Exit code: ${code} (how the conahcnuj driver process itself exited)
- Ended at: ${ended:-unknown}

## Error log

${log_block}

${closing}
EOF
}

# EXIT trap. The exit code is captured in the trap string ($? is not preserved
# inside a function call), so the report always knows why the run died; on a
# successful run (code 0) the report does nothing, so the happy-path flow tests
# need no extra tape entry. The trap must never change the exit code.
report_bug_on_exit() {
  local code="${1:-}"
  # The report is filed in the driver's own repository, but its "Issue/PR" line
  # must name the item the run was working on: a cross-repository run drives an
  # issue or PR in another repository (BUG_REPORT_TARGET), so the label has to
  # come from there and not from where the report lands. Fall back to the
  # report's repository when the target was never resolved.
  local driver_repo="${CONAHCNUJ_DRIVER_REPO:-conahcnuj/conahcnuj}"
  local owner="${driver_repo%%/*}" repo="${driver_repo#*/}" input="${BUG_REPORT_INPUT:-}"
  local label_owner="${owner}" label_repo="${repo}"
  local branch oid title body num
  if [[ -n "${BUG_REPORT_TARGET:-}" ]]; then
    label_owner="${BUG_REPORT_TARGET%%/*}"
    label_repo="${BUG_REPORT_TARGET#*/}"
  fi
  # Complete the run log (close the FIFO, reap the reader) so report_bug_body
  # sees the whole console output, then always clean up, successful run or not.
  run_log_finalize
  if [[ -z "${code}" || "${code}" == "0" || "${BUG_REPORTED}" == "1" ]]; then
    run_log_cleanup
    return 0
  fi
  # 130 (SIGINT) / 143 (SIGTERM): the user stopped the run on purpose (Ctrl-C in
  # PowerShell sends the interrupt through the WSL relaunch as a TERM). That is
  # not a driver defect, so it must not file a bug report (issue #203).
  if [[ "${code}" == "130" || "${code}" == "143" ]]; then
    echo "Interrupted (exit ${code}); not filing a bug report." >&2
    BUG_REPORTED="1"
    run_log_cleanup
    return 0
  fi
  # Every model round died on an environment/quota failure (provider
  # unreachable, credentials rejected, or quota/billing exhausted). The run
  # could not finish, but nothing points at a driver defect, so do not file a
  # bug report (the log already carries the diagnosis and re-run advice).
  if [[ "${ENVIRONMENT_DOWN}" == "1" ]]; then
    echo "Environment/quota unavailable (exit ${code}); not filing a bug report." >&2
    BUG_REPORTED="1"
    run_log_cleanup
    return 0
  fi
  if [[ -z "${owner}" || -z "${repo}" ]]; then
    echo "WARNING: abnormal exit (${code}) but no owner/repo is known; skipping the bug report." >&2
    BUG_REPORTED="1"
    run_log_cleanup
    return 0
  fi
  branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  oid="$(git rev-parse --short HEAD 2>/dev/null || true)"
  title="$(report_bug_title "${code}" "${input}")"
  body="$(report_bug_body "${code}" "${label_owner}" "${label_repo}" "${input}" "${branch}" "${oid}")"
  # Labels for the bug report issue (issue #46): always `bug`, plus an
  # environment label based on where the driver ran.
  local bug_labels="bug"
  if [[ -n "${WSL_DISTRO_NAME:-}" ]]; then
    bug_labels="${bug_labels},os/ubuntu"
  elif [[ "${OS:-}" == "Windows_NT" || "${OSTYPE:-}" == msys* || "${OSTYPE:-}" == cygwin* || "${OSTYPE:-}" == win32* ]]; then
    bug_labels="${bug_labels},os/windows"
  elif [[ "${OSTYPE:-}" == linux* ]]; then
    bug_labels="${bug_labels},os/ubuntu"
  fi
  echo "Driver exited abnormally (code ${code}); filing a bug report issue in ${owner}/${repo}." >&2
  if num="$(gh_api_create_issue "${owner}" "${repo}" "${title}" "${body}" "${bug_labels}" "true")"; then
    if [[ -n "${num}" ]]; then
      echo "Bug report issue #${num} created: https://github.com/${owner}/${repo}/issues/${num}" >&2
      BUG_REPORTED="1"
      run_log_cleanup
      return 0
    fi
  fi
  echo "WARNING: could not file a bug report issue (exit code ${code})." >&2
  BUG_REPORTED="1"
  run_log_cleanup
  return 0
}

# --- branches ---------------------------------------------------------------

issue_branch_name() {
  local num="${1}" title="${2}" slug
  slug="$(printf '%s' "${title}" | sed 's/[^a-zA-Z0-9]/-/g' | tr -s '-' | sed 's/^-//; s/-$//' | cut -c1-30)"
  [[ -n "${slug}" ]] || slug="issue"
  printf 'conahcnuj/%s-%s\n' "${num}" "${slug}"
}

# Pick the branch name to work on. GitHub only allows one PR per head branch
# (even a closed one), so a derived name that is already spent cannot host a new
# PR. Walk "<branch>", "<branch>-2", "<branch>-3", ... and take the first name
# that either has no PR at all (fresh branch) or has an OPEN PR (resume it).
next_free_branch() {
  local owner="${1}" repo="${2}" branch="${3}" cands cand info state i
  cands=("${branch}")
  for ((i = 2; i < 100; i++)); do
    cands+=("${branch}-${i}")
  done
  for cand in "${cands[@]}"; do
    info="$(gh_api_find_pr_by_head_any "${owner}" "${repo}" "${cand}")"
    if [[ -z "${info}" ]]; then
      printf '%s\n' "${cand}"
      return 0
    fi
    if [[ "${info#*|}" == "OPEN" ]]; then
      printf '%s\n' "${cand}"
      return 0
    fi
  done
  printf '%s\n' "${branch}"
}

# Drop any in-progress merge or unmerged index entries left by an interrupted
# round so a following `git checkout` can actually move HEAD. An unresolved
# conflict (MERGE_HEAD present, or "needs merge" entries in the index) makes
# `git checkout` refuse with "you need to resolve your current index first",
# which used to abort the run at the first checkout of a resumed PR (issue
# #489). The fetch has already succeeded by the time this runs, so the remote
# head is known; discarding the local conflict state loses only work that was
# never committed, which is the same fate an interrupted round already had.
clear_merge_state() {
  if git rev-parse --verify -q MERGE_HEAD >/dev/null 2>&1; then
    git merge --quit 2>/dev/null || git merge --abort 2>/dev/null || true
  fi
  git reset --hard HEAD >/dev/null 2>&1 || true
}

# Remove a leftover root TODO.jsonl that blocks a branch switch. TODO.jsonl is
# driver-managed per-issue WIP (it must never reach main) and a stale untracked
# copy left by an interrupted / different run can make the checkout refuse with
# "untracked working tree files would be overwritten by checkout: TODO.jsonl".
# The target branch's own TODO.jsonl is the authoritative one and is restored by
# the checkout, so discarding the local blocker is safe; other files are never
# touched. A tracked TODO.jsonl is not removed here.
clear_todo_blocker() {
  [[ -e "TODO.jsonl" || -L "TODO.jsonl" ]] || return 0
  if git ls-files --error-unmatch -- TODO.jsonl >/dev/null 2>&1; then
    return 0
  fi
  rm -f -- "TODO.jsonl" 2>/dev/null || true
}

# Fetch <branch> from origin and check out its head. A failed fetch stops the
# run instead of falling back to whatever origin/<branch> happens to hold: such
# a checkout "succeeds" at a stale commit, the driver then reads the branch as
# "not implemented yet" and hands a fresh implementation round to a model, which
# re-implements what is already committed and commits that second copy on top of
# the real branch head. A lost branch head is far more expensive than a stopped
# run (the stopped run files a bug report, issue #115).
checkout_branch_head() {
  local branch="${1}" out rc
  # An empty branch name makes `git fetch origin ""` silently fetch HEAD and
  # `git checkout -B "" "origin/"` die with "not a commit" (exit 128). Refuse
  # it here so a failed PR-state lookup can never reach git as an empty head.
  if [[ -z "${branch}" ]]; then
    echo "ERROR: empty branch name; refusing to fetch HEAD as a branch." >&2
    return 1
  fi
  # git's own output goes to stderr: callers capture this script's stdout, and
  # `git checkout -B <b> origin/<b>` prints "branch '<b>' set up to track ..."
  # to stdout, which would be captured as part of a branch name.
  if ! git fetch origin "${branch}" 1>&2; then
    echo "ERROR: could not fetch ${branch} from origin; refusing to work on a stale branch head." >&2
    return 1
  fi
  clear_merge_state
  out="$(git checkout -B "${branch}" "origin/${branch}" 2>&1)" && { printf '%s
' "${out}" >&2; return 0; }
  rc=$?
  if printf '%s' "${out}" | grep -q "TODO.jsonl"; then
    echo "WARNING: removing a leftover TODO.jsonl that blocks checkout of ${branch}." >&2
    clear_todo_blocker
    git checkout -B "${branch}" "origin/${branch}" 1>&2
    return 0
  fi
  printf '%s
' "${out}" >&2
  return "${rc}"
}

# Fetch a just-created feature branch, tolerating the short window between the
# ref being created through the API and the git endpoint advertising it (the
# create call returns 201 before a follow-up `git fetch` can always see the new
# ref, which used to abort the run with a bogus stale-head error). git's own
# error is printed only on the last attempt so a genuine failure is still
# explained in the run log. Returns non-zero when the ref stayed unfetchable.
# Args: branch
fetch_new_branch_ref() {
  local branch="${1}" attempt pause
  pause="${CONAHCNUJ_BRANCH_FETCH_RETRY_PAUSE:-2}"
  [[ "${GH_API_TEST_MODE:-0}" == "1" ]] && pause=0
  for attempt in 1 2 3; do
    if [[ "${attempt}" -lt 3 ]]; then
      if git fetch origin "${branch}" >/dev/null 2>&1; then
        return 0
      fi
      if [[ "${pause}" -gt 0 ]]; then
        sleep "${pause}"
      fi
    elif git fetch origin "${branch}" 1>&2; then
      return 0
    fi
  done
  return 1
}

# Check out a brand-new feature branch from the default-branch base. The branch
# was just created on the remote at ${default_oid}; that OID may not be in this
# clone yet (the clone can lag the API), so fall back to the locally known
# default branch, and finally to the current HEAD. This is only for a branch
# with no prior implementation, which is exactly what makes the fallback safe
# (see #115). Args: branch [default_branch] [default_oid]
checkout_new_branch_from_base() {
  local branch="${1}" default_branch="${2:-}" default_oid="${3:-}" base=""
  if [[ -n "${default_oid}" ]] && git rev-parse --verify -q "${default_oid}^{commit}" >/dev/null 2>&1; then
    base="${default_oid}"
  elif [[ -n "${default_branch}" ]] && git rev-parse --verify -q "origin/${default_branch}" >/dev/null 2>&1; then
    base="origin/${default_branch}"
  elif [[ -n "${default_branch}" ]] && git fetch origin "${default_branch}" 1>&2; then
    base="origin/${default_branch}"
  elif git rev-parse --verify -q "HEAD^{commit}" >/dev/null 2>&1; then
    base="HEAD"
  fi
  if [[ -z "${base}" ]]; then
    echo "ERROR: no base commit to start ${branch} from." >&2
    return 1
  fi
  clear_merge_state
  # Proactively drop a leftover TODO.jsonl; a stale copy can block the switch
  # or linger into a fresh branch (it never belongs on a new branch's base).
  clear_todo_blocker
  if ! git checkout -B "${branch}" "${base}" 1>&2; then
    echo "WARNING: removing a leftover TODO.jsonl that blocks checkout of ${branch}." >&2
    clear_todo_blocker
    git checkout -B "${branch}" "${base}" 1>&2
  fi
}

# Create (or reuse) the feature branch off the default branch and check it out.
ensure_issue_branch() {
  local owner="${1}" repo="${2}" num="${3}" title="${4}" default_branch="${5}" default_oid="${6}" branch_override="${7:-}"
  local branch
  if [[ -n "${branch_override}" ]]; then
    branch="${branch_override}"
  else
    branch="$(issue_branch_name "${num}" "${title}")"
  fi
  echo "Feature branch: ${branch} (from ${default_branch})" >&2

  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    clear_merge_state
    git checkout -B "${branch}" >/dev/null 2>&1 || git checkout -b "${branch}"
    printf '%s\n' "${branch}"
    return 0
  fi

  # This function's stdout is captured by the caller to obtain the branch
  # name, so every git command must keep its own output off stdout (checkout_branch_head
  # sends git's output to stderr).
  # Decide whether the branch exists on the remote from the remote itself,
  # not from a possibly stale local remote-tracking ref: a branch deleted on
  # the remote leaves origin/<branch> behind, and trusting it would resurrect
  # commits that no longer exist upstream (issue #115). A failed query leaves
  # the answer unknown, in which case recreating would be unsafe, so the run
  # stops with the same message as a failed fetch.
  local remote_state="unknown"
  local remote_ref=""
  if remote_ref="$(git ls-remote origin "refs/heads/${branch}" 2>/dev/null)"; then
    if [[ -n "${remote_ref}" ]]; then
      remote_state="present"
    else
      remote_state="absent"
    fi
  else
    remote_state="unknown"
  fi
  if [[ "${remote_state}" == "present" ]]; then
    # `|| return 1` rather than relying on errexit: this function runs inside a
    # command substitution, where bash does not honour it, and every command
    # after the checkout would otherwise run on the stale head.
    checkout_branch_head "${branch}" || return 1
    echo "Using existing feature branch ${branch} (resume)." >&2
  elif [[ "${remote_state}" == "unknown" ]]; then
    echo "ERROR: could not fetch ${branch} from origin; refusing to work on a stale branch head." >&2
    return 1
  else
    # Brand-new branch: create the remote ref so it can host the Verified
    # commits, then check it out. A freshly created ref is not always fetchable
    # at once, so fall back to the base commit when the create call succeeded:
    # no implementation exists on a new branch, so starting from the base loses
    # nothing (the #115 stale-head trap only applies to a branch that already
    # existed). If the creation itself failed, the branch may exist on the
    # remote under a head we cannot safely assume, so the run stops.
    local created=0
    if gh_api_create_branch "${owner}" "${repo}" "${branch}" "${default_oid}" >/dev/null 2>&1; then
      created=1
    else
      echo "WARNING: branch create returned an error for ${branch}; will try to fetch it." >&2
    fi
    if fetch_new_branch_ref "${branch}"; then
      clear_merge_state
      git checkout -B "${branch}" "origin/${branch}" 1>&2 || return 1
    elif [[ "${created}" == "1" ]]; then
      echo "WARNING: ${branch} is not fetchable right after creation; starting it from ${default_branch}." >&2
      checkout_new_branch_from_base "${branch}" "${default_branch}" "${default_oid}" || return 1
    else
      # Branch creation failed. The branch may still exist on the remote under
      # a head we cannot safely assume, in which case the run must stop; but
      # if the remote is reachable and the ref is verifiably absent, nothing
      # could have been committed on it, so starting from the base is safe and
      # avoids aborting the run on a transient create failure.
      local inner_remote_ref
      if inner_remote_ref="$(git ls-remote origin "refs/heads/${branch}" 2>/dev/null)"; then
        remote_ref="${inner_remote_ref}"
        if [[ -n "${remote_ref}" ]]; then
          echo "ERROR: could not fetch ${branch} from origin; refusing to work on a stale branch head." >&2
          return 1
        fi
        echo "WARNING: ${branch} is not fetchable right after creation; starting it from ${default_branch}." >&2
        checkout_new_branch_from_base "${branch}" "${default_branch}" "${default_oid}" || return 1
      else
        echo "ERROR: could not fetch ${branch} from origin; refusing to work on a stale branch head." >&2
        return 1
      fi
    fi
    echo "Created feature branch ${branch}." >&2
  fi
  printf '%s\n' "${branch}"
}

# Check out an existing PR's head branch (resume path).
ensure_pr_branch_head() {
  local owner="${1}" repo="${2}" head="${3}"
  if [[ -z "${head}" ]]; then
    echo "ERROR: PR head branch is empty; refusing to check out an unknown branch." >&2
    return 1
  fi
  echo "Checking out PR head branch ${head}..." >&2
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    clear_merge_state
    git checkout -B "${head}" >/dev/null 2>&1 || git checkout -b "${head}"
    return 0
  fi
  checkout_branch_head "${head}"
}

# Let the coding agent choose the feature branch. If the implementation round
# wrote .branch-name, use that name (renaming the local branch and, in real
# mode, creating the remote branch under it); otherwise keep the driver-derived
# name. A blank / malformed / already-in-use name falls back to ${current}.
# Prints the final branch name.
resolve_agent_branch_name() {
  local owner="${1}" repo="${2}" default_oid="${3}" current="${4}" want
  if [[ ! -f ".branch-name" ]]; then
    printf '%s\n' "${current}"
    return 0
  fi
  # Trim leading/trailing whitespace only; internal spaces stay and are then
  # rejected by git check-ref-format rather than silently altered.
  want="$(head -n 1 .branch-name | tr -d '\000' | sanitize_text | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  rm -f .branch-name
  if [[ -z "${want}" ]]; then
    echo "WARNING: .branch-name is empty; keeping the driver-derived branch ${current}." >&2
    printf '%s\n' "${current}"
    return 0
  fi
  if ! git check-ref-format --branch "${want}" >/dev/null 2>&1; then
    echo "WARNING: invalid branch name '${want}' in .branch-name; keeping ${current}." >&2
    printf '%s\n' "${current}"
    return 0
  fi
  if [[ "${want}" == "${current}" ]]; then
    printf '%s\n' "${current}"
    return 0
  fi
  if [[ "${GH_API_TEST_MODE:-0}" != "1" ]]; then
    if ! gh_api_create_branch "${owner}" "${repo}" "${want}" "${default_oid}" >/dev/null 2>&1; then
      echo "WARNING: could not create the remote branch ${want} (name in use?); keeping ${current}." >&2
      printf '%s\n' "${current}"
      return 0
    fi
    # The ref may not be fetchable the instant it was created; the branch is
    # brand-new, so starting it from the base loses no committed work.
    if fetch_new_branch_ref "${want}"; then
      clear_merge_state
      git checkout -B "${want}" "origin/${want}" 1>&2
    else
      echo "WARNING: ${want} is not fetchable right after creation; starting it from the base." >&2
      checkout_new_branch_from_base "${want}" "" "${default_oid}" || {
        printf '%s\n' "${current}"
        return 0
      }
    fi
  else
    clear_merge_state
    git checkout -B "${want}" >/dev/null 2>&1
  fi
  echo "Using the coding agent's feature branch: ${want}" >&2
  printf '%s\n' "${want}"
}

# --- collected context ------------------------------------------------------

# Gather the material the first model round would otherwise have to look up
# itself, so a run starts from what is already known: the review threads a
# resumed PR still has open, and the orientation files of the checkout
# (CONAHCNUJ_CONTEXT_FILES takes a space-separated list; an empty or unset
# value sends no files). Only
# deterministically collectable information goes in - the prompt labels it
# Collected context and shows it as data, never as instruction, so the agent
# contract stays the single paragraph that says how to work. Read after the
# branch checkout: the files must come from the head the agent will work on.
# Args: owner repo [pr]. Prints the sections; empty when there is nothing.
collect_initial_context() {
  local owner="${1}" repo="${2}" pr="${3:-}"
  local out="" labels="" rv payload raw threads
  if [[ -n "${pr}" ]]; then
    rv="$(gh_api_fetch_reviews "${owner}" "${repo}" "${pr}")"
    payload="$(printf '%s' "${rv}" | cut -d'|' -f2)"
    raw="$(gh_api_unb64 "${payload}")"
    threads="$(printf '%s' "${raw}" | gh_api_unresolved_threads)"
    if [[ -n "${threads}" ]]; then
      out="Unresolved review threads on PR #${pr}:
${threads}"
      labels="unresolved review threads of PR #${pr}"
    fi
    # Count the resolved (hidden) conversations so the agent knows they exist
    # and are already settled instead of re-reading them.
    local resolved_count
    resolved_count="$(printf '%s' "${raw}" | grep -oE '"isResolved"[[:space:]]*:[[:space:]]*true' | wc -l | tr -d '[:space:]')" || true
    resolved_count="${resolved_count:-0}"
    [[ "${resolved_count}" =~ ^[0-9]+$ ]] || resolved_count=0
    if [[ "${resolved_count}" -gt 0 ]]; then
      if [[ -n "${out}" ]]; then
        out="${out}
 
"
      fi
      out="${out}Hidden (resolved) conversations: ${resolved_count} — already settled; hidden conversations are resolved (treat hidden conversations as resolved)."
      labels="${labels:+${labels}, }hidden resolved conversations"
    fi
  fi

  local file_list file content
  # No colon in the expansion: an explicitly empty CONAHCNUJ_CONTEXT_FILES
  # means "collect no files at all", and an unset one now also collects no
  # files by default. Orientation files (README.md / AGENTS.md) are no longer
  # pulled in wholesale; dumping them into every prompt (and into the run log)
  # was too much noise, and the agent reads them itself when it needs them.
  # Opt in with CONAHCNUJ_CONTEXT_FILES="README.md AGENTS.md".
  file_list="${CONAHCNUJ_CONTEXT_FILES-}"
  while IFS= read -r file; do
    [[ -f "${file}" ]] || continue
    content="$(cat -- "${file}" | sed 's/[[:space:]]*$//')"
    [[ -n "${content}" ]] || continue
    if [[ -n "${out}" ]]; then
      out="${out}

"
    fi
    out="${out}${file}:
${content}"
    labels="${labels:+${labels}, }${file}"
  done < <(printf '%s\n' "${file_list}" | tr ' ' '\n')

  echo "Collected context up front: ${labels:-nothing}" >&2
  printf '%s\n' "${out}"
}

# --- implementation ---------------------------------------------------------

# Load the persistently-remembered dead models into OPENCODE_DEAD_MODELS.
# One provider/model per line; blank lines and #-comments are ignored. Additive
# and idempotent, so implement() can call it every round without duplicating.
load_missing_models() {
  [[ -f "${MISSING_MODELS_FILE}" ]] || return 0
  local line
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%%#*}"
    line="${line//[[:space:]]/}"
    [[ -n "${line}" ]] || continue
    case " ${OPENCODE_DEAD_MODELS} " in
      *" ${line} "*) ;;
      *) OPENCODE_DEAD_MODELS="${OPENCODE_DEAD_MODELS} ${line}" ;;
    esac
  done < "${MISSING_MODELS_FILE}"
}

# Whether a model is remembered as permanently gone (exact match).
is_missing_model() {
  local model="${1}"
  [[ -n "${model}" ]] || return 1
  [[ " ${OPENCODE_DEAD_MODELS} " == *" ${model} "* ]]
}

# Remember a model a round proved permanently gone: skip it for the rest of
# this process and append it to the committed list so the next run (a fresh CI
# checkout) skips it before spending a round on it (#209). Only a file that
# already exists is written to: a repository that never opted into the list
# must not have one created for it by a run. Appending to a tracked file makes
# the knowledge part of the run's own commit.
persist_missing_model() {
  local model="${1}"
  is_missing_model "${model}" || OPENCODE_DEAD_MODELS="${OPENCODE_DEAD_MODELS} ${model}"
  [[ -f "${MISSING_MODELS_FILE}" ]] || return 0
  grep -qxF "${model}" "${MISSING_MODELS_FILE}" 2>/dev/null && return 0
  printf '%s\n' "${model}" >> "${MISSING_MODELS_FILE}" 2>/dev/null || true
}

# Run opencode until one model completes the work. A failed model hands its
# session and working tree to the next model. Records tried models and handoffs.
# A model that left the tree untouched and only wrote .commit-msg is logged as
# such, because the run log is where that shows up.
#
# A round that dies on an environment error (provider unreachable, credentials
# rejected) says nothing about the model: no other model of the same provider
# can reach it either, so the provider is given up on and its remaining models
# are skipped. When every failure was environmental, the run ends with that
# diagnosis and the bug report says so, instead of blaming the driver for an
# environment that was down all along (#149).
#
# A round cut short by a provider rate limit (#155) is the opposite case: the
# provider works, its quota is just spent, so its other models stay in the pool
# and the next model is picked up immediately instead of waiting out opencode's
# retry backoff.
#
# A round that dies on account-level quota/billing exhaustion
# ("spending-limit", out of credits, OpenCode's free-tier usage limit) is
# provider-level like an environment error, not model-level and not a
# transient rate limit: every model of the same provider bills the same
# account, so the rest of that provider is skipped instead of burning a round
# per model (#276, #1072).
#
# A round that dies because the model itself is gone (deprecated, removed,
# unavailable, or not available in this region) says nothing about the provider:
# only that model is remembered as dead -- in MISSING_MODELS_FILE too, so later
# runs skip it up front instead of spending a round (and a log full of errors)
# on it (#209, #1128). Cancelled interactive requests are benign in the same
# sense: neither one is a driver defect, so a run that also hit an
# environment/quota failure diagnoses the environment rather than filing a bug
# for the driver (#1128).
#
# The base branch (4th arg) is passed only by the review-feedback round, where a
# model that answers with only a .commit-msg can be complete: the branch already
# carries the implementation, so the message (and any thread replies) is the
# whole deliverable, not a stand-in for missing work. Rounds that objectively
# need a change (a fresh branch, the TODO.jsonl gate, failing constraints) pass no
# base, so a message-only round there stays no work and still falls through to
# the other models.
implement() {
  local title="${1}" body="${2}" extra="${3:-}" workdir model previous_model="" run_failed run_timeout now wrote_message provider tree_changed model_retried head_before head_after committed round_status
  local dead_providers="" quota_providers="" failed_rounds=0 env_failed_rounds=0 quota_failed_rounds=0 benign_failed_rounds=0 ran_without_failure=0 message_only_rounds=0 clean_noop_rounds=0
  local other_failed_providers="" other_provider unexplained_other_failure
  local model_list known_skipped=""
  local base_branch="${4:-}"
  local prompt_override="${5:-}"
  local reply_round="false"
  [[ -n "${prompt_override}" ]] && reply_round="true"
  ENVIRONMENT_DOWN="0"
  OPENCODE_ROUND_SIGNAL_KILLED="false"
  OPENCODE_NO_WORK_NEEDED="false"
  workdir="$(pwd)"
  echo "Implementing with available models..." >&2
  OPENCODE_USED_MODELS=""
  OPENCODE_HANDOFFS=""
  OPENCODE_SESSION_ID=""
  load_missing_models
  model_list="$(opencode_get_models)"
  if [[ -z "${model_list//[[:space:]]/}" ]]; then
    echo "ERROR: no models available from \`opencode models\` (is opencode installed and on PATH?); cannot implement." >&2
    if [[ -n "${WSL_DISTRO_NAME:-}" ]] && ! opencode_command >/dev/null 2>&1; then
      echo "HINT: running under WSL without a runnable opencode (interop may be unavailable); run the driver under Git Bash instead: \"C:/Program Files/Git/bin/bash.exe\" conahcnuj <number>" >&2
    fi
    ENVIRONMENT_DOWN="1"
    echo "ERROR: every model round died on an environment error (provider unreachable, credentials rejected, or quota/billing exhausted; providers given up on:${dead_providers}${quota_providers}). Nothing the driver can do about that -- re-run it once its providers are usable again." >&2
    return 1
  fi
  for model in ${model_list}; do
    [[ -z "${model}" ]] && continue
    is_missing_model "${model}" && known_skipped="${known_skipped} ${model}"
  done
  [[ -n "${known_skipped}" ]] && echo "Skipping models remembered as permanently unavailable:${known_skipped}" >&2
  for model in ${model_list}; do
    [[ -z "${model}" ]] && continue
    check_timeout
    provider="${model%%/*}"
    if is_missing_model "${model}"; then
      continue
    fi
    if [[ " ${dead_providers} " == *" ${provider} "* ]]; then
      echo "Skipping ${model}: provider ${provider} already failed on an environment error, and no other of its models can change that." >&2
      continue
    fi
    if [[ " ${quota_providers} " == *" ${provider} "* ]]; then
      echo "Skipping ${model}: provider ${provider} already exhausted its quota/billing, and no other of its models can change that." >&2
      continue
    fi
    model_retried=0
    while true; do
      check_timeout
      now="$(date +%s)"
      run_timeout=$((MAX_DURATION - (now - START_TIME)))
      if (( run_timeout <= 0 )); then
        echo "Insufficient time remaining for another model round; stopping." >&2
        break 2
      fi
      if [[ -n "${OPENCODE_SESSION_ID}" && "${previous_model}" != "${model}" ]]; then
        echo "Handing off session ${OPENCODE_SESSION_ID} from ${previous_model} to ${model}." >&2
        OPENCODE_HANDOFFS="${OPENCODE_HANDOFFS}${previous_model}->${model} "
      elif [[ -n "${previous_model}" && "${previous_model}" != "${model}" && -z "${OPENCODE_SESSION_ID}" ]]; then
        echo "Session handoff was unavailable after ${previous_model}; ${model} will continue from the working tree." >&2
      fi
      run_failed="false"
      round_status=0
      head_before="$(git -C "${workdir}" rev-parse HEAD 2>/dev/null || true)"
      CONAHCNUJ_RUN_TIMEOUT_SECONDS="${run_timeout}" opencode_run "${title}" "${body}" "${workdir}" "${model}" "${extra}" "${OPENCODE_SESSION_ID}" "${previous_model}" "${COLLECTED_CONTEXT}" "${prompt_override}" || round_status=$?
      if [[ "${round_status}" -ne 0 ]]; then
        run_failed="true"
      fi
      OPENCODE_USED_MODELS="${OPENCODE_USED_MODELS}${model} "
      head_after="$(git -C "${workdir}" rev-parse HEAD 2>/dev/null || true)"
      committed="false"
      if [[ -n "${head_after}" && "${head_after}" != "${head_before}" ]]; then
        committed="true"
      fi
      wrote_message="false"
      if [[ -s "${workdir}/.commit-msg" ]]; then
        wrote_message="true"
      fi
      tree_changed="false"
      if workdir_changed "${workdir}"; then
        tree_changed="true"
      fi
      # A commit (or any other explicit completion signal) landed during the
      # round counts as finished work even when the model also triggered an
      # interactive prompt this non-interactive run could not answer (e.g. a
      # Web Search confirmation): the commit is conclusive evidence the work
      # was done, and the cancelled prompt is incidental (#964). Only a round
      # that leaves mere partial changes (no commit, no .commit-msg) is
      # treated as incomplete, so it can hand off to the next model.
      if [[ "${committed}" == "true" ]]; then
        rm -f "${workdir}/.commit-msg"
        if [[ "${OPENCODE_ROUND_COMMITTED_STOP}" == "true" ]]; then
          echo "Model ${model} completed the work and committed it; it did not end its own session, so the round was stopped." >&2
        else
          echo "Model ${model} completed the work and committed it." >&2
        fi
        OPENCODE_LAST_MODEL="${model}"
        return 0
      fi
      if [[ "${run_failed}" == "false" && "${tree_changed}" == "true" && "${wrote_message}" == "true" ]]; then
        echo "Model ${model} completed the work." >&2
        OPENCODE_LAST_MODEL="${model}"
        return 0
      fi
      if [[ "${run_failed}" == "false" && "${wrote_message}" == "true" ]] && branch_has_commits "" "${base_branch}"; then
        rm -f "${workdir}/.commit-msg"
        echo "Model ${model} wrote .commit-msg and left the tree as it was; the branch already carries the implementation, so the round is complete." >&2
        OPENCODE_LAST_MODEL="${model}"
        return 0
      fi
      # A model that changes nothing and writes no .commit-msg can still be a
      # complete round when the branch already carries the implementation: there
      # is simply nothing left to do, so the model's silence is the deliverable
      # rather than a failed round. Accepting it keeps the driver from looping
      # through every model (and eventually exhausting the time budget) on a
      # branch an earlier run already finished (#995).
      _model_real_change="false"
      if workdir_changed "${workdir}"; then
        if git -C "${workdir}" status --porcelain 2>/dev/null | grep -vE '\.commit-msg|\.branch-name|TODO\.jsonl' | grep -q .; then
          _model_real_change="true"
        fi
      fi
      if [[ "${_model_real_change}" == "false" && "${wrote_message}" == "false" && "${run_failed}" == "false" ]] && branch_has_commits "" "${base_branch}"; then
        rm -f "${workdir}/.commit-msg"
        echo "Model ${model} found the branch already implemented and made no changes; the round is complete." >&2
        OPENCODE_LAST_MODEL="${model}"
        return 0
      fi
      # Preserve .commit-msg on a time-budget exhaustion so the caller can
      # commit whatever partial work the round managed to produce before the
      # budget ran out. Removing it here (as for any other failed round) would
      # discard the agent's commit message and strand the partial change.
      if [[ "${OPENCODE_ROUND_TIME_BUDGET_EXHAUSTED}" != "true" ]]; then
        rm -f "${workdir}/.commit-msg"
      fi
      previous_model="${model}"
      if [[ "${run_failed}" == "true" ]]; then
        failed_rounds=$((failed_rounds + 1))
        if [[ "${OPENCODE_ROUND_MODEL_GONE}" == "true" ]]; then
          benign_failed_rounds=$((benign_failed_rounds + 1))
          persist_missing_model "${model}"
          echo "Model ${model} failed before completing the work: the model itself is gone (deprecated / removed / unavailable in this region); remembering it as unavailable and skipping it from now on." >&2
        elif [[ "${OPENCODE_ROUND_QUOTA_EXHAUSTED}" == "true" ]]; then
          quota_failed_rounds=$((quota_failed_rounds + 1))
          quota_providers="${quota_providers} ${provider}"
          echo "Model ${model} failed before completing the work: provider quota/billing exhausted; giving up on provider ${provider} for the rest of this run." >&2
        elif [[ "${OPENCODE_ROUND_ENVIRONMENT}" == "true" ]]; then
          env_failed_rounds=$((env_failed_rounds + 1))
          dead_providers="${dead_providers} ${provider}"
          echo "Model ${model} failed before completing the work: environment error (provider unreachable or credentials rejected); giving up on provider ${provider} for the rest of this run." >&2
        elif [[ "${OPENCODE_ROUND_RATE_LIMITED}" == "true" ]]; then
          other_failed_providers="${other_failed_providers} ${provider}"
          echo "Model ${model} hit a rate limit; trying the next model without waiting for the retry." >&2
        elif [[ "${OPENCODE_ROUND_STUCK_LOOP}" == "true" ]]; then
          benign_failed_rounds=$((benign_failed_rounds + 1))
          echo "Model ${model} got stuck repeating the same tool call with no progress; handing off to the next model." >&2
        elif [[ "${OPENCODE_ROUND_INPUT_CANCELLED}" == "true" ]]; then
          benign_failed_rounds=$((benign_failed_rounds + 1))
          echo "Model ${model} failed before completing the work: cancelled a request for input this run cannot answer; handing off to the next model." >&2
        elif [[ "${OPENCODE_ROUND_TIME_BUDGET_EXHAUSTED}" == "true" ]]; then
          echo "Model ${model} failed before completing the work: opencode exceeded the remaining driver time budget." >&2
          echo "ERROR: time budget (${MAX_DURATION}s) exhausted while waiting. Exiting." >&2
          # Let the caller commit any .commit-msg the round managed to write
          # before giving up, instead of discarding it with an immediate exit.
          return 1
        elif [[ "${round_status}" -ge 128 || "${OPENCODE_ROUND_SIGNAL_KILLED}" == "true" ]]; then
          # A signal kill (external pkill, CI timeout, ...) stops the whole run
          # as an interruption, like a TERM/INT delivered to the driver itself
          # (#203): it is not a driver defect, so there is no bug report to file.
          echo "Model ${model} failed before completing the work: opencode was terminated by a signal." >&2
          echo "ERROR: opencode was terminated by a signal. Exiting." >&2
          exit 143
        else
          other_failed_providers="${other_failed_providers} ${provider}"
          echo "Model ${model} failed before completing the work; handing off to the next model." >&2
        fi
        break
      else
        ran_without_failure=$((ran_without_failure + 1))
        if [[ "${wrote_message}" == "true" ]]; then
          message_only_rounds=$((message_only_rounds + 1))
          echo "Model ${model} left the working tree unchanged and only wrote .commit-msg; handing off to the next model." >&2
          break
        elif [[ "${tree_changed}" == "false" ]]; then
          # Decide "nothing to change" from the real diff against the live base
          # OID, not from branch_has_commits: a stale local origin/<base> ref
          # (or an initial TODO.jsonl-only commit counted as implementation)
          # makes the branch look implemented when it carries no code change,
          # turning a clean no-op round into "produced no complete work" and a
          # bogus exit 1 / bug report (#1130).
          if ! branch_has_real_diff "" "${base_branch}"; then
            # Clean tree, no commit, no .commit-msg, and no implementation on
            # the branch: the model deliberately made no code change. Give it
            # one confirmation pass, then hand off to the next model (and let
            # the post-loop check conclude "nothing to change" if every round
            # finished cleanly the same way) (#1112).
            clean_noop_rounds=$((clean_noop_rounds + 1))
            if [[ "${model_retried}" -eq 0 ]]; then
              model_retried=1
              echo "Model ${model} finished cleanly with no changes; confirming once with the same model." >&2
              continue
            fi
            echo "Model ${model} completed the work with no code changes (nothing to change)." >&2
            break
          fi
          if [[ "${model_retried}" -eq 0 ]]; then
            model_retried=1
            echo "Model ${model} produced no complete work; retrying once with the same model." >&2
            continue
          fi
          echo "Model ${model} produced no complete work." >&2
          break 2
        else
          echo "Model ${model} produced no complete work; handing off to the next model." >&2
          break
        fi
      fi
    done
  done
  # A reply round only posts review-thread replies; it may leave the tree
  # untouched and write no .commit-msg, which is still a complete round as
  # long as at least one model ran without an error.
  if [[ "${reply_round}" == "true" && "${ran_without_failure}" -gt 0 ]]; then
    return 0
  fi
  # Clean confirmation rounds with no code change on a branch that has no
  # implementation and a clean work tree: report the "nothing to change"
  # signal without the no-model-completed ERROR line (which log analyzers and
  # bug triage read as a failed run) (#1112). Rounds that failed (provider
  # error, rate limit, timeout, budget exhausted) or left changes behind do
  # not qualify and keep failing below as before.
  if [[ "${clean_noop_rounds}" -gt 0 && "${failed_rounds}" -eq 0 && "${message_only_rounds}" -eq 0 && "${OPENCODE_ROUND_TIME_BUDGET_EXHAUSTED}" != "true" ]] \
    && ! workdir_changed "${workdir}" && [[ ! -s "${workdir}/.commit-msg" ]]; then
    OPENCODE_NO_WORK_NEEDED="true"
    echo "Models finished cleanly without code changes; treating the issue as needing no code change." >&2
    return 1
  fi
  echo "ERROR: no available model completed the work (tried: ${OPENCODE_USED_MODELS:-none}; handoffs: ${OPENCODE_HANDOFFS:-none})." >&2
  # A cancelled interactive request or a model that is gone in this region is
  # not a driver defect either, but on its own it does not explain a failed run
  # (#1128's chain: Web Search cancelled -> geo-blocked model -> free-tier quota
  # exhausted). Earlier rate-limit or unclassified rounds on a provider that
  # the run then gave up on for environment/quota exhaustion are part of that
  # provider failing, not a driver defect either: in the #1144 run, big-pickle
  # and crux-alpha failed early on provider opencode, deepseek then hit the
  # account free usage limit, and every remaining model belonged to opencode
  # and was skipped -- yet counting only env/quota/benign rounds blamed a
  # driver bug. So when at least one environment/quota failure happened and
  # every non-benign failed round was on a provider given up on for
  # environment/quota reasons, diagnose the environment. Failures on a
  # provider still usable for environment/quota reasons, or a run with no
  # environment/quota failure at all, still blame the driver.
  unexplained_other_failure="false"
  for other_provider in ${other_failed_providers}; do
    if [[ " ${dead_providers} " != *" ${other_provider} "* && " ${quota_providers} " != *" ${other_provider} "* ]]; then
      unexplained_other_failure="true"
      break
    fi
  done
  if [[ "${failed_rounds}" -gt 0 && "$((env_failed_rounds + quota_failed_rounds))" -gt 0 && "${unexplained_other_failure}" == "false" ]]; then
    ENVIRONMENT_DOWN="1"
    echo "ERROR: every model round died on an environment error (provider unreachable, credentials rejected, or quota/billing exhausted; providers given up on:${dead_providers}${quota_providers}). Nothing the driver can do about that -- re-run it once its providers are usable again." >&2
    if [[ -n "${other_failed_providers}" ]]; then
      echo "Earlier rate-limit or unclassified failures on providers given up on above are part of those providers failing, not a driver defect." >&2
    elif [[ "${benign_failed_rounds}" -gt 0 ]]; then
      echo "The other rounds failed only on benign model-level conditions (cancelled interactive input, models unavailable in this environment, or a repetitive no-progress loop), which are not driver defects." >&2
    fi
  fi
  return 1
}

# --- PR lifecycle -----------------------------------------------------------

# Remove standalone closing-reference lines ("Closes #<n>", "Fixes #<n>",
# "Resolves #<n>", also comma-separated lists) from a body and collapse the
# blank lines the removal leaves behind, so the driver's own single
# "Closes #<n>" prefix is the only closing reference in the PR body (#143).
strip_closing_references() {
  printf '%s\n' "${1}" | sed -E '/^[[:space:]]*([Cc]lose[sd]?|[Ff]ix(e[sd])?|[Rr]esolve[sd]?)[[:space:]]+#[0-9]+([[:space:]]*,[[:space:]]*#[0-9]+)*[[:space:]]*$/d' | awk '/^$/{blank++; if(blank>1) next; print; next} {blank=0; print}'
}

# Reuse the open PR for this head branch, else create one. Both reuse paths keep
# the PR body derived from the linked issue ("Closes #<n>\n\n<issue body>"), so a
# PR that was created without a written body (or with a stale one) gets it set.
# The update runs at most once per driver process (PR_BODY_SYNCED_FILE) to avoid
# a PATCH on every poll iteration. Outputs PR number.
ensure_pr() {
  local owner="${1}" repo="${2}" pr="${3}" branch="${4}" base="${5}" title="${6}" body="${7}" closes="${8}" draft="${9:-false}"
  local pr_body
  # A resumed PR that is not linked to any issue must keep its body verbatim;
  # prefixing it with a bare "Closes #" would produce a malformed description.
  if [[ -n "${closes}" ]]; then
    # Trim trailing whitespace from issue body to avoid extra blank lines
    body="$(printf '%s' "${body}" | sed 's/[[:space:]]*$//')"
    # Drop closing-reference lines the issue body may already carry so the PR
    # body has exactly one "Closes #<n>" (#143).
    body="$(strip_closing_references "${body}")"
    pr_body="Closes #${closes}

${body}"
  else
    pr_body="${body}"
  fi
  if [[ -n "${pr}" ]]; then
    if [[ -n "${closes}" ]] && ! pr_body_synced; then
      echo "Syncing body of PR #${pr} with issue #${closes}." >&2
      gh_api_update_pr "${owner}" "${repo}" "${pr}" "${pr_body}"
      pr_body_mark_synced
    fi
    printf '%s\n' "${pr}"
    return 0
  fi
  local existing
  existing="$(gh_api_find_pr_by_head "${owner}" "${repo}" "${branch}")"
  if [[ -n "${existing}" ]]; then
    echo "Reusing open PR #${existing} for ${branch}." >&2
    if [[ -n "${closes}" ]] && ! pr_body_synced; then
      echo "Syncing body of PR #${existing} with issue #${closes}." >&2
      gh_api_update_pr "${owner}" "${repo}" "${existing}" "${pr_body}"
      pr_body_mark_synced
    fi
    printf '%s\n' "${existing}"
    return 0
  fi
  local num
  num="$(gh_api_create_pr "${owner}" "${repo}" "${title}" "${pr_body}" "${branch}" "${base}" "${draft}")"
  if [[ -z "${num}" ]]; then
    echo "ERROR: PR creation failed for ${branch} -> ${base}." >&2
    return 1
  fi
  if [[ "${draft}" == "true" ]]; then
    echo "Created draft PR #${num} (${branch} -> ${base}): TODO.jsonl still has unfinished tasks, so the issue is not ready to hand over." >&2
  else
    echo "Created PR #${num} (${branch} -> ${base})." >&2
  fi
  printf '%s\n' "${num}"
}

# Wait until every non-reviewer constraint (checks + mergeability) passes.
# Returns 0 when passable now, 1 when the PR needs new work. Exits when the PR
# left the open state while we were waiting: there is nothing left to drive then,
# and polling on would only end in a spurious bug report.
poll_conditions() {
  local owner="${1}" repo="${2}" pr="${3}" base="${4:-}" last_sig="${5:-}"
  CONSTRAINT_FAILURE=""
  while true; do
    check_timeout
    local cond state mergeable mss pr_state
    # A conditions call that failed is a transport problem, not a verdict on
    # the PR: retry it. Reading the failure as an empty payload used to coerce
    # the checks to SUCCESS and let the driver assume MERGEABLE, so a PR whose
    # merge state was never actually observed was reported as passing (issue
    # #253).
    if ! cond="$(gh_api_fetch_pr_conditions "${owner}" "${repo}" "${pr}")"; then
      echo "PR #${pr}: could not read constraints; retrying." >&2
      rate_limit_poll_sleep "${POLL_CONDITIONS_MIN}" "${POLL_CONDITIONS_MAX}"
      continue
    fi
    state="$(printf '%s' "${cond}" | cut -d'|' -f1)"
    mergeable="$(printf '%s' "${cond}" | cut -d'|' -f2)"
    mss="$(printf '%s' "${cond}" | cut -d'|' -f3)"
    pr_state="$(printf '%s' "${cond}" | cut -d'|' -f4)"
    echo "PR #${pr} constraints: checks=${state} mergeable=${mergeable} mergeState=${mss}" >&2
    # The auto-merge workflow merges the PR once CI is green and no longer
    # waits for this run's own check, so the PR can be merged out from under
    # the poll. Report that as the end of the road instead of looping on a PR
    # that can never become MERGEABLE again.
    case "${pr_state}" in
      MERGED)
        echo "PR #${pr} is merged while waiting; nothing left to do." >&2
        exit 0
        ;;
      CLOSED)
        echo "PR #${pr} is closed without merge while waiting; nothing left to do." >&2
        exit 0
        ;;
    esac
    if [[ "${state}" == "SUCCESS" && "${mergeable}" == "MERGEABLE" ]]; then
      CONSTRAINT_FAILURE=""
      echo "All non-reviewer constraints pass." >&2
      return 0
    fi
    if [[ "${state}" == "FAILURE" || "${state}" == "ERROR" || "${mergeable}" == "CONFLICTING" || "${mss}" == "DIRTY" ]]; then
      # A conflict is not a CI failure: the branch has to take the base
      # branch's changes and resolve them, so it gets its own reason and
      # wording (see constraint_fix_context below). DIRTY means GitHub already
      # knows the merge has conflicts, even when mergeable is not CONFLICTING
      # yet.
      if [[ "${mergeable}" == "CONFLICTING" || "${mss}" == "DIRTY" ]]; then
        # GitHub recomputes mergeability asynchronously after a push, so a
        # branch that already contains its base can still be reported as
        # CONFLICTING/DIRTY for a while. Treating that as a real conflict
        # sends the agent into another implement round that finds nothing to
        # merge and burns the time budget (issue #932). When the base is
        # already an ancestor of HEAD locally, there is no conflict to fix:
        # poll and wait for GitHub to catch up instead.
        if [[ -n "${base}" ]] && git remote get-url origin >/dev/null 2>&1; then
          # Recheck against the remote PR head, not a possibly stale local
          # HEAD: a local HEAD ahead of (or behind) the branch GitHub evaluates
          # made the driver wait for mergeability that would never arrive (#997).
          if [[ -n "${branch:-}" ]]; then
            git fetch origin "${branch}" >/dev/null 2>&1 || true
            if git rev-parse --verify "origin/${branch}" >/dev/null 2>&1; then
              git reset --hard "origin/${branch}" >/dev/null 2>&1 || true
            fi
          fi
          git fetch origin "${base}" >/dev/null 2>&1 || true
          if git rev-parse --verify "origin/${base}" >/dev/null 2>&1 && git merge-base --is-ancestor "origin/${base}" HEAD 2>/dev/null; then
            if [[ "${base_merge_waited:-false}" == "false" ]]; then
              echo "PR #${pr}: base branch '${base}' already merged locally; waiting for GitHub to recompute mergeability." >&2
              rate_limit_poll_sleep "${POLL_CONDITIONS_MIN}" "${POLL_CONDITIONS_MAX}"
              base_merge_waited="true"
              continue
            fi
            # One passive wait did not make GitHub recompute; stop waiting and
            # fall through to the active update-branch nudge below instead of
            # looping on the stale cache (#997).
            echo "PR #${pr}: base branch '${base}' still reported conflicting after a wait; asking GitHub to update the branch." >&2
          fi
          # Phantom conflict: GitHub reports CONFLICTING/DIRTY but the base
          # merges cleanly into the branch locally (usually a rename-detection
          # difference between git and GitHub's merge machinery). The branch's
          # remote ancestry lacks the base, so ask GitHub to merge the base in
          # via update-branch, which creates a verified merge commit. If that
          # succeeds, sync the working tree and wait for GitHub to recompute
          # instead of sending the agent into a conflict round that can only
          # re-push the same tree (#932).
          if git rev-parse --verify "origin/${base}" >/dev/null 2>&1 && git merge --no-commit --no-ff "origin/${base}" >/dev/null 2>&1; then
            git merge --abort >/dev/null 2>&1 || true
            echo "PR #${pr}: base branch '${base}' merges cleanly locally; asking GitHub to update the branch." >&2
            if gh_api_update_pr_branch "${owner}" "${repo}" "${pr}"; then
              local _br
              _br="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
              if [[ -n "${_br}" ]]; then
                git fetch origin "${_br}" >/dev/null 2>&1 || true
                git reset --hard "origin/${_br}" >/dev/null 2>&1 || true
              fi
              base_merge_waited="false"
              rate_limit_poll_sleep "${POLL_CONDITIONS_MIN}" "${POLL_CONDITIONS_MAX}"
              continue
            fi
            echo "PR #${pr}: GitHub could not update the branch; treating it as a real conflict." >&2
          else
            git merge --abort >/dev/null 2>&1 || true
          fi
        fi
        CONSTRAINT_FAILURE="conflict"
        echo "PR #${pr} has a merge conflict with its base branch (mergeable=${mergeable} mergeState=${mss}); the branch must be merged with the base and the conflicts resolved." >&2
      else
        CONSTRAINT_FAILURE="checks"
        echo "Constraints require changes (state=${state} mergeable=${mergeable})." >&2
      fi
      return 1
    fi
    # Anything else (checks still running, mergeable UNKNOWN, or a mergeable
    # state the API has not computed yet) is "not known to pass": keep polling
    # rather than assume the PR is mergeable. GitHub computes mergeability
    # asynchronously, so UNKNOWN is normal right after a push and resolves on a
    # later poll.
    # Before waiting, re-read the reviews: feedback that arrived while the
    # driver is polling (a bot review such as CodeQL's included) is handled in
    # this run instead of waiting for a new workflow run (#1070). Return 2 so
    # the caller goes straight back to the review-feedback phase.
    if review_feedback_arrived "${owner}" "${repo}" "${pr}" "${last_sig}"; then
      echo "PR #${pr}: new review feedback arrived while waiting on constraints; addressing it in this run." >&2
      return 2
    fi
    rate_limit_poll_sleep "${POLL_CONDITIONS_MIN}" "${POLL_CONDITIONS_MAX}"
  done
}

# Refresh the base branch a conflicting PR must be merged with. The clone's
# origin/<base> ref is a snapshot from checkout time and goes stale as the base
# branch advances through merged PRs; merging that stale ref fails to pick up
# the very changes the branch conflicts with, so the conflict looks "resolved"
# while it is not. Fetching it here means the agent's `git merge origin/<base>`
# resolves against the current base (best effort: without an origin remote, as
# in the offline tests, there is nothing to refresh). Args: base
refresh_base_branch() {
  local base="${1}"
  [[ -n "${base}" ]] || return 0
  git remote get-url origin >/dev/null 2>&1 || return 0
  if git fetch origin "${base}" >/dev/null 2>&1; then
    echo "Fetched the latest base branch '${base}' so the conflict can be resolved against it." >&2
  else
    echo "WARNING: could not fetch the base branch '${base}'; the agent must fetch it before merging." >&2
  fi
  return 0
}

# The instruction handed to the coding agent when a poll found failing
# constraints (reads CONSTRAINT_FAILURE). A merge conflict is not a CI failure:
# the branch has to take the base branch's changes and resolve every conflict,
# so say that explicitly and name both branches. A generic "fix the
# constraints" round let models commit cosmetic edits (or "resolve conflicts"
# messages) while the branch still could not merge (#355). Args: branch base
constraint_fix_context() {
  local branch="${1}" base="${2}"
  if [[ "${CONSTRAINT_FAILURE}" == "conflict" ]]; then
    printf '%s' "The pull request branch '${branch}' has merge conflicts with its base branch '${base}'. Merge the base branch into the working tree (git fetch origin ${base} && git merge origin/${base}), resolve every conflict, and remove all conflict markers. The resolution must actually contain the base branch's changes: an edit that leaves the branch unable to merge is not a resolution. Leave the resolved tree in the working tree and write .commit-msg."
    return 0
  fi
  printf '%s' "The pull request's CI / merge constraints are currently failing. Fix whatever breaks them."
}

# Hand the PR over to a human: the repository owner is assigned as reviewer,
# which is the last deliverable of a run. A reviewer who cannot be assigned
# (GitHub refuses e.g. the author of the PR) or a request that is already
# pending must not fail the run, so fall back to the unnamed ask-for-review.
# Each attempt is retried once: the endpoint is idempotent (asking for the same
# reviewer twice records no second request), and a single failure is not proof
# of anything — a transport error or a 5xx that arrives after GitHub recorded
# the request is indistinguishable from a refusal. Both POSTs reporting a
# failure is not proof that nobody was asked either, so the PR is read back
# before the hand-off is called lost: issue #134 died with "could not request
# review" on a PR GitHub had just recorded a review_requested event for, and
# issue #139 died the same way two minutes after GitHub had recorded the owner
# as the reviewer of PR #138 — a run whose work was complete, reported as a
# driver failure. Args: owner repo pr
request_review_from_owner() {
  local owner="${1}" repo="${2}" pr="${3}" requested="" read_state="answered"
  local reviewer="${REVIEWER:-${owner}}"
  REVIEW_HANDOFF_CONFIRMED="true"
  if request_review_with_retry "${owner}" "${repo}" "${pr}" "${reviewer}"; then
    echo "Assigned ${reviewer} as reviewer on PR #${pr}." >&2
    return 0
  fi
  if request_review_with_retry "${owner}" "${repo}" "${pr}"; then
    echo "Review requested on PR #${pr} (${reviewer} is not assignable; asked for review instead)." >&2
    REVIEW_HANDOFF_CONFIRMED="false"
    return 0
  fi
  # Reading the PR back is the only remaining evidence. Its answer has to be
  # read for what it is: a reviewer listed means the hand-off happened, an empty
  # answer means GitHub really has nobody asked, and an unreadable PR means the
  # driver cannot tell the two apart. Only the empty answer is proof of a lost
  # hand-off, so only that fails the run.
  if ! requested="$(gh_api_requested_reviewers "${owner}" "${repo}" "${pr}" 2>/dev/null)"; then
    read_state="unreadable"
  fi
  if [[ -n "${requested}" ]]; then
    echo "Review already requested on PR #${pr} (${requested//$'\n'/, }); the request call reported a failure but GitHub has it, so the hand-off is done." >&2
    return 0
  fi
  if [[ "${read_state}" == "unreadable" ]]; then
    REVIEW_HANDOFF_CONFIRMED="false"
    echo "WARNING: no review request on PR #${pr} was accepted and the PR could not be read back either, so nobody can be confirmed as asked. The PR is complete and waits for a human, so the run ends here instead of filing a bug report for an unverifiable hand-off." >&2
    return 0
  fi
  echo "ERROR: could not request review on PR #${pr}." >&2
  return 1
}

# One review-request call, retried once after a short pause. stderr is kept so
# gh_api_call's "-> <status>: <body>" reaches the run log: without it a failed
# hand-off explains nothing in the bug report. Args: owner repo pr [reviewer]
request_review_with_retry() {
  local owner="${1}" repo="${2}" pr="${3}" reviewer="${4:-}" attempt
  for attempt in 1 2; do
    if gh_api_request_review "${owner}" "${repo}" "${pr}" "${reviewer}" >/dev/null; then
      return 0
    fi
    if [[ "${attempt}" -eq 1 ]]; then
      echo "Review request on PR #${pr} reported a failure; retrying once." >&2
      hand_off_retry_pause
    fi
  done
  return 1
}

# Pause before the review-request retry. Offline runs never sleep, and 0 (or any
# value that is not a number) disables the pause.
hand_off_retry_pause() {
  local seconds="${CONAHCNUJ_HANDOFF_RETRY_SECONDS:-15}"
  if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
    return 0
  fi
  if [[ "${seconds}" =~ ^[0-9]+$ ]] && (( seconds > 0 )); then
    sleep "${seconds}"
  fi
  return 0
}

# Final line of a run whose PR now waits on a human reviewer. The wording
# depends on whether the reviewer assignment was actually confirmed, so the log
# never claims a request that the run could not verify.
log_review_handoff() {
  local owner="${1}" repo="${2}" pr="${3}" reviewer="${4}"
  if [[ "${REVIEW_HANDOFF_CONFIRMED}" == "true" ]]; then
    echo "Review requested on PR #${pr} (reviewer: ${reviewer}): https://github.com/${owner}/${repo}/pull/${pr}" >&2
  else
    echo "PR #${pr} is ready for a human reviewer: https://github.com/${owner}/${repo}/pull/${pr}" >&2
  fi
}

# Hand the PR to the reviewer and finish a CI run. Interactive runs mark the
# hand-off and keep waiting for the verdict; a CI run cannot wait for a human,
# so it ends here and lets pull_request_review start the next run. Every path
# that hands a PR over goes through this helper: a null reviewDecision (no
# review submitted yet) must not leave the driver polling until the job
# timeout (issue #1079).
handoff_to_reviewer() {
  local owner="${1}" repo="${2}" pr="${3}" reviewer="${4}"
  request_review_from_owner "${owner}" "${repo}" "${pr}" || return 1
  log_review_handoff "${owner}" "${repo}" "${pr}" "${reviewer}"
  if [[ "${CI_MODE}" == "true" ]]; then
    echo "CI mode: review requested; ending the run." >&2
    exit 0
  fi
}

# Resolve the human reviewer a run hands a PR to. An organisation cannot be
# assigned as a reviewer ("Reviews may only be requested from collaborators"),
# so when the repository owner is not itself an admin collaborator we pick the
# first human (non-bot) admin instead, falling back to the owner when no admin
# can be resolved. CONAHCNUJ_REVIEWER overrides the choice outright.
# Args: owner repo  (prints the chosen login on stdout)
resolve_reviewer() {
  local owner="${1}" repo="${2}" admins candidate
  if [[ -n "${CONAHCNUJ_REVIEWER:-}" ]]; then
    printf '%s' "${CONAHCNUJ_REVIEWER}"
    return 0
  fi
  admins="$(gh_api_repo_admins "${owner}" "${repo}" 2>/dev/null || true)"
  if printf '%s\n' "${admins}" | grep -Fxq "${owner}"; then
    printf '%s' "${owner}"
    return 0
  fi
  candidate="$(printf '%s\n' "${admins}" | grep -v '\[bot\]$' | sed '/^$/d' | head -n 1 || true)"
  if [[ -z "${candidate}" ]]; then
    candidate="$(printf '%s\n' "${admins}" | sed '/^$/d' | head -n 1 || true)"
  fi
  if [[ -z "${candidate}" ]]; then
    candidate="${owner}"
  fi
  printf '%s' "${candidate}"
}

# --- review fingerprint -----------------------------------------------------

# Whether a review payload carries feedback the driver must act on. A requested
# change / commented decision or an open thread is work; an approval is not. A
# payload without a decision counts only when it also has open threads (a null
# decision alone means no review has been recorded). REVIEW_REQUIRED is kept
# actionable for compatibility; with no body/thread it fingerprints empty, so
# the caller's fingerprint comparison still keeps it from starting a round.
# Args: decision unresolved_threads
review_state_actionable() {
  local decision="${1}" unresolved_threads="${2}"
  if [[ "${decision}" != "null" && -n "${decision}" ]]; then
    case "${decision}" in
      CHANGES_REQUESTED|COMMENTED|REVIEW_REQUIRED) return 0 ;;
    esac
    return 1
  fi
  [[ -n "${unresolved_threads}" ]]
}

# Checkpoint: has actionable review feedback appeared since this run last
# processed a fingerprint? Reviews are re-read while the driver is already
# running (between model rounds, during the constraint poll, before a hand-off)
# so feedback that arrives mid-run -- including another bot's review such as
# CodeQL -- is handled by the same run instead of a new workflow run cancelling
# this one and starting over (#1070). The snapshot is taken here; feedback that
# arrives while the following round runs is picked up at the next checkpoint.
# The bot's own thread replies are already dropped by the fingerprint.
# Args: owner repo pr last_fingerprint  (0 = new feedback, 1 = none/unreadable)
review_feedback_arrived() {
  local owner="${1}" repo="${2}" pr="${3}" last_sig="${4:-}"
  local rv decision payload raw sig threads
  if ! rv="$(gh_api_fetch_reviews "${owner}" "${repo}" "${pr}")"; then
    return 1
  fi
  decision="$(printf '%s' "${rv}" | cut -d'|' -f1)"
  payload="$(printf '%s' "${rv}" | cut -d'|' -f2)"
  raw="$(gh_api_unb64 "${payload}")"
  threads="$(printf '%s' "${raw}" | gh_api_unresolved_threads)"
  review_state_actionable "${decision}" "${threads}" || return 1
  sig="$(gh_api_review_fingerprint "${raw}")"
  [[ -n "${sig}" && "${sig}" != "${last_sig}" ]]
}

# Clean finish when the models concluded the issue needs no code change (#1112).
# An early draft PR created only to anchor the run (its only diff against the
# base is TODO.jsonl, which never belongs on main) is closed so no empty draft
# or review request is left behind. Exits 0 without filing a bug report.
# Args: owner repo pr base
finish_no_work_needed() {
  local owner="${1}" repo="${2}" pr="${3:-}" base="${4:-}"
  rm -f .commit-msg .branch-name
  if [[ -n "${pr}" ]] && ! branch_has_real_diff "" "${base}"; then
    echo "Closing PR #${pr}: the branch carries no code changes (only TODO.jsonl or nothing at all)." >&2
    gh_api_close_pr "${owner}" "${repo}" "${pr}" || echo "WARNING: could not close PR #${pr}; continuing." >&2
  fi
  echo "No code change is needed to resolve this issue; exiting cleanly." >&2
  exit 0
}

# Main state machine. Handles both the fresh-issue path and the resume path.
# Never auto-merges, but does take the PR to the owner's approval: it asks for
# review, then keeps polling for the verdict (addressing new feedback, waiting
# otherwise) and exits once the PR is approved.
drive() {
  local owner="${1}" repo="${2}" pr="${3}" branch="${4}" base="${5}" title="${6}" body="${7}" closes="${8}" initial_draft="${9:-false}"
  local last_sig=""
  local conflict_fix_pushed="false"
  # Whether the PR's last observed state was a merge conflict (CONFLICTING or
  # DIRTY). Tracked separately from conflict_fix_pushed so a conflict is never
  # treated as resolved just because no fix was pushed this cycle: the PR must
  # not be marked ready for review, nor handed to the reviewer, while it is in
  # this state (#1045).
  local conflict_state="false"
  # (conflict_fix_wait_count removed: conflicts are now resolved instead of
  # being kept in a waiting state, so there is no wait to bound, #1045.)
  # Whether we have already done one passive wait for GitHub to recompute
  # mergeability after seeing the base already merged locally. After one wait
  # we stop waiting and actively nudge GitHub (update-branch) instead, so a
  # stale mergeability cache cannot stall the run forever (#997).
  local base_merge_waited="false"
  # Whether the PR is currently a draft. The driver keeps it in sync with the
  # per-issue TODO.jsonl: a draft while the file has an unfinished task line,
  # marked ready once it has no line (see the TODO.jsonl gate below). A resumed
  # PR's state comes from resume_pr (its isDraft field); a fresh one is set
  # right after ensure_pr creates it.
  local pr_draft="${initial_draft}"
  # Whether this run has already handed the PR to the owner by asking for a
  # review, and is now only waiting for the verdict. Once true the driver never
  # asks again until new review feedback makes it work a fresh round: the job is
  # to take the PR to the owner's approval, not to stop at the request.
  local handed_off="false"
  local reply_pending="false"

  while true; do
    # Commit leftovers from a previously interrupted run. Only possible while
    # the interrupted run's agent had already written its .commit-msg: the
    # driver never invents a commit message, so a dirty tree without one (e.g.
    # when the branch is resumed / already implemented and no implement round
    # ran in this process, leaving scratch files behind) has nothing the driver
    # may commit. It keeps polling the PR instead of crashing over files it was
    # never asked to commit.
    if workdir_changed "$(pwd)" && [[ -f ".commit-msg" ]]; then
      # Work is resuming after a hand-off: a leftover commit on an already-ready
      # PR means the "ready" declaration is no longer truthful, so convert the
      # PR back to a draft before committing and let the normal flow re-verify
      # and re-hand it over (issue #916).
      if [[ "${pr_draft:-false}" == "false" && -n "${pr:-}" ]]; then
        echo "Work resuming after hand-off; converting PR #${pr} back to a draft." >&2
        gh_api_convert_pr_to_draft "${owner}" "${repo}" "${pr}" || echo "WARNING: could not convert PR #${pr} back to a draft; continuing." >&2
        pr_draft="true"
        handed_off="false"
      fi
      commit_changes
      # After committing our own fix, wait for CI to re-run instead of
      # immediately trying to implement (which would fail if nothing changed).
      continue
    fi

    # The budget expired. Once the PR is with the reviewer, that is simply a
    # human who has not answered yet, so end cleanly (the pull_request_review
    # trigger starts the next run and the merge workflow chains off the
    # approval); before the hand-off it is a real failure worth a bug report.
    if time_budget_exhausted; then
      if [[ "${handed_off}" == "true" ]]; then
        echo "PR #${pr}: the time budget is exhausted while waiting for the reviewer's decision; the PR is complete and waits for a human." >&2
        exit 0
      fi
      # A conflict fix has been pushed and GitHub has not yet recomputed
      # mergeability for it: the branch is with GitHub, not with us, and there
      # is nothing more the driver can do this run. Treat that like the
      # reviewer-wait case above (human/GitHub catches up on its own) instead
      # of filing a bug report for a state we cannot resolve locally (#1009).
      if [[ "${conflict_fix_pushed:-false}" == "true" ]]; then
        echo "PR #${pr}: the time budget is exhausted while waiting for GitHub to recompute mergeability; the conflict fix is pushed and waits for GitHub." >&2
        exit 0
      fi
      echo "ERROR: time budget (${MAX_DURATION}s) exhausted while waiting. Exiting." >&2
      exit 1
    fi

    # The PR is a draft exactly while the per-issue TODO.jsonl has a task line:
    # the agent's progress file has a line only while the issue is unfinished,
    # and a draft cannot be handed to the reviewer, so an unfinished issue can
    # never be presented as a ready (non-draft) PR. want_draft is the state this
    # iteration wants; pr_draft tracks what the PR actually is.
    local want_draft="false" creating="false"
    todo_present && want_draft="true"
    [[ -n "${pr}" ]] || creating="true"

    if ! pr="$(ensure_pr "${owner}" "${repo}" "${pr}" "${branch}" "${base}" "${title}" "${body}" "${closes}" "${want_draft}")"; then
      # PR creation failed (GitHub refuses a PR with no diff between base and
      # head, a vanished head ref, ...). There is nothing to gain by retrying
      # as-is, so run an implementation round to give the branch real work and
      # loop back. Dying here would just file the recursive "failed to resolve
      # #N" bug report chain (issues #33/#34).
      echo "PR could not be created for ${branch} -> ${base}; running an implementation round." >&2
      local produced_change="false"
      if implement "${title}" "${body}" "The pull request for ${branch} could not be opened; GitHub rejects a PR with no changes between the branches. Make a real change so the PR can be created." "${base}"; then
        produced_change="true"
      elif [[ "${OPENCODE_NO_WORK_NEEDED}" == "true" ]]; then
        finish_no_work_needed "${owner}" "${repo}" "" "${base}"
      fi
      # Only a round that both changed the tree AND named the commit may be
      # committed: a failed round can leave a dirty tree without a .commit-msg,
      # and the driver must not crash on it (it never invents a message).
      if workdir_changed "$(pwd)" && [[ -f ".commit-msg" ]]; then
        commit_changes
        produced_change="true"
      fi
      if [[ "${OPENCODE_ROUND_TIME_BUDGET_EXHAUSTED}" == "true" ]]; then
        exit 1
      fi
      if [[ "${produced_change}" != "true" ]]; then
        echo "No changes could be produced to open the PR; backing off before retrying." >&2
        rate_limit_poll_sleep "${POLL_CONDITIONS_MIN}" "${POLL_CONDITIONS_MAX}"
      fi
      continue
    fi
    # A PR this iteration created carries the wanted draft state (ensure_pr used
    # want_draft); a reused one keeps whatever state it already had.
    if [[ "${creating}" == "true" ]]; then
      pr_draft="${want_draft}"
    fi

    # --- TODO.jsonl gate ---
    # TODO.jsonl is the coding agent's per-issue progress file: one JSON line
    # per unfinished task, empty (or deleted) when the issue is resolved and
    # ready for review. It gates the hand-off: while it has a line the PR stays
    # a draft and no review is requested, and the agent gets another round to
    # finish (and empty it). Once it has no line the PR is marked ready and the
    # normal hand-off runs. This makes "the issue is done" a property of the
    # work tree, not a claim in a chat message, so an unfinished issue cannot be
    # presented as ready.
    if [[ "${want_draft}" == "true" && "${conflict_fix_pushed:-false}" != "true" && "${conflict_state}" != "true" ]]; then
      if [[ "${pr_draft}" != "true" ]]; then
        echo "PR #${pr} is not a draft while TODO.jsonl has unfinished tasks; converting it back to a draft." >&2
        gh_api_convert_pr_to_draft "${owner}" "${repo}" "${pr}" || echo "WARNING: could not convert PR #${pr} to a draft; continuing without requesting review." >&2
        pr_draft="true"
      fi
      echo "TODO.jsonl still has unfinished tasks; keeping PR #${pr} a draft and continuing the work." >&2
      local todo_change="false"
      local impl_completed="false"
      if implement "${title}" "${body}" "The per-issue progress file TODO.jsonl is still in the working tree, so the issue is not finished and the pull request is still a draft. Continue the work, keep TODO.jsonl current, and empty it (remove every line, or delete the file) once the issue is fully resolved and the pull request is ready for review." "${base}"; then
        todo_change="true"
        impl_completed="true"
      elif [[ "${OPENCODE_NO_WORK_NEEDED}" == "true" ]]; then
        finish_no_work_needed "${owner}" "${repo}" "${pr}" "${base}"
      fi
      # Same rule as the other rounds: only a dirty tree WITH a .commit-msg is
      # committed; a failed round never crashes the driver.
      if workdir_changed "$(pwd)" && [[ -f ".commit-msg" ]]; then
        commit_changes
        todo_change="true"
      fi
      if [[ "${OPENCODE_ROUND_TIME_BUDGET_EXHAUSTED}" == "true" ]]; then
        exit 1
      fi
      if [[ "${todo_change}" != "true" ]]; then
        echo "No model produced a change to finish the issue; backing off before retrying." >&2
        rate_limit_poll_sleep "${POLL_CONDITIONS_MIN}" "${POLL_CONDITIONS_MAX}"
      elif [[ "${impl_completed}" == "true" ]] && ! workdir_changed "$(pwd)" && [[ "$(todo_task_count)" -gt 0 ]]; then
        echo "The round completed without changing the work and TODO.jsonl still has unfinished tasks; backing off before retrying." >&2
        rate_limit_poll_sleep "${POLL_CONDITIONS_MIN}" "${POLL_CONDITIONS_MAX}"
      fi
      continue
    fi

    # A branch whose only diff against the base is TODO.jsonl (e.g. the model
    # only emptied the placeholder progress file on an early draft branch)
    # has nothing left to merge once TODO.jsonl is removed. Do not mark it
    # ready or hand it to the owner; close the empty PR and exit 0 (#1112).
    if ! todo_present && ! branch_has_real_diff "" "${base}" && ! workdir_changed "$(pwd)" \
      && [[ "${conflict_state:-false}" != "true" && "${conflict_fix_pushed:-false}" != "true" ]]; then
      finish_no_work_needed "${owner}" "${repo}" "${pr}" "${base}"
    fi

    # TODO.jsonl has no line: the issue is finished, so a draft can become a
    # real PR. Only the driver lifts the draft, never the agent, and only once
    # the branch head has no unfinished task line. An empty file is done but
    # must not land on main, so remove it before the hand-off.
    # Check review feedback BEFORE lifting the draft: a PR that still has new
    # review feedback must stay a draft while it is addressed, so marking it
    # ready only to convert it back to a draft a few lines later is pointless
    # noise (issue #970).
    local rv decision payload raw summary sig actionable has_new_feedback unresolved_threads review_threads
    rv="$(gh_api_fetch_reviews "${owner}" "${repo}" "${pr}")"
    decision="$(printf '%s' "${rv}" | cut -d'|' -f1)"
    payload="$(printf '%s' "${rv}" | cut -d'|' -f2)"
    raw="$(gh_api_unb64 "${payload}")"
    summary="$(printf '%s' "${raw}" | gh_api_review_summary)"
    sig="$(gh_api_review_fingerprint "${raw}")"
    unresolved_threads="$(printf '%s' "${raw}" | gh_api_unresolved_threads)"
    echo "reviewDecision: ${decision:-NONE}" >&2

    if [[ "${decision}" == "APPROVED" ]]; then
      if [[ "${pr_draft}" == "true" ]]; then
        echo "TODO.jsonl is clean; marking PR #${pr} ready for review." >&2
        gh_api_ready_pr "${owner}" "${repo}" "${pr}" || echo "WARNING: could not mark PR #${pr} ready for review; continuing." >&2
        pr_draft="false"
      fi
      remove_empty_todo
      echo "Ready to merge: https://github.com/${owner}/${repo}/pull/${pr}" >&2
      exit 0
    fi

    actionable="false"
    if review_state_actionable "${decision}" "${unresolved_threads}"; then
      actionable="true"
    fi

    has_new_feedback="false"
    if [[ "${actionable}" == "true" && -n "${sig}" && "${sig}" != "${last_sig}" ]]; then
      has_new_feedback="true"
    fi

    if [[ "${pr_draft}" == "true" && "${has_new_feedback}" != "true" && "${conflict_fix_pushed:-false}" != "true" && "${conflict_state}" != "true" ]]; then
      echo "TODO.jsonl is clean; marking PR #${pr} ready for review." >&2
      gh_api_ready_pr "${owner}" "${repo}" "${pr}" || echo "WARNING: could not mark PR #${pr} ready for review; continuing." >&2
      pr_draft="false"
    fi

    remove_empty_todo

    # --- review feedback phase ---
    # Address the review feedback (open threads / requested changes) BEFORE
    # waiting on the non-reviewer constraints. A PR that still has unresolved
    # review threads, or that waits on required conversation resolution, cannot
    # reach the constraints the poll below waits for until those threads are
    # answered, so polling first only burns the time budget while the known
    # feedback sits untouched (#219). The round runs even while checks are still
    # PENDING: any commit it makes restarts CI, which is re-verified below.
    #
    # The run's job is the owner's approval, not the review request: asking for
    # review hands the PR to a human, but the driver then keeps polling for the
    # verdict instead of stopping. An approval ends the run (the merge workflow
    # chains off it); new feedback loops back into this phase to be addressed;
    # while nothing changes it waits, below, without re-asking.
    # Review data and the actionable/new-feedback decision were collected above
    # (before the draft was lifted), so the PR is not marked ready only to be
    # converted back to a draft when review feedback is pending (issue #970).

    if [[ "${has_new_feedback}" == "true" ]]; then
      last_sig="${sig}"
      # A fresh round invalidates the previous hand-off: the owner has to be
      # asked again once this round's work passes the constraints, and until
      # then the driver must keep driving rather than wait.
      handed_off="false"
      conflict_fix_pushed="false"
      conflict_state="false"
      reply_pending="true"
      echo "New review feedback detected; addressing it." >&2
      # Track the review findings as TODO entries so the work stays a draft
      # until they are resolved (instead of being done with no TODO.jsonl).
      # The driver owns the progress file's lifecycle, so it seeds it here;
      # the coding agent keeps the lines current and empties the file when the
      # findings are addressed.
      local review_threads
      review_threads="$(printf '%s' "${raw}" | gh_api_unresolved_threads)"
      if [[ -n "${review_threads}" ]]; then
        if [[ ! -f "TODO.jsonl" ]] || ! grep -q '[^[:space:]]' "TODO.jsonl" 2>/dev/null; then
          : > TODO.jsonl
          while IFS= read -r _thread_line; do
            [[ -z "${_thread_line}" ]] && continue
            # Comments authored by this bot itself are replies it already
            # posted: they are context for deciding whether to edit vs. reply,
            # not new work items to seed into TODO.jsonl. A reply posted by
            # another bot is someone else's feedback and must be handled, so it
            # is seeded like any other comment.
            _self_bot="$(conahcnuj_self_bot_login)"
            if [[ "${_thread_line}" == *"by ${_self_bot}"* ]]; then
              continue
            fi
            printf '{"task":"%s"}\n' "$(gh_api_escape "${_thread_line}")" >> TODO.jsonl
          done <<<"${review_threads}"
          echo "Added review findings to TODO.jsonl." >&2
        fi
      fi
      # Address the feedback without flipping a ready PR back to a draft:
      # converting it to a draft right after it was marked ready (and handed
      # over) is pointless churn (issue #970). The PR keeps its current draft
      # state while the fix is made; the TODO.jsonl seeded above keeps the
      # work tracked, and the ready transition at the end of this round (or
      # the TODO.jsonl gate on the next iteration) lifts it when done.
      # The coding agent answers the reviewer in the thread itself (the reply
      # endpoint and every thread comment id are in the summary), besides any
      # code change the feedback asks for. The driver no longer posts its own
      # "Addressed the review feedback" comment: the in-thread replies are how
      # the reviewer learns what happened. Because the fingerprint drops
      # bot-authored comments, those replies never look like fresh feedback.
      local code_help="Address the pull request review feedback. Make the code changes, run the repository's own validation, commit them with \`git vc\`, and resolve any merge conflict (merge the base branch in, resolve every conflict, leave no conflict markers). Do not reply in the review threads yet: the driver verifies the checks after your push and asks you to reply once they pass, so a reply never precedes an unpushed or conflicting change. Do not request review yourself (the driver does that after the checks pass).

${summary}"
      local feedback_produced_change="false"
      if implement "${title}" "${body}" "${code_help}" "${base}"; then
        feedback_produced_change="true"
      else
        echo "No working-tree change was produced for this feedback; keeping whatever thread replies were already made." >&2
      fi
      # The agent is asked to commit with `git vc` itself; the driver only
      # commits uncommitted changes that still have a .commit-msg as a safety
      # net. A round can fail after leaving a partial change and no
      # .commit-msg (a provider outage mid-round is what filed issue #251):
      # there is nothing the driver may commit, and refusing must not abort the
      # run.
      if workdir_changed "$(pwd)" && [[ -f ".commit-msg" ]]; then
        commit_changes
        feedback_produced_change="true"
      fi
      if [[ "${OPENCODE_ROUND_TIME_BUDGET_EXHAUSTED}" == "true" ]]; then
        exit 1
      fi
      rm -f .commit-msg
      # Verify the non-reviewer constraints again before handing the PR back:
      # the fix restarted CI, so the reviewer is only asked once the checks are
      # green again (and the branch still merges), exactly as on the first
      # hand-off. Conflicts make CI status unreliable, so the reply (the
      # comment) is deferred until this passes.
      local poll_rc=0
      poll_conditions "${owner}" "${repo}" "${pr}" "${base}" "${last_sig}" || poll_rc=$?
      if [[ "${poll_rc}" -eq 2 ]]; then
        # More feedback arrived while the previous fix was being verified:
        # handle it in this run before handing the PR back (#1070).
        echo "New review feedback arrived while verifying the fix; addressing it before the hand-off." >&2
        continue
      fi
      if [[ "${poll_rc}" -ne 0 ]]; then
        # A conflict fix may have just been pushed while GitHub has not yet
        # recomputed mergeability for it. Track that so the loop waits instead
        # of re-running an implementation round (and re-pushing, which resets
        # GitHub's computation again) -- the failure mode of issue #1009.
        if [[ "${CONSTRAINT_FAILURE}" == "conflict" ]]; then
          conflict_state="true"
          if [[ "${feedback_produced_change}" == "true" ]]; then
            conflict_fix_pushed="true"
          fi
        else
          conflict_state="false"
        fi
        echo "Constraints failing after addressing feedback; fixing next cycle." >&2
        continue
      fi
      conflict_fix_pushed="false"
      conflict_state="false"
      # Checks pass and the branch merges: now it is safe to reply in the
      # review threads (push -> CI -> comment -> request review). The reply
      # round uses a prompt override so the thread ids reach the model.
      local reply_prompt="The pull request branch has been updated and every check passes with no merge conflict. Reply in each unresolved review thread below with one short, factual reply per thread (what changed or the answer to the question). If a thread's last comment is by you (the bot), do not post a new comment: edit that latest comment instead (PATCH https://api.github.com/repos/${owner}/${repo}/pulls/comments/<comment_id> with a JSON body {\"body\":\"...\"}). Otherwise post a new reply (POST https://api.github.com/repos/${owner}/${repo}/pulls/${pr}/comments/<comment_id>/replies). Re-check the thread's last comment right before you act: if a reviewer replied while you were composing, post a new reply instead of editing (never clobber a newer reviewer reply). Use \${GH_TOKEN} for auth and the comment id shown for each thread. Do not make code changes, do not commit, and do not request review.

${summary}"
      if ! implement "${title}" "${body}" "" "${base}" "${reply_prompt}"; then
        echo "No thread reply was posted for this feedback; continuing." >&2
      fi
      if workdir_changed "$(pwd)" && [[ -f ".commit-msg" ]]; then
        commit_changes
      fi
      if [[ "${OPENCODE_ROUND_TIME_BUDGET_EXHAUSTED}" == "true" ]]; then
        exit 1
      fi
      rm -f .commit-msg
      reply_pending="false"
      # The findings were addressed this round (checks passed and the thread
      # replies were posted), so the seeded TODO entries are done: empty and
      # remove the progress file so it never reaches main.
      if [[ -f "TODO.jsonl" ]]; then
        : > TODO.jsonl
      fi
      remove_empty_todo
      if [[ "${pr_draft}" == "true" ]]; then
        gh_api_ready_pr "${owner}" "${repo}" "${pr}" || echo "WARNING: could not mark PR #${pr} ready for review; continuing." >&2
        pr_draft="false"
      fi
      # Last checkpoint before handing the PR back: feedback that landed after
      # the constraint snapshot and while the reply round ran is addressed in
      # this run instead of being reported as addressed (#1070).
      if review_feedback_arrived "${owner}" "${repo}" "${pr}" "${last_sig}"; then
        echo "New review feedback arrived before the hand-off; addressing it in this run." >&2
        continue
      fi
      # A null decision with open threads can mean the reviewer has not
      # submitted a review yet, so interactive runs wait for that submission
      # instead of asking again. A CI run has no one to wait for: hand the PR
      # back and exit even when the decision is still null (#1079).
      if [[ "${decision}" != "null" && -n "${decision}" ]] || [[ "${CI_MODE}" == "true" ]]; then
        handoff_to_reviewer "${owner}" "${repo}" "${pr}" "${REVIEWER:-${owner}}" || exit 1
      fi
      handed_off="true"
      continue
    fi

    # --- wait for the reviewer phase ---
    # The PR is complete and with the owner; the driver has already asked for
    # review. Do not ask again: poll for the verdict. An approval is handled
    # just above (it ends the run); new feedback loops back there to be
    # addressed; while neither happens this keeps waiting, so the run takes the
    # issue to the owner's approval instead of stopping at the request. A
    # resumed run that finds the PR already requested and untouched comes here
    # too, which is what lets it stay with the reviewer across restarts.
    if [[ "${handed_off}" == "true" ]]; then
      # No CI run may reach a human-wait loop: the pull_request_review trigger
      # starts the next run, so this one has already delivered its part.
      if [[ "${CI_MODE}" == "true" ]]; then
        echo "CI mode: PR #${pr} was already handed to the reviewer; ending the run." >&2
        exit 0
      fi
      echo "PR #${pr}: waiting for the reviewer's decision." >&2
      rate_limit_poll_sleep "${POLL_CONDITIONS_MIN}" "${POLL_CONDITIONS_MAX}"
      continue
    fi

    # --- constraints phase ---
    # Verify every non-reviewer constraint (mergeability, then CI checks)
    # before asking the owner for review: the reviewer is handed a PR whose
    # branch already merges and whose CI is green, not one that might still
    # break. Whatever fails is fixed and the constraints are re-verified, so
    # the hand-off only happens on a PR that is actually ready. A merged or
    # closed PR ends the run inside poll_conditions itself.
    local poll_rc=0
    poll_conditions "${owner}" "${repo}" "${pr}" "${base}" "${last_sig}" || poll_rc=$?
    if [[ "${poll_rc}" -eq 2 ]]; then
      # Feedback arrived during the constraint poll: handle it before hand-off
      # instead of making a new workflow run cancel this one (#1070).
      echo "New review feedback arrived while waiting on constraints; addressing it in this run." >&2
      continue
    fi
    if [[ "${poll_rc}" -ne 0 ]]; then
      # CI failed or the branch conflicts: implement again with that context.
      # A conflict gets its own instruction (merge the base branch and resolve
      # it) instead of the generic CI wording; otherwise models patched around
      # it and the branch stayed unmergeable (#355). When no model produces a
      # change there is nothing new to push, so back off before re-checking
      # instead of hammering every model in a tight loop (poll_conditions
      # returns immediately on FAILURE).
      # A conflict fix may already have been pushed while GitHub has not yet
      # recomputed mergeability for it. Re-running implement in that window
      # only re-pushes (which resets GitHub's computation again) and burns
      # another full model round, so poll and wait instead (#932).
      # A conflict is never "kept" as a waiting state: resolve it. Track that
      # the PR is currently conflicting so it is not marked ready for review or
      # handed to the reviewer while it stays so (#1045).
      if [[ "${CONSTRAINT_FAILURE}" == "conflict" ]]; then
        conflict_state="true"
      else
        conflict_state="false"
      fi
      local produced_change="false" fix_context
      if [[ "${CONSTRAINT_FAILURE}" == "conflict" ]]; then
        refresh_base_branch "${base}"
        conflict_fix_pushed="false"
      fi
      fix_context="$(constraint_fix_context "${branch}" "${base}")"
      echo "PR #${pr}: constraints failing (${CONSTRAINT_FAILURE:-unknown}); fixing with a new implementation round." >&2
      if implement "${title}" "${body}" "${fix_context}" "${base}"; then
        produced_change="true"
      fi
      # Same rule as the feedback round: a dirty tree without a .commit-msg is
      # no commit, never a crash; back off and re-check instead.
      if workdir_changed "$(pwd)" && [[ -f ".commit-msg" ]]; then
        commit_changes
        produced_change="true"
      fi
      if [[ "${OPENCODE_ROUND_TIME_BUDGET_EXHAUSTED}" == "true" ]]; then
        exit 1
      fi
      if [[ "${produced_change}" == "true" && "${CONSTRAINT_FAILURE}" == "conflict" ]]; then
        conflict_fix_pushed="true"
      fi
      if [[ "${produced_change}" != "true" ]]; then
        echo "No model completed work for the failing constraints; backing off before re-checking." >&2
        rate_limit_poll_sleep "${POLL_CONDITIONS_MIN}" "${POLL_CONDITIONS_MAX}"
      fi
      continue
    fi

    conflict_fix_pushed="false"
    conflict_state="false"
    base_merge_waited="false"
    echo "PR #${pr}: non-reviewer constraints satisfied." >&2
    # If a feedback round's reply was deferred (its first poll failed on a
    # conflict or a CI failure), post it now that the branch is green and
    # conflict-free, before handing the PR back (push -> CI -> comment ->
    # request review).
    if [[ "${reply_pending}" == "true" ]]; then
      local reply_prompt="The pull request branch has been updated and every check passes with no merge conflict. Reply in each unresolved review thread below with one short, factual reply per thread (what changed or the answer to the question). If a thread's last comment is by you (the bot), do not post a new comment: edit that latest comment instead (PATCH https://api.github.com/repos/${owner}/${repo}/pulls/comments/<comment_id> with a JSON body {\"body\":\"...\"}). Otherwise post a new reply (POST https://api.github.com/repos/${owner}/${repo}/pulls/${pr}/comments/<comment_id>/replies). Re-check the thread's last comment right before you act: if a reviewer replied while you were composing, post a new reply instead of editing (never clobber a newer reviewer reply). Use \${GH_TOKEN} for auth and the comment id shown for each thread. Do not make code changes, do not commit, and do not request review.

${summary}"
      if ! implement "${title}" "${body}" "" "${base}" "${reply_prompt}"; then
        echo "No thread reply was posted for this feedback; continuing." >&2
      fi
      if workdir_changed "$(pwd)" && [[ -f ".commit-msg" ]]; then
        commit_changes
      fi
      if [[ "${OPENCODE_ROUND_TIME_BUDGET_EXHAUSTED}" == "true" ]]; then
        exit 1
      fi
      rm -f .commit-msg
      reply_pending="false"
    fi
    # Last checkpoint before the hand-off: the constraints were read a moment
    # ago and a reply round may have run since. Feedback that landed in that
    # window (including a bot review) is handled in this run, not left for a
    # new workflow run to cancel and restart the driver (#1070).
    if review_feedback_arrived "${owner}" "${repo}" "${pr}" "${last_sig}"; then
      echo "New review feedback arrived before the hand-off; addressing it in this run." >&2
      continue
    fi
    # The constraints pass, so the PR is ready for a human: hand it over. An
    # interactive run then waits for the verdict; a CI run exits below.
    if [[ "${decision}" == "null" || -z "${decision}" ]]; then
      # A null decision can mean a reviewer is still composing a review. That
      # wait only makes sense when a human is attached to this run: in CI it
      # would leave the job polling until the Actions timeout with no review
      # request ever sent (#1079).
      if [[ -z "${unresolved_threads}" ]] && [[ "${CI_MODE}" != "true" ]]; then
        if [[ "${CONAHCNUJ_VERBOSE:-0}" == "1" || "${CONAHCNUJ_VERBOSE:-}" == "true" || "${CONAHCNUJ_DEBUG:-0}" == "1" || "${CONAHCNUJ_DEBUG:-}" == "true" || "${VERBOSE:-0}" == "1" || "${VERBOSE:-}" == "true" ]]; then
          echo "PR #${pr}: reviewer has an unfinished (unsubmitted) review; waiting for it to be submitted." >&2
        fi
        handed_off="true"
        continue
      fi
    fi
    handoff_to_reviewer "${owner}" "${repo}" "${pr}" "${REVIEWER:-${owner}}" || exit 1
    handed_off="true"
    continue
  done
}

# --- entry points -----------------------------------------------------------

start_issue() {
  local owner="${1}" repo="${2}" num="${3}" issue="${4}"
  local title_b64 body_b64 title body
  title_b64="$(printf '%s' "${issue}" | cut -d'|' -f1)"
  body_b64="$(printf '%s' "${issue}" | cut -d'|' -f2)"
  title="$(gh_api_unb64 "${title_b64}")"
  body="$(gh_api_unb64 "${body_b64}")"
  echo "Issue #${num}: ${title}" >&2

  local repo_info default_branch default_oid
  repo_info="$(gh_api_get_repo "${owner}" "${repo}")"
  default_branch="$(printf '%s' "${repo_info}" | cut -d'|' -f1)"
  default_oid="$(printf '%s' "${repo_info}" | cut -d'|' -f2)"
  # Remember the live default-branch OID for helpers called with only a branch
  # name (implement / drive), so they compare against the same base as this run.
  DEFAULT_BRANCH_OID="${default_oid}"
  echo "Default branch: ${default_branch} (${default_oid:0:7})" >&2

  # A reopened issue is not necessarily new work. GitHub keeps the pull request
  # that closed the issue linked, so if a merged PR already put the change on
  # the default branch there is nothing to implement: a fresh branch would be
  # identical to the base, every model would (correctly) do nothing, and the
  # driver would exhaust its models and file a bogus bug report. That is the
  # failure mode of issue #1069 (a fix merged as PR #1739 was reopened to ask
  # about deployment; the driver then created an empty branch and exited 1).
  # End cleanly, like resuming a PR that is already merged. A genuinely new
  # request belongs in a new issue.
  local state_reason resolved_pr
  state_reason="$(printf '%s' "${issue}" | cut -d'|' -f5)"
  if [[ "${state_reason}" == "reopened" ]]; then
    resolved_pr="$(gh_api_issue_merged_pr "${owner}" "${repo}" "${num}" "${default_branch}")"
    if [[ -n "${resolved_pr}" ]]; then
      echo "Issue #${num} was already resolved by merged PR #${resolved_pr} on ${default_branch}; nothing left to implement." >&2
      exit 0
    fi
  fi

  local branch base_branch
  base_branch="$(issue_branch_name "${num}" "${title}")"
  branch="$(next_free_branch "${owner}" "${repo}" "${base_branch}")"
  branch="$(ensure_issue_branch "${owner}" "${repo}" "${num}" "${title}" "${default_branch}" "${default_oid}" "${branch}")"

  # Only after the checkout, so the files below are read from the head the
  # agent will work on. An issue has no PR yet, hence no review threads.
  COLLECTED_CONTEXT="$(collect_initial_context "${owner}" "${repo}")"

  # Open a draft PR early so its number is stable for the whole run (the
  # concurrency group and review/resume triggers can key on it instead of the
  # issue number). That requires at least one commit on the branch, so create
  # an initial commit carrying a TODO.jsonl progress file (instead of an empty
  # commit, which is disallowed) first: it carries the task and only exists to
  # let the PR be opened before the real implementation lands. Any commit on
  # top of the base counts here (even an initial one left by an interrupted
  # earlier run), so a second initial commit is never stacked on top of one.
  if [[ "$(branch_commit_count "${default_oid}" "${default_branch}")" == "0" ]]; then
    echo "Creating an initial commit with TODO.jsonl so a draft PR can be opened early." >&2
    printf '{"task":"Implement issue #%s: %s"}\n' "${num}" "$(gh_api_escape "${title}")" > TODO.jsonl
    INITIAL_TODO_CONTENT="$(cat TODO.jsonl)"
    git add -A -- TODO.jsonl >/dev/null 2>&1 || true
    if [[ "${GH_API_TEST_MODE:-0}" == "1" ]]; then
      git -c commit.gpgsign=false commit -q -m "Initial commit" 2>/dev/null || true
    else
      bash "${HERE}/../gh-app/api-commit.sh" -m "Initial commit" >/dev/null 2>&1 || echo "WARNING: could not create the initial commit; continuing." >&2
    fi
    INITIAL_COMMIT_OID="$(git rev-parse HEAD 2>/dev/null || true)"
  fi

  # Open the draft PR now, before implementation, so its number is available
  # from the start. It stays a draft while TODO.jsonl has unfinished tasks. PR
  # creation can fail when the branch has no real diff yet (e.g. only the empty
  # initial commit); recover the same way drive() does instead of dying.
  local early_pr=""
  if ! early_pr="$(ensure_pr "${owner}" "${repo}" "" "${branch}" "${default_branch}" "${title}" "${body}" "${num}" "true")"; then
    echo "PR could not be created for ${branch} -> ${default_branch}; running an implementation round." >&2
    if ! implement "${title}" "${body}" "The pull request for ${branch} could not be opened; GitHub rejects a PR with no changes between the branches. Make a real change so the PR can be created." "${default_branch}"; then
      if [[ "${OPENCODE_NO_WORK_NEEDED}" == "true" ]]; then
        finish_no_work_needed "${owner}" "${repo}" "" "${default_branch}"
      fi
      echo "ERROR: could not implement issue #${num} with any available model." >&2
      if workdir_changed "$(pwd)" && [[ -f ".commit-msg" ]]; then
        commit_changes
      fi
      exit 1
    fi
    rm -f .branch-name
    if workdir_changed "$(pwd)" && [[ -f ".commit-msg" ]]; then
      commit_changes
    fi
    if ! early_pr="$(ensure_pr "${owner}" "${repo}" "" "${branch}" "${default_branch}" "${title}" "${body}" "${num}" "true")"; then
      echo "No PR could be created; backing off before retrying." >&2
      rate_limit_poll_sleep "${POLL_CONDITIONS_MIN}" "${POLL_CONDITIONS_MAX}"
    fi
  fi
  echo "Early draft PR: #${early_pr}" >&2

  # An earlier run may have already committed the implementation to this
  # branch. In that case there is nothing left to implement, so skip the
  # model fall-through and go straight to opening the PR for review. This is
  # what keeps the driver from spinning through every model asking for work
  # that is already done.
  if branch_has_commits "${default_oid}" "${default_branch}"; then
    echo "Branch ${branch} already has commits; skipping implement and opening the PR." >&2
  elif workdir_changed "$(pwd)" && [[ -f ".commit-msg" ]]; then
    echo "Working tree has uncommitted changes; committing them as the implementation." >&2
    commit_changes
  else
    if ! implement "${title}" "${body}" "" "${default_branch}"; then
      if [[ "${OPENCODE_NO_WORK_NEEDED}" == "true" ]]; then
        finish_no_work_needed "${owner}" "${repo}" "${early_pr}" "${default_branch}"
      fi
      echo "ERROR: could not implement issue #${num} with any available model." >&2
      if workdir_changed "$(pwd)" && [[ -f ".commit-msg" ]]; then
        commit_changes
      fi
      exit 1
    fi
    # The PR is already open on the driver-derived branch, so keep that branch
    # stable instead of renaming it mid-flight: the PR number must not change.
    rm -f .branch-name
    if workdir_changed "$(pwd)" && [[ -f ".commit-msg" ]]; then
      commit_changes
    fi
  fi

  # A round can finish (e.g. the agent committed only an emptied TODO.jsonl)
  # without putting any reviewable change on the branch. Once TODO.jsonl is
  # removed there is nothing left to merge, so do not hand an empty PR to the
  # owner or loop in drive(); close the empty early PR and exit cleanly (#1112).
  if ! branch_has_real_diff "${default_oid}" "${default_branch}" && ! workdir_changed "$(pwd)"; then
    finish_no_work_needed "${owner}" "${repo}" "${early_pr}" "${default_branch}"
  fi

  drive "${owner}" "${repo}" "${early_pr}" "${branch}" "${default_branch}" "${title}" "${body}" "${num}" "true"
}

resume_pr() {
  local owner="${1}" repo="${2}" pr="${3}"
  local ps state title_b64 body_b64 head base closes title body draft
  if ! ps="$(gh_api_fetch_pr_state "${owner}" "${repo}" "${pr}")"; then
    echo "ERROR: could not read PR #${pr} state; refusing to resume with an unknown head." >&2
    exit 1
  fi
  state="$(printf '%s' "${ps}" | cut -d'|' -f2)"
  title_b64="$(printf '%s' "${ps}" | cut -d'|' -f3)"
  body_b64="$(printf '%s' "${ps}" | cut -d'|' -f4)"
  draft="$(printf '%s' "${ps}" | cut -d'|' -f5)"
  head="$(printf '%s' "${ps}" | cut -d'|' -f9)"
  base="$(printf '%s' "${ps}" | cut -d'|' -f10)"
  closes="$(printf '%s' "${ps}" | cut -d'|' -f12)"
  title="$(gh_api_unb64 "${title_b64}")"
  body="$(gh_api_unb64 "${body_b64}")"
  echo "PR #${pr}: state=${state} head=${head} base=${base}" >&2

  # When the PR body is still just the auto-generated "Closes #<n>" stub, derive
  # a real description from the linked issue so the resumed PR gets a written body.
  if [[ -n "${closes}" ]] && [[ "${body}" == "Closes #${closes}" || "${body}" == "Closes #${closes}"$'\n' ]]; then
    local iss iss_body
    iss="$(gh_api_fetch_issue "${owner}" "${repo}" "${closes}" || true)"
    iss_body="$(printf '%s' "${iss}" | cut -d'|' -f2 | gh_api_unb64)"
    if [[ -n "${iss_body}" ]]; then
      iss_body="$(strip_closing_references "${iss_body}")"
      echo "PR body is just the closing stub; reusing issue #${closes} as the PR body." >&2
      body="${iss_body}"
    fi
  fi

  case "${state}" in
    MERGED)
      echo "PR #${pr} is already merged. Nothing to do." >&2
      exit 0
      ;;
    CLOSED)
      echo "PR #${pr} is closed without merge. Nothing to do." >&2
      exit 0
      ;;
    OPEN) ;;
    *)
      echo "ERROR: unknown PR state: ${state}" >&2
      exit 1
      ;;
  esac
  if [[ -z "${head}" ]]; then
    echo "ERROR: PR #${pr} has no head branch; refusing to resume." >&2
    exit 1
  fi

  ensure_pr_branch_head "${owner}" "${repo}" "${head}"
  # Remember the base branch's checked-out tip for the same base-ref helpers as
  # start_issue: implement()/drive() call them with only the branch name.
  DEFAULT_BRANCH_OID=""
  if [[ -n "${base}" ]]; then
    DEFAULT_BRANCH_OID="$(git rev-parse --verify -q "origin/${base}^{commit}" 2>/dev/null || true)"
  fi
  # The PR's still-open review threads are gathered here, once, instead of
  # waiting for the review phase to hand them over mid-run.
  COLLECTED_CONTEXT="$(collect_initial_context "${owner}" "${repo}" "${pr}")"
  # Pass the PR's current draft state so drive() knows whether closing the
  # TODO.jsonl gate has to lift the draft; an empty field (older payload) is not a
  # draft.
  [[ "${draft}" == "true" ]] || draft="false"
  drive "${owner}" "${repo}" "${pr}" "${head}" "${base}" "${title}" "${body}" "${closes}" "${draft}"
}

main() {
  # On Windows, re-run under the configured Git Bash when this shell is WSL
  # (see driver_relaunch) so every helper shares the same path space.
  if driver_needs_relaunch; then
    driver_relaunch "$@" || true
  fi
  if [[ -n "${CONAHCNUJ_ORIG_PWD_WIN:-}" ]]; then
    cd "${CONAHCNUJ_ORIG_PWD_WIN}" 2>/dev/null || true
  fi
  if [[ $# -lt 1 ]]; then
    echo "Usage: $0 [--max-effort] <issue-or-pr-number>" >&2
    exit 1
  fi
  local input="" repo_info owner repo
  local max_effort=""
  local -a positional=()
  while [[ $# -gt 0 ]]; do
    case "${1}" in
      --max-effort)
        max_effort="1"
        shift
        ;;
      --)
        shift
        positional+=("$@")
        break
        ;;
      -*)
        echo "Unknown option: ${1}" >&2
        exit 1
        ;;
      *)
        positional+=("${1}")
        shift
        ;;
    esac
  done
  if [[ ${#positional[@]} -ne 1 ]]; then
    echo "Usage: $0 [--max-effort] <issue-or-pr-number>" >&2
    exit 1
  fi
  input="${positional[0]}"
  if [[ "${max_effort}" == "1" ]]; then
    export CONAHCNUJ_MAX_EFFORT="1"
  fi
  if [[ "${input}" == -* ]]; then
    echo "Unknown option: ${input}" >&2
    exit 1
  fi

  verify_opencode_environment

  repo_info="$(repo_detect)"
  owner="${repo_info%%/*}"
  repo="${repo_info#*/}"
  BUG_REPORT_TARGET="${repo_info}"
  # Keep the run log focused on what the agent and the driver actually do; the
  # target repository is already implied by the invocation and the bug report's
  # "Issue/PR" line, so announcing it here is just noise.

  # The reviewer a run hands the PR to is not always the repository owner: an
  # organisation cannot be assigned as a reviewer ("Reviews may only be requested
  # from collaborators"), and the human who owns the work is one of its admins.
  # Resolve an admin collaborator when the owner itself is not usable, falling
  # back to the owner for ordinary user-owned repositories. CONAHCNUJ_REVIEWER
  # overrides the choice outright.
  REVIEWER="${CONAHCNUJ_REVIEWER:-}"
  if [[ -z "${REVIEWER}" ]]; then
    REVIEWER="$(resolve_reviewer "${owner}" "${repo}")"
  fi
  if [[ -z "${REVIEWER}" ]]; then
    REVIEWER="${owner}"
  fi
  export REVIEWER

  # A target/origin mismatch (a stale workflow pin or a hand-rolled
  # CONAHCNUJ_REPO override) and a target the App installation cannot reach are
  # configuration errors, not driver bugs, so they stop the run before the
  # bug-report trap is registered: the clear error on stderr is the report, and
  # filing an issue for it would only add noise (#309 / #841).
  if [[ "${GH_API_TEST_MODE:-0}" != "1" ]]; then
    verify_repo_alignment "${repo_info}"
    verify_app_repo_access "${repo_info}"
  fi

  # File a bug report issue when the run terminates abnormally. Registered only
  # once owner/repo and the input are known: a usage error or a failed repo
  # detection has no target to report to and stays quiet.
  BUG_REPORT_INPUT="${input}"
  trap 'bug_exit_code=$?; report_bug_on_exit "${bug_exit_code}"' EXIT

  # Capture the run's stderr into a log so an abnormal exit can attach a
  # detailed error log to the bug report (see run_log_start).
  run_log_start

  if [[ "${GH_API_TEST_MODE:-0}" != "1" ]]; then
    bash "${HERE}/../gh-app/setup-git.sh"
  fi

  local issue is_pr
  if ! issue="$(gh_api_fetch_issue "${owner}" "${repo}" "${input}")"; then
    echo "ERROR: could not read issue/PR #${input}; aborting." >&2
    exit 1
  fi
  is_pr="$(printf '%s' "${issue}" | cut -d'|' -f4)"
  if [[ "${is_pr}" == "true" ]]; then
    echo "Input #${input} is a pull request; resuming it in place." >&2
    resume_pr "${owner}" "${repo}" "${input}"
  else
    start_issue "${owner}" "${repo}" "${input}" "${issue}"
  fi
}

# SOURCEABLE: tests set CONAHCNUJ_IMPORT=1 to source this file (instead of
# invoking main) so driver internals such as ensure_pr can be unit-tested.
if [[ "${CONAHCNUJ_IMPORT:-0}" != "1" ]]; then
  main "$@"
fi
