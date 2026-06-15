#!/usr/bin/env bash
# tests/selftest.sh — proves the harness itself works: a clean image passes, and
# every injected fault makes verify.sh go RED with exactly the right class. Also
# proves the xfail (known-issues) path turns a known drift YELLOW, and that a
# stale known-issues entry surfaces as an XPASS failure.
#
# This is the "negative / drift check": evidence that a genuinely broken image
# would be caught, not silently passed.
#
# Runs entirely in fixture mode — no Docker required. Exit 0 iff all meta-checks
# pass.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERIFY="$SCRIPT_DIR/verify.sh"

# Isolate the self-test from the repo's real known-issues.txt (override per-case).
export KNOWN_ISSUES_FILE="/dev/null"

if [[ -t 1 ]]; then
  G=$'\033[1;32m'; R=$'\033[1;31m'; B=$'\033[1m'; N=$'\033[0m'
else
  G=''; R=''; B=''; N=''
fi

ST_PASS=0
ST_FAIL=0
OUT=""
RC=0

run() { OUT="$("$@" 2>&1)"; RC=$?; }

ok() { ST_PASS=$((ST_PASS + 1)); printf '    %sok%s   %s\n' "$G" "$N" "$1"; }
no() {
  ST_FAIL=$((ST_FAIL + 1))
  printf '    %sFAIL%s %s\n' "$R" "$N" "$1"
  printf '%s\n' "$OUT" | sed 's/^/        | /'
}

want_rc()  { if [[ "$RC" -eq "$1" ]]; then ok "exit $RC ($2)"; else no "expected exit $1, got $RC ($2)"; fi; }
want_has() { if grep -qF "$1" <<<"$OUT"; then ok "contains: $1 ($2)"; else no "missing: $1 ($2)"; fi; }
want_not() { if grep -qF "$1" <<<"$OUT"; then no "must NOT contain: $1 ($2)"; else ok "absent: $1 ($2)"; fi; }

scenario() { printf '%s== %s ==%s\n' "$B" "$1" "$N"; }

# --- 1. clean fixture (richest flavor) passes ------------------------------
scenario "clean aws-azure-gcp-tf passes green"
run bash "$VERIFY" --flavor aws-azure-gcp --tool tf
want_rc 0 "clean image is green"
want_not "[FAIL]" "no failures on a clean image"

# --- 2. version drift -> DRIFT only ----------------------------------------
scenario "drift-iac classifies as DRIFT (and nothing else)"
run bash "$VERIFY" --flavor aws --tool tf --fault drift-iac
want_rc 1 "drift fails the run"
want_has "[FAIL][DRIFT]" "drift is classified DRIFT"
want_not "[FAIL][VARIANT]" "drift is not mis-classified as VARIANT"
want_not "[FAIL][ENTRYPOINT]" "drift is not mis-classified as ENTRYPOINT"

# --- 3. forbidden binary present -> VARIANT only ---------------------------
scenario "variant-extra classifies as VARIANT"
run bash "$VERIFY" --flavor aws --tool tf --fault variant-extra
want_rc 1 "extra forbidden binary fails the run"
want_has "[FAIL][VARIANT]" "extra binary is classified VARIANT"
want_not "[FAIL][DRIFT]" "not mis-classified as DRIFT"
want_not "[FAIL][ENTRYPOINT]" "not mis-classified as ENTRYPOINT"

# --- 4. required binary missing -> VARIANT ---------------------------------
scenario "variant-missing classifies as VARIANT"
run bash "$VERIFY" --flavor azure-gcp --tool ot --fault variant-missing
want_rc 1 "missing required binary fails the run"
want_has "[FAIL][VARIANT]" "missing binary is classified VARIANT"

# --- 5. entrypoint lies -> ENTRYPOINT only ---------------------------------
scenario "entrypoint-tamper classifies as ENTRYPOINT"
run bash "$VERIFY" --flavor plain --tool tf --fault entrypoint-tamper
want_rc 1 "entrypoint inconsistency fails the run"
want_has "[FAIL][ENTRYPOINT]" "tamper is classified ENTRYPOINT"
want_not "[FAIL][VARIANT]" "not mis-classified as VARIANT"

# --- 6. tag says one version, container another -> DRIFT(tag) --------------
scenario "tag<->content mismatch classifies as DRIFT"
run bash "$VERIFY" --flavor aws --tool tf --image "local/x:aws-tf-9.9.9-tg-1.0.8"
want_rc 1 "tag drift fails the run"
want_has "[FAIL][DRIFT]" "tag mismatch is classified DRIFT"
want_has "tag" "the failure is about the tag"

# --- 7. known-issues turns a drift YELLOW (xfail), not RED -----------------
scenario "registered known-issue -> XFAIL (suite stays green)"
ki="$(mktemp)"
printf '%s\n' 'aws-tf:tflint' >"$ki"
run env KNOWN_ISSUES_FILE="$ki" bash "$VERIFY" --flavor aws --tool tf --fault drift-helper
want_rc 0 "registered drift does not fail the suite"
want_has "[XFAIL]" "registered drift is reported as XFAIL"
want_not "[FAIL]" "no hard failure for a registered drift"
rm -f "$ki"

# --- 8. same drift WITHOUT registration is RED -----------------------------
scenario "unregistered drift -> FAIL DRIFT (proves xfail isn't hiding it)"
run env KNOWN_ISSUES_FILE="/dev/null" bash "$VERIFY" --flavor aws --tool tf --fault drift-helper
want_rc 1 "unregistered drift fails the run"
want_has "[FAIL][DRIFT]" "unregistered drift is RED"
want_has "tflint" "the drift is about tflint"

# --- 9. stale known-issue entry surfaces as XPASS failure ------------------
scenario "stale known-issue on a passing binary -> XPASS failure"
ki="$(mktemp)"
printf '%s\n' 'aws-tf:tflint' >"$ki"
run env KNOWN_ISSUES_FILE="$ki" bash "$VERIFY" --flavor aws --tool tf
want_rc 1 "a stale known-issue fails the run"
want_has "XPASS" "stale entry is flagged XPASS so it gets cleaned up"
rm -f "$ki"

# --- summary ---------------------------------------------------------------
total=$((ST_PASS + ST_FAIL))
printf '%s────────────────────────────────────────%s\n' "$B" "$N"
if [[ "$ST_FAIL" -eq 0 ]]; then
  printf '%sselftest: %d/%d meta-checks passed%s\n' "$G" "$ST_PASS" "$total" "$N"
  exit 0
else
  printf '%sselftest: %d/%d meta-checks FAILED%s\n' "$R" "$ST_FAIL" "$total" "$N"
  exit 1
fi
