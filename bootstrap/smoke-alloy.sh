#!/usr/bin/env bash
# Copyright (c) 2026 sca-templates contributors
# SPDX-License-Identifier: MIT
# smoke-alloy.sh — verify Alloy ships a fresh pod log from another namespace to Loki.
# A uniquely named scratch namespace emits a marker; logcli queries Loki with the
# namespace/pod labels attached by Alloy's relabel pipeline.
set -euo pipefail

LOKI_NAMESPACE="${LOKI_NAMESPACE:-loki}"
LOKI_SERVICE="${LOKI_SERVICE:-loki}"
LOKI_URL="${LOKI_URL:-http://${LOKI_SERVICE}.${LOKI_NAMESPACE}.svc.cluster.local:3100}"
ALLOY_NAMESPACE="${ALLOY_NAMESPACE:-observability}"
ALLOY_DAEMONSET="${ALLOY_DAEMONSET:-alloy}"
TIMEOUT="${SMOKE_TIMEOUT:-240s}"
DEADLINE_SECONDS="${SMOKE_DEADLINE:-300}"
POLL="${SMOKE_POLL:-3}"
SUFFIX="$(date +%s)-$$"
SMOKE_NS="alloy-smoke-${SUFFIX}"
POD="logger"
MARKER="alloy-smoke-marker-${SUFFIX}"
QUERY_JOB="alloy-smoke-query-${SUFFIX}"

. "$(dirname "$0")/versions.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

cleanup() {
  kubectl -n "$LOKI_NAMESPACE" delete job "$QUERY_JOB" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl delete namespace "$SMOKE_NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "── smoke(alloy): statefulset ${LOKI_NAMESPACE}/${LOKI_SERVICE} Ready"
kubectl -n "$LOKI_NAMESPACE" rollout status "statefulset/${LOKI_SERVICE}" --timeout="$TIMEOUT" >/dev/null

echo "── smoke(alloy): daemonset ${ALLOY_NAMESPACE}/${ALLOY_DAEMONSET} Ready"
kubectl -n "$ALLOY_NAMESPACE" rollout status "daemonset/${ALLOY_DAEMONSET}" --timeout="$TIMEOUT" >/dev/null

echo "── smoke(alloy): scratch namespace ${SMOKE_NS}"
kubectl create namespace "$SMOKE_NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n "$SMOKE_NS" apply -f - <<EOF >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: ${POD}
  namespace: ${SMOKE_NS}
  labels:
    app: alloy-smoke
spec:
  restartPolicy: Never
  terminationGracePeriodSeconds: 0
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: logger
      image: ${ALLOY_SMOKE_LOGGER_IMAGE}
      command: ["/bin/sh", "-c"]
      args:
        - echo '${MARKER}'; sleep 300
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
          cpu: 50m
          memory: 64Mi
EOF
kubectl -n "$SMOKE_NS" wait --for=condition=Ready "pod/${POD}" --timeout="$TIMEOUT" >/dev/null

echo "── smoke(alloy): logcli query Job ${LOKI_NAMESPACE}/${QUERY_JOB}"
kubectl -n "$LOKI_NAMESPACE" apply -f - <<EOF >/dev/null
apiVersion: batch/v1
kind: Job
metadata:
  name: ${QUERY_JOB}
  namespace: ${LOKI_NAMESPACE}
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
            - name: QUERY
              value: "{namespace=\"${SMOKE_NS}\",pod=\"${POD}\"}"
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
              attempt=1
              while [ "\$attempt" -le 60 ]; do
                out="\$(/usr/bin/logcli query "\$QUERY" \
                  --addr="\${LOKI_URL}" --since=15m --limit=50 --quiet 2>&1)" && \
                  printf '%s\n' "\$out" | grep -q "\${MARKER}" && {
                    printf '%s\n' "\$out"
                    exit 0
                  }
                [ "\$attempt" -eq 60 ] && break
                attempt="\$((attempt + 1))"
                sleep 3
              done
              printf 'last logcli output:\n%s\n' "\$out" >&2
              echo "FAIL: logcli did not find \${MARKER} in \$QUERY" >&2
              exit 1
EOF

deadline=$(( $(date +%s) + DEADLINE_SECONDS ))
while : ; do
  kubectl -n "$LOKI_NAMESPACE" get job "$QUERY_JOB" --no-headers >/dev/null 2>&1 && break
  [ "$(date +%s)" -lt "$deadline" ] || fail "query Job ${QUERY_JOB} was not created within ${DEADLINE_SECONDS}s"
  sleep "$POLL"
done

kubectl -n "$LOKI_NAMESPACE" wait --for=condition=complete "job/${QUERY_JOB}" --timeout="$TIMEOUT" >/dev/null || {
  echo "FAIL: logcli query Job ${QUERY_JOB} did not complete" >&2
  kubectl -n "$LOKI_NAMESPACE" logs "job/${QUERY_JOB}" --tail=100 >&2 2>/dev/null || true
  exit 1
}
kubectl -n "$LOKI_NAMESPACE" logs "job/${QUERY_JOB}" --tail=20 >/dev/null

printf '[OK] smoke(alloy): fresh pod log from %s reached Loki through Alloy\n' "$SMOKE_NS"
