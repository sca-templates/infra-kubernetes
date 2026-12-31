#!/usr/bin/env bash
set -euo pipefail

NAMESPACE="${KPS_NS:-observability}"
APP="${KPS_APP:-kube-prometheus-stack-local}"
PROXY_NAMESPACE="${KPS_PROXY_NS:-envoy-gateway-system}"
PROXY_SVC="${KPS_PROXY_SVC:-}"
PROXY_GATEWAY_NS="${KPS_PROXY_GATEWAY_NS:-edge}"
PROXY_GATEWAY_NAME="${KPS_PROXY_GATEWAY_NAME:-sca-edge}"
TIMEOUT="${SMOKE_TIMEOUT:-600s}"
POLL="${SMOKE_POLL:-5}"
PROM_PORT="${KPS_SMOKE_PROM_PORT:-19090}"
EDGE_PORT="${KPS_SMOKE_EDGE_PORT:-19444}"
TEMPO_PORT="${KPS_SMOKE_TEMPO_PORT:-19082}"
GRAFANA_HOST="${KPS_GRAFANA_HOST:-grafana.local}"
ALERTMANAGER_HOST="${KPS_ALERTMANAGER_HOST:-alertmanager.local}"
RADAR_RECEIVER_NAME="${KPS_RADAR_RECEIVER_NAME:-radar-receiver}"
RADAR_SINK_PORT="${KPS_RADAR_SINK_PORT:-8080}"
SMOKE_ID="kps-radar-$(date +%s)-$$"
TRACE_JOB="${SMOKE_ID}-trace"
LOG_JOB="${SMOKE_ID}-log"

. "$(dirname "$0")/versions.sh"

EXPECTED_CRDS=(
  prometheuses.monitoring.coreos.com
  alertmanagers.monitoring.coreos.com
  servicemonitors.monitoring.coreos.com
  podmonitors.monitoring.coreos.com
  prometheusrules.monitoring.coreos.com
)

prom_pid=""
edge_pid=""
tempo_pid=""
grafana_ca=""
alertmanager_ca=""
RADAR_SINK_CREATED=0
prom_pf_log="${SMOKE_DIAGNOSE_DIR:-.generated}/kps-prometheus-portforward.log"
edge_pf_log="${SMOKE_DIAGNOSE_DIR:-.generated}/kps-edge-portforward.log"
tempo_pf_log="${SMOKE_DIAGNOSE_DIR:-.generated}/kps-tempo-portforward.log"
mkdir -p "$(dirname "$prom_pf_log")"
: > "$prom_pf_log"
: > "$edge_pf_log"
: > "$tempo_pf_log"

cleanup() {
  if [ -n "$prom_pid" ]; then
    kill "$prom_pid" 2>/dev/null || true
    wait "$prom_pid" 2>/dev/null || true
  fi
  if [ -n "$edge_pid" ]; then
    kill "$edge_pid" 2>/dev/null || true
    wait "$edge_pid" 2>/dev/null || true
  fi
  if [ -n "$tempo_pid" ]; then
    kill "$tempo_pid" 2>/dev/null || true
    wait "$tempo_pid" 2>/dev/null || true
  fi
  if [ "$RADAR_SINK_CREATED" = "1" ]; then
    kubectl -n "$NAMESPACE" delete deployment,service,configmap "$RADAR_RECEIVER_NAME" --ignore-not-found >/dev/null 2>&1 || true
  fi
  kubectl -n "$NAMESPACE" delete job "$TRACE_JOB" "$LOG_JOB" --ignore-not-found >/dev/null 2>&1 || true
  [ -n "$grafana_ca" ] && rm -f "$grafana_ca" 2>/dev/null || true
  [ -n "$alertmanager_ca" ] && rm -f "$alertmanager_ca" 2>/dev/null || true
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

ensure_prom_port_forward() {
  if [ -n "${prom_pid:-}" ] && kill -0 "$prom_pid" 2>/dev/null; then return 0; fi
  if [ -n "${prom_pid:-}" ]; then
    echo "  WARN: port-forward to prometheus died; stderr tail:" >&2
    tail -n 10 "$prom_pf_log" >&2 2>/dev/null || true
  fi
  kubectl -n "$NAMESPACE" port-forward service/kube-prometheus-stack-prometheus "${PROM_PORT}:9090" >>"$prom_pf_log" 2>&1 &
  prom_pid=$!
}

ensure_edge_port_forward() {
  if [ -n "${edge_pid:-}" ] && kill -0 "$edge_pid" 2>/dev/null; then return 0; fi
  if [ -n "${edge_pid:-}" ]; then
    echo "  WARN: port-forward to ${PROXY_NAMESPACE}/${PROXY_SVC} died; stderr tail:" >&2
    tail -n 10 "$edge_pf_log" >&2 2>/dev/null || true
  fi
  kubectl -n "$PROXY_NAMESPACE" port-forward "service/${PROXY_SVC}" "${EDGE_PORT}:443" >>"$edge_pf_log" 2>&1 &
  edge_pid=$!
}

ensure_tempo_port_forward() {
  if [ -n "${tempo_pid:-}" ] && kill -0 "$tempo_pid" 2>/dev/null; then return 0; fi
  kubectl -n tempo port-forward service/tempo "${TEMPO_PORT}:3200" >>"$tempo_pf_log" 2>&1 &
  tempo_pid=$!
}

wait_app() {
  local status=""
  echo "── smoke(kube-prometheus-stack): Application ${APP} Synced/Healthy"
  for attempt in {1..120}; do
    status="$(kubectl -n argocd get application "$APP" \
      -o jsonpath='{.status.sync.status}{"/"}{.status.health.status}' 2>/dev/null || true)"
    [ "$status" = "Synced/Healthy" ] && return 0
    [ "$attempt" -eq 120 ] && fail "Application ${APP} never reached Synced/Healthy (last: ${status:-<none>})"
    sleep "$POLL"
  done
}

wait_externalsecret() {
  local name="$1" reason=""
  echo "── smoke(kube-prometheus-stack): ExternalSecret ${NAMESPACE}/${name} SecretSynced"
  for attempt in {1..120}; do
    reason="$(kubectl -n "$NAMESPACE" get externalsecret "$name" \
      -o jsonpath='{.status.conditions[?(@.type=="Ready")].reason}' 2>/dev/null || true)"
    [ "$reason" = "SecretSynced" ] && return 0
    [ "$attempt" -eq 120 ] && fail "ExternalSecret ${NAMESPACE}/${name} never reached SecretSynced (last: ${reason:-<none>})"
    sleep "$POLL"
  done
}

wait_operator_cr() {
  local kind="$1" name="$2" status=""
  echo "── smoke(kube-prometheus-stack): ${kind}/${name} Available"
  for attempt in {1..120}; do
    status="$(kubectl -n "$NAMESPACE" get "$kind" "$name" \
      -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null || true)"
    [ "$status" = "True" ] && return 0
    [ "$attempt" -eq 120 ] && fail "${kind}/${name} never became Available (last: ${status:-<none>})"
    sleep "$POLL"
  done
}

check_ingress() {
  local name="$1" host="$2" secret="$3" service="$4" port="$5" actual
  echo "── smoke(kube-prometheus-stack): Ingress ${NAMESPACE}/${name} → ${host} (skipped: edge via Gateway API/HTTPRoute)"
  # Edge is managed by Envoy Gateway (HTTPRoute); legacy ingress checks removed.
  return 0
}

wait_app

echo "── smoke(kube-prometheus-stack): namespace ${NAMESPACE} present"
kubectl get namespace "$NAMESPACE" --no-headers >/dev/null

echo "── smoke(kube-prometheus-stack): monitoring CRDs ${EXPECTED_CRDS[*]}"
for crd in "${EXPECTED_CRDS[@]}"; do
  kubectl get crd "$crd" --no-headers >/dev/null 2>&1 || fail "CRD ${crd} is missing"
  kubectl wait --for=condition=Established "crd/${crd}" --timeout="$TIMEOUT" >/dev/null
done

wait_externalsecret grafana-admin
wait_externalsecret alertmanager-sca

echo "── smoke(kube-prometheus-stack): projected Secrets hold the chart keys"
user_b64="$(kubectl -n "$NAMESPACE" get secret grafana-admin -o jsonpath='{.data.admin-user}' 2>/dev/null || true)"
pass_b64="$(kubectl -n "$NAMESPACE" get secret grafana-admin -o jsonpath='{.data.admin-password}' 2>/dev/null || true)"
[ -n "$user_b64" ] && [ -n "$pass_b64" ] || fail "secret/grafana-admin is missing admin-user or admin-password"
config_b64="$(kubectl -n "$NAMESPACE" get secret alertmanager-sca -o jsonpath='{.data.alertmanager\.yaml}' 2>/dev/null || true)"
[ -n "$config_b64" ] || fail "secret/alertmanager-sca is missing alertmanager.yaml"

echo "── smoke(kube-prometheus-stack): edge Certificates Ready (sca-ca TLS)"
for secret in grafana-tls alertmanager-tls; do
  kubectl -n "$NAMESPACE" wait --for=condition=Ready "certificate/${secret}" --timeout="$TIMEOUT" >/dev/null
  kubectl -n "$NAMESPACE" get secret "$secret" --no-headers >/dev/null
done

echo "── smoke(kube-prometheus-stack): workloads Ready"
kubectl -n "$NAMESPACE" rollout status deployment/kube-prometheus-stack-operator --timeout="$TIMEOUT" >/dev/null
kubectl -n "$NAMESPACE" rollout status deployment/kube-prometheus-stack-grafana --timeout="$TIMEOUT" >/dev/null
kubectl -n "$NAMESPACE" rollout status deployment/kube-prometheus-stack-kube-state-metrics --timeout="$TIMEOUT" >/dev/null
kubectl -n "$NAMESPACE" rollout status daemonset/kube-prometheus-stack-prometheus-node-exporter --timeout="$TIMEOUT" >/dev/null
wait_operator_cr prometheus kube-prometheus-stack-prometheus
wait_operator_cr alertmanager kube-prometheus-stack-alertmanager

check_ingress grafana "$GRAFANA_HOST" grafana-tls kube-prometheus-stack-grafana 80
check_ingress alertmanager "$ALERTMANAGER_HOST" alertmanager-tls kube-prometheus-stack-alertmanager 9093

echo "── smoke(kube-prometheus-stack): port-forward ${NAMESPACE}/prometheus ${PROM_PORT}:9090"
for _ in $(seq 1 60); do
  ensure_prom_port_forward
  if curl -fsS -o /dev/null "http://127.0.0.1:${PROM_PORT}/-/ready" 2>/dev/null; then break; fi
  sleep 1
done

echo "── smoke(kube-prometheus-stack): native scrape jobs up"
for job in node-exporter kube-state-metrics; do
  result="$(curl -fsS --get --data-urlencode "query=up{job=\"${job}\"} == 1" \
    "http://127.0.0.1:${PROM_PORT}/api/v1/query" 2>/dev/null || true)"
  printf '%s' "$result" | grep -q '"result":\[{' || fail "no up target for job=${job}"
  echo "  job=${job} up"
done

if [ -z "$PROXY_SVC" ]; then
  PROXY_SVC="$(kubectl -n "$PROXY_NAMESPACE" get svc \
    -l "gateway.envoyproxy.io/owning-gateway-namespace=${PROXY_GATEWAY_NS},gateway.envoyproxy.io/owning-gateway-name=${PROXY_GATEWAY_NAME}" \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
fi
if [ -z "$PROXY_SVC" ]; then
  kubectl -n "$PROXY_NAMESPACE" get svc >&2 || true
  fail "no Envoy proxy Service for ${PROXY_GATEWAY_NS}/${PROXY_GATEWAY_NAME} in ${PROXY_NAMESPACE}"
fi

echo "── smoke(kube-prometheus-stack): port-forward ${PROXY_NAMESPACE}/${PROXY_SVC} ${EDGE_PORT}:443"
ensure_edge_port_forward

dump_edge_diag() {
  local label="$1" host="$2" path="$3"
  shift 3
  echo "── diagnose: ${label} via sca-edge" >&2
  kubectl -n "$PROXY_GATEWAY_NS" get gateway "$PROXY_GATEWAY_NAME" -o yaml >&2 || true
  kubectl -n "$NAMESPACE" get httproute -o wide >&2 || true
  for route in grafana alertmanager; do
    kubectl -n "$NAMESPACE" get httproute "$route" -o yaml >&2 || true
  done
  for svc in kube-prometheus-stack-grafana kube-prometheus-stack-alertmanager; do
    kubectl -n "$NAMESPACE" get svc "$svc" -o wide >&2 || true
  done
  kubectl -n "$PROXY_NAMESPACE" get pods -o wide >&2 || true
  echo "── diagnose: port-forward stderr log" >&2
  tail -n 30 "$edge_pf_log" >&2 || true
  curl -ksS -o "${SMOKE_DIAGNOSE_DIR:-.generated}/kps-${label}-body.txt" -w "http_code=%{http_code}\n" \
    --resolve "${host}:${EDGE_PORT}:127.0.0.1" "$@" \
    "https://${host}:${EDGE_PORT}${path}" >&2 || true
  echo "  body:" >&2
  sed -n '1,20p' "${SMOKE_DIAGNOSE_DIR:-.generated}/kps-${label}-body.txt" >&2 2>/dev/null || true
}

grafana_ca="$(mktemp)"
grafana_verify=(-k)
if kubectl -n "$PROXY_GATEWAY_NS" get secret grafana-edge-tls -o jsonpath='{.data.ca\.crt}' 2>/dev/null \
    | base64 --decode > "$grafana_ca" 2>/dev/null && [ -s "$grafana_ca" ]; then
  grafana_verify=(--cacert "$grafana_ca")
fi
alertmanager_ca="$(mktemp)"
alertmanager_verify=(-k)
if kubectl -n "$PROXY_GATEWAY_NS" get secret alertmanager-edge-tls -o jsonpath='{.data.ca\.crt}' 2>/dev/null \
    | base64 --decode > "$alertmanager_ca" 2>/dev/null && [ -s "$alertmanager_ca" ]; then
  alertmanager_verify=(--cacert "$alertmanager_ca")
fi

basic="$(printf '%s' "$user_b64" | base64 --decode):$(printf '%s' "$pass_b64" | base64 --decode)"
grafana_curl=(-fsS "${grafana_verify[@]}" --resolve "${GRAFANA_HOST}:${EDGE_PORT}:127.0.0.1")
alertmanager_curl=(-fsS "${alertmanager_verify[@]}" --resolve "${ALERTMANAGER_HOST}:${EDGE_PORT}:127.0.0.1")

echo "── smoke(kube-prometheus-stack): Grafana API via https://${GRAFANA_HOST}"
health=""
for attempt in $(seq 1 60); do
  ensure_edge_port_forward
  if health="$(curl "${grafana_curl[@]}" -u "$basic" \
      "https://${GRAFANA_HOST}:${EDGE_PORT}/api/health" 2>/dev/null)"; then break; fi
  [ "$attempt" -eq 60 ] && { dump_edge_diag grafana "$GRAFANA_HOST" /api/health "${grafana_verify[@]}" -u "$basic"; fail "Grafana /api/health did not become reachable within 120s"; }
  sleep 2
done
printf '%s' "$health" | grep -Eq '"database"[[:space:]]*:[[:space:]]*"ok"' || fail "Grafana /api/health did not report database=ok"
curl "${grafana_curl[@]}" -u "$basic" -o /dev/null \
  "https://${GRAFANA_HOST}:${EDGE_PORT}/api/search?limit=1" || fail "Grafana /api/search is not authenticated"

echo "── smoke(kube-prometheus-stack): Alertmanager config via https://${ALERTMANAGER_HOST}"
status=""
for attempt in $(seq 1 60); do
  ensure_edge_port_forward
  if status="$(curl "${alertmanager_curl[@]}" \
      "https://${ALERTMANAGER_HOST}:${EDGE_PORT}/api/v2/status" 2>/dev/null)"; then break; fi
  [ "$attempt" -eq 60 ] && { dump_edge_diag alertmanager "$ALERTMANAGER_HOST" /api/v2/status "${alertmanager_verify[@]}"; fail "Alertmanager /api/v2/status did not become reachable within 120s"; }
  sleep 2
done
printf '%s' "$status" | grep -q 'noop' || fail "Alertmanager config has no noop receiver"
printf '%s' "$status" | grep -q 'radar-webhook' || fail "Alertmanager config has no radar-webhook receiver"
printf '%s' "$config_b64" | base64 --decode | grep -q 'radar-receiver.observability.svc.cluster.local' || fail "alertmanager-sca alertmanager.yaml has no radar webhook URL"

echo "── smoke(kube-prometheus-stack): radar rules evaluated"
kubectl -n "$NAMESPACE" get prometheusrule sca-radar --no-headers >/dev/null || fail "PrometheusRule/sca-radar is missing"
rules="$(curl -fsS "http://127.0.0.1:${PROM_PORT}/api/v1/rules" 2>/dev/null || true)"
printf '%s' "$rules" | grep -q '"name":"ProdSyncPending"' || fail "rule ProdSyncPending is not loaded"
printf '%s' "$rules" | grep -q '"name":"RadarCanary"' || fail "rule RadarCanary is not loaded"
for attempt in $(seq 1 60); do
  alerts="$(curl -fsS --get --data-urlencode 'query=ALERTS{alertname="RadarCanary"}' \
    "http://127.0.0.1:${PROM_PORT}/api/v1/query" 2>/dev/null || true)"
  if printf '%s' "$alerts" | grep -q '"result":\[{'; then break; fi
  [ "$attempt" -eq 60 ] && fail "RadarCanary did not fire in Prometheus"
  sleep 2
done

echo "── smoke(kube-prometheus-stack): component monitors scraped"
for job in observability/argocd-metrics observability/envoy-gateway-metrics \
  cloudnative-pg/cnpg-cloudnative-pg observability/cnpg-instances observability/cnpg-pooler \
  observability/redis-operator-metrics observability/redis-exporter-metrics; do
  found=0
  for attempt in $(seq 1 60); do
    result="$(curl -fsS --get --data-urlencode "query=up{job=\"${job}\"} == 1" \
      "http://127.0.0.1:${PROM_PORT}/api/v1/query" 2>/dev/null || true)"
    if printf '%s' "$result" | grep -q '"result":\[{'; then found=1; break; fi
    sleep 2
  done
  [ "$found" = "1" ] || fail "no up target for radar job=${job}"
  echo "  job=${job} up"
done

# An alert on a metric that does not exist never fires and never complains, so
# check that every metric the PostgreSQL rules use is really being scraped.
# kubelet_volume_stats_* is absent on local (local-path is not a CSI volume).
echo "── smoke(kube-prometheus-stack): PostgreSQL alerts loaded and their metrics present"
rules="$(curl -fsS "http://127.0.0.1:${PROM_PORT}/api/v1/rules" 2>/dev/null || true)"
grep -q '"name":"PostgresWalArchiveStale"' <<<"$rules" || fail "PrometheusRule/sca-postgres is not loaded"
for metric in $(kubectl -n "$NAMESPACE" get prometheusrule sca-postgres -o jsonpath='{.spec.groups[*].rules[*].expr}' \
  | grep -oE '(cnpg|barman_cloud|kube)_[a-z_]+' | sort -u); do
  found=0
  for attempt in $(seq 1 45); do
    result="$(curl -fsS --get --data-urlencode "query=count(${metric}{namespace=\"data\"})" \
      "http://127.0.0.1:${PROM_PORT}/api/v1/query" 2>/dev/null || true)"
    if grep -q '"result":\[{' <<<"$result"; then found=1; break; fi
    sleep 2
  done
  [ "$found" = "1" ] || fail "alert metric ${metric} is not scraped from namespace data"
done

echo "── smoke(kube-prometheus-stack): ephemeral radar webhook sink"
kubectl -n "$NAMESPACE" apply -f - <<EOF >/dev/null
apiVersion: v1
kind: ConfigMap
metadata:
  name: ${RADAR_RECEIVER_NAME}
  namespace: ${NAMESPACE}
data:
  default.conf: |
    log_format radar '\$remote_addr - \$status "\$request" \$request_body';
    server {
      listen 8080;
      client_body_in_single_buffer on;
      client_body_buffer_size 1m;
      access_log /dev/stdout radar;
      location / {
        proxy_pass http://127.0.0.1:18080;
        proxy_buffering off;
      }
    }
    server {
      listen 127.0.0.1:18080;
      access_log off;
      location / {
        return 200 "ok\n";
      }
    }
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${RADAR_RECEIVER_NAME}
  namespace: ${NAMESPACE}
  labels:
    app.kubernetes.io/name: ${RADAR_RECEIVER_NAME}
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: ${RADAR_RECEIVER_NAME}
  template:
    metadata:
      labels:
        app.kubernetes.io/name: ${RADAR_RECEIVER_NAME}
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 101
        runAsGroup: 101
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: nginx
          image: ${RADAR_RECEIVER_IMAGE}
          imagePullPolicy: IfNotPresent
          ports:
            - name: http
              containerPort: 8080
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop:
                - ALL
          resources:
            requests:
              cpu: 10m
              memory: 32Mi
            limits:
              cpu: 100m
              memory: 128Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
            - name: nginx-conf
              mountPath: /etc/nginx/conf.d/default.conf
              subPath: default.conf
              readOnly: true
      volumes:
        - name: tmp
          emptyDir: {}
        - name: nginx-conf
          configMap:
            name: ${RADAR_RECEIVER_NAME}
---
apiVersion: v1
kind: Service
metadata:
  name: ${RADAR_RECEIVER_NAME}
  namespace: ${NAMESPACE}
  labels:
    app.kubernetes.io/name: ${RADAR_RECEIVER_NAME}
spec:
  type: ClusterIP
  selector:
    app.kubernetes.io/name: ${RADAR_RECEIVER_NAME}
  ports:
    - name: http
      port: ${RADAR_SINK_PORT}
      targetPort: http
      protocol: TCP
EOF
RADAR_SINK_CREATED=1
kubectl -n "$NAMESPACE" rollout status "deployment/${RADAR_RECEIVER_NAME}" --timeout="$TIMEOUT" >/dev/null
notified=0
for attempt in $(seq 1 60); do
  if kubectl -n "$NAMESPACE" logs "deployment/${RADAR_RECEIVER_NAME}" --tail=200 2>/dev/null \
      | grep -q 'RadarCanary'; then
    notified=1
    break
  fi
  sleep 2
done
[ "$notified" = "1" ] || fail "Alertmanager did not deliver RadarCanary to the radar webhook sink"

# End to end: pgaudit -> Alloy -> Loki ruler -> Alertmanager -> webhook.
echo "── smoke(kube-prometheus-stack): role created outside Vault alerts"
audit_role="smoke_audit_$(date +%s)"
audit_pod="$(kubectl -n data get pod -l cnpg.io/cluster=postgres-app,cnpg.io/instanceRole=primary -o jsonpath='{.items[0].metadata.name}')"
kubectl -n data exec "$audit_pod" -c postgres -- psql -v ON_ERROR_STOP=1 -q \
  -c "CREATE ROLE ${audit_role} NOLOGIN" -c "DROP ROLE ${audit_role}" >/dev/null || fail "could not create the audit role"
notified=0
for attempt in $(seq 1 120); do
  received="$(kubectl -n "$NAMESPACE" logs "deployment/${RADAR_RECEIVER_NAME}" --tail=200 2>/dev/null || true)"
  if grep -q 'PostgresRoleCreatedOutsideVault' <<<"$received"; then notified=1; break; fi
  sleep 2
done
[ "$notified" = "1" ] || fail "creating a role by hand did not deliver PostgresRoleCreatedOutsideVault to the webhook"

echo "── smoke(kube-prometheus-stack): PostgreSQL dashboards provisioned"
for uid in cloudnative-pg sca-postgres-ops; do
  curl "${grafana_curl[@]}" -u "$basic" -o /dev/null "https://${GRAFANA_HOST}:${EDGE_PORT}/api/dashboards/uid/${uid}" \
    || fail "Grafana dashboard ${uid} is not provisioned"
done

echo "── smoke(kube-prometheus-stack): Grafana correlation config"
datasources="$(curl "${grafana_curl[@]}" -u "$basic" \
  "https://${GRAFANA_HOST}:${EDGE_PORT}/api/datasources" 2>/dev/null || true)"
for needle in '"uid":"loki"' '"uid":"tempo"' 'derivedFields' 'tracesToLogsV2' 'exemplarTraceIdDestinations'; do
  printf '%s' "$datasources" | grep -q "$needle" || fail "Grafana datasources missing ${needle}"
done

echo "── smoke(kube-prometheus-stack): send OTLP trace (job ${TRACE_JOB})"
kubectl -n "$NAMESPACE" apply -f - <<EOF >/dev/null
apiVersion: batch/v1
kind: Job
metadata:
  name: ${TRACE_JOB}
  namespace: ${NAMESPACE}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 120
  ttlSecondsAfterFinished: 600
  template:
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: telemetrygen
          image: ${TEMPO_TELEMETRYGEN_IMAGE}
          args:
            - traces
            - --otlp-endpoint=tempo.tempo.svc.cluster.local:4317
            - --otlp-insecure
            - --traces=1
            - --service=${SMOKE_ID}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop:
                - ALL
          resources:
            requests:
              cpu: 10m
              memory: 32Mi
            limits:
              cpu: 200m
              memory: 128Mi
EOF
kubectl -n "$NAMESPACE" wait --for=condition=complete "job/${TRACE_JOB}" --timeout=120s >/dev/null || {
  echo "FAIL: telemetrygen Job ${TRACE_JOB} did not complete" >&2
  kubectl -n "$NAMESPACE" logs "job/${TRACE_JOB}" --tail=120 >&2 2>/dev/null || true
  exit 1
}

echo "── smoke(kube-prometheus-stack): port-forward tempo/tempo ${TEMPO_PORT}:3200"
for _ in $(seq 1 60); do
  ensure_tempo_port_forward
  if curl -fsS -o /dev/null "http://127.0.0.1:${TEMPO_PORT}/ready" 2>/dev/null; then break; fi
  sleep 1
done

trace_id=""
for attempt in $(seq 1 60); do
  search="$(curl -fsS -G --data-urlencode "q={resource.service.name=\"${SMOKE_ID}\"}" \
    "http://127.0.0.1:${TEMPO_PORT}/api/search" 2>/dev/null || true)"
  trace_id="$(printf '%s' "$search" | grep -oE '"traceID":"[a-f0-9]{32}"' | head -1 | cut -d'"' -f4 || true)"
  [ -n "$trace_id" ] && break
  sleep 2
done
[ -n "$trace_id" ] || fail "trace for service=${SMOKE_ID} not found in Tempo"

echo "── smoke(kube-prometheus-stack): emit correlated log (job ${LOG_JOB})"
kubectl -n "$NAMESPACE" apply -f - <<EOF >/dev/null
apiVersion: batch/v1
kind: Job
metadata:
  name: ${LOG_JOB}
  namespace: ${NAMESPACE}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 120
  ttlSecondsAfterFinished: 600
  template:
    metadata:
      labels:
        app.kubernetes.io/name: ${SMOKE_ID}
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: logger
          image: ${ALLOY_SMOKE_LOGGER_IMAGE}
          command: ["/bin/sh", "-ec"]
          args:
            - 'echo "smoke traceID=${trace_id} service.name=${SMOKE_ID}"'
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
              cpu: 100m
              memory: 64Mi
EOF
kubectl -n "$NAMESPACE" wait --for=condition=complete "job/${LOG_JOB}" --timeout=120s >/dev/null || {
  echo "FAIL: log Job ${LOG_JOB} did not complete" >&2
  kubectl -n "$NAMESPACE" logs "job/${LOG_JOB}" --tail=120 >&2 2>/dev/null || true
  exit 1
}

echo "── smoke(kube-prometheus-stack): traceID=${trace_id} in Loki and Tempo via Grafana proxy"
found_log=0
for attempt in $(seq 1 60); do
  now_ns="$(date +%s)000000000"
  start_ns="$(( $(date +%s) - 600 ))000000000"
  log_result="$(curl "${grafana_curl[@]}" -u "$basic" -G \
    --data-urlencode "query={app=\"${SMOKE_ID}\"}" \
    --data-urlencode "start=${start_ns}" \
    --data-urlencode "end=${now_ns}" \
    --data-urlencode "limit=100" \
    "https://${GRAFANA_HOST}:${EDGE_PORT}/api/datasources/proxy/uid/loki/loki/api/v1/query_range" 2>/dev/null || true)"
  if printf '%s' "$log_result" | grep -q "traceID=${trace_id}"; then
    found_log=1
    break
  fi
  sleep 2
done
[ "$found_log" = "1" ] || fail "log with traceID=${trace_id} not found in Loki via Grafana proxy"

trace_hex_escaped=""
for ((i = 0; i < ${#trace_id}; i += 2)); do
  printf -v trace_hex_escaped '%s\\x%s' "$trace_hex_escaped" "${trace_id:i:2}"
done
trace_b64="$(printf '%b' "$trace_hex_escaped" | base64 | tr -d '\n')"
trace_found=0
for attempt in $(seq 1 60); do
  trace_result="$(curl "${grafana_curl[@]}" -u "$basic" \
    "https://${GRAFANA_HOST}:${EDGE_PORT}/api/datasources/proxy/uid/tempo/api/traces/${trace_id}" 2>/dev/null || true)"
  if printf '%s' "$trace_result" | grep -Fq "${trace_b64}"; then
    trace_found=1
    break
  fi
  sleep 2
done
[ "$trace_found" = "1" ] || fail "trace ${trace_id} not returned by Tempo via Grafana proxy"

printf '[OK] smoke(kube-prometheus-stack): stack Healthy, CRDs Ready, Prometheus scraping, radar rules/routing/sink, component monitors, PostgreSQL alerts and audit trail, Grafana correlation and sca-ca TLS verified\n'
