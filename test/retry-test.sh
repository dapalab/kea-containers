#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# Tests for build/retry.sh. Delays are set to 0 so this runs in a second.
# Also run under busybox sh (RETRY_SHELL=sh in an Alpine container), because
# the Dockerfile runs retry.sh there.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SH="${RETRY_SHELL:-sh}"
RETRY=("$SH" "$HERE/../build/retry.sh")
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

pass() { printf '  \033[32mPASS\033[0m  %s\n' "$*"; }
fail() { printf '  \033[31mFAIL\033[0m  %s\n' "$*"; exit 1; }

# flaky <file> <failures-before-success>: fails that many times, then
# succeeds, printing "out" to stdout and "noise" to stderr every attempt.
cat > "$WORK/flaky" <<'SH'
#!/bin/sh
n=$(cat "$1" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$1"
echo noise >&2
[ "$n" -gt "$2" ] || exit 7
echo out
SH
chmod +x "$WORK/flaky"

out="$("${RETRY[@]}" -d 0 true)" || fail "a command that succeeds failed"
pass "success on the first attempt"

rm -f "$WORK/c"; out="$("${RETRY[@]}" -d 0 "$WORK/flaky" "$WORK/c" 2 2>"$WORK/err")" \
  || fail "two failures then success should succeed with 3 attempts"
[ "$(cat "$WORK/c")" = 3 ] || fail "expected 3 attempts, got $(cat "$WORK/c")"
[ "$out" = out ] || fail "stdout should hold only the command's output, got [$out]"
[ "$(grep -c '::warning::attempt' "$WORK/err")" = 2 ] || fail "expected 2 retry warnings"
pass "recovers after two failures, warns twice, stdout stays clean"

rm -f "$WORK/c"; rc=0; "${RETRY[@]}" -d 0 "$WORK/flaky" "$WORK/c" 5 >/dev/null 2>"$WORK/err" || rc=$?
[ "$rc" = 7 ] || fail "should exit with the command's own status (7), got $rc"
[ "$(cat "$WORK/c")" = 3 ] || fail "default should be 3 attempts, got $(cat "$WORK/c")"
grep -q '::error::failed 3 time' "$WORK/err" || fail "no ::error:: after giving up"
pass "gives up after 3 attempts with the command's exit status"

rm -f "$WORK/c"; rc=0; "${RETRY[@]}" -n 1 -d 0 "$WORK/flaky" "$WORK/c" 5 >/dev/null 2>&1 || rc=$?
[ "$rc" = 7 ] && [ "$(cat "$WORK/c")" = 1 ] || fail "-n 1 should mean exactly one attempt"
pass "-n 1 runs once"

rm -f "$WORK/c"; "${RETRY[@]}" -n 4 -d 0 -- "$WORK/flaky" "$WORK/c" 3 >/dev/null 2>&1 \
  || fail "-n 4 should allow three failures"
pass "-n and -- work"

# The waits: 1s then 2s with -d 1 (doubling), so at least 3s for 3 attempts.
rm -f "$WORK/c"; start=$(date +%s)
"${RETRY[@]}" -d 1 "$WORK/flaky" "$WORK/c" 2 >/dev/null 2>"$WORK/err" || fail "timed run failed"
took=$(( $(date +%s) - start ))
[ "$took" -ge 3 ] || fail "expected waits of 1s then 2s (>=3s), took ${took}s"
grep -q 'retrying in 1s' "$WORK/err" || fail "the first wait should be 1s"
grep -q 'retrying in 2s' "$WORK/err" || fail "the wait should double to 2s"
pass "waits double between attempts (1s, 2s)"

for bad in "-n x" "-d -1" "-n 0" "-q"; do
  rc=0
  # shellcheck disable=SC2086
  "${RETRY[@]}" $bad true >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] || fail "bad option [$bad] should exit 2, got $rc"
done
rc=0; "${RETRY[@]}" >/dev/null 2>&1 || rc=$?; [ "$rc" = 2 ] || fail "no command should exit 2"
pass "rejects bad options and a missing command"

printf '\n\033[32mAll retry tests passed (%s).\033[0m\n' "$SH"
