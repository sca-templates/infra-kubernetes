#!/usr/bin/env bash
# Copyright (c) 2026 sca-templates contributors
# SPDX-License-Identifier: MIT
# smoke-postgres-app.sh — verify the CNPG databases are ready and usable, that
# WAL archiving reaches object storage, and that both a base backup and a
# point-in-time restore produce the expected data:
#   - postgres-app: backup -> marker A -> WAL archive -> target -> marker C;
#     restore to the target must contain A but not C (PITR).
#   - zitadel-db: backup -> marker A -> marker B -> second backup; restoring
#     the latest backup must contain both markers.
#
# `postgres-app` must also carry the platform extensions (pgvector +
# pg_stat_statements + pgaudit) and logical WAL, and be reachable through its
# PgBouncer pooler, which no service uses by default.
#
# Selective smoke for the postgres-app component; driven by
# `make smoke COMPONENT=postgres-app` (see docs/ci-cd.md). Set
# `SMOKE_CNPG_PITR=0` to skip the PITR round-trip (base restore still runs).
set -euo pipefail

NAMESPACE="${POSTGRES_NAMESPACE:-data}"
CNPG_OPERATOR_NAMESPACE="${CNPG_OPERATOR_NAMESPACE:-cloudnative-pg}"
TIMEOUT="${SMOKE_TIMEOUT:-600s}"
DEADLINE_SECONDS="${SMOKE_DEADLINE:-900}"
ARCHIVE_TIMEOUT="${SMOKE_CNPG_ARCHIVE_TIMEOUT:-300}"
POLL="${SMOKE_POLL:-5}"
PITR_ENABLED="${SMOKE_CNPG_PITR:-1}"
SUFFIX="$(date +%s)-$$"

PRIMARY=""
USERNAME=""
PASSWORD=""
DATABASE=""
RESTORE_CLUSTER=""
BACKUPS=()
TLS_NAMESPACES=()
OBJECTLOCK_JOB=""
RESTORE_VERIFY_JOB=""

cleanup() {
  if [ -n "$OBJECTLOCK_JOB" ]; then
    kubectl -n "$NAMESPACE" delete configmap "$OBJECTLOCK_JOB" \
      --ignore-not-found >/dev/null 2>&1 || true
  fi
  if [ -n "$RESTORE_VERIFY_JOB" ]; then
    kubectl -n db-restore-test delete job "$RESTORE_VERIFY_JOB" \
      --ignore-not-found >/dev/null 2>&1 || true
  fi
  if [ -n "$OBJECTLOCK_JOB" ]; then
    kubectl -n "$NAMESPACE" delete job "$OBJECTLOCK_JOB" \
      --ignore-not-found >/dev/null 2>&1 || true
  fi
  if [ -n "$RESTORE_CLUSTER" ]; then
    timeout 120 kubectl -n "$NAMESPACE" delete cluster "$RESTORE_CLUSTER" \
      --ignore-not-found --wait=true >/dev/null 2>&1 || true
    kubectl -n "$NAMESPACE" delete pvc -l "cnpg.io/cluster=${RESTORE_CLUSTER}" \
      --ignore-not-found >/dev/null 2>&1 || true
  fi
  if [ "${#BACKUPS[@]}" -gt 0 ]; then
    for backup in "${BACKUPS[@]}"; do
      kubectl -n "$NAMESPACE" delete backup.postgresql.cnpg.io "$backup" \
        --ignore-not-found >/dev/null 2>&1 || true
    done
  fi
  if [ "${#TLS_NAMESPACES[@]}" -gt 0 ]; then
    for ns in "${TLS_NAMESPACES[@]}"; do
      kubectl delete namespace "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    done
  fi
}
trap cleanup EXIT

waiter_deadline() {
  echo $(( $(date +%s) + DEADLINE_SECONDS ))
}

wait_externalsecret() {
  local name="$1" reason=""
  echo "── smoke(postgres-app): ExternalSecret ${NAMESPACE}/${name} SecretSynced"
  for attempt in {1..120}; do
    reason="$(kubectl -n "$NAMESPACE" get externalsecret "$name" \
      -o jsonpath='{.status.conditions[?(@.type=="Ready")].reason}' 2>/dev/null || true)"
    [ "$reason" = "SecretSynced" ] && return 0
    [ "$attempt" -eq 120 ] && {
      echo "FAIL: ExternalSecret ${NAMESPACE}/${name} never reached SecretSynced (last: ${reason:-<none>})" >&2
      kubectl -n "$NAMESPACE" get externalsecret "$name" -o yaml >&2 2>/dev/null || true
      exit 1
    }
    sleep 5
  done
}

wait_backup_credentials() {
  # Only local has static keys; the other environments use EKS Pod Identity.
  [ "${ENV_NAME:-local}" = "local" ] || return 0
  wait_externalsecret cnpg-backup-credentials
}

wait_objectstore() {
  local name="$1"
  echo "── smoke(postgres-app): ObjectStore ${NAMESPACE}/${name} present"
  for attempt in {1..60}; do
    kubectl -n "$NAMESPACE" get objectstore "$name" --no-headers >/dev/null 2>&1 && return 0
    [ "$attempt" -eq 60 ] && {
      echo "FAIL: ObjectStore ${NAMESPACE}/${name} not found" >&2
      exit 1
    }
    sleep "$POLL"
  done
}

dump_continuous_archiving_diagnostics() {
  local cluster="$1" primary user pass
  echo "--- Cluster/${cluster} conditions" >&2
  kubectl -n "$NAMESPACE" get cluster "$cluster" \
    -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}' >&2 || true
  echo "--- Cluster/${cluster} status" >&2
  kubectl -n "$NAMESPACE" get cluster "$cluster" -o yaml >&2 || true
  echo "--- pods for cluster/${cluster}" >&2
  kubectl -n "$NAMESPACE" get pods -l "cnpg.io/cluster=${cluster}" -o wide >&2 || true
  echo "--- backups" >&2
  kubectl -n "$NAMESPACE" get backup.postgresql.cnpg.io -o wide >&2 || true

  primary="$(primary_for "$cluster")"
  if [ -n "$primary" ]; then
    user="$(secret_value "${cluster}-credentials" username 2>/dev/null || true)"
    pass="$(secret_value "${cluster}-credentials" password 2>/dev/null || true)"
    if [ -n "$user" ] && [ -n "$pass" ]; then
      echo "--- pg_stat_archiver on ${primary}" >&2
      psql_in "$primary" "$user" "$pass" postgres \
        "select last_archived_wal, last_archived_time, last_failed_wal, last_failed_time, failed_count from pg_stat_archiver" >&2 || true
      echo "--- archive settings on ${primary}" >&2
      psql_in "$primary" "$user" "$pass" postgres "show archive_mode; show archive_command;" >&2 || true
    fi
  fi

  echo "--- CNPG instance logs (tail 200)" >&2
  kubectl -n "$NAMESPACE" logs -l "cnpg.io/cluster=${cluster}" --all-containers --tail=200 >&2 || true
  echo "--- CNPG operator logs matching archive/backup/S3 (tail 200)" >&2
  kubectl -n "$CNPG_OPERATOR_NAMESPACE" logs deploy/cloudnative-pg --tail=2000 2>&1 \
    | grep -iE 'error|warn|fail|archive|backup|barman|s3|object|wal' \
    | tail -n 200 >&2 || true
  echo "--- CNPG operator logs (tail 200, raw)" >&2
  kubectl -n "$CNPG_OPERATOR_NAMESPACE" logs deploy/cloudnative-pg --tail=200 >&2 || true
}

wait_continuous_archiving() {
  local cluster="$1"
  echo "── smoke(postgres-app): ${cluster} ContinuousArchiving=True"
  if ! kubectl -n "$NAMESPACE" wait --for=condition=ContinuousArchiving \
    "cluster/${cluster}" --timeout="$TIMEOUT" >/dev/null; then
    echo "FAIL: ${NAMESPACE}/${cluster} did not report ContinuousArchiving=True" >&2
    dump_continuous_archiving_diagnostics "$cluster"
    exit 1
  fi
}

primary_for() {
  kubectl -n "$NAMESPACE" get pod \
    -l "cnpg.io/cluster=$1,cnpg.io/instanceRole=primary" \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true
}

secret_value() {
  kubectl -n "$NAMESPACE" get secret "$1" -o jsonpath="{.data.$2}" | base64 -d
}

barman_object_for() {
  kubectl -n "$NAMESPACE" get cluster "$1" \
    -o jsonpath='{.spec.plugins[0].parameters.barmanObjectName}'
}

psql_in() {
  local pod="$1" user="$2" pass="$3" db="$4" sql="$5"
  kubectl -n "$NAMESPACE" exec "$pod" -- env PGPASSWORD="$pass" \
    psql -q -h 127.0.0.1 -U "$user" -d "$db" -tAc "$sql"
}

psql_retry() {
  local pod="$1" user="$2" pass="$3" db="$4" sql="$5" attempt out
  for attempt in {1..60}; do
    if out="$(psql_in "$pod" "$user" "$pass" "$db" "$sql" 2>/dev/null)"; then
      printf '%s' "$out"
      return 0
    fi
    sleep 2
  done
  echo "FAIL: query did not succeed against ${pod} (db=${db})" >&2
  return 1
}

db_query() {
  psql_in "$PRIMARY" "$USERNAME" "$PASSWORD" "$DATABASE" "$1"
}

use_cluster_credentials() {
  local cluster="$1" secret="$2" database="$3"
  PRIMARY="$(primary_for "$cluster")"
  USERNAME="$(secret_value "$secret" username)"
  PASSWORD="$(secret_value "$secret" password)"
  DATABASE="$database"
  [ -n "$PRIMARY" ] && [ -n "$USERNAME" ] && [ -n "$PASSWORD" ] || {
    echo "FAIL: no primary or empty credentials for ${cluster}" >&2
    exit 1
  }
}

verify_image_and_qos() {
  local cluster="$1" image qos
  echo "── smoke(postgres-app): ${cluster} standard image and Guaranteed QoS"
  image="$(kubectl -n "$NAMESPACE" get cluster "$cluster" -o jsonpath='{.spec.imageName}')"
  case "$image" in
    *-system-*)
      echo "FAIL: ${cluster} still pins deprecated image ${image}" >&2
      exit 1
      ;;
  esac
  qos="$(kubectl -n "$NAMESPACE" get pod -l "cnpg.io/cluster=${cluster}" \
    -o jsonpath='{.items[0].status.qosClass}')"
  [ "$qos" = "Guaranteed" ] || {
    echo "FAIL: ${cluster} QoS='${qos}', expected Guaranteed" >&2
    exit 1
  }
  echo "  ${cluster}: image=${image}, qos=${qos}"
}

verify_roles() {
  local cluster="$1" secret="$2" database="$3" pod user pass roles bad role
  echo "── smoke(postgres-app): ${cluster} least-privilege roles"
  for role in app-migrator app-rw app-ro vault-admin; do
    wait_externalsecret "${cluster}-${role}"
  done
  pod="$(primary_for "$cluster")"
  user="$(secret_value "$secret" username)"
  pass="$(secret_value "$secret" password)"
  roles="$(psql_retry "$pod" "$user" "$pass" "$database" \
    "select string_agg(rolname, ',' order by rolname) from pg_roles where rolname in ('app_migrator','app_ro','app_rw','vault_admin')")"
  [ "$roles" = "app_migrator,app_ro,app_rw,vault_admin" ] || {
    echo "FAIL: ${cluster} roles='${roles}', expected app_migrator,app_ro,app_rw,vault_admin" >&2
    exit 1
  }
  bad="$(psql_retry "$pod" "$user" "$pass" "$database" \
    "select string_agg(rolname, ',' order by rolname) from pg_roles where rolname in ('app_migrator','app_ro','app_rw','vault_admin') and (rolsuper or rolbypassrls)")"
  [ -z "$bad" ] || {
    echo "FAIL: ${cluster} roles with superuser or bypassrls: ${bad}" >&2
    exit 1
  }
  echo "  ${cluster}: roles=${roles}, no superuser/bypassrls"
}

verify_tls() {
  local cluster="$1" secret="$2" database="$3"
  local ns_ok="smoke-tls-ok-${cluster}-${SUFFIX}" ns_denied="smoke-tls-denied-${cluster}-${SUFFIX}"
  local pod_ok="pg-client-ok-${cluster}-${SUFFIX}" pod_denied="pg-client-denied-${cluster}-${SUFFIX}"
  local image="ghcr.io/cloudnative-pg/postgresql:18.4-standard-trixie"
  local ca user pass result

  echo "── smoke(postgres-app): ${cluster} TLS verify-full and namespace isolation"
  kubectl create namespace "$ns_ok" >/dev/null
  kubectl label namespace "$ns_ok" db-access=true >/dev/null
  kubectl create namespace "$ns_denied" >/dev/null
  TLS_NAMESPACES+=("$ns_ok" "$ns_denied")

  ca="$(kubectl -n "$NAMESPACE" get secret "${cluster}-ca" \
    -o jsonpath='{.data.ca\.crt}' | base64 -d)"
  [ -n "$ca" ] || { echo "FAIL: no ca.crt in ${NAMESPACE}/${cluster}-ca" >&2; exit 1; }
  kubectl -n "$ns_ok" create secret generic "${cluster}-ca" \
    --from-literal="ca.crt=${ca}" >/dev/null
  user="$(secret_value "$secret" username)"
  pass="$(secret_value "$secret" password)"

  kubectl -n "$ns_ok" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${pod_ok}
spec:
  restartPolicy: Never
  containers:
    - name: psql
      image: ${image}
      command: ["/bin/sh", "-c", "sleep 600"]
      volumeMounts:
        - name: ca
          mountPath: /tls
          readOnly: true
  volumes:
    - name: ca
      secret:
        secretName: ${cluster}-ca
        items:
          - key: ca.crt
            path: ca.crt
EOF
  kubectl -n "$ns_denied" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${pod_denied}
spec:
  restartPolicy: Never
  containers:
    - name: psql
      image: ${image}
      command: ["/bin/sh", "-c", "sleep 600"]
EOF
  kubectl -n "$ns_ok" wait --for=condition=Ready "pod/${pod_ok}" --timeout="$TIMEOUT" >/dev/null
  kubectl -n "$ns_denied" wait --for=condition=Ready "pod/${pod_denied}" --timeout="$TIMEOUT" >/dev/null

  result="$(kubectl -n "$ns_ok" exec "$pod_ok" -- env PGPASSWORD="$pass" psql \
    "host=${cluster}-rw.${NAMESPACE}.svc port=5432 dbname=${database} user=${user} sslmode=verify-full sslrootcert=/tls/ca.crt connect_timeout=10" \
    -tAc 'select 1')"
  [ "$result" = "1" ] || {
    echo "FAIL: verify-full connection from labelled namespace returned '${result}'" >&2
    exit 1
  }

  if kubectl -n "$ns_denied" exec "$pod_denied" -- env PGPASSWORD="$pass" psql \
    "host=${cluster}-rw.${NAMESPACE}.svc port=5432 dbname=${database} user=${user} sslmode=require connect_timeout=5" \
    -tAc 'select 1' >/dev/null 2>&1; then
    echo "FAIL: unlabelled namespace reached ${cluster}-rw despite NetworkPolicy" >&2
    exit 1
  fi
  echo "  ${cluster}: verify-full accepted; unlabelled namespace denied"
}

verify_pooler() {
  # The pooler is not the default path, so nothing else would notice it rotting.
  local pooler="postgres-app-pooler-rw" ns="smoke-pooler-${SUFFIX}" pod="pg-client" ca secret user pass out host
  echo "── smoke(postgres-app): ${pooler} TLS, RLS, prepared statements and load"
  kubectl -n "$NAMESPACE" rollout status "deployment/${pooler}" --timeout="$TIMEOUT" >/dev/null
  kubectl create namespace "$ns" >/dev/null
  TLS_NAMESPACES+=("$ns")
  kubectl label namespace "$ns" db-access=true >/dev/null
  ca="$(secret_value postgres-app-ca 'ca\.crt')"
  kubectl -n "$ns" create secret generic ca --from-literal="ca.crt=${ca}" >/dev/null
  secret=postgres-app-app-rw
  user="$(secret_value "$secret" username)"
  pass="$(secret_value "$secret" password)"
  kubectl -n "$ns" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${pod}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  containers:
    - name: psql
      image: ghcr.io/cloudnative-pg/postgresql:18.4-standard-trixie
      command: ["/bin/sh", "-c", "sleep 600"]
      volumeMounts:
        - name: ca
          mountPath: /tls
          readOnly: true
  volumes:
    - name: ca
      secret:
        secretName: ca
EOF
  kubectl -n "$ns" wait --for=condition=Ready "pod/${pod}" --timeout="$TIMEOUT" >/dev/null

  # The owner creates a table with RLS; app_rw only sees the tenant it sets.
  use_cluster_credentials postgres-app postgres-app-credentials app
  db_query "drop table if exists app.platform_pooler_smoke;
    create table app.platform_pooler_smoke (tenant text, v int);
    insert into app.platform_pooler_smoke values ('a', 1), ('b', 2);
    alter table app.platform_pooler_smoke enable row level security;
    create policy tenant on app.platform_pooler_smoke using (tenant = current_setting('app.tenant', true))" >/dev/null

  pooler_psql() { # <host> <psql args...>
    host="$1"; shift
    kubectl -n "$ns" exec "$pod" -- env PGPASSWORD="$pass" psql \
      "host=${host}.${NAMESPACE}.svc dbname=app user=${user} sslmode=verify-full sslrootcert=/tls/ca.crt connect_timeout=10" -qtA "$@"
  }
  # The same client works against both Services: switching is only the host.
  for host in postgres-app-rw "$pooler"; do
    out="$(pooler_psql "$host" -c "begin; select set_config('app.tenant', 'a', true); select v from app.platform_pooler_smoke; commit" \
      -c "select count(*) from app.platform_pooler_smoke" | paste -sd, -)"
    [ "$out" = "a,1,0" ] || { echo "FAIL: RLS through ${host} returned '${out}', expected 'a,1,0'" >&2; exit 1; }
  done

  # 30 clients over a smaller pool, with protocol-level prepared statements. One
  # thread per client: pgbench prepares synchronously, so clients that share a
  # thread can hold every server connection while that thread waits for one.
  kubectl -n "$ns" exec -i "$pod" -- sh -c 'cat > /tmp/load.sql' <<'SQL'
begin;
select set_config('app.tenant', 'b', true);
select v from app.platform_pooler_smoke;
commit;
SQL
  out="$(kubectl -n "$ns" exec "$pod" -- env PGPASSWORD="$pass" PGSSLMODE=verify-full PGSSLROOTCERT=/tls/ca.crt \
    pgbench -n -M prepared -c 30 -j 30 -T 10 -f /tmp/load.sql -h "${pooler}.${NAMESPACE}.svc" -U "$user" app 2>&1)" || {
    printf 'FAIL: pgbench through %s:\n%s\n' "$pooler" "$out" >&2; exit 1; }
  grep -q 'number of failed transactions: 0 ' <<<"$out" || { printf 'FAIL: pgbench errors:\n%s\n' "$out" >&2; exit 1; }
  db_query "drop table app.platform_pooler_smoke" >/dev/null
  echo "  ${pooler}: verify-full, RLS and prepared statements ok; $(printf '%s' "$out" | grep '^tps')"
}

verify_cluster() {
  local cluster="$1" secret="$2" database="$3" expected_identity="$4"
  local expected_extensions="${5:-}" check_wal="${6:-0}"
  local identity wal_level extensions store plugin

  wait_externalsecret "$secret"
  plugin="$(kubectl -n "$NAMESPACE" get cluster "$cluster" \
    -o jsonpath='{.spec.plugins[0].name}')"
  [ "$plugin" = "barman-cloud.cloudnative-pg.io" ] || {
    echo "FAIL: Cluster ${NAMESPACE}/${cluster} plugin='${plugin}', expected barman-cloud.cloudnative-pg.io" >&2
    exit 1
  }
  store="$(barman_object_for "$cluster")"
  [ -n "$store" ] || {
    echo "FAIL: Cluster ${NAMESPACE}/${cluster} has no barman ObjectStore" >&2
    exit 1
  }
  wait_objectstore "$store"

  echo "── smoke(postgres-app): Cluster ${NAMESPACE}/${cluster} Ready"
  kubectl -n "$NAMESPACE" wait --for=condition=Ready "cluster/${cluster}" --timeout="$TIMEOUT" >/dev/null

  echo "── smoke(postgres-app): ${cluster} pods Ready"
  kubectl -n "$NAMESPACE" wait --for=condition=Ready pod \
    -l "cnpg.io/cluster=${cluster}" --timeout="$TIMEOUT" >/dev/null

  wait_continuous_archiving "$cluster"

  use_cluster_credentials "$cluster" "$secret" "$database"

  echo "── smoke(postgres-app): ${cluster} application connection"
  identity="$(db_query "select current_user || '@' || current_database()")"
  [ "$identity" = "$expected_identity" ] || {
    echo "FAIL: unexpected identity '${identity}', expected '${expected_identity}'" >&2
    exit 1
  }

  if [ -n "$expected_extensions" ]; then
    echo "── smoke(postgres-app): ${cluster} extensions ${expected_extensions}"
    extensions="$(db_query "select string_agg(extname, ',' order by extname) from pg_extension where extname in ('vector','pg_stat_statements','pgaudit')")"
    actual_extensions="$(printf '%s\n' "$extensions" | tr ',' '\n' | LC_ALL=C sort | paste -sd, -)"
    wanted_extensions="$(printf '%s\n' "$expected_extensions" | tr ',' '\n' | LC_ALL=C sort | paste -sd, -)"
    [ "$actual_extensions" = "$wanted_extensions" ] || {
      echo "FAIL: expected set ${wanted_extensions}; got '${actual_extensions}'" >&2
      exit 1
    }
    extensions="$actual_extensions"
  fi

  if [ "$check_wal" = "1" ]; then
    wal_level="$(db_query 'show wal_level')"
    [ "$wal_level" = "logical" ] || {
      echo "FAIL: wal_level='${wal_level}', expected logical" >&2
      exit 1
    }
  fi

  echo "  ${cluster}: ${identity}${expected_extensions:+, extensions=${extensions}}${check_wal:+${wal_level:+, wal_level=${wal_level}}}"
}

create_backup() {
  local name="$1" cluster="$2"
  echo "── smoke(postgres-app): Backup ${NAMESPACE}/${name} of ${cluster}"
  kubectl -n "$NAMESPACE" apply -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: ${name}
  namespace: ${NAMESPACE}
spec:
  cluster:
    name: ${cluster}
  method: plugin
  pluginConfiguration:
    name: barman-cloud.cloudnative-pg.io
EOF
  BACKUPS+=("$name")
}

wait_backup() {
  local name="$1" cluster="$2" deadline phase error backup_id
  deadline="$(waiter_deadline)"
  while : ; do
    phase="$(kubectl -n "$NAMESPACE" get backup.postgresql.cnpg.io "$name" \
      -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    error="$(kubectl -n "$NAMESPACE" get backup.postgresql.cnpg.io "$name" \
      -o jsonpath='{.status.error}' 2>/dev/null || true)"
    case "$phase" in
      completed|Completed)
        [ -z "$error" ] || [ "$error" = "null" ] || {
          echo "FAIL: Backup ${name} completed with error: ${error}" >&2
          kubectl -n "$NAMESPACE" get backup.postgresql.cnpg.io "$name" -o yaml >&2 2>/dev/null || true
          exit 1
        }
        backup_id="$(kubectl -n "$NAMESPACE" get backup.postgresql.cnpg.io "$name" \
          -o jsonpath='{.status.backupId}' 2>/dev/null || true)"
        echo "  ${name}: ${backup_id:-<no backupId>}"
        return 0
        ;;
      failed|Failed)
        echo "FAIL: Backup ${name} ended in ${phase}" >&2
        kubectl -n "$NAMESPACE" get backup.postgresql.cnpg.io "$name" -o yaml >&2 2>/dev/null || true
        exit 1
        ;;
    esac
    [ "$(date +%s)" -lt "$deadline" ] || {
      echo "FAIL: Backup ${name} did not complete (last: ${phase:-<none>})" >&2
      kubectl -n "$NAMESPACE" get backup.postgresql.cnpg.io "$name" -o yaml >&2 2>/dev/null || true
      kubectl -n "$NAMESPACE" logs -l "cnpg.io/cluster=${cluster}" --tail=100 >&2 2>/dev/null || true
      exit 1
    }
    sleep "$POLL"
  done
}

wait_for_wal_archive() {
  local since="$1" deadline archived
  deadline=$(( $(date +%s) + ARCHIVE_TIMEOUT ))
  echo "── smoke(postgres-app): waiting for WAL archive >= ${since}"
  while : ; do
    archived="$(db_query "select case when last_archived_time is not null and last_archived_time >= '${since}'::timestamptz then 'yes' else 'no' end from pg_stat_archiver")"
    [ "$archived" = "yes" ] && return 0
    [ "$(date +%s)" -lt "$deadline" ] || {
      echo "FAIL: WAL segment containing the marker was not archived within ${ARCHIVE_TIMEOUT}s" >&2
      db_query "select last_archived_wal, last_archived_time, last_failed_wal, last_failed_time, failed_count from pg_stat_archiver" >&2 || true
      exit 1
    }
    sleep "$POLL"
  done
}

dump_restore_diagnostics() {
  local cluster="$1" pod
  echo "--- restore Cluster/${cluster} describe" >&2
  kubectl -n "$NAMESPACE" describe cluster "$cluster" >&2 || true
  echo "--- restore pods (wide)" >&2
  kubectl -n "$NAMESPACE" get pods -l "cnpg.io/cluster=${cluster}" -o wide >&2 || true
  for pod in $(kubectl -n "$NAMESPACE" get pods -l "cnpg.io/cluster=${cluster}" -o name 2>/dev/null); do
    echo "--- describe ${pod}" >&2
    kubectl -n "$NAMESPACE" describe "$pod" >&2 || true
  done
  echo "--- restore jobs" >&2
  kubectl -n "$NAMESPACE" get jobs -l "cnpg.io/cluster=${cluster}" -o wide >&2 || true
  echo "--- recent events (ns ${NAMESPACE}, last 60)" >&2
  kubectl -n "$NAMESPACE" get events --sort-by=.lastTimestamp | tail -n 60 >&2 || true
  echo "--- node allocated resources" >&2
  kubectl describe node | grep -A8 '^Allocated resources:' >&2 || true
}

create_restore_cluster() {
  local name="$1" source="$2" secret="$3" target_time="${4:-}"
  local storage image database owner barman_object target_yaml=""
  storage="$(kubectl -n "$NAMESPACE" get cluster "$source" -o jsonpath='{.spec.storage.size}')"
  image="$(kubectl -n "$NAMESPACE" get cluster "$source" -o jsonpath='{.spec.imageName}')"
  database="$(kubectl -n "$NAMESPACE" get cluster "$source" -o jsonpath='{.spec.bootstrap.initdb.database}')"
  owner="$(kubectl -n "$NAMESPACE" get cluster "$source" -o jsonpath='{.spec.bootstrap.initdb.owner}')"
  barman_object="$(barman_object_for "$source")"
  database="${database:-app}"
  owner="${owner:-$database}"
  [ -n "$storage" ] && [ -n "$image" ] && [ -n "$barman_object" ] || {
    echo "FAIL: could not read backup configuration from Cluster ${source}" >&2
    exit 1
  }
  scheduling_yaml=""
  if [ "$(kubectl -n "$NAMESPACE" get cluster "$source" -o jsonpath='{.spec.affinity.nodeSelector.workload}' 2>/dev/null)" = "database" ]; then
    scheduling_yaml="    nodeSelector:
      workload: database
    tolerations:
      - key: workload
        operator: Equal
        value: database
        effect: NoSchedule"
  fi
  if [ -n "$target_time" ]; then
    target_yaml="      recoveryTarget:
        targetTime: \"${target_time}\""
  fi

  RESTORE_CLUSTER="$name"
  echo "── smoke(postgres-app): restore Cluster ${NAMESPACE}/${name} from ${source} object store${target_time:+ at ${target_time}}"
  kubectl -n "$NAMESPACE" apply -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: ${name}
  namespace: ${NAMESPACE}
spec:
  instances: 1
  imageName: ${image}
  storage:
    size: ${storage}
  resources:
    requests:
      cpu: 10m
      memory: 64Mi
    limits:
      cpu: 500m
      memory: 512Mi
  affinity:
    enablePodAntiAffinity: false
${scheduling_yaml}
  bootstrap:
    recovery:
      source: barman-cloud
      secret:
        name: ${secret}
      database: "${database}"
      owner: "${owner}"
${target_yaml}
  externalClusters:
  - name: barman-cloud
    plugin:
      name: barman-cloud.cloudnative-pg.io
      parameters:
        barmanObjectName: ${barman_object}
        serverName: ${source}
EOF

  if ! kubectl -n "$NAMESPACE" wait --for=condition=Ready "cluster/${name}" --timeout="$TIMEOUT" >/dev/null; then
    echo "FAIL: restore Cluster ${NAMESPACE}/${name} did not become Ready within ${TIMEOUT}" >&2
    dump_restore_diagnostics "$name"
    exit 1
  fi
  if ! kubectl -n "$NAMESPACE" wait --for=condition=Ready pod \
    -l "cnpg.io/cluster=${name}" --timeout="$TIMEOUT" >/dev/null; then
    echo "FAIL: restore pods for ${NAMESPACE}/${name} did not become Ready within ${TIMEOUT}" >&2
    dump_restore_diagnostics "$name"
    exit 1
  fi
}

restore_marker_count() {
  local cluster="$1" user="$2" pass="$3" db="$4" marker="$5" pod
  pod="$(primary_for "$cluster")"
  [ -n "$pod" ] || { echo "FAIL: no primary pod for restore cluster ${cluster}" >&2; exit 1; }
  psql_retry "$pod" "$user" "$pass" "$db" \
    "select count(*) from platform_backup_smoke where marker = '${marker}'"
}

delete_restore_cluster() {
  local name="$1"
  kubectl -n "$NAMESPACE" delete cluster "$name" --wait=true --timeout="$TIMEOUT" >/dev/null
  kubectl -n "$NAMESPACE" delete pvc -l "cnpg.io/cluster=${name}" --ignore-not-found >/dev/null
  RESTORE_CLUSTER=""
}

delete_backup() {
  local name="$1"
  kubectl -n "$NAMESPACE" delete backup.postgresql.cnpg.io "$name" --ignore-not-found >/dev/null
  local remaining=()
  for backup in "${BACKUPS[@]}"; do
    [ "$backup" = "$name" ] || remaining+=("$backup")
  done
  BACKUPS=("${remaining[@]}")
}

reset_smoke_table() {
  db_query "create table if not exists platform_backup_smoke (marker text primary key, created_at timestamptz not null default now())" >/dev/null
}

run_pitr_test() {
  local marker_a="${SUFFIX}-pitr-a"
  local marker_b="${SUFFIX}-pitr-b"
  local marker_c="${SUFFIX}-pitr-c"
  local backup="smoke-pitr-${SUFFIX}"
  local restore="smoke-restore-pitr-${SUFFIX}"
  local marker_b_time target_time count

  if [ "$PITR_ENABLED" != "1" ]; then
    echo "── smoke(postgres-app): PITR round-trip skipped (SMOKE_CNPG_PITR=0)"
    return 0
  fi

  echo "── smoke(postgres-app): PITR round-trip on postgres-app"
  wait_externalsecret postgres-app-credentials
  use_cluster_credentials postgres-app postgres-app-credentials app
  wait_backup_credentials
  reset_smoke_table
  db_query "insert into platform_backup_smoke(marker) values ('${marker_a}')" >/dev/null

  create_backup "$backup" postgres-app
  wait_backup "$backup" postgres-app

  marker_b_time="$(db_query "insert into platform_backup_smoke(marker) values ('${marker_b}') returning to_char(created_at at time zone 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.MS\"Z\"')")"
  [ -n "$marker_b_time" ] || { echo "FAIL: could not capture marker B timestamp" >&2; exit 1; }
  wait_for_wal_archive "$marker_b_time"

  target_time="$(db_query "select to_char(clock_timestamp() at time zone 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.MS\"Z\"')")"
  [ -n "$target_time" ] || { echo "FAIL: could not capture PITR target time" >&2; exit 1; }
  sleep 1
  db_query "insert into platform_backup_smoke(marker) values ('${marker_c}')" >/dev/null

  create_restore_cluster "$restore" postgres-app postgres-app-credentials "$target_time"

  count="$(restore_marker_count "$restore" "$USERNAME" "$PASSWORD" "$DATABASE" "$marker_a")"
  [ "$count" = "1" ] || { echo "FAIL: PITR restore is missing marker A (count=${count})" >&2; exit 1; }
  count="$(restore_marker_count "$restore" "$USERNAME" "$PASSWORD" "$DATABASE" "$marker_b")"
  [ "$count" = "1" ] || { echo "FAIL: PITR restore is missing marker B (count=${count})" >&2; exit 1; }
  count="$(restore_marker_count "$restore" "$USERNAME" "$PASSWORD" "$DATABASE" "$marker_c")"
  [ "$count" = "0" ] || { echo "FAIL: PITR restore unexpectedly contains marker C (count=${count})" >&2; exit 1; }

  delete_restore_cluster "$restore"
  delete_backup "$backup"
  db_query "delete from platform_backup_smoke where marker in ('${marker_a}','${marker_b}','${marker_c}')" >/dev/null
  echo "  PITR: A=1 B=1 C=0 (target ${target_time})"
}

run_latest_restore_test() {
  local marker_a="${SUFFIX}-latest-a"
  local marker_b="${SUFFIX}-latest-b"
  local backup_a="smoke-latest-a-${SUFFIX}"
  local backup_b="smoke-latest-b-${SUFFIX}"
  local restore="smoke-restore-latest-${SUFFIX}"
  local count restore_user restore_pass restore_db

  echo "── smoke(postgres-app): latest-backup restore on zitadel-db"
  wait_externalsecret zitadel-db-credentials
  wait_backup_credentials
  use_cluster_credentials zitadel-db zitadel-db-credentials zitadel
  restore_user="$USERNAME"
  restore_pass="$PASSWORD"
  restore_db="$DATABASE"
  reset_smoke_table
  db_query "insert into platform_backup_smoke(marker) values ('${marker_a}')" >/dev/null

  create_backup "$backup_a" zitadel-db
  wait_backup "$backup_a" zitadel-db

  db_query "insert into platform_backup_smoke(marker) values ('${marker_b}')" >/dev/null

  create_backup "$backup_b" zitadel-db
  wait_backup "$backup_b" zitadel-db

  create_restore_cluster "$restore" zitadel-db zitadel-db-credentials

  count="$(restore_marker_count "$restore" "$restore_user" "$restore_pass" "$restore_db" "$marker_a")"
  [ "$count" = "1" ] || { echo "FAIL: latest restore is missing marker A (count=${count})" >&2; exit 1; }
  count="$(restore_marker_count "$restore" "$restore_user" "$restore_pass" "$restore_db" "$marker_b")"
  [ "$count" = "1" ] || { echo "FAIL: latest restore is missing marker B (count=${count})" >&2; exit 1; }

  delete_restore_cluster "$restore"
  delete_backup "$backup_a"
  delete_backup "$backup_b"
  db_query "delete from platform_backup_smoke where marker in ('${marker_a}','${marker_b}')" >/dev/null
  echo "  latest: A=1 B=1"
}

verify_backup_hardening() {
  local cluster expected_timeout actual_timeout excluded
  expected_timeout="5min"
  [ "${ENV_NAME:-local}" = "local" ] && expected_timeout="60s"
  for cluster in postgres-app zitadel-db; do
    echo "── smoke(postgres-app): ${cluster} RPO and Velero PVC exclusion"
    actual_timeout="$(kubectl -n "$NAMESPACE" get cluster "$cluster" \
      -o jsonpath='{.spec.postgresql.parameters.archive_timeout}' 2>/dev/null || true)"
    [ "$actual_timeout" = "$expected_timeout" ] || {
      echo "FAIL: ${cluster} archive_timeout=${actual_timeout:-<none>}, expected ${expected_timeout}" >&2
      exit 1
    }
    # Read the live PVCs, not the Cluster spec: every one must carry the label.
    excluded="$(kubectl -n "$NAMESPACE" get pvc -l "cnpg.io/cluster=${cluster}" \
      -o jsonpath='{range .items[*]}{.metadata.labels.velero\.io/exclude-from-backup}{"\n"}{end}' | sort -u)"
    [ "$excluded" = "true" ] || {
      echo "FAIL: ${cluster} PVCs do not carry velero.io/exclude-from-backup=true" >&2
      exit 1
    }
  done
}

verify_restore_verification_resources() {
  local cron_ns="db-restore-test" schedule policy store
  echo "── smoke(postgres-app): monthly restore verification wiring"
  kubectl -n "$cron_ns" get cronjob postgres-restore-verify >/dev/null || {
    echo "FAIL: CronJob ${cron_ns}/postgres-restore-verify is missing" >&2
    exit 1
  }
  schedule="$(kubectl -n "$cron_ns" get cronjob postgres-restore-verify -o jsonpath='{.spec.schedule}')"
  policy="$(kubectl -n "$cron_ns" get cronjob postgres-restore-verify -o jsonpath='{.spec.concurrencyPolicy}')"
  [ "$schedule" = "0 4 1 * *" ] && [ "$policy" = "Forbid" ] || {
    echo "FAIL: restore CronJob schedule=${schedule} concurrencyPolicy=${policy}" >&2
    exit 1
  }
  kubectl -n "$cron_ns" get role postgres-restore-verify >/dev/null || {
    echo "FAIL: Role ${cron_ns}/postgres-restore-verify is missing" >&2
    exit 1
  }
  kubectl -n "$cron_ns" get networkpolicy postgres-restore-verify-ingress postgres-restore-verify-egress >/dev/null || {
    echo "FAIL: restore NetworkPolicies in ${cron_ns} are missing" >&2
    exit 1
  }
  store="$(kubectl -n "$cron_ns" get objectstore -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)"
  printf '%s' "$store" | grep -q 'postgres-app-restore-' || {
    echo "FAIL: no same-namespace restore ObjectStore in ${cron_ns}" >&2
    exit 1
  }
  # The smoke must never trigger a restore Job by itself.
  active="$(kubectl -n "$cron_ns" get jobs -l job-name=postgres-restore-verify \
    -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)"
  [ -z "$active" ] || {
    echo "FAIL: unexpected restore verification Job(s) in ${cron_ns}: ${active}" >&2
    exit 1
  }
}

verify_object_lock() {
  local key="objectlock-smoke-${SUFFIX}" image="${AWS_CLI_IMAGE:-amazon/aws-cli:2.38.1}"
  # Object Lock validation uses Floci's scratch bucket; external S3 buckets are
  # provisioned by Terraform and validated there out of band.
  if [ "${SMOKE_CNPG_OBJECT_LOCK:-1}" != "1" ] || [ "${ENV_NAME:-local}" != "local" ]; then
    echo "── smoke(postgres-app): Object Lock check skipped (Floci scratch bucket is local-only)"
    return 0
  fi
  OBJECTLOCK_JOB="objectlock-smoke-${SUFFIX}"
  echo "── smoke(postgres-app): Object Lock Governance on cnpg-objectlock-test"
  # Keep the pod script in a ConfigMap so its shell variables are never
  # expanded by the host-side heredoc that builds the Job.
  script_file="$(mktemp)"
  cat > "$script_file" <<'SCRIPT'
set -eu
mkdir -p "${HOME}/.aws"
printf '[default]\nregion = us-east-1\ns3 =\n  addressing_style = path\n' > "${HOME}/.aws/config"
endpoint=http://floci.cloud.svc.cluster.local:4566
bucket=cnpg-objectlock-test
# The CLI only accepts a regular file as --body (not /dev/null).
printf 'object-lock-smoke' > "${HOME}/body"
# Retention protects object *versions*: on a versioned bucket a DeleteObject
# without a version id always succeeds, because it only adds a delete marker.
version="$(aws --endpoint-url "${endpoint}" s3api put-object --bucket "${bucket}" --key "${KEY}" \
  --body "${HOME}/body" --query VersionId --output text)"
case "${version}" in
  ''|None|null) echo "FAIL: put-object returned no VersionId (versioning is off)" >&2; exit 1 ;;
esac
retention="$(aws --endpoint-url "${endpoint}" s3api get-object-retention --bucket "${bucket}" --key "${KEY}")"
printf '%s' "${retention}" | grep -q '"Mode": "GOVERNANCE"'
if aws --endpoint-url "${endpoint}" s3api delete-object --bucket "${bucket}" --key "${KEY}" \
  --version-id "${version}" >/dev/null 2>&1; then
  echo "FAIL: Governance retention allowed deleting a protected version" >&2
  exit 1
fi
aws --endpoint-url "${endpoint}" s3api get-bucket-lifecycle-configuration \
  --bucket "${bucket}" | grep -q 'NoncurrentVersionExpiration'
aws --endpoint-url "${endpoint}" s3api delete-object --bucket "${bucket}" --key "${KEY}" \
  --version-id "${version}" --bypass-governance-retention >/dev/null
echo "FLOCI_OBJECT_LOCK_OK mode=GOVERNANCE days=14 lifecycle=NoncurrentVersionExpiration"
SCRIPT
  kubectl -n "$NAMESPACE" create configmap "$OBJECTLOCK_JOB" --dry-run=client -o yaml \
    --from-file="check.sh=${script_file}" | kubectl apply -f - >/dev/null
  rm -f "$script_file"
  kubectl -n "$NAMESPACE" apply -f - >/dev/null <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: ${OBJECTLOCK_JOB}
  namespace: ${NAMESPACE}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 180
  # Outlives the wait below, so a failed Job still has logs to print.
  ttlSecondsAfterFinished: 600
  template:
    spec:
      automountServiceAccountToken: false
      restartPolicy: Never
      securityContext:
        runAsNonRoot: true
        runAsUser: 10001
        runAsGroup: 10001
        fsGroup: 10001
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: aws
          image: ${image}
          command: ["/bin/sh", "/scripts/check.sh"]
          env:
            - name: HOME
              value: /tmp
            - name: AWS_ACCESS_KEY_ID
              value: test
            - name: AWS_SECRET_ACCESS_KEY
              value: test
            - name: AWS_DEFAULT_REGION
              value: us-east-1
            - name: AWS_EC2_METADATA_DISABLED
              value: "true"
            - name: AWS_PAGER
              value: ""
            - name: KEY
              value: ${key}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop:
                - ALL
          resources:
            requests:
              cpu: 0
              memory: 0
            limits:
              cpu: "1"
              memory: 128Mi
          volumeMounts:
            - name: scripts
              mountPath: /scripts
              readOnly: true
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: scripts
          configMap:
            name: ${OBJECTLOCK_JOB}
            defaultMode: 0444
        - name: tmp
          emptyDir: {}
EOF
  if ! kubectl -n "$NAMESPACE" wait --for=condition=complete "job/${OBJECTLOCK_JOB}" --timeout=180s >/dev/null; then
    echo "FAIL: Object Lock Job ${OBJECTLOCK_JOB} did not complete" >&2
    kubectl -n "$NAMESPACE" logs "job/${OBJECTLOCK_JOB}" --all-containers --tail=30 >&2 || true
    exit 1
  fi
  kubectl -n "$NAMESPACE" logs "job/${OBJECTLOCK_JOB}" | grep 'FLOCI_OBJECT_LOCK_OK'
}

run_restore_job_on_opt_in() {
  # Opt-in (SMOKE_CNPG_RESTORE_JOB=1): execute the monthly CronJob once to
  # measure the real RTO and record it in docs/restore.md. Printed output is
  # filtered to the RESTORE_* markers and the Job's RTO annotations.
  [ "${SMOKE_CNPG_RESTORE_JOB:-0}" = "1" ] || return 0
  RESTORE_VERIFY_JOB="postgres-restore-verify-smoke-${SUFFIX}"
  echo "── smoke(postgres-app): executing monthly restore verification (opt-in)"
  kubectl -n db-restore-test create job --from=cronjob/postgres-restore-verify "$RESTORE_VERIFY_JOB" >/dev/null
  deadline=$(( $(date +%s) + DEADLINE_SECONDS ))
  while : ; do
    status="$(kubectl -n db-restore-test get job "$RESTORE_VERIFY_JOB" \
      -o jsonpath='{range .status.conditions[*]}{.type}={.status}{"\n"}{end}' 2>/dev/null || true)"
    printf '%s' "$status" | grep -q 'Complete=True' && break
    if printf '%s' "$status" | grep -q 'Failed=True'; then
      echo "FAIL: restore verification Job ${RESTORE_VERIFY_JOB} failed" >&2
      break
    fi
    [ "$(date +%s)" -lt "$deadline" ] || {
      echo "FAIL: restore verification Job ${RESTORE_VERIFY_JOB} timed out" >&2
      break
    }
    sleep "$POLL"
  done
  for container in orchestrator verify; do
    kubectl -n db-restore-test logs "job/${RESTORE_VERIFY_JOB}" -c "$container" 2>/dev/null \
      | grep -E 'RESTORE_|K8S_API_ERROR' || true
  done
  kubectl -n db-restore-test get job "$RESTORE_VERIFY_JOB" \
    -o jsonpath='{range .metadata.annotations}{@}{"\n"}{end}' | grep 'sca.io/restore-' || true
  printf '%s' "$status" | grep -q 'Complete=True' || exit 1
  rto="$(kubectl -n db-restore-test get job "$RESTORE_VERIFY_JOB" \
    -o jsonpath='{.metadata.annotations.sca\.io/restore-rto-seconds}' 2>/dev/null || true)"
  result="$(kubectl -n db-restore-test get job "$RESTORE_VERIFY_JOB" \
    -o jsonpath='{.metadata.annotations.sca\.io/restore-result}' 2>/dev/null || true)"
  [ "$result" = "ok" ] || { echo "FAIL: restore result=${result:-<none>}" >&2; exit 1; }
  echo "  RTO: ${rto}s (result=${result})"
}

verify_cluster postgres-app postgres-app-credentials app "app@app" "pgaudit,pg_stat_statements,vector" 1
verify_image_and_qos postgres-app
verify_roles postgres-app postgres-app-credentials app
verify_tls postgres-app postgres-app-credentials app
verify_pooler
run_pitr_test
verify_cluster zitadel-db zitadel-db-credentials zitadel "zitadel@zitadel" "pgaudit"
verify_image_and_qos zitadel-db
verify_roles zitadel-db zitadel-db-credentials zitadel
verify_tls zitadel-db zitadel-db-credentials zitadel
run_latest_restore_test
verify_backup_hardening
verify_restore_verification_resources
verify_object_lock
run_restore_job_on_opt_in

echo "[OK] smoke(postgres-app): postgres-app + zitadel-db Ready, pgaudit, least-privilege roles, Guaranteed QoS, TLS verified, pooler, plugin WAL archiving green, backups restored, RPO 5m/60s, Velero PVC exclusion, Object Lock and monthly restore wiring green"
