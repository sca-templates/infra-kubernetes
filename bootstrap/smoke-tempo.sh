#!/usr/bin/env bash
# Copyright (c) 2026 sca-templates contributors
# SPDX-License-Identifier: MIT
# smoke-tempo.sh — verify Tempo ingests an OTLP trace and serves it via query API.
# Sends a trace with telemetrygen (gRPC OTLP) to tempo:4317, then queries
# /api/search on tempo:3200 until the trace appears (or times out). Selective
# smoke for the tempo component; driven by `make smoke COMPONENT=tempo`.
set -euo pipefail

NAMESPACE="${TEMPO_NAMESPACE:-tempo}"
SERVICE="${TEMPO_SERVICE:-tempo}"
TEMPO_OTLP_HOST="${TEMPO_OTLP_HOST:-${SERVICE}.${NAMESPACE}.svc.cluster.local}"
TEMPO_QUERY_URL="${TEMPO_QUERY_URL:-http://${SERVICE}.${NAMESPACE}.svc.cluster.local:3200}"
TIMEOUT="${SMOKE_TIMEOUT:-180s}"
DEADLINE_SECONDS="${SMOKE_DEADLINE:-300}"
POLL="${SMOKE_POLL:-3}"
SUFFIX="$(date +%s)-$$"
SMOKE_ID="tempo-smoke-${SUFFIX}"
TRACE_JOB="tempo-smoke-send-${SUFFIX}"
QUERY_JOB="tempo-smoke-query-${SUFFIX}"

. "$(dirname "$0")/versions.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

cleanup() {
  kubectl -n "$NAMESPACE" delete job "$TRACE_JOB" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NAMESPACE" delete job "$QUERY_JOB" --ignore-not-found >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "── smoke(tempo): workload ${NAMESPACE}/${SERVICE} Ready"
if kubectl -n "$NAMESPACE" get deploy "$SERVICE" >/dev/null 2>&1; then
  kubectl -n "$NAMESPACE" rollout status "deploy/${SERVICE}" --timeout="$TIMEOUT" >/dev/null
elif kubectl -n "$NAMESPACE" get statefulset "$SERVICE" >/dev/null 2>&1; then
  kubectl -n "$NAMESPACE" rollout status "statefulset/${SERVICE}" --timeout="$TIMEOUT" >/dev/null
else
  # Try common tempo name patterns
  found=""
  for r in deploy statefulset; do
    name="$(kubectl -n "$NAMESPACE" get "$r" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
    if [ -n "$name" ] && echo "$name" | grep -q "tempo"; then
      found="$r/$name"
      break
    fi
  done
  [ -n "$found" ] || fail "no Deployment/StatefulSet for tempo found in ${NAMESPACE}"
  kubectl -n "$NAMESPACE" rollout status "$found" --timeout="$TIMEOUT" >/dev/null
fi

echo "── smoke(tempo): send OTLP trace via telemetrygen (job ${TRACE_JOB})"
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
            - --otlp-endpoint=${TEMPO_OTLP_HOST}:4317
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

echo "── smoke(tempo): query /api/search for service=${SMOKE_ID} (job ${QUERY_JOB})"
kubectl -n "$NAMESPACE" apply -f - <<EOF >/dev/null
apiVersion: batch/v1
kind: Job
metadata:
  name: ${QUERY_JOB}
  namespace: ${NAMESPACE}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 300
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
        - name: query
          image: ${TEMPO_SMOKE_CURL_IMAGE}
          command: ["/bin/sh", "-ec"]
          env:
            - name: TEMPO_QUERY_URL
              value: "${TEMPO_QUERY_URL}"
            - name: SMOKE_ID
              value: "${SMOKE_ID}"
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
          args:
            - |
              attempt=1
              while [ "\$attempt" -le 60 ]; do
                # Tempo API search (v2 style differs by version); try common query params
                out="\$(curl -fsS "\${TEMPO_QUERY_URL}/api/search?q=%7Bresource.service.name%3D%22\${SMOKE_ID}%22%7D&limit=5" 2>&1 || curl -fsS "\${TEMPO_QUERY_URL}/api/search?tags=service.name%3D\${SMOKE_ID}&limit=5" 2>&1 || true)"
                if echo "\$out" | grep -q "\"traces\""; then
                  # If traces array is not empty
                  if echo "\$out" | grep -q '"traceID"'; then
                    echo "\$out"
                    echo "FOUND"
                    exit 0
                  fi
                fi
                if [ "\$attempt" -eq 60 ]; then
                  echo "last query output:" >&2
                  echo "\$out" >&2
                  echo "FAIL: trace for service \${SMOKE_ID} not found" >&2
                  exit 1
                fi
                attempt="\$((attempt + 1))"
                sleep 3
              done
EOF

kubectl -n "$NAMESPACE" wait --for=condition=complete "job/${QUERY_JOB}" --timeout="$TIMEOUT" >/dev/null || {
  echo "FAIL: query Job ${QUERY_JOB} did not complete" >&2
  kubectl -n "$NAMESPACE" logs "job/${QUERY_JOB}" --tail=120 >&2 2>/dev/null || true
  exit 1
}

kubectl -n "$NAMESPACE" logs "job/${QUERY_JOB}" --tail=30
printf '[OK] smoke(tempo): trace sent via OTLP and queried from Tempo API\n'
