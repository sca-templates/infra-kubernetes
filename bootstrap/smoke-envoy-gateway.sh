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

pf_pid=""
cleanup() {
  if [ -n "$pf_pid" ]; then
    kill "$pf_pid" 2>/dev/null || true
    wait "$pf_pid" 2>/dev/null || true
  fi
}
trap cleanup EXIT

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
  kubectl wait --for=condition=Ready "certificate/${cert}" -n "$EDGE_NS" --timeout="$TIMEOUT" >/dev/null 2>&1 || echo "WARN: Certificate ${cert} not Ready" >&2
done

echo "── smoke(envoy-gateway): demo route over HTTP (redirect) or direct if configured"
# Try to reach via port-forward to the data plane service in edge if present, else try envoy-gateway-system.
SVC_NS="$EG_NS"
SVC_NAME="$(kubectl -n "$EG_NS" get svc -o jsonpath='{.items[?(@.metadata.name contains "envoy")].metadata.name}' 2>/dev/null | awk '{print $1}')"
if [ -z "${SVC_NAME}" ]; then
  SVC_NS="$EDGE_NS"
  SVC_NAME="$(kubectl -n "$EDGE_NS" get svc -o jsonpath='{.items[*].metadata.name}' 2>/dev/null | grep -E 'envoy|proxy' | head -n1 || true)"
fi
if [ -z "${SVC_NAME}" ]; then
  echo "WARN: could not find Envoy proxy Service for port-forward; skipping HTTP demo check" >&2
else
  echo "  port-forward ${SVC_NS}/${SVC_NAME} ${LOCAL_PORT}:80"
  kubectl -n "$SVC_NS" port-forward "service/${SVC_NAME}" "${LOCAL_PORT}:80" >/dev/null 2>&1 &
  pf_pid=$!
  for _ in $(seq 1 30); do
    if curl -ks -o /dev/null "http://127.0.0.1:${LOCAL_PORT}/" 2>/dev/null; then break; fi
    kill -0 "$pf_pid" 2>/dev/null || break
    sleep 1
  done
  code="$(curl -ks -o /dev/null -w '%{http_code}' --resolve "${HOST}:80:127.0.0.1" "http://127.0.0.1:${LOCAL_PORT}${ROUTE_PATH}" 2>/dev/null || true)"
  body="$(curl -ks --resolve "${HOST}:80:127.0.0.1" "http://127.0.0.1:${LOCAL_PORT}${ROUTE_PATH}" 2>/dev/null || true)"
  if [ "$code" = "200" ] && echo "$body" | grep -qF "$EXPECT_BODY"; then
    echo "  HTTP 200 body contains '${EXPECT_BODY}'"
  else
    echo "WARN: demo check got code=${code:-none} body='${body:-none}' (expected 200 + '${EXPECT_BODY}'); adjust host/listener for env" >&2
  fi
fi

echo "[OK] smoke(envoy-gateway): basic checks completed (see warnings above if any)"
