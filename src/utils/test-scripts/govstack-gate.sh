#!/usr/bin/env bash
# govstack-gate.sh: deploy Gazelle with our own builds of the Payment Hub services, run the GovStack scenarios,
# and compare the ones that pass with config/govstack/baseline.txt.
#
# Usage: govstack-gate.sh <refs-file> <out-dir>      e.g. govstack-gate.sh config/govstack/refs.env out
#
# Needs Ubuntu 22 or 24, 4 CPUs, 16 GB of memory, 30 GB of free disk, JDK 21, and a normal user with sudo.
# Use a machine kept for this. It installs k3s, replaces ~/.kube, edits /etc/hosts, clones into $HOME, and deletes
# localdev.py's saved overrides (src/deployer/operators/paymenthub/config/cr/local) to write its own.
#
# Exit status: 0 = no scenario of the baseline is lost; 1 = some are, each on a LOST line; 2 = the run proves
# nothing: the refs file lacks a name or a value it needs, a clone has local changes, a service doesn't run our
# jar, there are no results, or the baseline is empty. Any other part that fails stops the script with that
# command's status.

set -euo pipefail

[[ $# -eq 2 ]] || { echo "Usage: $(basename "$0") <refs-file> <out-dir>" >&2; exit 2; }
out=$(realpath -m "$2")
source "$(realpath "$1")" || exit 2
[[ -n ${CORE-} && -n ${E2E-} && -n ${CHANNEL+x} && -n ${AMS+x} && -n ${BULK+x} && -n ${DATA_PIPELINE+x} ]] ||
  { echo "$1: all six names must be there, and CORE and E2E need a value" >&2; exit 2; }
cd "$(dirname "$0")/../../.."
overrides=src/deployer/operators/paymenthub/config/cr/local

# <PaymentHubDeployment> <folder in $HOME that builds its jar> <ref>
services=(
  "paymenthub-ee-connector-channel paymenthub-ee-connector-channel $CHANNEL"
  "paymenthub-ee-connector-ams-mifosx paymenthub-ee-connector-ams-mifosx $AMS"
  "paymenthub-ee-bulk-processor paymenthub-ee-bulk-processor $BULK"
  "paymenthub-ee-zeebe-ops paymenthub-ee-data-pipeline/zeebe-ops $DATA_PIPELINE"
)

part() {
  echo "==> $*"
  free -h
  df -h /
}

checkout() {  # <repo> <ref>
  local dir=$HOME/$1 changes
  [[ -d $dir ]] || git init -q "$dir"
  changes=$(git -C "$dir" status --porcelain)
  [[ -z $changes ]] || { printf '%s has local changes or untracked files:\n%s\n' "$dir" "$changes" >&2; exit 2; }
  git -C "$dir" fetch -q "https://github.com/avikganguly01/$1.git" "$2"
  git -C "$dir" checkout -q --detach FETCH_HEAD
  echo "$1: $2 at $(git -C "$dir" rev-parse --short HEAD)"
}

part "Clone core, the e2e tests and the services"
checkout paymenthub-ee-core "$CORE"
checkout paymenthub-ee-e2e-tests "$E2E"
rm -rf "$overrides"
ours=()
for service in "${services[@]}"; do
  read -r name dir ref <<< "$service"
  if [[ -n $ref ]]; then
    checkout "${dir%%/*}" "$ref"
    ours+=("$name $dir")
  else
    echo "$name: Gazelle's own image"
  fi
done

part "Build core and the services, and point the services at our jars"
"$HOME/paymenthub-ee-core/gradlew" -p "$HOME/paymenthub-ee-core" --no-daemon publishToMavenLocal
# mavenLocal first, so that every service is built with this core and not with the one on JFrog
init=$(mktemp --suffix=.gradle)
echo 'allprojects { repositories { mavenLocal() } }' > "$init"
mkdir -p "$overrides"
for service in "${ours[@]}"; do
  read -r name dir <<< "$service"
  "$HOME/${dir%%/*}/gradlew" -I "$init" -p "$HOME/$dir" --no-daemon bootJar
  # the format of localdev.py's _save_override; localdev-overrides.sh reads the three comments
  cat > "$overrides/$name.yaml" <<YAML
# localdev-hostpath: $HOME/$dir
# localdev-app-type: springboot
# localdev-kind: cr
spec:
  localDev:
    enabled: true
    hostPath: "$HOME/$dir"
    jarPath: /app/build/libs/app.jar
    image: "eclipse-temurin:21"
YAML
done

part "Install k3s and the tools"
# Without -y it asks, and does nothing when nobody answers. Its helm and kubectl run as root and must not write
# into this user's home, or run.sh can't read the files. sudo can keep HOME, and /etc/environment can point the
# XDG folders there, so both are replaced.
sudo -H env -u XDG_CONFIG_HOME -u XDG_CACHE_HOME ./setup-env.sh -e local -u "$(id -un)" -d true -y
export KUBECONFIG="$HOME/.kube/config"

part "Deploy MifosX"
./run.sh -m deploy -a mifosx -d true

# The CPU requests of everything together, with the suite's own pod, add up to 4.8, so on 4 CPUs the last pods
# would never start. Without these five, which neither Payment Hub nor the suite uses, it's 3.7.
part "Stop what the scenarios don't need"
kubectl -n mifosx scale deployment credit-bureau loan-module message-gateway mifos-workflow --replicas=0
kubectl -n infra scale deployment infra-kibana --replicas=0

part "Deploy Payment Hub"
./run.sh -m deploy -a paymenthub -d true

part "Check that the services run our jars"
kubectl get pods -A
for service in "${ours[@]}"; do
  read -r name dir <<< "$service"
  path=$(kubectl -n paymenthub get deployment "$name" -o jsonpath='{.metadata.annotations.paymenthub\.mifos\.org/local-dev}') || exit 2
  [[ $path == "$HOME/$dir" ]] || { echo "$name doesn't run our jar (local-dev annotation: '$path')" >&2; exit 2; }
  kubectl -n paymenthub rollout status "deployment/$name" --timeout=5m || exit 2
done

part "Run the scenarios"
rm -f "$out/cucumber.json"  # left by an earlier run
src/utils/test-scripts/run-e2e-suite.sh -s "$HOME/paymenthub-ee-e2e-tests" -o "$out" || true  # some fail in the baseline too

part "Compare with the baseline"
python3 src/utils/test-scripts/compare-scenarios.py config/govstack/baseline.txt "$out/cucumber.json"
