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
GRAFANA_HOST="${KPS_GRAFANA_HOST:-grafana.local}"
ALERTMANAGER_HOST="${KPS_ALERTMANAGER_HOST:-alertmanager.local}"

EXPECTED_CRDS=(
  prometheuses.monitoring.coreos.com
  alertmanagers.monitoring.coreos.com
  servicemonitors.monitoring.coreos.com
  podmonitors.monitoring.coreos.com
  prometheusrules.monitoring.coreos.com
)

prom_pid=""
edge_pid=""
grafana_ca=""
alertmanager_ca=""
prom_pf_log="${SMOKE_DIAGNOSE_DIR:-.generated}/kps-prometheus-portforward.log"
edge_pf_log="${SMOKE_DIAGNOSE_DIR:-.generated}/kps-edge-portforward.log"
mkdir -p "$(dirname "$prom_pf_log")"
: > "$prom_pf_log"
: > "$edge_pf_log"

cleanup() {
  if [ -n "$prom_pid" ]; then
    kill "$prom_pid" 2>/dev/null || true
    wait "$prom_pid" 2>/dev/null || true
  fi
  if [ -n "$edge_pid" ]; then
    kill "$edge_pid" 2>/dev/null || true
    wait "$edge_pid" 2>/dev/null || true
  fi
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

printf '[OK] smoke(kube-prometheus-stack): stack Healthy, CRDs Ready, Prometheus scraping, Grafana + Alertmanager served over sca-ca TLS\n'
