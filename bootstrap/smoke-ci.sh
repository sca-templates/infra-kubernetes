#!/usr/bin/env bash
# Copyright (c) 2026 sca-templates contributors
# SPDX-License-Identifier: MIT
# smoke-ci.sh — cluster-smoke framework for `pr-cluster.yml` (Phase 1).
# Encapsulates the boot → apply → wait → run → diagnose → teardown cycle the
# cluster smoke needs, so each component only adds its own smoke command in
# `bootstrap/smoke-<component>.sh` (dispatched via smoke-target.sh).
#
# There is a single substrate: Floci's emulated EKS (a real k3s node;
# bootstrap/eks-emulator.sh). The framework boots the *full* platform through
# the real app-of-apps (`make bootstrap ENV=local`, `<name>-local`), converges
# every catalog Application, seeds Vault, and then runs the component smokes for
# the touched components plus the EKS/ECR and cloud integration smokes.
#
# Ordering matters for convergence: Vault is seeded/unsealed as soon as its
# Application is Synced — it is born sealed and its secrets are a bootstrap
# prerequisite for consumers such as Zitadel — then every Application is gated
# on `Synced` (any health), Vault is smoked, and the whole platform is gated on
# `Synced/Healthy`.
#
# More than one component can be smoked in a single run: `<component>` is a
# comma-separated list, the cluster is booted once, the cloud emulator is
# brought up once, each component is smoked in turn, and teardown runs once.
#
# Usage:
#   bootstrap/smoke-ci.sh <component[,component...]> <ref> [--keep] [--no-cluster] [--no-cloud]
#   <component>  component(s) to smoke (maps to bootstrap/smoke-<c>.sh); `cloud`
#                and `eks` are smoke targets with no ArgoCD Application
#   <ref>        git ref (branch/sha) the ArgoCD Applications track
#   --keep       do not delete the cluster on exit (diagnosis)
#   --no-cluster skip eks-up (use an existing, bootstrapped cluster)
#   --no-cloud   skip the cloud-integration smoke (SMOKE_CLOUD=0 does the same)
set -euo pipefail

# Load the local `.env` seam if present (same behaviour as bootstrap/sca.sh):
# KEY=value lines become shell variables here, so SMOKE_CLOUD / SMOKE_TIMEOUT
# knobs set in `.env` reach this framework without needing `export`.
for _sca_env in "$(dirname "$0")/../.env" ".env"; do
  if [ -f "$_sca_env" ]; then
    # shellcheck disable=SC1090,SC1091
    . "$_sca_env"
    break
  fi
done
unset _sca_env

# shellcheck source=bootstrap/versions.sh
. "$(dirname "$0")/versions.sh"

components_raw="${1:-}"
ref="${2:-}"
KEEP_CLUSTER=0
BOOT_CLUSTER=1
CLOUD_ON=1
RUN_EKS_SMOKE=1
if [ -n "${SMOKE_CLOUD:-}" ] && [ "${SMOKE_CLOUD}" = "0" ]; then
  CLOUD_ON=0
fi
if [ -n "${SMOKE_EKS:-}" ] && [ "${SMOKE_EKS}" = "0" ]; then
  RUN_EKS_SMOKE=0
fi

while [ "$#" -gt 0 ]; do
  case "$1" in
    --keep) KEEP_CLUSTER=1 ;;
    --no-cluster) BOOT_CLUSTER=0 ;;
    --no-cloud) CLOUD_ON=0 ;;
    --no-eks-smoke) RUN_EKS_SMOKE=0 ;;
    --*) echo "ERROR: unknown flag '$1'" >&2; exit 2 ;;
  esac
  shift
done

[ -n "$components_raw" ] || { echo "ERROR: usage: $0 <component[,component...]> <ref> [--keep] [--no-cluster] [--no-cloud] [--no-eks-smoke]" >&2; exit 2; }
[ -n "$ref" ] || { echo "ERROR: <ref> is required (head branch/sha for the ArgoCD Applications)" >&2; exit 2; }

# Split the comma-separated list into an array (commas -> spaces, then word
# split); component names never contain whitespace.
COMPONENTS=()
for _c in ${components_raw//,/ }; do
  [ -n "$_c" ] && COMPONENTS+=("$_c")
done
unset _c
[ "${#COMPONENTS[@]}" -gt 0 ] || { echo "ERROR: no components resolved from '${components_raw}'" >&2; exit 2; }

# `cloud` and `eks` are smoke targets, not ArgoCD Applications: they never go
# through the Application wait. Everything else is an Application rendered by
# the platform ApplicationSet.
APP_COMPONENTS=()
HAS_CLOUD=0
for c in "${COMPONENTS[@]}"; do
  case "$c" in
    cloud) HAS_CLOUD=1 ;;
    cni | eks) ;;
    *) APP_COMPONENTS+=("$c") ;;
  esac
done

# In PRs, the EKS/ECR/push-pull smoke is expensive and redundant for most
# changes; keep it opt-in via `--no-eks-smoke` (default skipped in PR, forced on
# otherwise). workflow_dispatch keeps full coverage unless explicitly skipped.
if [ "${GITHUB_EVENT_NAME:-}" = "pull_request" ]; then
  RUN_EKS_SMOKE=0
fi
for c in "${COMPONENTS[@]}"; do
  if [ "$c" = "eks" ]; then
    RUN_EKS_SMOKE=1
    break
  fi
done

# The cloud emulator is the EKS substrate itself, so it is always running here;
# --no-cloud / SMOKE_CLOUD=0 only skips the cloud-integration smoke. Asking for
# `component=cloud` while skipping it is contradictory.
if [ "${HAS_CLOUD}" = "1" ] && [ "${CLOUD_ON}" != "1" ]; then
  echo "ERROR: component=cloud needs the cloud smoke — drop --no-cloud / SMOKE_CLOUD=0" >&2
  exit 2
fi

STATE_DIR=".generated"
TIMEOUT="${SMOKE_TIMEOUT:-900}"
POLL="${SMOKE_POLL:-10}"
TEARDOWN_TIMEOUT="${SMOKE_TEARDOWN_TIMEOUT:-300}"
DIAGNOSE_TIMEOUT="${SMOKE_DIAGNOSE_TIMEOUT:-600}"
APP_SUFFIX="local"
APPSET_NAME="platform-local"
MESSAGING_APPSET_NAME="messaging-local"

# Platform Applications, read from the repo so a newly-landed component is
# covered for free: infrastructure/<c> → <c>-local. NATS/NACK are optional:
# their descriptor in argocd/messaging/<env>/ is the ADR-005 toggle, so they
# only enter the convergence gate when the local environment is in NATS mode.
CATALOG=()
for d in infrastructure/*/; do
  [ -d "$d" ] || continue
  c="${d%/}"; c="${c##*/}"
  case "$c" in
    # Packaged charts live under infrastructure/charts/ but are not catalog components.
    charts) continue ;;
    nats | nack) [ -f "argocd/messaging/${APP_SUFFIX}/${c}.yaml" ] || continue ;;
  esac
  CATALOG+=("$c")
done

mkdir -p "${STATE_DIR}"

# Ephemeral-storage guard: kubelet evicts the whole platform when the Docker
# root filesystem crosses its eviction threshold (~10% by default). Fail fast
# with the numbers instead of timing out after 20 minutes on a mass eviction.
# SMOKE_MIN_FREE_GIB=0 disables the gate (e.g. a deliberately tight local run).
disk_guard() {
  local target free_kib free_gib min_gib
  target="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || true)"
  [ -n "${target}" ] && [ -d "${target}" ] || target=/
  free_kib="$(df -Pk "${target}" 2>/dev/null | awk 'NR==2 {print $4}')"
  free_kib="${free_kib:-0}"
  free_gib=$(( free_kib / 1024 / 1024 ))
  min_gib="${SMOKE_MIN_FREE_GIB:-15}"
  echo "── disk: ${free_gib} GiB free on ${target} (min ${min_gib} GiB)"
  df -h "${target}" 2>/dev/null || true
  docker system df 2>/dev/null || true
  if [ "${min_gib}" -gt 0 ] && [ "${free_gib}" -lt "${min_gib}" ]; then
    echo "ERROR: only ${free_gib} GiB free on ${target}; the full platform needs >= ${min_gib} GiB." >&2
    echo "       kubelet evicts every pod at its ephemeral-storage threshold (~10%)." >&2
    echo "       Free space (e.g. docker system prune -af) or set SMOKE_MIN_FREE_GIB=0 to override." >&2
    exit 1
  fi
}
disk_guard

cleanup() {
  if [ "${KEEP_CLUSTER}" = "1" ]; then
    echo "── smoke-ci: keeping the EKS substrate (--keep) — remove with: make eks-down"
  elif [ "${BOOT_CLUSTER}" = "1" ]; then
    echo "── smoke-ci: tearing down the EKS substrate"
    if ! timeout "${TEARDOWN_TIMEOUT}" make eks-down 2>/dev/null; then
      echo "WARN: EKS substrate teardown timed out or failed after ${TEARDOWN_TIMEOUT}s" >&2
    fi
  else
    echo "── smoke-ci: --no-cluster, leaving the cluster untouched"
  fi
}
trap cleanup EXIT

DIAGNOSED=0

diagnose_application() {
  local app="$1" group kind namespace name status message resource
  echo "── diagnose: Application/${app}"
  kubectl get application "${app}" -n argocd -o yaml 2>/dev/null < /dev/null | tee "${STATE_DIR}/${app}-diagnose.yaml" || true
  echo "── diagnose: ${app} status.conditions"
  kubectl get application "${app}" -n argocd -o jsonpath='{range .status.conditions[*]}{.type}: {.message}{"\n"}{end}' 2>/dev/null < /dev/null || true
  echo "── diagnose: ${app} operationState"
  kubectl get application "${app}" -n argocd -o jsonpath='{.status.operationState.phase}{" — "}{.status.operationState.message}{"\n"}' 2>/dev/null < /dev/null || true
  echo "── diagnose: ${app} managed resources (sync + health)"
  kubectl get application "${app}" -n argocd -o jsonpath='{range .status.resources[*]}{.kind}/{.namespace}/{.name} sync={.status} health={.health.status} {.health.message}{"\n"}{end}' 2>/dev/null < /dev/null || true
  echo "── diagnose: ${app} syncResult resources"
  kubectl get application "${app}" -n argocd -o jsonpath='{range .status.operationState.syncResult.resources[*]}{.kind}/{.namespace}/{.name} {.status} {.message}{"\n"}{end}' 2>/dev/null < /dev/null || true
  echo "── diagnose: ${app} OutOfSync resources (live YAML + managedFields)"
  while IFS=$'\t' read -r group kind namespace name status message; do
    [ "${status}" = "OutOfSync" ] || continue
    resource="${kind}"
    [ -z "${group}" ] || resource="${kind}.${group}"
    echo "--- ${resource} ${namespace}/${name} ${message}"
    if [ -n "${namespace}" ]; then
      kubectl -n "${namespace}" get "${resource}" "${name}" -o yaml --show-managed-fields 2>&1 < /dev/null || true
    else
      kubectl get "${resource}" "${name}" -o yaml --show-managed-fields 2>&1 < /dev/null || true
    fi
  done < <(kubectl get application "${app}" -n argocd -o jsonpath='{range .status.resources[*]}{.group}{"\t"}{.kind}{"\t"}{.namespace}{"\t"}{.name}{"\t"}{.status}{"\t"}{.message}{"\n"}{end}' 2>/dev/null < /dev/null || true)
}

diagnose_inner() {
  local app c pod job zpod ready cluster primary user pass focus_app="${1:-}" probe_image phase
  if [ -n "${focus_app}" ]; then
    diagnose_application "${focus_app}"
  fi
  for c in "${APP_COMPONENTS[@]}"; do
    app="${c}-${APP_SUFFIX}"
    [ "${app}" = "${focus_app}" ] && continue
    diagnose_application "${app}"
  done
  echo "── diagnose: ApplicationSet/${APPSET_NAME}"
  kubectl get applicationset "${APPSET_NAME}" -n argocd -o yaml 2>/dev/null | tee "${STATE_DIR}/${APPSET_NAME}-diagnose.yaml" || true
  echo "── diagnose: ApplicationSet/${MESSAGING_APPSET_NAME}"
  kubectl get applicationset "${MESSAGING_APPSET_NAME}" -n argocd -o yaml 2>/dev/null | tee "${STATE_DIR}/${MESSAGING_APPSET_NAME}-diagnose.yaml" || true
  echo "── diagnose: pods (all namespaces not Running/Completed or not Ready)"
  kubectl get pods -A --no-headers 2>/dev/null | awk '{split($3, a, "/"); if (($4 != "Running" && $4 !~ /^Completed/) || a[1] != a[2]) print}' || true
  echo "── diagnose: recent events (all namespaces, last 100)"
  kubectl get events -A --sort-by=.lastTimestamp 2>/dev/null | tail -n 100 | tee "${STATE_DIR}/events.txt" || true
  echo "── diagnose: node conditions / allocated resources"
  kubectl get nodes -o wide 2>/dev/null || true
  kubectl describe nodes 2>/dev/null | tee "${STATE_DIR}/node-conditions.txt" || true
  kubectl top nodes 2>/dev/null | tee -a "${STATE_DIR}/node-conditions.txt" || true
  echo "── diagnose: non-Ready pods (all namespaces, describe + tailed logs)"
  while IFS= read -r ns pod _; do
    [ -n "${ns}" ] && [ -n "${pod}" ] || continue
    echo "--- describe pod/${ns}/${pod}"
    kubectl -n "${ns}" describe pod "${pod}" 2>/dev/null < /dev/null || true
    echo "--- logs pod/${ns}/${pod} (tail 50)"
    kubectl -n "${ns}" logs "pod/${pod}" --tail=50 2>/dev/null < /dev/null || true
  done < <(kubectl get pods -A --no-headers 2>/dev/null | grep -vE 'Running|Completed' || true)
  for c in "${APP_COMPONENTS[@]}"; do
    echo "── diagnose: ${c} namespace (if any)"
    kubectl -n "${c}" get pods -o wide 2>/dev/null < /dev/null || true
    echo "── diagnose: non-Ready pods in ${c} namespace (describe + tailed logs)"
    while IFS= read -r pod; do
      [ -n "${pod}" ] || continue
      ready="$(kubectl -n "${c}" get pod "${pod}" \
        -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null < /dev/null || true)"
      [ "${ready}" = "True" ] && continue
      echo "--- describe pod/${pod}"
      kubectl -n "${c}" describe pod "${pod}" 2>/dev/null < /dev/null || true
      echo "--- logs pod/${pod} (tail 100)"
      kubectl -n "${c}" logs "pod/${pod}" --tail=100 2>/dev/null < /dev/null || true
    done < <(kubectl -n "${c}" get pods -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null < /dev/null || true)
    echo "── diagnose: endpoint slices backing ${c} services"
    kubectl -n "${c}" get endpointslice -o wide 2>/dev/null || true
  done
  if kubectl get namespace data >/dev/null 2>&1; then
    echo "── diagnose: CNPG clusters/backups (ns data)"
    {
      kubectl -n data get cluster,backup,scheduledbackup -o wide 2>&1 || true
      echo "--- Cluster conditions"
      kubectl -n data get cluster -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{range .status.conditions[*]}  {.type}={.status} {.reason}: {.message}{"\n"}{end}{end}' 2>&1 || true
      echo "--- Cluster and Backup manifests"
      kubectl -n data get cluster,backup -o yaml 2>&1 || true
      echo "--- cnpg-backup-credentials keys"
      kubectl -n data get secret cnpg-backup-credentials -o go-template='{{range $k,$v := .data}}{{$k}}{{"\n"}}{{end}}' 2>&1 || true
      echo "--- data namespace events (tail 100)"
      kubectl -n data get events --sort-by=.lastTimestamp 2>&1 | tail -n 100 || true
      for cluster in $(kubectl -n data get cluster -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null); do
        primary="$(kubectl -n data get pod \
          -l "cnpg.io/cluster=${cluster},cnpg.io/instanceRole=primary" \
          -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
        [ -n "${primary}" ] || { echo "--- Cluster/${cluster} archiver: no primary pod"; continue; }
        user="$(kubectl -n data get secret "${cluster}-credentials" \
          -o jsonpath='{.data.username}' 2>/dev/null | base64 -d || true)"
        pass="$(kubectl -n data get secret "${cluster}-credentials" \
          -o jsonpath='{.data.password}' 2>/dev/null | base64 -d || true)"
        if [ -n "${user}" ] && [ -n "${pass}" ]; then
          echo "--- Cluster/${cluster} pg_stat_archiver (${primary})"
          timeout 30 kubectl -n data exec "${primary}" -- env PGPASSWORD="${pass}" \
            psql -h 127.0.0.1 -U "${user}" -d postgres -tAc \
            "select last_archived_wal, last_archived_time, last_failed_wal, last_failed_time, failed_count from pg_stat_archiver" 2>&1 || true
          echo "--- Cluster/${cluster} archive settings (${primary})"
          timeout 30 kubectl -n data exec "${primary}" -- env PGPASSWORD="${pass}" \
            psql -h 127.0.0.1 -U "${user}" -d postgres -tAc \
            "show archive_mode; show archive_command;" 2>&1 || true
        fi
      done
      echo "--- CNPG operator logs matching archive/backup/S3 (tail 200)"
      kubectl -n "${CNPG_OPERATOR_NAMESPACE:-cloudnative-pg}" logs deploy/cloudnative-pg --tail=2000 2>&1 \
        | grep -iE 'error|warn|fail|archive|backup|barman|s3|object|wal' \
        | tail -n 200 2>&1 || true
      echo "--- CNPG operator logs (tail 200, raw)"
      kubectl -n "${CNPG_OPERATOR_NAMESPACE:-cloudnative-pg}" logs deploy/cloudnative-pg --tail=200 2>&1 || true
      echo "--- CNPG instance logs (tail 200)"
      kubectl -n data logs -l 'cnpg.io/cluster' --all-containers --tail=200 2>&1 || true
    } | tee "${STATE_DIR}/cnpg-diagnose.txt" || true
  fi
  echo "── diagnose: cloud emulator (ns ${CLOUD_NAMESPACE:-cloud})"
  kubectl -n "${CLOUD_NAMESPACE:-cloud}" get svc,endpointslice,pods -o wide 2>&1 \
    | tee "${STATE_DIR}/cloud-diagnose.txt" || true
  kubectl -n "${CLOUD_SMOKE_NS:-cloud-smoke}" get job,pods -o wide 2>&1 \
    | tee -a "${STATE_DIR}/cloud-diagnose.txt" || true
  echo "── diagnose: EKS substrate (context ${FLOCI_EKS_CONTEXT:-floci-eks})"
  kubectl --context "${FLOCI_EKS_CONTEXT:-floci-eks}" get nodes -o wide 2>&1 \
    | tee "${STATE_DIR}/eks-diagnose.txt" || true
  kubectl --context "${FLOCI_EKS_CONTEXT:-floci-eks}" -n "${EKS_SMOKE_NS:-eks-smoke}" get job,pods -o wide 2>&1 \
    | tee -a "${STATE_DIR}/eks-diagnose.txt" || true
  if kubectl get namespace "${ZITADEL_NS:-zitadel}" >/dev/null 2>&1; then
    echo "── diagnose: zitadel jobs/pods"
    {
      kubectl -n "${ZITADEL_NS:-zitadel}" get jobs,pods -o wide 2>&1 || true
      for job in zitadel-init zitadel-setup; do
        echo "--- describe job/${job}"
        kubectl -n "${ZITADEL_NS:-zitadel}" describe "job/${job}" 2>&1 < /dev/null || true
        for zpod in $(kubectl -n "${ZITADEL_NS:-zitadel}" get pods -l "job-name=${job}" \
            -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null < /dev/null || true); do
          echo "--- logs ${job} pod/${zpod} --all-containers --prefix --tail=200"
          kubectl -n "${ZITADEL_NS:-zitadel}" logs "${zpod}" --all-containers --prefix --tail=200 2>&1 < /dev/null || true
        done
      done
      for zpod in $(kubectl -n "${ZITADEL_NS:-zitadel}" get pods \
          -o custom-columns=NAME:.metadata.name,JOB:.metadata.labels.job-name --no-headers 2>/dev/null < /dev/null \
          | awk '$2 == "<none>" {print $1}' || true); do
        echo "--- logs zitadel app pod/${zpod} --all-containers --prefix --tail=120"
        kubectl -n "${ZITADEL_NS:-zitadel}" logs "${zpod}" --all-containers --prefix --tail=120 2>&1 < /dev/null || true
        echo "--- logs zitadel app pod/${zpod} --previous --tail=120"
        kubectl -n "${ZITADEL_NS:-zitadel}" logs "${zpod}" --all-containers --prefix --previous --tail=120 2>&1 < /dev/null || true
      done
      echo "--- zitadel namespace labels"
      kubectl get namespace "${ZITADEL_NS:-zitadel}" -o jsonpath='{range $k,$v := .metadata.labels}{$k}{"="}{$v}{"\n"}{end}' 2>&1 || true
      echo "--- cnpg-data-ingress NetworkPolicy"
      kubectl -n data get networkpolicy cnpg-data-ingress -o yaml 2>&1 || true
      echo "--- zitadel-db-rw Service and EndpointSlices"
      kubectl -n data get service zitadel-db-rw -o yaml 2>&1 || true
      kubectl -n data get endpointslice -l kubernetes.io/service-name=zitadel-db-rw -o yaml 2>&1 || true
      echo "--- zitadel-db pods"
      kubectl -n data get pods -l cnpg.io/cluster=zitadel-db -o wide 2>&1 || true
      probe_image="$(kubectl -n data get job role-bootstrap-zitadel-db-local \
        -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)"
      if [ -z "${probe_image}" ]; then
        probe_image="$(kubectl -n data get job role-bootstrap-postgres-app-local \
          -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)"
      fi
      if [ -n "${probe_image}" ]; then
        kubectl -n "${ZITADEL_NS:-zitadel}" delete pod zitadel-db-probe --ignore-not-found >/dev/null 2>&1 || true
        cat <<EOF | kubectl -n "${ZITADEL_NS:-zitadel}" apply -f - >/dev/null 2>&1 || true
apiVersion: v1
kind: Pod
metadata:
  name: zitadel-db-probe
spec:
  restartPolicy: Never
  containers:
    - name: psql
      image: "${probe_image}"
      env:
        - name: DSN
          valueFrom:
            secretKeyRef:
              name: zitadel-db-credentials
              key: dsn
      command:
        - /bin/sh
        - -c
      args:
        - psql "\$DSN" -tAc 'select 1'
EOF
        for _ in $(seq 1 30); do
          phase="$(kubectl -n "${ZITADEL_NS:-zitadel}" get pod zitadel-db-probe \
            -o jsonpath='{.status.phase}' 2>/dev/null || true)"
          case "${phase}" in
            Succeeded | Failed) break ;;
          esac
          sleep 2
        done
        echo "--- zitadel db probe phase"
        kubectl -n "${ZITADEL_NS:-zitadel}" get pod zitadel-db-probe \
          -o jsonpath='{.status.phase}{"\n"}' 2>&1 || true
        echo "--- zitadel db probe logs"
        kubectl -n "${ZITADEL_NS:-zitadel}" logs pod/zitadel-db-probe --tail=50 2>&1 || true
        kubectl -n "${ZITADEL_NS:-zitadel}" delete pod zitadel-db-probe --ignore-not-found >/dev/null 2>&1 || true
      fi
      echo "--- zitadel namespace events (tail 100)"
      kubectl -n "${ZITADEL_NS:-zitadel}" get events --sort-by=.lastTimestamp 2>&1 | tail -n 100 || true
    } | tee "${STATE_DIR}/zitadel-diagnose.txt" || true
  fi
}

diagnose() {
  DIAGNOSED=1
  export STATE_DIR APPSET_NAME MESSAGING_APPSET_NAME
  export -f diagnose_inner diagnose_application
  if ! timeout "${DIAGNOSE_TIMEOUT}" bash -c 'diagnose_inner "$@"' _ "$@"; then
    echo "WARN: diagnostics timed out or failed after ${DIAGNOSE_TIMEOUT}s" >&2
  fi
}

diagnose_on_error() {
  local status=$?
  if [ "${DIAGNOSED}" = "0" ]; then
    echo "── smoke-ci: failure detected (status ${status}); collecting diagnostics"
    diagnose
  fi
  exit "${status}"
}
trap diagnose_on_error ERR

echo "== smoke-ci: components=${COMPONENTS[*]} ref=${ref} keep=${KEEP_CLUSTER} boot=${BOOT_CLUSTER} cloud=${CLOUD_ON}"

export AWS_ENDPOINT_URL="http://127.0.0.1:${FLOCI_PORT:-4566}"
export AWS_DEFAULT_REGION="${FLOCI_AWS_REGION:-us-east-1}"
export AWS_EC2_METADATA_DISABLED=true

if [ "${BOOT_CLUSTER}" = "1" ]; then
  echo "── make eks-up"
  make eks-up
fi

# kubectl authenticates through `aws eks get-token`. A fresh runner has no
# `.secrets/eks-admin.env` until `make eks-up` creates it, so load it only after
# the boot path; this also covers `--no-cluster`, where an existing substrate
# already left the file behind.
if [ ! -f ".secrets/eks-admin.env" ]; then
  echo "ERROR: .secrets/eks-admin.env missing; cannot authenticate kubectl to the Floci EKS substrate" >&2
  exit 1
fi
# shellcheck disable=SC1091
. ".secrets/eks-admin.env"
export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY

# CNI is substrate, not a catalog Application: verify it before ArgoCD renders
# anything, so a broken dataplane fails the smoke without burning the platform
# convergence timeout. This runs on every smoke, regardless of touched paths.
echo "── verify bootstrap CNI substrate: make smoke COMPONENT=cni"
if ! make smoke COMPONENT=cni; then
  diagnose
  exit 1
fi

if [ "${CLOUD_ON}" = "1" ]; then
  echo "── preflight cloud integration: make smoke COMPONENT=cloud"
  if ! make smoke COMPONENT=cloud; then
    diagnose
    exit 1
  fi
fi

# Wait for an Application to become Synced (any health). Health is deliberately
# NOT a gate here: stateful components (e.g. Vault) are born sealed/uninitialized
# and only become Healthy *after* their own smoke seeds them (smoke-vault.sh →
# seed-vault.sh). Requiring Healthy first would deadlock their bootstrap, so
# converge on `Synced` first and let the platform gate below assert health.
wait_for_synced() {
  local app="$1" announced=0 deadline now output sync_health status
  echo "── wait for Application/${app} Synced (any health; timeout ${TIMEOUT}s)"
  deadline=$(( $(date +%s) + TIMEOUT ))
  while : ; do
    now="$(date +%s)"
    [ "${now}" -lt "${deadline}" ] || { echo "FAIL: Application/${app} did not become Synced within ${TIMEOUT}s" >&2; diagnose "${app}"; exit 1; }

    sync_health=""
    if output="$(kubectl get application "${app}" -n argocd --no-headers \
        -o custom-columns=SYNC:.status.sync.status,HEALTH:.status.health.status 2>/dev/null)"; then
      sync_health="${output}"
    elif [ "${announced}" = "0" ]; then
      echo "── waiting for Application/${app} to appear (ApplicationSet controller)..." >&2
      announced=1
    fi

    [ -n "${sync_health}" ] || { sleep "${POLL}"; continue; }

    status="$(printf '%s\n' "${sync_health}" | awk '{print $1}')"
    if [ "${status}" = "Missing" ]; then
      echo "FAIL: Application/${app} sync Missing (source not found)" >&2; diagnose "${app}"; exit 1
    fi
    if [ "${status}" = "Synced" ]; then
      echo "[OK] Application/${app} is Synced (health: $(printf '%s\n' "${sync_health}" | awk '{print $2}'))"
      return 0
    fi
    sleep "${POLL}"
  done
}

# Platform convergence gate: every catalog Application must reach
# Synced/Healthy. Degraded is tolerated as transient (CRD-shipping apps are born
# Degraded while CRDs establish, argoproj/argo-cd#26346) — the gate is the
# deadline.
wait_for_healthy() {
  local app="$1" degraded_announced=0 deadline now output health status health_status
  echo "── wait for Application/${app} Synced/Healthy (timeout ${TIMEOUT}s)"
  deadline=$(( $(date +%s) + TIMEOUT ))
  while : ; do
    now="$(date +%s)"
    [ "${now}" -lt "${deadline}" ] || { echo "FAIL: Application/${app} did not converge to Healthy within ${TIMEOUT}s" >&2; diagnose "${app}"; exit 1; }

    health=""
    if output="$(kubectl get application "${app}" -n argocd --no-headers \
        -o custom-columns=SYNC:.status.sync.status,HEALTH:.status.health.status 2>/dev/null)"; then
      health="${output}"
    fi
    [ -n "${health}" ] || { sleep "${POLL}"; continue; }
    status="$(printf '%s\n' "${health}" | awk '{print $1}')"
    health_status="$(printf '%s\n' "${health}" | awk '{print $2}')"
    [ "${status}" = "Missing" ] && { echo "FAIL: Application/${app} sync Missing" >&2; diagnose "${app}"; exit 1; }
    case "${status}/${health_status}" in
      Synced/Healthy) echo "[OK] Application/${app} is Synced/Healthy"; return 0 ;;
      Synced/Degraded)
        if [ "${degraded_announced}" = "0" ]; then
          echo "── Application/${app} Degraded (${health_status}) — possibly transient CRD/operator convergence, waiting for ArgoCD refresh..." >&2
          degraded_announced=1
        fi ;;
    esac
    sleep "${POLL}"
  done
}

# ── boot the platform COMPLETE (real app-of-apps) ───────────────────────────
# `make bootstrap` is the single owner of the catalog wiring: it seeds the
# platform/messaging ApplicationSets (argocd/apps-<env>.yaml,
# argocd/messaging-<env>.yaml), dedicated Envoy Gateway/Edge and other dedicated
# Applications with GIT_TARGET_BRANCH resolved to the PR head, so the children
# track the ref under test. No git serve is involved: the host seeds the objects
# directly (the runner cannot reach the EKS node's pod network). `local` runs no
# services, so there is no root Application to apply.
echo "── make bootstrap ENV=${ENV:-local} (full platform on the EKS substrate)"
ENV="${ENV:-local}" GIT_TARGET_BRANCH="${ref}" make bootstrap

# Fail fast if the host cannot authenticate to the substrate: otherwise every
# wait below mistakes an AWS exec-credential failure for an Application that has
# not appeared yet and burns the full convergence timeout.
echo "── preflight: verify kubectl can authenticate against the EKS substrate"
if ! kubectl get namespace argocd >/dev/null 2>&1; then
  echo "ERROR: kubectl cannot reach the cluster; check the Floci EKS credentials and context" >&2
  exit 1
fi

echo "── wait for External Secrets webhook endpoints before credential waves"
webhook_deadline=$(( $(date +%s) + TIMEOUT ))
while : ; do
  webhook_now="$(date +%s)"
  [ "${webhook_now}" -lt "${webhook_deadline}" ] || { echo "FAIL: external-secrets-webhook endpoints never became Ready within ${TIMEOUT}s" >&2; diagnose; exit 1; }
  webhook_endpoints="$(kubectl -n external-secrets get endpointslice -l kubernetes.io/service-name=external-secrets-webhook -o jsonpath='{.items[*].endpoints[*].addresses[*]}' 2>/dev/null || true)"
  [ -n "${webhook_endpoints}" ] && break
  sleep "${POLL}"
done

# Vault is born sealed and projected secrets are a prerequisite for consumers
# whose sync hooks wait on them (Zitadel), so seed it before waiting for the
# rest of the catalog. seed-vault.sh is idempotent.
echo "── seed Vault (bootstrap prerequisite): bootstrap/seed-vault.sh"
wait_for_synced "vault-${APP_SUFFIX}"
"$(dirname "$0")/seed-vault.sh"
kubectl annotate clustersecretstore vault force-sync="$(date +%s)" --overwrite >/dev/null 2>&1 || true

echo "── waiting for ${#CATALOG[@]} platform Applications to converge: ${CATALOG[*]}"
for c in "${CATALOG[@]}"; do
  wait_for_synced "${c}-${APP_SUFFIX}"
done

echo "── vault smoke (bootstrap prerequisite for the health gate): make smoke COMPONENT=vault"
make smoke COMPONENT=vault

for c in "${CATALOG[@]}"; do
  wait_for_healthy "${c}-${APP_SUFFIX}"
done
echo "[OK] full platform converged on the EKS substrate"

# Component-level smokes for the touched components, on the converged platform.
for c in "${APP_COMPONENTS[@]}"; do
  [ "$c" = "vault" ] && continue
  echo "── run smoke: make smoke COMPONENT=${c}"
  if ! make smoke COMPONENT="${c}"; then
    diagnose "${c}-${APP_SUFFIX}"
    exit 1
  fi
done

# EKS-specific: real Kubernetes API via IAM kubeconfig + ECR push/pull.
if [ "${RUN_EKS_SMOKE}" = "1" ]; then
  echo "── run EKS smoke: make smoke COMPONENT=eks"
  make smoke COMPONENT=eks
else
  echo "── run EKS smoke skipped (PR/default): include component=eks or set SMOKE_EKS=1"
fi

# Cloud-integration smoke: proves the cluster reaches the emulated cloud
# endpoint and can operate against it (see docs/ci-cd.md).
if [ "${CLOUD_ON}" = "1" ]; then
  echo "── run cloud smoke: make smoke COMPONENT=cloud"
  make smoke COMPONENT=cloud
  echo "[OK] smoke-ci: ${COMPONENTS[*]} smoke passed (ref=${ref}); cloud-integration smoke green"
else
  echo "[OK] smoke-ci: ${COMPONENTS[*]} smoke passed (ref=${ref}); cloud smoke skipped (--no-cloud)"
fi
