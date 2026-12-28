#!/usr/bin/env bash
# Tests scripts/gate.sh against a fake `boop` (records argv, exits as told) and a throwaway git
# remote, so no network or API key is needed. Run: bash tests/gate.test.sh
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
GATE="$ROOT/scripts/gate.sh"
fails=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; fails=$((fails + 1)); }

setup() {
  T=$(mktemp -d)
  git init -q --bare -b main "$T/origin.git"
  git clone -q "$T/origin.git" "$T/seed" 2>/dev/null
  (cd "$T/seed" && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m base && echo a > a.ts && git add a.ts \
    && git -c user.email=t@t -c user.name=t commit -q -m main && git push -q origin main)
  # The job's checkout: a shallow, detached PR commit (like actions/checkout on pull_request).
  git clone -q --depth=1 "file://$T/origin.git" "$T/ws" 2>/dev/null
  (cd "$T/ws" && git checkout -q --detach && echo b > b.ts && git add b.ts && git -c user.email=t@t -c user.name=t commit -q -m pr \
    && git branch -D main -q)
  mkdir -p "$T/bin"
  cat > "$T/bin/boop" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_LOG"
case "$1" in
  review) printf '%b' "${FAKE_REVIEW_OUT:-}"; exit "${FAKE_REVIEW_EXIT:-0}" ;;
  check)  printf '%b' "${FAKE_CHECK_OUT:-}"; exit "${FAKE_CHECK_EXIT:-0}" ;;
  *) exit 0 ;;
esac
FAKE
  chmod +x "$T/bin/boop"
  export FAKE_LOG="$T/calls" GITHUB_OUTPUT="$T/out"
  : > "$FAKE_LOG"; : > "$GITHUB_OUTPUT"
  unset FAKE_REVIEW_OUT FAKE_REVIEW_EXIT FAKE_CHECK_OUT FAKE_CHECK_EXIT
}
run_gate() { (cd "$T/ws" && PATH="$T/bin:$PATH" bash "$GATE") >"$T/stdout" 2>&1; echo $?; }
out() { grep "^$1=" "$GITHUB_OUTPUT" | tail -1 | cut -d= -f2-; }

# 1. A pull request is reviewed against its base, never scanned (a scan would replace the
#    default branch's shared index), and the base becomes a local branch so --base names it.
setup; export BOOP_BASE_REF=main INPUT_SCAN=true INPUT_PR_REVIEW=true INPUT_FAIL_ON=errors INPUT_CATEGORY=all INPUT_PROJECT_ID=""
export FAKE_REVIEW_OUT='INFO: Analyzed 1 file(s) — found 0 violation(s)\n'; code=$(run_gate)
[ "$code" = 0 ] && pass "PR clean review exits 0" || fail "PR clean review exits 0 (got $code)"
grep -q "^review --base main" "$FAKE_LOG" && pass "PR runs 'boop review --base main'" || fail "PR runs review --base main: $(cat "$FAKE_LOG")"
grep -qE "^(scan|check)" "$FAKE_LOG" && fail "PR must not scan or check: $(cat "$FAKE_LOG")" || pass "PR does not scan or check"
(cd "$T/ws" && git rev-parse -q --verify refs/heads/main >/dev/null) && pass "base fetched as a local branch" || fail "base fetched as a local branch"
[ "$(out result)" = passed ] && pass "result=passed" || fail "result=passed (got $(out result))"

# 2. Errors fail the PR by default.
setup; export FAKE_REVIEW_EXIT=2 FAKE_REVIEW_OUT='INFO: Analyzed 1 file(s) — found 3 violation(s)\nERROR: ❌ Errors found — fix before proceeding.\n'; code=$(run_gate)
[ "$code" != 0 ] && pass "errors fail the PR" || fail "errors fail the PR"
[ "$(out result)" = failed ] && [ "$(out issues)" = 3 ] && pass "result=failed issues=3" || fail "result/issues (got $(out result)/$(out issues))"

# 3. Warnings only: pass under fail-on=errors, fail under fail-on=warnings.
setup; export FAKE_REVIEW_EXIT=1 FAKE_REVIEW_OUT='INFO: Analyzed 1 file(s) — found 2 violation(s)\nWARNING: ⚠️  Warnings found — review recommended.\n'; code=$(run_gate)
[ "$code" = 0 ] && pass "warnings pass under fail-on=errors" || fail "warnings pass under fail-on=errors (got $code)"
setup; export INPUT_FAIL_ON=warnings; export FAKE_REVIEW_EXIT=1 FAKE_REVIEW_OUT='WARNING: ⚠️  Warnings found — review recommended.\n'; code=$(run_gate)
[ "$code" != 0 ] && pass "warnings fail under fail-on=warnings" || fail "warnings fail under fail-on=warnings"
export INPUT_FAIL_ON=errors

# 4. Exit 1 WITHOUT the warnings line is a CLI failure (bad key, no project), never a pass.
setup; export FAKE_REVIEW_EXIT=1 FAKE_REVIEW_OUT='Error: no project ID\n'; code=$(run_gate)
[ "$code" != 0 ] && pass "a failed review run fails the PR" || fail "a failed review run must not pass"

# 5. fail-on=never is advisory, even on errors.
setup; export INPUT_FAIL_ON=never; export FAKE_REVIEW_EXIT=2 FAKE_REVIEW_OUT='ERROR: ❌ Errors found — fix before proceeding.\n'; code=$(run_gate)
[ "$code" = 0 ] && [ "$(out result)" = failed ] && pass "fail-on=never exits 0, result=failed" || fail "fail-on=never (code $code, result $(out result))"
export INPUT_FAIL_ON=errors

# 6. A push (no base ref) keeps scan + check.
setup; export BOOP_BASE_REF=""; export FAKE_CHECK_OUT='Found 0 issues\n'; code=$(run_gate)
[ "$code" = 0 ] && [ "$(head -1 "$FAKE_LOG" | cut -d' ' -f1)" = scan ] && grep -q "^check all" "$FAKE_LOG" && pass "push runs scan then check" || fail "push scan+check (code $code): $(cat "$FAKE_LOG")"
setup; export FAKE_CHECK_EXIT=1; code=$(run_gate)
[ "$code" != 0 ] && [ "$(out result)" = failed ] && pass "push check failure fails" || fail "push check failure"

# 7. pr-review=false opts a PR back into scan + check.
setup; export BOOP_BASE_REF=main INPUT_PR_REVIEW=false; code=$(run_gate)
grep -q "^scan" "$FAKE_LOG" && grep -q "^check" "$FAKE_LOG" && ! grep -q "^review" "$FAKE_LOG" && pass "pr-review=false scans + checks" || fail "pr-review=false: $(cat "$FAKE_LOG")"
export INPUT_PR_REVIEW=true

# 8. project-id is forwarded.
setup; export INPUT_PROJECT_ID=11111111-2222-3333-4444-555555555555; code=$(run_gate)
grep -q -- "--project-id 11111111-2222-3333-4444-555555555555" "$FAKE_LOG" && pass "project-id forwarded" || fail "project-id forwarded: $(cat "$FAKE_LOG")"

echo; [ "$fails" = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
