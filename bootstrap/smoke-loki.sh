#!/usr/bin/env bash
# Copyright (c) 2026 sca-templates contributors
# SPDX-License-Identifier: MIT
# smoke-loki.sh — verify Loki ingests and queries a uniquely marked log line.
# The line is pushed through the in-cluster HTTP API, then read back with logcli
# from a throwaway Job, so both the S3-backed write path and the query path are
# covered. Selective smoke for the loki component; driven by
# `make smoke COMPONENT=loki` (see docs/ci-cd.md).
set -euo pipefail

NAMESPACE="${LOKI_NAMESPACE:-loki}"
SERVICE="${LOKI_SERVICE:-loki}"
SECRET="${LOKI_CREDENTIALS_SECRET:-loki-s3-credentials}"
LOKI_URL="${LOKI_URL:-http://${SERVICE}.${NAMESPACE}.svc.cluster.local:3100}"
LOCAL_PORT="${LOKI_SMOKE_PORT:-13100}"
TIMEOUT="${SMOKE_TIMEOUT:-180s}"
DEADLINE_SECONDS="${SMOKE_DEADLINE:-300}"
POLL="${SMOKE_POLL:-3}"
SUFFIX="$(date +%s)-$$"
SMOKE_ID="loki-smoke-${SUFFIX}"
MARKER="loki-smoke-marker-${SUFFIX}"
JOB="loki-smoke-${SUFFIX}"
pf_pid=""

. "$(dirname "$0")/versions.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

cleanup() {
  [ -z "$pf_pid" ] || kill "$pf_pid" >/dev/null 2>&1 || true
  kubectl -n "$NAMESPACE" delete job "$JOB" --ignore-not-found >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "── smoke(loki): statefulset ${NAMESPACE}/${SERVICE} Ready"
kubectl -n "$NAMESPACE" rollout status "statefulset/${SERVICE}" --timeout="$TIMEOUT" >/dev/null

echo "── smoke(loki): secret ${NAMESPACE}/${SECRET} projected"
deadline=$(( $(date +%s) + DEADLINE_SECONDS ))
while : ; do
  kubectl -n "$NAMESPACE" get secret "$SECRET" --no-headers >/dev/null 2>&1 && break
  [ "$(date +%s)" -lt "$deadline" ] || fail "secret ${SECRET} was not projected within ${DEADLINE_SECONDS}s"
  sleep "$POLL"
done

echo "── smoke(loki): port-forward ${NAMESPACE}/${SERVICE} ${LOCAL_PORT}:3100"
kubectl -n "$NAMESPACE" port-forward "service/${SERVICE}" "${LOCAL_PORT}:3100" >/dev/null 2>&1 &
pf_pid=$!
for attempt in $(seq 1 60); do
  curl -fsS -o /dev/null "http://127.0.0.1:${LOCAL_PORT}/ready" 2>/dev/null && break
  kill -0 "$pf_pid" 2>/dev/null || fail "port-forward to ${SERVICE} died"
  [ "$attempt" -eq 60 ] && fail "${SERVICE} /ready did not become reachable within 60s"
  sleep 1
done

echo "── smoke(loki): push marked log line ${MARKER}"
timestamp="$(( $(date +%s) * 1000000000 ))"
payload="$(printf '{"streams":[{"stream":{"app":"loki-smoke","smoke_id":"%s"},"values":[["%s","%s"]]}]}' \
  "$SMOKE_ID" "$timestamp" "$MARKER")"
curl -fsS -X POST -H 'Content-Type: application/json' \
  --data "$payload" "http://127.0.0.1:${LOCAL_PORT}/loki/api/v1/push" >/dev/null

echo "── smoke(loki): logcli query from throwaway Job ${NAMESPACE}/${JOB}"
kubectl -n "$NAMESPACE" apply -f - <<EOF >/dev/null
apiVersion: batch/v1
kind: Job
metadata:
  name: ${JOB}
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
        - name: logcli
          image: ${LOGCLI_IMAGE}
          command: ["/bin/sh", "-ec"]
          env:
            - name: LOKI_URL
              value: "${LOKI_URL}"
            - name: SMOKE_ID
              value: "${SMOKE_ID}"
            - name: MARKER
              value: "${MARKER}"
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
              cpu: 200m
              memory: 128Mi
          args:
            - |
              query="\$(printf '{smoke_id="%s"}' "\${SMOKE_ID}")"
              attempt=1
              while [ "\$attempt" -le 60 ]; do
                out="\$(/usr/bin/logcli query "\$query" \
                  --addr="\${LOKI_URL}" --since=15m --limit=20 --quiet 2>&1)" && \
                  printf '%s\n' "\$out" | grep -q "\${MARKER}" && {
                    printf '%s\n' "\$out"
                    exit 0
                  }
                [ "\$attempt" -eq 60 ] && break
                attempt="\$((attempt + 1))"
                sleep 3
              done
              printf 'last logcli output:\n%s\n' "\$out" >&2
              echo "FAIL: logcli did not find \${MARKER}" >&2
              exit 1
EOF

kubectl -n "$NAMESPACE" wait --for=condition=complete "job/${JOB}" --timeout="$TIMEOUT" >/dev/null || {
  echo "FAIL: logcli query Job ${JOB} did not complete" >&2
  kubectl -n "$NAMESPACE" logs "job/${JOB}" --tail=100 >&2 2>/dev/null || true
  exit 1
}
kubectl -n "$NAMESPACE" logs "job/${JOB}" --tail=20 >/dev/null

printf '[OK] smoke(loki): StatefulSet Ready, credentials projected, log line pushed and queried with logcli\n'
