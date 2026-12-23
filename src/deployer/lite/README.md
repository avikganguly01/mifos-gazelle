# Payment Hub EE Lite

Payment Hub EE (PH-EE) v2 without Kubernetes: the same services, run as plain Java processes on one
machine in about 6 GB of memory. One bash script, `lite.sh`, builds, starts, checks and stops them, and
runs PH-EE's end-to-end tests.

## What this is

Lite is for two things: running PH-EE's end-to-end (Cucumber) test suite on a desktop, and small installs.
It is not for production. It has no high availability, one broker partition, no TLS between services and
no backups, and Zeebe 8.2 no longer gets security patches.

**Duplicate protection is weaker than on Gazelle.** Channel answers a repeated request (same
`X-CorrelationID`) from an idempotency claim instead of starting a second transfer. Lite keeps those claims
in channel's memory, not in Redis:

- A channel restart loses them. A client that retries after a restart can start a second transfer, where
  Redis would replay the first response (or answer 409 while the first request is still pending).
- Claims are not shared between channel instances, so run one channel only.
- A single claim cannot be deleted. Where channel's `IdInterceptor` says to delete the key of a stuck
  claim, on lite you check that the transfer did not start and then restart channel, which drops every
  claim, or wait for the claim to expire after `redis.idempotency.pendingTimeout` (24 h).
- `up --with-fineract` turns duplicate protection off for `/channel/gsma/transaction`: run C's tests send
  the same `X-CorrelationID` on every GSMA call, so channel would answer later scenarios with the first
  one's stored reply and start no workflow.

What runs, one Java process each:

- **Zeebe**, the workflow engine that runs the payment flows (BPMN), with PH-EE's Kafka exporter;
- **Kafka**, which carries the records Zeebe exports;
- **importer-rdbms**, which reads those records from Kafka and writes them to PostgreSQL;
- **ops-app** (the `paymenthub-ee-bff` repository), the operations API, which serves transfers from PostgreSQL;
- **channel**, the payment API that clients call;
- **mock-payment-schema**, a stand-in payment scheme that answers locally;
- with `up --with-fineract` only: **ams-mifosx**, the Fineract connector, on its built-in Fineract stub,
  and **WireMock**, which stands in for Fineract itself.

A payment goes channel → Zeebe → mock-payment-schema. Its records go Zeebe → Kafka → importer-rdbms →
PostgreSQL, where ops-app reads them.

## Prerequisites

- **JDK 21**, set as `JAVA_HOME` and first on `PATH`. `up` checks `java -version` for both.
- **Git and bash**: Git Bash on Windows 11, or the bash of macOS or Linux.
- **PostgreSQL** that this machine can reach, with a user that may create databases. Host, port and user
  are in [`lite.properties`](lite.properties) (`LITE_PG_HOST=localhost`, `LITE_PG_PORT=5432`,
  `LITE_PG_USER=postgres`). The password goes in `.env` (see Quick start). `up` creates the databases it needs.
  On a shared PostgreSQL server, check that the database names are free: `up` (its `dbInit` step) reuses an
  existing database of the same name, and `clean --db` drops them without asking.
- About 4 GB of free memory when you run `up` (lite's Java peaked at 3.2 GB; PostgreSQL is not counted).

Nothing else is needed at runtime: no Docker, Kubernetes, curl or psql. The first `up` needs internet
access, because Gradle downloads Zeebe, Kafka and the services' dependencies.

### The repositories, side by side

Lite builds each service from its own repository. The repositories sit next to this one, each on its
`lite` branch:

```
<any folder>/
├── mifos-gazelle/                        this repository; lite.sh is in src/deployer/lite
├── paymenthub-ee-connector-channel/      channel
├── paymenthub-ee-bff/                    ops-app
├── paymenthub-ee-data-pipeline/          importer-rdbms and the Zeebe Kafka exporter
├── paymenthub-ee-e2e-tests/              mock-payment-schema and the test suite
├── paymenthub-ee-connector-ams-mifosx/   ams-mifosx, only for up --with-fineract
└── paymenthub-ee-core/                   the library the services share; optional
```

- Keep the folder names as shown: lite finds each repository by its name.
- `LITE_REPOS_DIR` in `lite.properties` is the folder that holds them, relative to `src/deployer/lite`.
  The default, `../../../..`, is the folder above `mifos-gazelle`. Change it in `lite.properties`, or set
  it in `.env`, which `lite.sh` reads after `lite.properties`.
- The branch each service repository must be on is its `ref.<repository>` line in
  [`gradle.properties`](gradle.properties). If a repository is missing, the build stops and prints the
  `git clone` command for it.
- `paymenthub-ee-core` is the exception. When it is there, lite builds the services with its `core`
  library. When it is not, they use the core that Mifos publishes, and the build does not say so. The
  published core can lack classes that the forks' services need. The BOM (the list of library versions)
  comes from Mifos. `./lite.sh unit` is different: it first publishes this core and its BOM to the local
  Maven folder (`~/.m2`), because the tests of channel and ams-mifosx need core's test classes. The test
  runner that `./lite.sh test` starts still uses the published core.

## Quick start

1. Clone the seven repositories into one folder. Set `FORKS` to the GitHub account that hosts the forks
   with the `lite` branch:

   ```bash
   FORKS=https://github.com/<owner>
   for r in paymenthub-ee-connector-channel paymenthub-ee-bff paymenthub-ee-data-pipeline \
            paymenthub-ee-e2e-tests paymenthub-ee-connector-ams-mifosx paymenthub-ee-core; do
     git clone -c core.autocrlf=false --branch lite "$FORKS/$r.git"
   done
   ```

   `core.autocrlf=false` checks files out exactly as committed, with LF line ends. Then clone Gazelle
   itself. On macOS and Linux:

   ```bash
   git clone --branch lite "$FORKS/mifos-gazelle.git"
   ```

   On Windows a full checkout of Gazelle fails, because some of its file names contain `*`. Check out
   only the two folders lite uses:

   ```bash
   git clone -c core.autocrlf=false --no-checkout --branch lite "$FORKS/mifos-gazelle.git"
   git -C mifos-gazelle sparse-checkout set --cone --sparse-index src/deployer/lite orchestration/feel
   git -C mifos-gazelle checkout lite
   ```

2. In `mifos-gazelle/src/deployer/lite`, create a file named `.env` with one line:

   ```
   LITE_PG_PASSWORD='<your password>'
   ```

   Keep the single quotes: `lite.sh` reads `.env` as bash code (`source`), so without them a `$`, `&` or
   space in the password breaks `up`. Write a single quote inside the password as `'\''`: the password
   `it's` becomes `LITE_PG_PASSWORD='it'\''s'`.

   `.env` is git-ignored. You can export `LITE_PG_PASSWORD` in the shell instead. Lite gives the password
   only to the processes that use it (ops-app, importer-rdbms and Gradle's database tasks), through their
   environment, never on a command line, and never prints it.

3. Start the stack, run the tests, stop the stack:

   ```bash
   cd mifos-gazelle/src/deployer/lite
   ./lite.sh up
   ./lite.sh test
   ./lite.sh down
   ```

## Commands

Run them from `src/deployer/lite` as `./lite.sh <command>`. With no command, `lite.sh` prints its usage line.

| Command | What it does |
|---|---|
| `up` | Checks the password, Java 21 and that every lite port is free. Builds what changed and creates any missing database. Starts Kafka, Zeebe, ops-app, importer-rdbms, channel and mock-payment-schema in that order, each once the one before is healthy. Deploys the BPMN flows for each tenant, then prints `status`. If a step fails, it stops what it started. If everything already runs it prints `already up`; if only part runs it refuses. |
| `up --with-fineract` | The same, plus ams-mifosx, WireMock and the Fineract flow. `test` then also does run C. |
| `down` | Stops every service of the last `up`. On Windows it force-kills (`taskkill /F`). On macOS and Linux it sends SIGTERM and, after 30 s, SIGKILL. It lists, but never kills, Java processes started since `up` that lite does not manage. |
| `status` | One row per service, then the `other java since up` row and the total against the 6,144 MB budget (see Memory). |
| `logs <name>` | Shows the last 200 lines of `logs/<name>.log` and follows it; Ctrl+C stops. Names: `kafka`, `zeebe`, `ops-app`, `importer-rdbms`, `channel`, `mock-payment-schema`, and after `up --with-fineract` also `ams-mifosx` and `wiremock`. |
| `clean` | Runs `down`, then deletes `run/`, `logs/` and `data/` (Kafka's and Zeebe's data). |
| `clean --db` | The same, and drops the databases `LITE_CORE_DB` and `LITE_TENANTS` name (default `lite_tenants`, `gorilla`, `wakanda`). Needs PostgreSQL 13 or later, for `DROP DATABASE … WITH (FORCE)`. |
| `test [TAG_EXPRESSION]` | Runs the end-to-end suite against the running stack (see Tests). |
| `unit` | Runs the unit tests of the five service repositories; needs no database; run it with the stack down and port 5000 free (see Tests). |

**Command**: what follows `./lite.sh`. **What it does**: its effect, in order.

## Ports

| Process | Port(s) | Set by | `lite.properties` key |
|---|---|---|---|
| Kafka | 9092 broker, 9093 controller | generated `run/kafka.properties` | `LITE_PORT_KAFKA`, `LITE_PORT_KAFKA_CONTROLLER` |
| Zeebe | 26500 gateway, 26501 command, 26502 internal, 9600 monitoring | environment: `ZEEBE_BROKER_*`, and `SERVER_PORT` for monitoring | `LITE_PORT_ZEEBE_GATEWAY`, `LITE_PORT_ZEEBE_COMMAND`, `LITE_PORT_ZEEBE_INTERNAL`, `LITE_PORT_ZEEBE_MONITORING` |
| importer-rdbms | **5000 health (hard-coded)**; it has no web server | fixed in the importer's `Healthcheck.java` | none (5000 cannot be changed) |
| ops-app | 5001 | `--server.port` | `LITE_PORT_OPS_APP` |
| ams-mifosx (`--with-fineract`) | 7070 HTTP and its Fineract stub, 5002 Camel | `--server.port`, `--camel.server-port` | `LITE_PORT_AMS`, `LITE_PORT_AMS_CAMEL` |
| channel | 8081 API, 8082 actuator, 5003 Camel | `--server.port`, `--management.server.port`, `--camel.server-port` | `LITE_PORT_CHANNEL`, `LITE_PORT_CHANNEL_ACTUATOR`, `LITE_PORT_CHANNEL_CAMEL` |
| mock-payment-schema | 8083 | `--server.port` | `LITE_PORT_MOCK` |
| WireMock, the Fineract stand-in (`--with-fineract`) | 8084 | `--port` | `LITE_PORT_WIREMOCK` |
| The test suite's own callback server | 53013 | fixed in the suite's `application.yaml` | none; keep it free |

**Process**: what listens. **Port(s)**: the default lite gives it. **Set by**: how `lite.sh` passes the
port. **`lite.properties` key**: where you change it.

`up` refuses to start when a port it will use is taken, and names the port.

Ports 5000, 5002 and 5003 listen on all network interfaces, because configuration cannot move them: the
importer's health server, and the Camel REST ports of ams-mifosx and channel. Every other port lite opens listens on
loopback (127.0.0.1) only. The test suite's callback server (53013) listens on all interfaces while `test`
runs.

## Tenants

Lite runs two tenants, `gorilla` and `wakanda` (`LITE_TENANTS=gorilla,wakanda`), each with its own
PostgreSQL database. ops-app's core database is `lite_tenants`. They are two of the tenant ids the test
suite uses: its `application.yaml` maps aliases to them, for example `paymentbb2` to `gorilla` and
`payerfsp1` to `wakanda`. On lite, the suite's `rhino` alias also means `gorilla`; `lite.sh test` sets
that (`TENANTCONFIG_TENANTS_RHINO=gorilla`).

Both tenants exist on every stack, so the configuration needs no per-stack branches. To change them, edit
`LITE_TENANTS` in `lite.properties` and the tenant lists in `config/channel.yml`,
`config/importer-rdbms.yml`, `config/mock-payment-schema.yml` and `config/ams-mifosx.yml`. The suite's
mappings must name the same tenants, or its scenarios call tenants lite does not have.

## Memory

`./lite.sh status` adds up the memory of every service lite started and of every Java process started
since `up` that lite did not start (the `other java since up` row: the test JVM and Gradle). It compares
the total with a budget of 6,144 MB and prints `OK` or `OVER`. On Windows each figure is the process's
working set as `tasklist` reports it. Windows trims working sets when memory runs short, so a reading is a
snapshot. On macOS and Linux the figure is the resident size from `ps`. The totals count Java processes
only, not PostgreSQL or the operating system.

Measured on Windows 11:

| Stack | When | Total MB | Other Java MB |
|---|---|---|---|
| `up` (six services) | right after `up` | 1,945 | 0 |
| `up` (six services) | during `test` | 2,446 | 476 |
| `up --with-fineract` (eight services) | right after `up` | 2,395 | 0 |
| `up --with-fineract` (eight services) | during run C of `test` | 3,164 | 716 |

**Stack**: which `up` started it. **When**: the moment of the `status` reading. **Total MB**: the total
line of `status`. **Other Java MB**: the `other java since up` row, which the total includes.

## Tests

### Tier A: `./lite.sh unit`

`unit` runs `./gradlew test` in each service repository: channel, ops-app, data-pipeline, e2e-tests (its
`mock-payment-schema` module only) and ams-mifosx. It needs no database; run it with the stack down and port
5000 free, because data-pipeline's zeebe-ops test binds port 5000. Otherwise `unit` refuses. It keeps
`LITE_PG_PASSWORD` out of the test JVMs. It prints one row per repository: REPO, then TESTS, FAILURES,
ERRORS and SKIPPED summed over that repository's JUnit results. It fails if any repository has a failure or
an error, or if Gradle itself fails. A repository that is not checked out gets a "skipped" row.

Excluded unit tests: none. [`unit-excludes.txt`](unit-excludes.txt) has no entries. A line there of the
form `<rootProject.name>|<test class or method pattern>|<reason>` makes `unit` skip those tests.

When nothing changed since the last run, Gradle can treat a test task as up to date, and the table then
shows that earlier run's numbers.

### End-to-end: `./lite.sh test`

`test` needs every service of the last `up` running; otherwise it prints `stack is down: ./lite.sh up
first`. It first deletes old `logs/cucumber-*.xml` files. Then it runs the suite in
`paymenthub-ee-e2e-tests` (`:integration-test:test`) once for each run below, each with a scenario-name
filter:

| Run | Scenarios | When | Result file |
|---|---|---|---|
| B | 1: MFT-001, the money path | always, first, because it creates the transfer that GT-001 and GTX-002 read | `logs/cucumber-B.xml` |
| B2 | 19: the `@common` and `@gov` reads and validations that need no GovStack service, the suite's self-contained checks, and the end-to-end channel collection of a transaction request | always | `logs/cucumber-B2.xml` |
| C | 8 of the `@amsIntegration` scenarios (account and GSMA transaction), which go through the Fineract connector (AMS: account management system) | only when the last `up` was `up --with-fineract` | `logs/cucumber-C.xml` |

**Run**: the run's name, also used in its result file. **Scenarios**: how many its filter selects, and
what they cover. **When**: when `test` runs it. **Result file**: the run's Cucumber JUnit report; its
`<testsuite>` line counts `tests`, `failures`, `errors` and `skipped`.

`cmd_test` in `lite.sh` has the scenario-name filters for each run.

Every run goes ahead even when an earlier one failed, and `test` exits non-zero if any run failed. Each
Gradle run also runs the suite's few plain JUnit tests, which need no stack, so the console counts more
tests than scenarios; the 5 pending ones are skipped upstream.

On lite, MFT-001 runs through the mock flow: channel starts `minimal_mock_fund_transfer-<tenant>`, whose
steps mock-payment-schema carries out. Gazelle runs MFT-001 through `PayerFundTransfer` and Fineract.
Run C covers the Fineract path on stubs: ams-mifosx on its built-in Fineract stub, and WireMock answering
for Fineract from the mappings in `stubs/fineract/mappings/`.

`./lite.sh test '<tag expression>'` runs the suite once with that Cucumber tag filter instead of the runs
above, and keeps the result as `logs/cucumber-tags.xml`. Lite runs only the services in the ports table,
so scenarios that need any other service cannot pass on it.

## Troubleshooting

**Read a service's log** with `./lite.sh logs <name>`. A failed `up` also prints the last 40 lines of the
service that did not start.

**What `up` prints when it refuses or fails:**

| Message | Meaning | What to do |
|---|---|---|
| `LITE_PG_PASSWORD is not set (put it in .env)` | No password in `.env` or the shell | Create `.env` (Quick start, step 2) |
| `java 21 is required, java -version reports …` | The `java` on `PATH`, or `$JAVA_HOME/bin/java`, is not 21 | Put JDK 21 first on `PATH` and set `JAVA_HOME` to it |
| `partly running: ./lite.sh down first` | Some services of an earlier `up` still run | `./lite.sh down`, then `up` |
| `port <n> is in use by another program` | Another program listens on a lite port | Stop it, or move lite's port in `lite.properties` (5000 cannot move) |
| `<name> did not answer 2xx on port …`, or for Kafka `kafka did not open port …` | The service was not healthy in time | Read the log lines printed below it. On a slow machine, raise that service's `LITE_TIMEOUT_*` in `lite.properties` |
| `Error when running flyway on tenant …` | ops-app failed a tenant's database migration, though it reported healthy | Read `logs/ops-app.log` |

**Message**: what `up` prints. **Meaning**: why. **What to do**: the fix.

Every failure from the port check onwards also prints `up failed, stopping what started`, and `up` runs
`down`.

**importer-rdbms logs ERROR lines after every `up`.** They are for the Zeebe deployment records
(`Invalid bpmnProcessIdWithTenant`, or a NullPointerException), which the importer sends to its
dead-letter topic. This is upstream importer behaviour and does not affect the tests.

**macOS: port 5000.** The AirPlay Receiver listens on port 5000, which the importer needs for its
hard-coded health port, so `up` stops with `port 5000 is in use by another program`, and `unit` refuses
too. Turn AirPlay Receiver off in System Settings, under General → AirDrop & Handoff.

**Windows: `down` force-kills,** with `taskkill /F`. Afterwards `tasklist //FI "IMAGENAME eq java.exe"`
should list none of lite's processes (write `//FI` in Git Bash, which would rewrite `/FI` as a path).
`down` lists any Java started since `up` that it left running, such as the test JVM or Gradle. After a
force-kill, Kafka's next start took 14–15 s on Windows, against 5 s on empty data.

**Closing the window that ran `up` does not stop the stack.** Git Bash first asks for confirmation, because
processes are running. When the window was closed anyway, Kafka and Zeebe kept running (checked on Windows,
with those two services). Stop the stack with `./lite.sh down` from a new window.

**The first `up` stops while Gradle downloads itself.** On a slow network the Gradle wrapper's download can
time out: it waits 10 s (`networkTimeout=10000`, in milliseconds, in
`gradle/wrapper/gradle-wrapper.properties`). Run `up` again. If it still times out, raise `networkTimeout`
in that file, for example to `120000`.

**Kafka and Zeebe:**

- On Windows lite runs Kafka 3.9.2: in KRaft mode on native Windows, 3.5.1 cannot rename its
  `quorum-state` file and fails at start. macOS and Linux use 3.5.1.
- Kafka ships no logging binding, and 3.5.1 exited silently without one, so lite's build adds `slf4j-reload4j`.
- Zeebe 8.2's broker ignores program arguments: change Zeebe settings in `config/zeebe.yml`.
- Lite switches off Zeebe's disk-space monitoring, so on a nearly full drive Zeebe writes until writes
  fail. Keep free space on the drive that holds `data/`.
- Zeebe 8.2.12 runs on Java 21 (checked on Windows); the broker needs no second JDK.

## Versions and licences

- **Zeebe 8.2.12**, under the Zeebe Community License. It must stay at 8.5 or below: from 8.6, Zeebe is
  under the Camunda License, which needs a paid licence for production use.
- **Kafka 3.5.1**, in KRaft mode, so no ZooKeeper; Windows uses 3.9.2 (see Troubleshooting).
- Java 21, Gradle wrapper 8.10.2, WireMock 3.13.1.

Zeebe, Kafka and WireMock versions are set in [`gradle.properties`](gradle.properties).
