#!/usr/bin/env bash
# Copyright (c) 2026 sca-templates contributors
# SPDX-License-Identifier: MIT
# test-alert-rules.sh — unit-test the PostgreSQL alerts without a cluster: every
# Prometheus alert with promtool, the Alertmanager routing and inhibition config
# with amtool, and the Loki audit rules by feeding CNPG-shaped pgaudit lines to a
# real Loki ruler. Needs docker, jq, curl and node (js-yaml, as the image preload
# does).
set -euo pipefail

cd "$(dirname "$0")/.."
KPS=infrastructure/kube-prometheus-stack
PROMETHEUS_IMAGE="prom/prometheus:v3.16.0"
ALERTMANAGER_IMAGE="prom/alertmanager:v0.35.1"
LOKI_IMAGE="grafana/loki:3.7.11"
LOKI_NAME="sca-loki-rules-test-$$"
WORK="$(mktemp -d)"
cleanup() {
  docker rm -f "$LOKI_NAME" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

to_json() { npx --yes js-yaml@4.1.0 "$1"; }

# promtool wants a bare rule file (JSON is valid YAML), not the PrometheusRule.
# Annotations are checked for presence here and dropped, so the tests can focus
# on when each alert fires and with which labels.
to_json "${KPS}/manifests/postgres-rules.yaml" > "${WORK}/rule.json"
jq -e '[.spec.groups[].rules[] | select((.annotations.summary and .annotations.description
  and (.annotations.runbook_url | test("/docs/runbooks/postgres.md#")) and .for) | not)] == []' \
  "${WORK}/rule.json" >/dev/null || { echo "FAIL: an alert lacks for, summary, description or runbook_url" >&2; exit 1; }
jq '{groups: .spec.groups}' "${WORK}/rule.json" > "${WORK}/full.yaml"
jq '{groups: (.spec.groups | map(.rules |= map(del(.annotations))))}' "${WORK}/rule.json" > "${WORK}/postgres-rules.yaml"
cp "${KPS}/tests/postgres-rules.test.yaml" "${KPS}/alertmanager.config.example.yaml" "$WORK/"
chmod -R a+rX "$WORK"

# Every runbook link must land on a real heading.
headings="$(grep -E '^#+ ' docs/runbooks/postgres.md | sed -E 's/^#+ //' | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9 \n-' | tr ' ' '-')"
jq -r '.spec.groups[].rules[].annotations.runbook_url | sub(".*#"; "")' "${WORK}/rule.json" | sort -u | while read -r anchor; do
  grep -qx "$anchor" <<<"$headings" || { echo "FAIL: docs/runbooks/postgres.md has no heading for #${anchor}" >&2; exit 1; }
done

echo "── alert rules: promtool"
docker run --rm -v "${WORK}:/w:ro" -w /w --entrypoint promtool "$PROMETHEUS_IMAGE" check rules full.yaml
docker run --rm -v "${WORK}:/w:ro" -w /w --entrypoint promtool "$PROMETHEUS_IMAGE" test rules postgres-rules.test.yaml

echo "── alert routing: amtool"
amtool() { docker run --rm -v "${WORK}:/w:ro" -w /w --entrypoint amtool "$ALERTMANAGER_IMAGE" "$@"; }
amtool check-config alertmanager.config.example.yaml >/dev/null
route() { # <expected receiver> <label...>
  local want="$1" got; shift
  got="$(amtool config routes test --config.file=alertmanager.config.example.yaml "$@")"
  [ "$got" = "$want" ] || { echo "FAIL: {$*} routes to '${got}', expected '${want}'" >&2; exit 1; }
  echo "  {$*} -> ${got}"
}
route radar-webhook component=postgres severity=critical
route radar-webhook radar=true severity=info
route noop severity=warning

echo "── audit rules: Loki ruler with pgaudit samples"
mkdir -p "${WORK}/rules/fake"
to_json infrastructure/loki/manifests/loki-rules.yaml | jq -r '.data["postgres-audit.yaml"]' \
  | sed 's/interval: 1m/interval: 2s/' > "${WORK}/rules/fake/postgres-audit.yaml"
cat > "${WORK}/loki.yaml" <<'YAML'
auth_enabled: false
server: {http_listen_port: 3100, log_level: error}
common:
  path_prefix: /tmp/loki
  replication_factor: 1
  ring: {instance_addr: 127.0.0.1, kvstore: {store: inmemory}}
  storage: {filesystem: {chunks_directory: /tmp/loki/chunks, rules_directory: /tmp/loki/none}}
schema_config:
  configs: [{from: 2024-04-01, store: tsdb, object_store: filesystem, schema: v13, index: {prefix: index_, period: 24h}}]
ruler:
  rule_path: /tmp/loki/rules-tmp
  storage: {type: local, local: {directory: /w/rules}}
YAML
chmod -R a+rX "$WORK"
docker run -d --name "$LOKI_NAME" -p 127.0.0.1::3100 -v "${WORK}:/w:ro" "$LOKI_IMAGE" -config.file=/w/loki.yaml >/dev/null
loki="http://$(docker port "$LOKI_NAME" 3100/tcp | head -1)"
for _ in $(seq 40); do curl -fsS "${loki}/ready" >/dev/null 2>&1 && break; sleep 1; done

audit() { # <pod> <user> <application> <class> <command>
  local line
  line="$(jq -cn --arg p "$1" --arg u "$2" --arg a "$3" --arg c "$4" --arg k "$5" \
    '{level:"info",ts:"2026-01-01T00:00:00Z",logger:"pgaudit",msg:"record",
      record:{user_name:$u,application_name:$a,audit:{audit_type:"SESSION",class:$c,command:$k}},logging_pod:$p}')"
  jq -cn --arg p "$1" --arg l "$line" --arg t "$(date +%s%N)" \
    '{streams:[{stream:{namespace:"data",container:"postgres",pod:$p},values:[[$t,$l]]}]}' \
    | curl -fsS -H 'Content-Type: application/json' --data @- "${loki}/loki/api/v1/push"
}
# Expected activity: the operator, a migration, the database owner and Vault.
audit postgres-app-1 postgres cnpg-instance-manager ROLE "CREATE ROLE"
audit postgres-app-1 app_migrator prisma DDL "CREATE TABLE"
audit zitadel-db-1 zitadel zitadel DDL "ALTER TABLE"
audit postgres-app-1 vault_admin vault ROLE "CREATE ROLE"
# Activity that must alert.
audit postgres-app-1 postgres psql ROLE "CREATE ROLE"
audit zitadel-db-1 app_rw api DDL "DROP TABLE"
audit postgres-app-1 app_rw api ROLE GRANT

want='PostgresRoleCreatedOutsideVault critical postgres-app postgres
PostgresUnexpectedDdlOrGrant warning postgres-app app_rw
PostgresUnexpectedDdlOrGrant warning zitadel-db app_rw'
got=""
for _ in $(seq 30); do
  got="$(curl -fsS "${loki}/prometheus/api/v1/alerts" \
    | jq -r '.data.alerts[]? | [.labels.alertname, .labels.severity, .labels.cluster, .labels.db_user] | join(" ")' | sort)"
  [ "$got" = "$want" ] && break
  sleep 1
done
[ "$got" = "$want" ] || { printf 'FAIL: Loki alerts:\n%s\nexpected:\n%s\n' "$got" "$want" >&2; docker logs "$LOKI_NAME" 2>&1 | tail -5 >&2; exit 1; }
printf '%s\n' "$got" | sed 's/^/  firing: /'
echo "[OK] alert rules, routing and audit rules"
