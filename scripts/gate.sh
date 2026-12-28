#!/usr/bin/env bash
# The Boop quality gate. Inputs arrive as env vars (set by action.yml):
#   BOOP_BASE_REF     github.base_ref — set only on pull_request events
#   INPUT_PR_REVIEW   'true' → a pull request is REVIEWED against its base, not scanned
#   INPUT_SCAN        'true' → re-index before checking (pushes / pr-review=false)
#   INPUT_CATEGORY    check category for `boop check`
#   INPUT_FAIL_ON     errors | warnings | never
#   INPUT_PROJECT_ID  optional project id
# Writes `issues` and `result` (passed|failed) to $GITHUB_OUTPUT.
#
# Why a pull request is reviewed and not scanned: the index holds ONE generation per repo, so
# scanning a PR's code replaces the default branch's index for everyone (and is refused by the
# server once default-branch protection is on, leaving `boop check` to grade the default
# branch's code instead of the PR's). `boop review --base <base>` reads the base branch's index
# and analyses the PR's changed files without writing anything.
set -euo pipefail

FAIL_ON="${INPUT_FAIL_ON:-errors}"
PID_ARGS=()
[ -n "${INPUT_PROJECT_ID:-}" ] && PID_ARGS=(--project-id "$INPUT_PROJECT_ID")

emit() { echo "issues=$1" >> "$GITHUB_OUTPUT"; echo "result=$2" >> "$GITHUB_OUTPUT"; }

if [ -n "${BOOP_BASE_REF:-}" ] && [ "${INPUT_PR_REVIEW:-true}" = "true" ]; then
  BASE="$BOOP_BASE_REF"
  # `--base` names both the git diff base and the index branch to read, so it must be the bare
  # branch name resolving locally. On a PR checkout HEAD is detached, so fetching the base into
  # refs/heads/<base> is safe. Shallow checkout → fetch just the tip (a two-dot diff needs trees,
  # not history); full checkout → a normal fetch (a --depth fetch would make it shallow).
  DEPTH=()
  [ "$(git rev-parse --is-shallow-repository)" = "true" ] && DEPTH=(--depth=1)
  git fetch --no-tags -q ${DEPTH[@]+"${DEPTH[@]}"} origin "+refs/heads/$BASE:refs/heads/$BASE" \
    || echo "::warning::could not fetch base branch '$BASE'"
  if ! git rev-parse -q --verify "refs/heads/$BASE^{commit}" >/dev/null; then
    echo "::error::base branch '$BASE' is not available locally; cannot review this pull request"
    emit 0 failed
    exit 1
  fi

  set +e
  OUTPUT=$(boop review --base "$BASE" ${PID_ARGS[@]+"${PID_ARGS[@]}"} 2>&1)
  CODE=$?
  set -e
  echo "$OUTPUT"
  ISSUES=$(sed -nE 's/.*found ([0-9]+) violation.*/\1/p' <<<"$OUTPUT" | tail -1)
  ISSUES=${ISSUES:-0}

  # boop review: 0 = clean, 1 = warnings only, 2 = errors. A CLI failure (bad key, no project)
  # also exits 1, so "warnings only" is trusted only with its own summary line.
  if [ "$CODE" = 0 ]; then
    emit "$ISSUES" passed; exit 0
  elif [ "$CODE" = 1 ] && grep -q "Warnings found" <<<"$OUTPUT"; then
    if [ "$FAIL_ON" = "warnings" ]; then emit "$ISSUES" failed; exit 1; fi
    emit "$ISSUES" passed; exit 0
  fi
  emit "$ISSUES" failed
  [ "$FAIL_ON" = "never" ] && exit 0
  exit "$CODE"
fi

# Push (or pr-review: false): re-index, then gate on the checks.
if [ "${INPUT_SCAN:-true}" = "true" ]; then
  boop scan ${PID_ARGS[@]+"${PID_ARGS[@]}"}
fi

CHECK_ARGS=("${INPUT_CATEGORY:-all}" ${PID_ARGS[@]+"${PID_ARGS[@]}"})
[ "$FAIL_ON" = "warnings" ] && CHECK_ARGS+=(--strict)
set +e
OUTPUT=$(boop check "${CHECK_ARGS[@]}" 2>&1)
CODE=$?
set -e
echo "$OUTPUT"
ISSUES=$(sed -nE 's/.*Found ([0-9]+) issue.*/\1/p' <<<"$OUTPUT" | tail -1)
ISSUES=${ISSUES:-0}
if [ "$CODE" = 0 ]; then
  emit "$ISSUES" passed
else
  emit "$ISSUES" failed
  [ "$FAIL_ON" != "never" ] && exit "$CODE"
fi
exit 0
