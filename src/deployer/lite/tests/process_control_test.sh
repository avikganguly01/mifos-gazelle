#!/usr/bin/env bash
# Checks lite.sh's process functions from a copy under a folder whose name has a space.
set -euo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
W="$TMP/lite dir"
mkdir -p "$W/tests"
cp "$SRC/lite.sh" "$W/"
cp "$SRC/tests/Sleeper.java" "$W/tests/"
cd "$W"
export LITE_SOURCE_ONLY=1
# shellcheck disable=SC1091
source ./lite.sh
mkdir -p run logs

fail() { echo "FAIL $*"; stop_process sleeper || true; stop_process listener || true; exit 1; }
pass() { echo "PASS $1"; }
# the PID is gone from the process list
gone() {
  if [[ "$(uname -s)" == MINGW* || "$(uname -s)" == MSYS* ]]; then
    ! tasklist /FI "PID eq $1" /FO CSV /NH | grep -q "\"$1\""
  else
    ! ps -p "$1" >/dev/null 2>&1
  fi
}

# a: a Java argument starting with / reaches Java unchanged; the PID is Java itself
start_process sleeper 0 -- tests/Sleeper.java /fineract || fail a start
sleep 3
is_running sleeper || fail a is_running
pid="$(cat run/sleeper.pid)"
if [[ "$(uname -s)" == MINGW* || "$(uname -s)" == MSYS* ]]; then
  img="$(tasklist /FI "PID eq $pid" /FO CSV /NH | cut -d, -f1 | tr -d '"\r')"
  [ "$img" = "java.exe" ] || fail "a image=$img"
else
  ps -p "$pid" -o comm= | grep -q java || fail a image
fi
grep -qx '/fineract' logs/sleeper.log || fail "a log: $(cat logs/sleeper.log)"
pass a

# b: a second start is refused while the first runs
if (start_process sleeper 0 -- tests/Sleeper.java) >/dev/null 2>&1; then fail b second start succeeded; fi
pass b

# c: stop works and the PID is gone
stop_process sleeper || fail c stop
if is_running sleeper; then fail c still running; fi
gone "$pid" || fail c listed
pass c

# d: a stale PID file pointing at a non-Java process reads as down and is never killed
if [[ "$(uname -s)" == MINGW* || "$(uname -s)" == MSYS* ]]; then cat /proc/$$/winpid > run/stale.pid; else echo $$ > run/stale.pid; fi
if is_running stale; then fail d is_running stale; fi
stop_process stale || true
kill -0 $$ || fail d shell died
pass d

# e: the folder has a space (cases a-d ran in it)
case "$PWD" in *" "*) pass e ;; *) fail e no space ;; esac

# f: nothing listens on port 1
[ "$(http_status 1 /)" = "000" ] || fail f
pass f

# g: a busy port is refused
start_process listener 0 -- tests/Sleeper.java --listen 18999 || fail g listener
wait_port 18999 30 || fail g wait_port
out="$( (start_process other 18999 -- tests/Sleeper.java) 2>&1 || true)"
case "$out" in *"port 18999 is in use by another program"*) ;; *) fail "g message: $out" ;; esac
is_running other && fail g other started
stop_process listener || fail g stop listener
pass g
