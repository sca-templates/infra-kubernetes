#!/usr/bin/env bash
set -euo pipefail

NAMESPACE="${KPS_NS:-observability}"
APP="${KPS_APP:-kube-prometheus-stack-local}"
GATEWAY_NAMESPACE="${KPS_GATEWAY_NS:-kong}"
TIMEOUT="${SMOKE_TIMEOUT:-600s}"
POLL="${SMOKE_POLL:-5}"
PROM_PORT="${KPS_SMOKE_PROM_PORT:-19090}"
KONG_PORT="${KPS_SMOKE_KONG_PORT:-19444}"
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
kong_pid=""
grafana_ca=""
alertmanager_ca=""

cleanup() {
  if [ -n "$prom_pid" ]; then
    kill "$prom_pid" 2>/dev/null || true
    wait "$prom_pid" 2>/dev/null || true
  fi
  if [ -n "$kong_pid" ]; then
    kill "$kong_pid" 2>/dev/null || true
    wait "$kong_pid" 2>/dev/null || true
  fi
  [ -n "$grafana_ca" ] && rm -f "$grafana_ca" 2>/dev/null || true
  [ -n "$alertmanager_ca" ] && rm -f "$alertmanager_ca" 2>/dev/null || true
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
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
  echo "── smoke(kube-prometheus-stack): Ingress ${NAMESPACE}/${name} → ${host}"
  actual="$(kubectl -n "$NAMESPACE" get ingress "$name" -o jsonpath='{.spec.ingressClassName}' 2>/dev/null || true)"
  [ "$actual" = "kong" ] || fail "ingress/${name} class '${actual:-<missing>}', expected kong"
  actual="$(kubectl -n "$NAMESPACE" get ingress "$name" -o jsonpath='{.spec.tls[0].secretName}' 2>/dev/null || true)"
  [ "$actual" = "$secret" ] || fail "ingress/${name} TLS secret '${actual:-<missing>}', expected ${secret}"
  actual="$(kubectl -n "$NAMESPACE" get ingress "$name" -o jsonpath='{.spec.rules[0].host}' 2>/dev/null || true)"
  [ "$actual" = "$host" ] || fail "ingress/${name} host '${actual:-<missing>}', expected ${host}"
  actual="$(kubectl -n "$NAMESPACE" get ingress "$name" -o jsonpath='{.spec.rules[0].http.paths[0].backend.service.name}' 2>/dev/null || true)"
  [ "$actual" = "$service" ] || fail "ingress/${name} service '${actual:-<missing>}', expected ${service}"
  actual="$(kubectl -n "$NAMESPACE" get ingress "$name" -o jsonpath='{.spec.rules[0].http.paths[0].backend.service.port.number}' 2>/dev/null || true)"
  [ "$actual" = "$port" ] || fail "ingress/${name} port '${actual:-<missing>}', expected ${port}"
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
kubectl -n "$NAMESPACE" port-forward service/kube-prometheus-stack-prometheus "${PROM_PORT}:9090" >/dev/null 2>&1 &
prom_pid=$!
for _ in $(seq 1 60); do
  if curl -fsS -o /dev/null "http://127.0.0.1:${PROM_PORT}/-/ready" 2>/dev/null; then break; fi
  kill -0 "$prom_pid" 2>/dev/null || fail "port-forward to prometheus died"
  sleep 1
done

echo "── smoke(kube-prometheus-stack): native scrape jobs up"
for job in node-exporter kube-state-metrics; do
  result="$(curl -fsS --get --data-urlencode "query=up{job=\"${job}\"} == 1" \
    "http://127.0.0.1:${PROM_PORT}/api/v1/query" 2>/dev/null || true)"
  printf '%s' "$result" | grep -q '"result":\[{' || fail "no up target for job=${job}"
  echo "  job=${job} up"
done

echo "── smoke(kube-prometheus-stack): port-forward ${GATEWAY_NAMESPACE}/${PROXY_SVC} ${EDGE_PORT}:443"
kubectl -n "$GATEWAY_NAMESPACE" port-forward "service/${PROXY_SVC}" "${EDGE_PORT}:443" >/dev/null 2>&1 &
kong_pid=$!
for _ in $(seq 1 60); do
  if curl -ks -o /dev/null "https://127.0.0.1:${EDGE_PORT}/" 2>/dev/null; then break; fi
  kill -0 "$kong_pid" 2>/dev/null || fail "port-forward to proxy service died"
  sleep 1
done

grafana_ca="$(mktemp)"
grafana_verify=(-k)
if kubectl -n "$NAMESPACE" get secret grafana-tls -o jsonpath='{.data.ca\.crt}' 2>/dev/null \
    | base64 --decode > "$grafana_ca" 2>/dev/null && [ -s "$grafana_ca" ]; then
  grafana_verify=(--cacert "$grafana_ca")
fi
alertmanager_ca="$(mktemp)"
alertmanager_verify=(-k)
if kubectl -n "$NAMESPACE" get secret alertmanager-tls -o jsonpath='{.data.ca\.crt}' 2>/dev/null \
    | base64 --decode > "$alertmanager_ca" 2>/dev/null && [ -s "$alertmanager_ca" ]; then
  alertmanager_verify=(--cacert "$alertmanager_ca")
fi

basic="$(printf '%s' "$user_b64" | base64 --decode):$(printf '%s' "$pass_b64" | base64 --decode)"
grafana_curl=(-fsS "${grafana_verify[@]}" --resolve "${GRAFANA_HOST}:${EDGE_PORT}:127.0.0.1")
alertmanager_curl=(-fsS "${alertmanager_verify[@]}" --resolve "${ALERTMANAGER_HOST}:${EDGE_PORT}:127.0.0.1")

echo "── smoke(kube-prometheus-stack): Grafana API via https://${GRAFANA_HOST}"
health=""
for attempt in $(seq 1 60); do
  if health="$(curl "${grafana_curl[@]}" -u "$basic" \
      "https://${GRAFANA_HOST}:${EDGE_PORT}/api/health" 2>/dev/null)"; then break; fi
  [ "$attempt" -eq 60 ] && fail "Grafana /api/health did not become reachable within 120s"
  sleep 2
done
printf '%s' "$health" | grep -Eq '"database"[[:space:]]*:[[:space:]]*"ok"' || fail "Grafana /api/health did not report database=ok"
curl "${grafana_curl[@]}" -u "$basic" -o /dev/null \
  "https://${GRAFANA_HOST}:${EDGE_PORT}/api/search?limit=1" || fail "Grafana /api/search is not authenticated"

echo "── smoke(kube-prometheus-stack): Alertmanager config via https://${ALERTMANAGER_HOST}"
status=""
for attempt in $(seq 1 60); do
  if status="$(curl "${alertmanager_curl[@]}" \
      "https://${ALERTMANAGER_HOST}:${EDGE_PORT}/api/v2/status" 2>/dev/null)"; then break; fi
  [ "$attempt" -eq 60 ] && fail "Alertmanager /api/v2/status did not become reachable within 120s"
  sleep 2
done
printf '%s' "$status" | grep -q 'noop' || fail "Alertmanager config has no noop receiver"

printf '[OK] smoke(kube-prometheus-stack): stack Healthy, CRDs Ready, Prometheus scraping, Grafana + Alertmanager served over sca-ca TLS\n'
