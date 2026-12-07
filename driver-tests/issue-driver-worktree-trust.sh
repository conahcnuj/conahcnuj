#!/usr/bin/env bash
# issue-driver.yml must trust the target work tree in the job's own global git
# config before it runs the driver.
#
# `actions/checkout` adds `safe.directory` to a *temporary* HOME that it
# discards when the step ends (the log says "Temporarily overriding HOME=...").
# A work tree owned by another user - the runner owns the workspace directory
# while the job's container runs as root - is therefore still "dubious
# ownership" for the next step. setup-git.sh repairs that on main, but a caller
# that pins the reusable workflow to a commit from before the repair runs the
# old helper, whose `git config --local` then dies with
# "fatal: --local can only be used inside a git repository" (exit 128) and
# files another recurring bug report (#1053 / #1055 / #1063 / #1065).
#
# Trusting the work tree at the workflow level happens before any driver code,
# so the run works regardless of which driver version the caller pinned.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/.." && pwd)"
WF="${REPO}/.github/workflows/issue-driver.yml"

[[ -f "${WF}" ]] || { echo "FAIL: missing ${WF}"; exit 1; }

# It must be a write to the persistent global config for the workspace root:
# a temporary HOME or a repository-local config would not survive into the
# driver step. The literal `${GITHUB_WORKSPACE}` is what the workflow file
# contains, so it must stay in single quotes.
# shellcheck disable=SC2016
grep -Fq 'git config --global --add safe.directory "${GITHUB_WORKSPACE}"' "${WF}" \
  || { echo "FAIL: issue-driver.yml does not add GITHUB_WORKSPACE to the global safe.directory"; exit 1; }

trust_line="$(grep -n 'name: Trust the target work tree' "${WF}" | head -1 | cut -d: -f1)"
run_line="$(grep -n 'name: Run the conahcnuj driver' "${WF}" | head -1 | cut -d: -f1)"
[[ -n "${trust_line}" ]] || { echo "FAIL: missing the work-tree trust step"; exit 1; }
[[ -n "${run_line}" ]] || { echo "FAIL: missing the driver run step"; exit 1; }
(( trust_line < run_line )) \
  || { echo "FAIL: the work tree must be trusted before the driver runs"; exit 1; }

echo "issue-driver work-tree trust test passed"
