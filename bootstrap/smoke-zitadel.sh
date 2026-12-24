#!/usr/bin/env bash
# Copyright (c) 2026 sca-templates contributors
# SPDX-License-Identifier: MIT
# smoke-zitadel.sh — verify the E2 edge for Zitadel: Vault/ESO projections
# synced, bootstrap Jobs completed, both Deployments rolled out, the sca-ca
# Certificate ready, edge HTTPRoutes/Gateway bindings validated, and the OIDC
# discovery document served through the Envoy Gateway edge advertising the canonical issuer.
#
# Selective smoke for the zitadel component; driven by
# `make smoke COMPONENT=zitadel` (see docs/ci-cd.md). Service-side OIDC client
# flows remain in the E3 cutover.
set -euo pipefail

NAMESPACE="${ZITADEL_NS:-zitadel}"
PROXY_NAMESPACE="${ZITADEL_PROXY_NS:-envoy-gateway-system}"
PROXY_SVC="${ZITADEL_PROXY_SVC:-}"
PROXY_GATEWAY_NS="${ZITADEL_PROXY_GATEWAY_NS:-edge}"
PROXY_GATEWAY_NAME="${ZITADEL_PROXY_GATEWAY_NAME:-sca-edge}"
HOST="${ZITADEL_SMOKE_HOST:-zitadel.local}"
EXPECTED_ISSUER="${ZITADEL_EXPECTED_ISSUER:-https://${HOST}}"
LOCAL_PORT="${ZITADEL_SMOKE_PORT:-19443}"
TIMEOUT="${SMOKE_TIMEOUT:-600s}"
TLS_SECRET="${ZITADEL_TLS_SECRET:-zitadel-edge-tls}"

pf_pid=""
ca_file=""
pf_log="${SMOKE_DIAGNOSE_DIR:-.generated}/zitadel-portforward.log"
mkdir -p "$(dirname "$pf_log")"
: > "$pf_log"

cleanup() {
  if [ -n "$pf_pid" ]; then
    kill "$pf_pid" 2>/dev/null || true
    wait "$pf_pid" 2>/dev/null || true
  fi
  if [ -n "$ca_file" ]; then
    rm -f "$ca_file"
  fi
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

wait_externalsecret() {
  local name="$1" reason=""
  echo "── smoke(zitadel): ExternalSecret ${NAMESPACE}/${name} SecretSynced"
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

wait_job() {
  local name="$1"
  echo "── smoke(zitadel): Job ${NAMESPACE}/${name} Complete"
  kubectl -n "$NAMESPACE" wait --for=condition=complete "job/${name}" --timeout="$TIMEOUT" >/dev/null
}

echo "── smoke(zitadel): namespace ${NAMESPACE} present"
kubectl get namespace "$NAMESPACE" --no-headers >/dev/null

wait_externalsecret zitadel-masterkey
wait_externalsecret zitadel-db-credentials
wait_externalsecret zitadel-login-session

echo "── smoke(zitadel): projected Secret keys wired"
masterkey="$(kubectl -n "$NAMESPACE" get secret zitadel-masterkey -o jsonpath='{.data.masterkey}' 2>/dev/null || true)"
[ -n "$masterkey" ] || { echo "FAIL: zitadel-masterkey has no 'masterkey' key" >&2; exit 1; }
dsn="$(kubectl -n "$NAMESPACE" get secret zitadel-db-credentials -o jsonpath='{.data.dsn}' 2>/dev/null | base64 -d || true)"
case "$dsn" in
  *"dbname=zitadel"*) ;;
  *) echo "FAIL: zitadel-db-credentials dsn does not point to dbname=zitadel" >&2; exit 1 ;;
esac
session_len="$(kubectl -n "$NAMESPACE" get secret zitadel-login-session \
  -o jsonpath='{.data.ZITADEL_SESSION_COOKIE_SECRET}' 2>/dev/null | base64 -d | wc -c)"
[ "$session_len" -ge 32 ] || {
  echo "FAIL: ZITADEL_SESSION_COOKIE_SECRET is ${session_len} bytes, expected at least 32" >&2
  exit 1
}
echo "  masterkey + dsn + session cookie secret present"

echo "── smoke(zitadel): edge Certificate ${PROXY_GATEWAY_NS}/${TLS_SECRET} Ready (sca-ca TLS)"
kubectl wait --for=condition=Ready "certificate/${TLS_SECRET}" -n "$PROXY_GATEWAY_NS" --timeout="$TIMEOUT" >/dev/null
kubectl get secret "$TLS_SECRET" -n "$PROXY_GATEWAY_NS" --no-headers >/dev/null
echo "  Certificate Ready, ${PROXY_GATEWAY_NS}/secret/${TLS_SECRET} present"

echo "── smoke(zitadel): Envoy Gateway HTTPRoutes (${NAMESPACE})"
for hr in zitadel-api zitadel-login; do
  kubectl -n "$NAMESPACE" get httproute "$hr" --no-headers >/dev/null 2>&1 || {
    echo "FAIL: HTTPRoute/${hr} not found in ${NAMESPACE}" >&2
    exit 1
  }
done
api_host="$(kubectl -n "$NAMESPACE" get httproute zitadel-api -o jsonpath='{.spec.hostnames[0]}' 2>/dev/null || true)"
[ "$api_host" = "$HOST" ] || { echo "FAIL: HTTPRoute/zitadel-api hostname '${api_host:-<missing>}', expected ${HOST}" >&2; exit 1; }
parent="$(kubectl -n "$NAMESPACE" get httproute zitadel-api -o jsonpath='{.spec.parentRefs[0].namespace}/{.spec.parentRefs[0].name}' 2>/dev/null || true)"
[ "$parent" = "${PROXY_GATEWAY_NS}/${PROXY_GATEWAY_NAME}" ] || {
  echo "FAIL: HTTPRoute/zitadel-api parentRef '${parent:-<missing>}', expected ${PROXY_GATEWAY_NS}/${PROXY_GATEWAY_NAME}" >&2
  exit 1
}
api_backend="$(kubectl -n "$NAMESPACE" get httproute zitadel-api -o jsonpath='{.spec.rules[0].backendRefs[0].name}' 2>/dev/null || true)"
[ "$api_backend" = "zitadel" ] || { echo "FAIL: HTTPRoute/zitadel-api backend '${api_backend:-<missing>}', expected zitadel" >&2; exit 1; }
login_backend="$(kubectl -n "$NAMESPACE" get httproute zitadel-login -o jsonpath='{.spec.rules[0].backendRefs[0].name}' 2>/dev/null || true)"
[ "$login_backend" = "zitadel-login" ] || { echo "FAIL: HTTPRoute/zitadel-login backend '${login_backend:-<missing>}', expected zitadel-login" >&2; exit 1; }
echo "  HTTPRoutes bound to ${parent}, hostname=${HOST}, backends zitadel + zitadel-login"

wait_job zitadel-init
wait_job zitadel-setup

echo "── smoke(zitadel): Deployments ${NAMESPACE}/zitadel and ${NAMESPACE}/zitadel-login Ready"
kubectl -n "$NAMESPACE" rollout status deployment/zitadel --timeout="$TIMEOUT" >/dev/null
kubectl -n "$NAMESPACE" rollout status deployment/zitadel-login --timeout="$TIMEOUT" >/dev/null
echo "  zitadel + zitadel-login Ready"

if [ -z "$PROXY_SVC" ]; then
  PROXY_SVC="$(kubectl -n "$PROXY_NAMESPACE" get svc \
    -l "gateway.envoyproxy.io/owning-gateway-namespace=${PROXY_GATEWAY_NS},gateway.envoyproxy.io/owning-gateway-name=${PROXY_GATEWAY_NAME}" \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
fi
[ -n "$PROXY_SVC" ] || {
  echo "FAIL: no Envoy proxy Service for ${PROXY_GATEWAY_NS}/${PROXY_GATEWAY_NAME} in ${PROXY_NAMESPACE}" >&2
  kubectl -n "$PROXY_NAMESPACE" get svc >&2 || true
  exit 1
}

echo "── smoke(zitadel): port-forward ${PROXY_NAMESPACE}/${PROXY_SVC} ${LOCAL_PORT}:443"
ensure_port_forward

ca_file="$(mktemp)"
verify=(-k)
if kubectl -n "$PROXY_GATEWAY_NS" get secret "$TLS_SECRET" -o jsonpath='{.data.ca\.crt}' 2>/dev/null \
    | base64 --decode > "$ca_file" 2>/dev/null && [ -s "$ca_file" ]; then
  verify=(--cacert "$ca_file")
else
  echo "  (no ca.crt in ${PROXY_GATEWAY_NS}/secret/${TLS_SECRET}; verifying with -k only)" >&2
fi
curl_common=(-fsS "${verify[@]}" --resolve "${HOST}:${LOCAL_PORT}:127.0.0.1")
base_url="https://${HOST}:${LOCAL_PORT}"

echo "── smoke(zitadel): wait for edge to serve ${HOST} with ${PROXY_GATEWAY_NS}/secret/${TLS_SECRET}"
discovery=""
for attempt in $(seq 1 60); do
  ensure_port_forward
  if discovery="$(curl "${curl_common[@]}" "${base_url}/.well-known/openid-configuration" 2>/dev/null)" \
      && curl "${curl_common[@]}" -o /dev/null "${base_url}/ui/v2/login/ready" 2>/dev/null; then
    break
  fi
  if [ "$attempt" -eq 60 ]; then
    echo "FAIL: edge did not serve discovery + login UI for ${HOST} with ${PROXY_GATEWAY_NS}/secret/${TLS_SECRET} within 120s" >&2
    curl "${curl_common[@]}" -o /dev/null "${base_url}/.well-known/openid-configuration" >&2 || true
    echo "── diagnose: port-forward stderr log" >&2
    tail -n 30 "$pf_log" >&2 || true
    kubectl -n "$PROXY_NAMESPACE" get pods -o wide >&2 2>/dev/null || true
    exit 1
  fi
  sleep 2
done

echo "── smoke(zitadel): OIDC discovery issuer ${EXPECTED_ISSUER}"
issuer="$(printf '%s' "$discovery" | grep -o '"issuer":"[^"]*"' | head -n1 | cut -d'"' -f4)"
[ "$issuer" = "$EXPECTED_ISSUER" ] || {
  echo "FAIL: discovery issuer '${issuer:-<missing>}', expected '${EXPECTED_ISSUER}'" >&2
  exit 1
}
for endpoint in authorization_endpoint token_endpoint jwks_uri; do
  printf '%s' "$discovery" | grep -q "\"${endpoint}\"" || {
    echo "FAIL: discovery does not advertise ${endpoint}" >&2
    exit 1
  }
done
echo "  authorization_endpoint + token_endpoint + jwks_uri present"

printf '[OK] smoke(zitadel): Envoy Gateway edge TLS Ready, discovery=%s, login UI routed\n' "$EXPECTED_ISSUER"
