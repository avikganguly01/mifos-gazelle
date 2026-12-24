#!/usr/bin/env bash
# Starts and stops a real Java process with lite.sh's functions, in a folder whose name has a space.
set -euo pipefail
lite="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
mkdir "$tmp/lite dir"
cp "$lite/lite.sh" "$lite/tests/Sleeper.java" "$tmp/lite dir/"
cd "$tmp/lite dir"
LITE_SOURCE_ONLY=1 source ./lite.sh
trap 'kill $(jobs -p) 2>/dev/null || true; wait; cd /; rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*"; exit 1; }

start_process sleeper 18999 -- Sleeper.java --listen 18999 /fineract
wait_port 18999 30 || fail "the process did not start"
is_running sleeper || fail "a running process counts as down"
grep -qx /fineract logs/sleeper.log || fail "Git Bash turned /fineract into a Windows path"
(start_process sleeper 0 -- -version) && fail "the same process started twice"
(start_process other 18999 -- -version) && fail "a port in use was accepted"

pid="$(cat run/sleeper.pid)"
stop_process sleeper || fail "stop did not work"
[ -z "$(image_of "$pid")" ] || fail "the process is still there after stop"

# A PID file left by a crash can name another program, here this shell. It must not be killed.
if is_windows; then cat "/proc/$$/winpid"; else echo $$; fi >run/stale.pid
is_running stale && fail "another program counts as ours"
stop_process stale
echo PASS
