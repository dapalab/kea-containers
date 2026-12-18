#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
#
# retry.sh [-n ATTEMPTS] [-d DELAY] [-x FACTOR] [--] COMMAND [ARGS...]
#
# Run COMMAND, and if it fails, run it again, up to ATTEMPTS times in all
# (default 3). Waits DELAY seconds before the first retry (default 15),
# multiplying the wait by FACTOR each time (default 2): 15s, then 30s.
# Exits with COMMAND's status from the last attempt.
#
# For network operations only: a download, a registry push or pull, an API
# call. Never for a test or a check that could fail at random for reasons of
# its own, because a retry would hide exactly the bug the test is there to
# find (the smoke test's `| head -1` race was re-run in October 2026 instead
# of fixed, and came back). A check whose answer can't change between
# attempts, like inspecting a manifest or verifying a signature, is fine to
# retry: a retry can only cost time, never turn a real failure into a pass.
# See D33.
#
# POSIX sh, because the Dockerfile uses it too, under Alpine's busybox ash
# (bind-mounted for each RUN, so it's never part of an image). Messages go to
# stderr, so `x="$(retry.sh cmd)"` captures only the command's own output.
# In GitHub Actions, ::warning:: and ::error:: lines become annotations.
set -u

attempts=3 delay=15 factor=2
while [ $# -gt 0 ]; do
  case "$1" in
    -n) attempts="$2"; shift 2 ;;
    -d) delay="$2"; shift 2 ;;
    -x) factor="$2"; shift 2 ;;
    --) shift; break ;;
    -*) echo "retry.sh: unknown option $1" >&2; exit 2 ;;
    *) break ;;
  esac
done
if [ $# -eq 0 ]; then
  echo "usage: retry.sh [-n attempts] [-d delay] [-x factor] [--] command..." >&2
  exit 2
fi
case "$attempts$delay$factor" in
  *[!0-9]*) echo "retry.sh: -n, -d and -x take whole numbers" >&2; exit 2 ;;
esac
[ "$attempts" -ge 1 ] || { echo "retry.sh: -n must be at least 1" >&2; exit 2; }

n=1
while :; do
  "$@"
  rc=$?
  [ "$rc" -eq 0 ] && exit 0
  if [ "$n" -ge "$attempts" ]; then
    echo "::error::failed ${attempts} time(s), giving up (exit ${rc}): $*" >&2
    exit "$rc"
  fi
  echo "::warning::attempt ${n}/${attempts} failed (exit ${rc}), retrying in ${delay}s: $*" >&2
  sleep "$delay"
  delay=$((delay * factor))
  n=$((n + 1))
done
