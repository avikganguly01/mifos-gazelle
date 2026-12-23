#!/usr/bin/env bash
# PH-EE Lite entry point: up [--with-fineract] | down | status | logs <name> | clean [--db] | test [TAG_EXPRESSION] | unit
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
  # the password reaches only the processes that use it (dbInit/dbDrop, ops-app, importer-rdbms), each by name
  export -n LITE_PG_PASSWORD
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

KNOWN="kafka zeebe ops-app importer-rdbms channel mock-payment-schema"
# ams-mifosx and wiremock count when run/stack.env says the last up started them; cmd_up decides for itself
if grep -qx 'WITH_FINERACT=1' run/stack.env 2>/dev/null; then KNOWN="$KNOWN ams-mifosx wiremock"; fi
# Gazelle's own flags for every Spring service (paymenthub-ee-connector-channel.yaml:157)
SPRING_JVM=(-Xms128m -Xmx256m -XX:+UseSerialGC -XX:ReservedCodeCacheSize=64m -XX:MaxMetaspaceSize=128m)

# prints "<running> <total>" for the KNOWN services
count_running() {
  local n running=0 total=0
  for n in $KNOWN; do
    total=$((total + 1))
    if is_running "$n"; then running=$((running + 1)); fi
  done
  echo "$running $total"
}

cmd_up() {
  local fin="" wf=0 n p j ver busy running=0 total=0
  case "${1:-}" in
    "") ;;
    --with-fineract) fin=-PwithFineract; wf=1; KNOWN="${KNOWN% ams-mifosx wiremock} ams-mifosx wiremock" ;;
    *) echo "unknown option '$1'; usage: lite.sh up [--with-fineract]"; return 1 ;;
  esac
  load_settings
  if [ -z "${LITE_PG_PASSWORD:-}" ]; then echo "LITE_PG_PASSWORD is not set (put it in .env)"; return 1; fi
  # gradlew runs on JAVA_HOME, the services on PATH's java
  for j in java ${JAVA_HOME:+"$JAVA_HOME/bin/java"}; do
    ver="$("$j" -version 2>&1 | sed -nE 's/.*version "([^"]*)".*/\1/p' | head -n 1 || true)"
    if [ "${ver%%.*}" != "21" ]; then echo "java 21 is required, $j -version reports ${ver:-nothing}"; return 1; fi
  done
  read -r running total <<<"$(count_running)"
  if [ "$running" -eq "$total" ]; then echo "already up (./lite.sh status)"; return 0; fi
  if [ "$running" -gt 0 ]; then echo "partly running: ./lite.sh down first"; return 1; fi
  # a pid file whose process is gone is stale: a failed up's trap must not kill a reused PID. Checked per
  # service, so an ams-mifosx or WireMock left by an earlier --with-fineract up keeps its file for down
  for n in kafka zeebe ops-app importer-rdbms channel mock-payment-schema ams-mifosx wiremock; do
    is_running "$n" || rm -f "run/$n.pid"
  done
  # nothing runs, so this up's flag decides the list (run/stack.env may name a stopped --with-fineract stack)
  if [ "$wf" = 0 ]; then KNOWN="${KNOWN% ams-mifosx wiremock}"; fi

  # from here on a failed step stops whatever started (the trap is cleared at the end of a good up)
  trap 'echo "up failed, stopping what started"; cmd_down' EXIT
  java_pids >run/baseline.pids
  # nothing of ours runs, so an open port belongs to another program; this covers the health ports
  # (9600, 5000, the channel actuator) too, where a squatter would otherwise answer the health check.
  # Probed in parallel: on Windows a closed port takes about 2 s to refuse a connection.
  busy="$(for p in "$LITE_PORT_KAFKA" "$LITE_PORT_KAFKA_CONTROLLER" "$LITE_PORT_ZEEBE_GATEWAY" "$LITE_PORT_ZEEBE_COMMAND" \
    "$LITE_PORT_ZEEBE_INTERNAL" "$LITE_PORT_ZEEBE_MONITORING" "$LITE_PORT_OPS_APP" 5000 \
    "$LITE_PORT_CHANNEL" "$LITE_PORT_CHANNEL_ACTUATOR" "$LITE_PORT_CHANNEL_CAMEL" "$LITE_PORT_MOCK" \
    ${fin:+$LITE_PORT_AMS $LITE_PORT_AMS_CAMEL $LITE_PORT_WIREMOCK}; do
    (if port_open "$p"; then echo "$p"; fi) &
  done; wait)"
  for p in $busy; do echo "port $p is in use by another program"; done
  [ -z "$busy" ] || return 1
  LITE_PG_PASSWORD="$LITE_PG_PASSWORD" ./gradlew --no-daemon liteManifest liteJars dbInit ${fin:+"$fin"}
  # shellcheck disable=SC1091
  while IFS='=' read -r k v; do export "$k=$v"; done < build/lite/manifest.env

  # Kafka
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
  if ! wait_port "$LITE_PORT_KAFKA" "$LITE_TIMEOUT_KAFKA"; then
    echo "kafka did not open port $LITE_PORT_KAFKA within ${LITE_TIMEOUT_KAFKA}s; last log lines:"
    tail -n 40 logs/kafka.log || true
    return 1
  fi
  echo "kafka up in ${SECONDS}s"

  # Zeebe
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
  wait_http zeebe "$LITE_PORT_ZEEBE_MONITORING" /ready "$LITE_TIMEOUT_ZEEBE"
  echo "zeebe up in ${SECONDS}s"

  # ops-app: the password reaches it only through its environment
  SECONDS=0
  start_process ops-app "$LITE_PORT_OPS_APP" "FINERACT_DATASOURCE_CORE_PASSWORD=$LITE_PG_PASSWORD" -- "${SPRING_JVM[@]}" \
    -jar "$JAR_OPS_APP" "--spring.config.additional-location=file:$LITE_DIR/config/ops-app.yml" \
    "--server.port=$LITE_PORT_OPS_APP" --server.address=127.0.0.1 "--tenants=$LITE_TENANTS" \
    "--fineract.datasource.core.host=$LITE_PG_HOST" "--fineract.datasource.core.port=$LITE_PG_PORT" \
    "--fineract.datasource.core.username=$LITE_PG_USER" "--fineract.datasource.core.schema=$LITE_CORE_DB" \
    "--channel-connector.url=http://localhost:$LITE_PORT_CHANNEL"
  wait_http ops-app "$LITE_PORT_OPS_APP" /actuator/health "$LITE_TIMEOUT_OPS_APP"
  # ops-app logs a failed tenant migration and still reports UP
  if grep -q 'Error when running flyway' logs/ops-app.log; then
    grep 'Error when running flyway' logs/ops-app.log
    return 1
  fi
  echo "ops-app up in ${SECONDS}s"

  # importer-rdbms: config/importer-rdbms.yml reads LITE_PG_* from the environment; the password is passed to this start only.
  # Without the tenants profile the packaged application-tenants.yml stays out. It has no web server: its only port is the health server on 5000 (hard-coded, all interfaces).
  SECONDS=0
  start_process importer-rdbms 5000 "LITE_PG_PASSWORD=$LITE_PG_PASSWORD" -- "${SPRING_JVM[@]}" \
    -jar "$JAR_IMPORTER" "--spring.config.additional-location=file:$LITE_DIR/config/importer-rdbms.yml" \
    --spring.profiles.active=local "--kafka.brokers=localhost:$LITE_PORT_KAFKA"
  wait_http importer-rdbms 5000 /ready "$LITE_TIMEOUT_IMPORTER"
  echo "importer-rdbms up in ${SECONDS}s"

  # channel
  SECONDS=0
  # the apiList argument, only with --with-fineract, drops /channel/gsma/transaction from duplicate protection:
  # tier C's step definitions send X-CorrelationID 123456789 on every GSMA call (GSMATransferStepDef.java:360,380),
  # so the loan scenarios got the savings scenarios' replayed answer and started no workflow
  start_process channel "$LITE_PORT_CHANNEL" -- "${SPRING_JVM[@]}" \
    -jar "$JAR_CHANNEL" "--spring.config.additional-location=file:$LITE_DIR/config/channel.yml" \
    "--server.port=$LITE_PORT_CHANNEL" --server.address=127.0.0.1 \
    "--management.server.port=$LITE_PORT_CHANNEL_ACTUATOR" --management.server.address=127.0.0.1 \
    "--camel.server-port=$LITE_PORT_CHANNEL_CAMEL" "--zeebe.broker.contactpoint=localhost:$LITE_PORT_ZEEBE_GATEWAY" \
    "--operations.url=http://localhost:$LITE_PORT_OPS_APP/api/v1" \
    ${fin:+"--redis.idempotency.apiList=/channel/transfer,/channel/collection,/channel/transactionRequest"}
  wait_http channel "$LITE_PORT_CHANNEL_ACTUATOR" /actuator/health "$LITE_TIMEOUT_CHANNEL"
  echo "channel up in ${SECONDS}s"

  # mock-payment-schema
  SECONDS=0
  start_process mock-payment-schema "$LITE_PORT_MOCK" -- "${SPRING_JVM[@]}" \
    -jar "$JAR_MOCK" "--spring.config.additional-location=file:$LITE_DIR/config/mock-payment-schema.yml" \
    "--server.port=$LITE_PORT_MOCK" --server.address=127.0.0.1 "--zeebe.broker.contactpoint=localhost:$LITE_PORT_ZEEBE_GATEWAY"
  wait_http mock-payment-schema "$LITE_PORT_MOCK" /actuator/health "$LITE_TIMEOUT_MOCK"
  echo "mock-payment-schema up in ${SECONDS}s"

  if [ "$wf" = 1 ]; then
    # ams-mifosx on its built-in Fineract stub: AMS_LOCAL_ENABLED=false overrides the fin12 profile's true
    SECONDS=0
    start_process ams-mifosx "$LITE_PORT_AMS" AMS_LOCAL_ENABLED=false -- "${SPRING_JVM[@]}" \
      -jar "$JAR_AMS" "--spring.config.additional-location=file:$LITE_DIR/config/ams-mifosx.yml" \
      --spring.profiles.active=fin12 "--server.port=$LITE_PORT_AMS" --server.address=127.0.0.1 \
      "--camel.server-port=$LITE_PORT_AMS_CAMEL" \
      "--zeebe.broker.contactpoint=localhost:$LITE_PORT_ZEEBE_GATEWAY" \
      "--ams.local.keystore-path=$LITE_DIR/build/lite/tls/keystore.p12"
    wait_http ams-mifosx "$LITE_PORT_AMS" /fineract/actuator/health "$LITE_TIMEOUT_AMS"
    echo "ams-mifosx up in ${SECONDS}s"

    # WireMock, the Fineract stand-in the suite calls (mappings recorded under stubs/fineract)
    SECONDS=0
    start_process wiremock "$LITE_PORT_WIREMOCK" -- -Xmx128m -XX:+UseSerialGC -jar "$WIREMOCK_JAR" \
      --port "$LITE_PORT_WIREMOCK" --bind-address 127.0.0.1 --root-dir "$LITE_DIR/stubs/fineract" --disable-banner
    wait_http wiremock "$LITE_PORT_WIREMOCK" /__admin/health "$LITE_TIMEOUT_WIREMOCK"
    echo "wiremock up in ${SECONDS}s"
  fi

  ./gradlew --no-daemon deployBpmns ${fin:+"$fin"}
  echo "WITH_FINERACT=$wf" >run/stack.env
  trap - EXIT
  cmd_status
}

cmd_down() {
  local rc=0 n p left=""
  for n in wiremock ams-mifosx mock-payment-schema channel importer-rdbms ops-app zeebe kafka; do
    if ! stop_process "$n"; then echo "$n is still running"; rc=1; fi
  done
  # report, never kill, Java started since up that lite.sh does not manage (the test JVM, Gradle, ...)
  if [ -f run/baseline.pids ]; then
    for p in $(java_pids); do
      grep -qx "$p" run/baseline.pids && continue
      left="$left $p"
    done
    if [ -n "$left" ]; then echo "warning: java started since up is still running:$left"; fi
  fi
  [ "$rc" -eq 0 ] && echo "stack down"
  return "$rc"
}

cmd_clean() {
  cmd_down
  rm -rf run logs data
  if [ "${1:-}" = "--db" ]; then
    load_settings
    LITE_PG_PASSWORD="${LITE_PG_PASSWORD:-}" ./gradlew --no-daemon dbDrop
  fi
}

cmd_status() {
  load_settings
  local n port pid mb total=0 state other=0 p
  local managed=" "
  printf '%-20s %-5s %-6s %-8s %s\n' NAME STATE PORT PID MB
  for n in $KNOWN; do
    case "$n" in
      kafka) port="$LITE_PORT_KAFKA" ;; zeebe) port="$LITE_PORT_ZEEBE_GATEWAY" ;;
      ops-app) port="$LITE_PORT_OPS_APP" ;; importer-rdbms) port=5000 ;;
      channel) port="$LITE_PORT_CHANNEL" ;; mock-payment-schema) port="$LITE_PORT_MOCK" ;;
      ams-mifosx) port="$LITE_PORT_AMS" ;; wiremock) port="$LITE_PORT_WIREMOCK" ;;
    esac
    if is_running "$n"; then
      pid="$(tr -d '\r\n ' <"run/$n.pid")"; mb="$(rss_mb "$pid")"; state=up
      total=$((total + mb)); managed="$managed$pid "
    else
      pid=-; mb=-; state=down
    fi
    printf '%-20s %-5s %-6s %-8s %s\n' "$n" "$state" "$port" "$pid" "$mb"
  done
  if [ -f run/baseline.pids ]; then
    for p in $(java_pids); do
      grep -qx "$p" run/baseline.pids && continue
      case "$managed" in *" $p "*) continue ;; esac
      other=$((other + $(rss_mb "$p")))
    done
  fi
  total=$((total + other))
  printf '%-20s %-5s %-6s %-8s %s\n' "other java since up" "" "" "" "$other"
  if [ "$total" -le 6144 ]; then echo "total ${total} MB of 6144 MB budget: OK"; else echo "total ${total} MB of 6144 MB budget: OVER"; fi
}

# run_suite TIER CUCUMBER_FILTER...: one run of the suite; its cucumber.xml is kept as logs/cucumber-TIER.xml,
# since the next run overwrites it. Returns Gradle's status.
run_suite() {
  local tier="$1" e2e="$LITE_REPOS_DIR/paymenthub-ee-e2e-tests" code=0
  shift
  rm -f "$e2e/integration-test/build/cucumber.xml"
  # --rerun: Gradle would otherwise skip a test task it considers up to date
  "$e2e/gradlew" -p "$(native_path "$e2e")" --no-daemon :integration-test:test --rerun "$@" || code=$?
  cp "$e2e/integration-test/build/cucumber.xml" "logs/cucumber-$tier.xml" 2>/dev/null || true
  return "$code"
}

cmd_test() {
  local running total rc=0 f
  read -r running total <<<"$(count_running)"
  if [ "$running" -ne "$total" ]; then echo "stack is down: ./lite.sh up first"; return 1; fi
  # no result file from an earlier test call survives, whichever runs this call makes
  rm -f logs/cucumber-*.xml
  load_settings
  # every placeholder in the suite's integration-test application.yaml whose default host is a lite process
  export CHANNEL_CONNECTOR_CONTACTPOINT="http://localhost:$LITE_PORT_CHANNEL" CHANNEL_BASE_URL="http://localhost:$LITE_PORT_CHANNEL" \
    OPERATIONS_APP_CONTACTPOINT="http://localhost:$LITE_PORT_OPS_APP" OPERATIONS_APP_DPG_CONTACTPOINT="http://localhost:$LITE_PORT_OPS_APP" \
    MOCK_PAYMENT_SCHEMA_CONTACTPOINT="http://localhost:$LITE_PORT_MOCK" \
    AMS_BASE_URL="http://localhost:$LITE_PORT_AMS_CAMEL" AMS_MIFOS_MOCK_BASE_URL="http://localhost:$LITE_PORT_AMS" \
    FINERACT_BASE_URL="http://localhost:$LITE_PORT_WIREMOCK" CALLBACK_URL="http://localhost:53013"
  # on lite "rhino" means gorilla: lite has no rhino tenant, and the suite looks tenants up by this alias
  export TENANTCONFIG_TENANTS_RHINO=gorilla
  if [ -n "${1:-}" ]; then run_suite tags "-Dcucumber.filter.tags=$1"; return; fi
  # every run goes ahead even if an earlier one failed; the exit status counts them all
  # B: the money path, first, because it seeds the transfer that GT-001 and GTX-002 read
  run_suite B "-Dcucumber.filter.name=^MFT-001 " || rc=$?
  # B2: the @common and @gov reads and validations that need no GovStack service, the suite's self-contained checks,
  # and the end-to-end channel collection of a transaction request
  run_suite B2 "-Dcucumber.filter.name=^(GT-001 |GTX-001 |GTX-002 |MS-001 |MS-002 |TS-001 |TS-002 |ECV-00[1-4] |Parse X\.509 Certificate|Parse public key from certificate|Checking if application context is starter or not|Set Variable|Retrieve Variable|Do the encryption and decryption on data|PublicKey to String conversion|Post channel collection API for Minimal Mock Transfer Request flow)" || rc=$?
  # C: the AMS segment, when the last up started ams-mifosx and WireMock
  if grep -qx 'WITH_FINERACT=1' run/stack.env 2>/dev/null; then
    run_suite C -Dcucumber.filter.tags=@amsIntegration \
      "-Dcucumber.filter.name=^(Savings account Creation Test|Loan account Creation Test|AMS Mifos Deposit Mock API Call Test|AMS Mifos Loan Repayment Mock API Call Test|Savings account Status Test|Savings account Name Test)" || rc=$?
  fi
  # B2 is a hand-kept name list: a renamed scenario drops out silently, so print every run's count
  for f in logs/cucumber-*.xml; do
    [ -f "$f" ] && echo "$f:$(grep -m 1 -o '<testsuite [^>]*' "$f" | grep -oE ' (tests|failures|errors|skipped)="[0-9]+"' | tr -d '\n"')"
  done
  return "$rc"
}

# prints "tests failures errors skipped" summed over the JUnit XML files under $1
sum_results() {
  find "$1" -path '*/build/test-results/test/TEST-*.xml' -exec grep -h -m 1 '<testsuite ' {} + |
    awk '{ for (i = 1; i <= NF; i++) if (split($i, kv, "=") == 2) { gsub(/[">]/, "", kv[2]); v[kv[1]] += kv[2] } }
      END { printf "%d %d %d %d\n", v["tests"], v["failures"], v["errors"], v["skipped"] }'
}

cmd_unit() {
  local r dir task root code rc=0 rows="" t f e s running total
  load_settings
  read -r running total <<<"$(count_running)"
  if [ "$running" -gt 0 ] || port_open 5000; then
    echo "unit needs the stack down and port 5000 free (data-pipeline's zeebe-ops test binds it): ./lite.sh down first (if the stack is down, another program holds 5000)"; return 1
  fi
  # ponytail: no OPS_APP_PG_TEST_* here; ops-app's MigrationParityTest also needs MySQL, which tier A lacks, so it skips
  LITE_UNIT_EXCLUDES="$(native_path "$LITE_DIR/unit-excludes.txt")"
  export LITE_UNIT_EXCLUDES
  # channel's and ams-mifosx's tests need core's test fixtures, which Mifos does not publish
  if [ -d "$LITE_REPOS_DIR/paymenthub-ee-core" ]; then
    (cd "$LITE_REPOS_DIR/paymenthub-ee-core" && ./gradlew --no-daemon publishToMavenLocal) || return 1
  fi
  for r in paymenthub-ee-connector-channel paymenthub-ee-bff paymenthub-ee-data-pipeline \
    paymenthub-ee-e2e-tests paymenthub-ee-connector-ams-mifosx; do
    dir="$LITE_REPOS_DIR/$r"
    if [ ! -d "$dir" ]; then rows="$rows$(printf '%-36s no checkout at %s, skipped' "$r" "$dir")"$'\n'; continue; fi
    task=test root="$dir"
    if [ "$r" = paymenthub-ee-e2e-tests ]; then task=:mock-payment-schema:test root="$dir/mock-payment-schema"; fi
    code=0
    (cd "$dir" && ./gradlew --no-daemon --continue --init-script "$(native_path "$LITE_DIR/unit-excludes.gradle")" "$task") || code=$?
    read -r t f e s <<<"$(sum_results "$root")"
    if [ "$code" -ne 0 ] || [ $((f + e)) -gt 0 ]; then rc=1; fi
    rows="$rows$(printf '%-36s %6s %8s %6s %7s' "$r" "$t" "$f" "$e" "$s")$([ "$code" -eq 0 ] || echo "  (gradle exit $code)")"$'\n'
  done
  printf '%-36s %6s %8s %6s %7s\n' REPO TESTS FAILURES ERRORS SKIPPED
  printf '%s' "$rows"
  return "$rc"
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
    up) cmd_up "${2:-}" ;;
    down) cmd_down ;;
    status) cmd_status ;;
    logs) cmd_logs "${2:-}" ;;
    clean) cmd_clean "${2:-}" ;;
    test) cmd_test "${2:-}" ;;
    unit) cmd_unit ;;
    *) echo "usage: lite.sh up [--with-fineract] | down | status | logs <name> | clean [--db] | test [TAG_EXPRESSION] | unit"; return 1 ;;
  esac
}

if [ "${LITE_SOURCE_ONLY:-}" != "1" ]; then main "$@"; fi
