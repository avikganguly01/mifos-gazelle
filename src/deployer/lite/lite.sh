#!/usr/bin/env bash
# PH-EE Lite entry point: up | down | status | logs <name>   (this commit: Kafka and Zeebe only)
# With LITE_SOURCE_ONLY=1, sourcing this file only defines the functions.
set -euo pipefail
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'

is_windows() { case "$(uname -s)" in MINGW*|MSYS*) return 0 ;; *) return 1 ;; esac; }

native_path() {
  if is_windows; then cygpath -m "$1"; else printf '%s\n' "$1"; fi
}

LITE_DIR="$(native_path "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)")"
cd "$LITE_DIR"
mkdir -p run logs
# Java classpath entries are separated by ';' on Windows and ':' elsewhere
if is_windows; then PSEP=';'; else PSEP=':'; fi

load_settings() {
  set -a
  # shellcheck disable=SC1091
  source "$LITE_DIR/lite.properties"
  # shellcheck disable=SC1091
  if [ -f "$LITE_DIR/.env" ]; then source "$LITE_DIR/.env"; fi
  set +a
}

# Image name of a PID ("java.exe" / "java"); empty when the PID does not exist.
image_of() {
  if is_windows; then
    local line
    line="$(tasklist /FI "PID eq $1" /FO CSV /NH 2>/dev/null | head -n 1 | tr -d '\r')"
    case "$line" in \"*) line="${line%%,*}"; line="${line#\"}"; printf '%s\n' "${line%\"}" ;; esac
  else
    ps -p "$1" -o comm= 2>/dev/null || true
  fi
}

is_running() {
  local pf="run/$1.pid" pid img
  [ -f "$pf" ] || return 1
  pid="$(tr -d '\r\n ' <"$pf")"
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  img="$(image_of "$pid")"
  if is_windows; then [ "$img" = "java.exe" ]; else case "$img" in *java*) return 0 ;; *) return 1 ;; esac; fi
}

port_open() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

# start_process NAME PORT [VAR=value ...] -- JAVA_ARG...
start_process() {
  local name="$1" port="$2" pair
  shift 2
  local vars=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do vars+=("$1"); shift; done
  shift
  if is_running "$name"; then echo "$name is already running"; return 1; fi
  if [ "$port" -gt 0 ] && port_open "$port"; then echo "port $port is in use by another program"; return 1; fi
  for pair in ${vars[@]+"${vars[@]}"}; do export "${pair?}"; done
  java "$@" >"logs/$name.log" 2>&1 </dev/null &
  local pid=$!
  for pair in ${vars[@]+"${vars[@]}"}; do unset "${pair%%=*}"; done
  if is_windows; then
    pid="$(cat "/proc/$pid/winpid")"
  fi
  printf '%s\n' "$pid" >"run/$name.pid"
}

# ponytail: after a reboot a PID file can name another JVM, and `down` would kill that one process.
# Upgrade: check that the PID owns the service port before killing it.
stop_process() {
  local name="$1" pid i
  if ! is_running "$name"; then rm -f "run/$name.pid"; return 0; fi
  pid="$(tr -d '\r\n ' <"run/$name.pid")"
  if is_windows; then
    taskkill /PID "$pid" /F >/dev/null 2>&1 || true
  else
    kill -TERM "$pid" 2>/dev/null || true
    for i in $(seq 1 30); do is_running "$name" || break; sleep 1; done
    if is_running "$name"; then kill -KILL "$pid" 2>/dev/null || true; fi
  fi
  for i in $(seq 1 50); do is_running "$name" || break; sleep 0.2; done
  if is_running "$name"; then return 1; fi
  rm -f "run/$name.pid"
}

wait_port() {
  local port="$1" timeout="$2" t=0
  while ! port_open "$port"; do
    [ "$t" -ge "$timeout" ] && return 1
    sleep 1; t=$((t + 1))
  done
}

http_status() {
  local line
  line="$( (
    exec 3<>"/dev/tcp/127.0.0.1/$1" || exit 1
    printf 'GET %s HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n' "$2" >&3
    read -r -t 5 l <&3 && printf '%s' "$l"
  ) 2>/dev/null || true)"
  line="$(printf '%s' "$line" | tr -d '\r' | awk '{print $2}')"
  if [[ "$line" =~ ^[0-9]{3}$ ]]; then printf '%s\n' "$line"; else printf '000\n'; fi
}

wait_http() {
  local name="$1" port="$2" path="$3" timeout="$4" t=0 code
  while :; do
    code="$(http_status "$port" "$path")"
    case "$code" in 2??) return 0 ;; esac
    if [ "$t" -ge "$timeout" ]; then
      echo "$name did not answer 2xx on port $port $path within ${timeout}s; last log lines:"
      tail -n 40 "logs/$name.log" || true
      return 1
    fi
    sleep 1; t=$((t + 1))
  done
}

rss_mb() {
  if is_windows; then
    local kb
    kb="$(tasklist /FI "PID eq $1" /FO CSV /NH 2>/dev/null | head -n 1 | tr -d '\r' | sed -E 's/.*,"([^"]*) K"$/\1/' | tr -dc '0-9')"
    echo $(( ${kb:-0} / 1024 ))
  else
    echo $(( $(ps -o rss= -p "$1" 2>/dev/null | tr -d ' ' || echo 0) / 1024 ))
  fi
}

java_pids() {
  if is_windows; then
    tasklist /FI "IMAGENAME eq java.exe" /FO CSV /NH 2>/dev/null | tr -d '\r' | sed -nE 's/^"java\.exe","([0-9]+)".*/\1/p'
  else
    ps -A -o pid=,comm= | awk '$2 ~ /java/ {print $1}'
  fi
}

# ---- commands ----------------------------------------------------------------

KNOWN="kafka zeebe"

cmd_up() {
  load_settings
  ./gradlew --no-daemon liteManifest
  # shellcheck disable=SC1091
  while IFS='=' read -r k v; do export "$k=$v"; done < build/lite/manifest.env
  if ! is_running kafka && ! is_running zeebe; then java_pids >run/baseline.pids; fi

  # Kafka
  if is_running kafka; then
    echo "kafka already running"
  else
    {
      cat config/kafka.properties
      echo "listeners=PLAINTEXT://127.0.0.1:$LITE_PORT_KAFKA,CONTROLLER://127.0.0.1:$LITE_PORT_KAFKA_CONTROLLER"
      echo "advertised.listeners=PLAINTEXT://127.0.0.1:$LITE_PORT_KAFKA"
      echo "controller.quorum.voters=1@localhost:$LITE_PORT_KAFKA_CONTROLLER"
      echo "log.dirs=$LITE_DIR/data/kafka"
    } >run/kafka.properties
    if [ ! -f data/kafka/meta.properties ]; then
      local id
      id="$(java "-Dlog4j.configuration=file:$LITE_DIR/config/kafka-log4j.properties" -cp "$KAFKA_LIBS/*" kafka.tools.StorageTool random-uuid | tail -n 1 | tr -d '\r')"
      java "-Dlog4j.configuration=file:$LITE_DIR/config/kafka-log4j.properties" -cp "$KAFKA_LIBS/*" kafka.tools.StorageTool format -t "$id" -c run/kafka.properties
    fi
    SECONDS=0
    start_process kafka "$LITE_PORT_KAFKA" -- -Xmx256m -XX:+UseSerialGC \
      "-Dlog4j.configuration=file:$LITE_DIR/config/kafka-log4j.properties" \
      -cp "$KAFKA_LIBS/*" kafka.Kafka run/kafka.properties
  fi
  if ! wait_port "$LITE_PORT_KAFKA" "$LITE_TIMEOUT_KAFKA"; then
    echo "kafka did not open port $LITE_PORT_KAFKA within ${LITE_TIMEOUT_KAFKA}s; last log lines:"
    tail -n 40 logs/kafka.log || true
    return 1
  fi
  echo "kafka up in ${SECONDS}s"

  # Zeebe
  if is_running zeebe; then
    echo "zeebe already running"
  else
    mkdir -p data/zeebe
    SECONDS=0
    # -D, not a --spring.config... argument: Zeebe 8.2's StandaloneBroker ignores program arguments
    # app.home only decides where Zeebe's log4j2.xml puts its rolling file: keep it out of build/infra (liteInfraZeebe syncs that folder)
    start_process zeebe "$LITE_PORT_ZEEBE_GATEWAY" \
      "ZEEBE_BROKER_DATA_DIRECTORY=$LITE_DIR/data/zeebe" \
      "ZEEBE_BROKER_EXPORTERS_KAFKA_JARPATH=$EXPORTER_JAR" \
      "ZEEBE_BROKER_EXPORTERS_KAFKA_ARGS_KAFKAURL=localhost:$LITE_PORT_KAFKA" \
      "ZEEBE_BROKER_GATEWAY_NETWORK_PORT=$LITE_PORT_ZEEBE_GATEWAY" \
      "ZEEBE_BROKER_NETWORK_COMMANDAPI_PORT=$LITE_PORT_ZEEBE_COMMAND" \
      "ZEEBE_BROKER_NETWORK_INTERNALAPI_PORT=$LITE_PORT_ZEEBE_INTERNAL" \
      "SERVER_PORT=$LITE_PORT_ZEEBE_MONITORING" \
      "SERVER_ADDRESS=127.0.0.1" \
      "ZEEBE_BROKER_NETWORK_HOST=127.0.0.1" \
      "ZEEBE_BROKER_GATEWAY_NETWORK_HOST=127.0.0.1" \
      -- -Xmx512m -XX:+UseSerialGC -XX:+ExitOnOutOfMemoryError -Dfile.encoding=UTF-8 -Xshare:auto \
      -Dapp.name=broker "-Dapp.home=$LITE_DIR/run/zeebe-home" "-Dbasedir=$ZEEBE_HOME" \
      "-Dspring.config.additional-location=file:$LITE_DIR/config/zeebe.yml" \
      -cp "$ZEEBE_HOME/config$PSEP$ZEEBE_HOME/lib/*" io.camunda.zeebe.broker.StandaloneBroker
  fi
  wait_http zeebe "$LITE_PORT_ZEEBE_MONITORING" /ready "$LITE_TIMEOUT_ZEEBE"
  echo "zeebe up in ${SECONDS}s"
  echo "infra healthy"
}

cmd_down() {
  local rc=0 n
  for n in zeebe kafka; do
    if ! stop_process "$n"; then echo "$n is still running"; rc=1; fi
  done
  [ "$rc" -eq 0 ] && echo "infra down"
  return "$rc"
}

cmd_status() {
  load_settings
  local n port pid mb total=0 state other=0 p
  local managed=" "
  printf '%-18s %-5s %-6s %-8s %s\n' NAME STATE PORT PID MB
  for n in $KNOWN; do
    case "$n" in kafka) port="$LITE_PORT_KAFKA" ;; zeebe) port="$LITE_PORT_ZEEBE_GATEWAY" ;; esac
    if is_running "$n"; then
      pid="$(tr -d '\r\n ' <"run/$n.pid")"; mb="$(rss_mb "$pid")"; state=up
      total=$((total + mb)); managed="$managed$pid "
    else
      pid=-; mb=-; state=down
    fi
    printf '%-18s %-5s %-6s %-8s %s\n' "$n" "$state" "$port" "$pid" "$mb"
  done
  if [ -f run/baseline.pids ]; then
    for p in $(java_pids); do
      grep -qx "$p" run/baseline.pids && continue
      case "$managed" in *" $p "*) continue ;; esac
      other=$((other + $(rss_mb "$p")))
    done
  fi
  total=$((total + other))
  printf '%-18s %-5s %-6s %-8s %s\n' "other java since up" "" "" "" "$other"
  if [ "$total" -le 6144 ]; then echo "total ${total} MB of 6144 MB budget: OK"; else echo "total ${total} MB of 6144 MB budget: OVER"; fi
}

cmd_logs() {
  local name="${1:-}" n
  for n in $KNOWN; do
    if [ "$n" = "$name" ]; then exec tail -n 200 -f "logs/$n.log"; fi
  done
  echo "unknown name '$name'; known: $KNOWN"
  return 1
}

main() {
  case "${1:-}" in
    up) cmd_up ;;
    down) cmd_down ;;
    status) cmd_status ;;
    logs) cmd_logs "${2:-}" ;;
    *) echo "usage: lite.sh up | down | status | logs <name>"; return 1 ;;
  esac
}

if [ "${LITE_SOURCE_ONLY:-}" != "1" ]; then main "$@"; fi
