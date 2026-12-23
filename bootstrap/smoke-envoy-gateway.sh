#!/usr/bin/env bash
# Copyright (c) 2026 sca-templates contributors
# SPDX-License-Identifier: MIT
# smoke-envoy-gateway.sh — verify Envoy Gateway control plane, GatewayClass,
# Gateway (sca-edge), Certificates in edge, and the demo route.
#
# Selective smoke for the envoy-gateway/edge components; driven by
# `make smoke COMPONENT=envoy-gateway` (see docs/ci-cd.md).
set -euo pipefail

EG_NS="${ENVOY_GATEWAY_NS:-envoy-gateway-system}"
EDGE_NS="${EDGE_NS:-edge}"
TIMEOUT="${SMOKE_TIMEOUT:-120s}"
ROLLOUT_TIMEOUT="${EG_ROLLOUT_TIMEOUT:-300}"
LOCAL_PORT="${EDGE_SMOKE_PORT:-18080}"
HOST="${EDGE_SMOKE_HOST:-envoy.local}"
ROUTE_PATH="${EDGE_SMOKE_PATH:-/demo}"
EXPECT_BODY="${EDGE_SMOKE_BODY:-envoy ok}"
PROXY_NAMESPACE="${EDGE_PROXY_NS:-envoy-gateway-system}"
PROXY_SVC="${EDGE_PROXY_SVC:-}"
PROXY_GATEWAY_NAME="${EDGE_PROXY_GATEWAY_NAME:-sca-edge}"

pf_pid=""
ca_file=""
pf_log="${SMOKE_DIAGNOSE_DIR:-.generated}/edge-portforward.log"
mkdir -p "$(dirname "$pf_log")"
: > "$pf_log"

cleanup() {
  if [ -n "$pf_pid" ]; then
    kill "$pf_pid" 2>/dev/null || true
    wait "$pf_pid" 2>/dev/null || true
  fi
  [ -n "$ca_file" ] && rm -f "$ca_file" 2>/dev/null || true
}
trap cleanup EXIT

ensure_port_forward() {
  if [ -n "${pf_pid:-}" ] && kill -0 "$pf_pid" 2>/dev/null; then return 0; fi
  if [ -n "${pf_pid:-}" ]; then
    echo "  WARN: port-forward to ${PROXY_NAMESPACE}/${PROXY_SVC} died; stderr tail:" >&2
    tail -n 10 "$pf_log" >&2 2>/dev/null || true
  fi
  kubectl -n "$PROXY_NAMESPACE" port-forward "service/${PROXY_SVC}" "${LOCAL_PORT}:443" >>"$pf_log" 2>&1 &
  pf_pid=$!
}

echo "── smoke(envoy-gateway): namespace ${EG_NS} present"
kubectl get namespace "$EG_NS" --no-headers >/dev/null

echo "── smoke(envoy-gateway): control plane Deployment available"
# TODO: adjust deployment name if different (common: envoy-gateway or eg-envoy-gateway).
kubectl -n "$EG_NS" rollout status deploy/envoy-gateway --timeout="${ROLLOUT_TIMEOUT}s" >/dev/null 2>&1 \
  || kubectl -n "$EG_NS" rollout status deploy/eg-envoy-gateway --timeout="${ROLLOUT_TIMEOUT}s" >/dev/null 2>&1 \
  || { echo "FAIL: could not find envoy-gateway deployment in ${EG_NS}" >&2; kubectl -n "$EG_NS" get deploy -o wide >&2; exit 1; }

echo "── smoke(envoy-gateway): GatewayClass envoy"
kubectl get gatewayclass envoy --no-headers >/dev/null
kubectl wait --for=condition=Accepted "gatewayclass/envoy" --timeout="$TIMEOUT" >/dev/null 2>&1 || echo "WARN: GatewayClass envoy not Accepted (continuing)" >&2

echo "── smoke(envoy-gateway): namespace ${EDGE_NS} present"
kubectl get namespace "$EDGE_NS" --no-headers >/dev/null

echo "── smoke(envoy-gateway): Gateway sca-edge"
kubectl -n "$EDGE_NS" get gateway sca-edge --no-headers >/dev/null
kubectl wait --for=condition=Programmed "gateway/sca-edge" -n "$EDGE_NS" --timeout="$TIMEOUT" >/dev/null 2>&1 || echo "WARN: Gateway sca-edge not Programmed (continuing)" >&2

echo "── smoke(envoy-gateway): Certificates Ready (best effort)"
for cert in $(kubectl -n "$EDGE_NS" get certificate -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
  kubectl wait --for=condition=Ready "certificate/${cert}" -n "$EDGE_NS" --timeout="$TIMEOUT" >/dev/null 2>&1 || { echo "FAIL: Certificate ${cert} not Ready" >&2; exit 1; }
done

if [ -z "$PROXY_SVC" ]; then
  PROXY_SVC="$(kubectl -n "$PROXY_NAMESPACE" get svc \
    -l "gateway.envoyproxy.io/owning-gateway-namespace=${EDGE_NS},gateway.envoyproxy.io/owning-gateway-name=${PROXY_GATEWAY_NAME}" \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
fi
[ -n "$PROXY_SVC" ] || {
  echo "FAIL: no Envoy proxy Service for ${EDGE_NS}/${PROXY_GATEWAY_NAME} in ${PROXY_NAMESPACE}" >&2
  kubectl -n "$PROXY_NAMESPACE" get svc >&2 || true
  exit 1
}

echo "── smoke(envoy-gateway): demo route over TLS through ${PROXY_NAMESPACE}/${PROXY_SVC}"

ca_file="$(mktemp)"
kubectl -n "$EDGE_NS" get secret envoy-edge-tls -o jsonpath='{.data.ca\.crt}' 2>/dev/null \
  | base64 --decode > "$ca_file" 2>/dev/null || true
[ -s "$ca_file" ] || { echo "FAIL: secret/${EDGE_NS}/envoy-edge-tls has no ca.crt" >&2; exit 1; }

echo "  port-forward ${PROXY_NAMESPACE}/${PROXY_SVC} ${LOCAL_PORT}:443"
for _ in $(seq 1 30); do
  ensure_port_forward
  if curl -ksS -o /dev/null "https://127.0.0.1:${LOCAL_PORT}/" 2>/dev/null; then break; fi
  sleep 1
done

dump_demo_diag() {
  echo "── diagnose: edge demo route failure" >&2
  kubectl -n "$EDGE_NS" get gateway,httproute,httproutefilter -o wide >&2 || true
  kubectl -n "$EDGE_NS" get gateway sca-edge -o yaml >&2 || true
  for route in envoy-demo http-to-https-redirect; do
    kubectl -n "$EDGE_NS" get httproute "$route" -o yaml >&2 || true
  done
  kubectl -n "$EDGE_NS" get httproutefilter envoy-demo-direct-response -o yaml >&2 || true
  kubectl -n "$PROXY_NAMESPACE" get svc,endpointslice,pods -o wide >&2 || true
  echo "── diagnose: port-forward stderr log" >&2
  tail -n 30 "$pf_log" >&2 || true
  curl -skS -o "${SMOKE_DIAGNOSE_DIR:-.generated}/edge-demo-body.txt" -w "http_code=%{http_code}\n" \
    --cacert "$ca_file" --resolve "${HOST}:${LOCAL_PORT}:127.0.0.1" \
    "https://${HOST}:${LOCAL_PORT}${ROUTE_PATH}" >&2 || true
  echo "  body:" >&2
  sed -n '1,20p' "${SMOKE_DIAGNOSE_DIR:-.generated}/edge-demo-body.txt" >&2 2>/dev/null || true
}

body=""
for attempt in $(seq 1 60); do
  ensure_port_forward
  if body="$(curl -fsS --cacert "$ca_file" --resolve "${HOST}:${LOCAL_PORT}:127.0.0.1" \
      "https://${HOST}:${LOCAL_PORT}${ROUTE_PATH}" 2>/dev/null)"; then break; fi
  [ "$attempt" -eq 60 ] && { dump_demo_diag; echo "FAIL: demo route did not serve ${HOST}${ROUTE_PATH} over TLS" >&2; exit 1; }
  sleep 2
done
echo "$body" | grep -qF "$EXPECT_BODY" || { dump_demo_diag; echo "FAIL: demo body does not contain '${EXPECT_BODY}'" >&2; exit 1; }
echo "  HTTPS 200 body contains '${EXPECT_BODY}'"

echo "[OK] smoke(envoy-gateway): GatewayClass, TLS certificates and demo route over TLS verified"
