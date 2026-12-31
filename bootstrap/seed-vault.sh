#!/usr/bin/env bash
# Copyright (c) 2026 sca-templates contributors
# SPDX-License-Identifier: MIT
# seed-vault.sh — Initialize, unseal and seed the local Vault instance.
#   1. Saves init material only under .secrets/
#   2. Configures KV-v2 and Kubernetes auth for External Secrets Operator
#   3. Seeds non-production placeholder values only when they are missing
#      (SEED_ROTATE=1 forces rotation); rotate them before promotion
# Usage: bootstrap/seed-vault.sh
set -euo pipefail

NAMESPACE="${VAULT_NAMESPACE:-vault}"
POD="${VAULT_POD:-vault-0}"
# Env-scoped KV paths (`secret/<service>/<env>`). The seed script is the local
# bootstrap; dev/qa/prod seed their own Vaults with the same path shape.
ENV="${ENV:-local}"
SEED_ROTATE="${SEED_ROTATE:-0}"
SECRETS_DIR="${SECRETS_DIR:-.secrets}"
INIT_FILE="${SECRETS_DIR}/init-keys.json"
ROOT_FILE="${SECRETS_DIR}/root-token"
# set -u would trip on the unset VAULT_TOKEN in vault_exec/vault_pod_exec
# before the root token is read below; default it so the early probe call
# (which needs no token) is safe under `set -euo pipefail`.
export VAULT_TOKEN="${VAULT_TOKEN:-}"
POD_WAIT="${VAULT_WAIT_TIMEOUT:-180s}"
# HA raft: write operations must reach the active leader. The chart's
# vault-active Service follows the elected leader; the leaf certificate covers
# it (see infrastructure/vault/manifests/vault-tls-certificate.yaml).
VAULT_HTTPS="https://vault-active.vault.svc.cluster.local:8200"
# HA raft: the API Service (vault) load-balances votes; init/unseal must hit a
# concrete node. Use each Pod's loopback so we never depend on the Service or
# on DNS names outside the leaf certificate.
VAULT_POD_HTTPS="https://127.0.0.1:8200"

mkdir -p "$SECRETS_DIR"
chmod 700 "$SECRETS_DIR"

vault_exec() {
  # Operate on the API Service, which serves the active leader (or redirects to
  # it). Used for writes that need the leader: KV, auth, policies, roles.
  kubectl -n "$NAMESPACE" exec "$POD" -- env \
    VAULT_ADDR="$VAULT_HTTPS" \
    VAULT_CACERT=/vault/userconfig/vault-tls/ca.crt \
    VAULT_TOKEN="$VAULT_TOKEN" vault "$@"
}

vault_pod_exec() {
  # Operate on one concrete node (init/unseal/status) via its loopback. The
  # leaf certificate is issued for vault*.vault.svc.cluster.local, not for pod
  # IPs, so disable verification for this local, same-node call.
  local pod="$1"
  shift
  kubectl -n "$NAMESPACE" exec "$pod" -- env \
    VAULT_ADDR="$VAULT_POD_HTTPS" \
    VAULT_CACERT=/vault/userconfig/vault-tls/ca.crt \
    VAULT_TLS_SERVER_NAME=vault.vault.svc.cluster.local \
    VAULT_TOKEN="$VAULT_TOKEN" vault "$@"
}

# Keep stale init material out of the way without deleting it: the emulated
# cluster is throwaway, but the file may still be useful for post-mortem.
archive_secret_file() {
  local f="$1" ts
  [ -e "$f" ] || return 0
  ts="$(date -u +%Y%m%dT%H%M%SZ)-$$"
  mv "$f" "${f}.stale.${ts}"
  echo "  archived ${f} -> ${f}.stale.${ts}"
}

# Seed a KV path only when it does not exist yet. Re-running bootstrap must not
# rotate credentials that already have consumers (ExternalSecrets, CNPG, Redis,
# ...), so an existing path is left untouched unless SEED_ROTATE=1.
kv_seed() {
  local path="$1"
  shift
  if [ "$SEED_ROTATE" != "1" ] && vault_exec kv get "$path" >/dev/null 2>&1; then
    echo "  (kept) ${path}"
    return 0
  fi
  vault_exec kv put "$path" "$@" >/dev/null
  echo "  (seeded) ${path}"
}

zitadel_seed() {
  local path="$1" masterkey session cert key key_file cert_file
  masterkey="$(vault_exec kv get -field=masterkey "$path" 2>/dev/null || true)"
  session="$(vault_exec kv get -field=session_cookie_secret "$path" 2>/dev/null || true)"
  cert="$(vault_exec kv get -field=login_service_key_tls_crt "$path" 2>/dev/null || true)"
  key="$(vault_exec kv get -field=login_service_key_tls_key "$path" 2>/dev/null || true)"
  if [ "$SEED_ROTATE" = "1" ] || [ -z "$masterkey" ]; then
    masterkey="$(openssl rand -hex 16)"
  fi
  if [ "$SEED_ROTATE" = "1" ] || [ -z "$session" ]; then
    session="$(openssl rand -hex 24)"
  fi
  if [ "$SEED_ROTATE" = "1" ] || [ -z "$cert" ] || [ -z "$key" ]; then
    key_file="$(mktemp)"
    cert_file="$(mktemp)"
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
      -subj "/CN=login-service" -addext "subjectAltName=DNS:login-service" \
      -keyout "$key_file" -out "$cert_file" >/dev/null 2>&1
    key="$(cat "$key_file")"
    cert="$(cat "$cert_file")"
    rm -f "$key_file" "$cert_file"
  fi
  vault_exec kv put "$path" \
    masterkey="$masterkey" \
    session_cookie_secret="$session" \
    login_service_key_tls_crt="$cert" \
    login_service_key_tls_key="$key" >/dev/null
  echo "  (ready) ${path}"
}

# Pods that must be unsealed in an HA raft cluster. Derive from the
# StatefulSet ordinal range rather than hardcoding three.
VAULT_REPLICAS="$(
  kubectl -n "$NAMESPACE" get statefulset vault -o jsonpath='{.spec.replicas}' 2>/dev/null || echo 1
)"

# ArgoCD creates the Vault pod asynchronously after bootstrap, so it may not
# exist yet. Poll until it appears (kubectl wait fails instantly on a missing
# pod), then wait until it is Running.
echo "── Waiting for Vault pod ${NAMESPACE}/${POD} to be created by ArgoCD"
for attempt in {1..180}; do
  if kubectl -n "$NAMESPACE" get pod "$POD" -o name >/dev/null 2>&1; then
    break
  fi
  [ "$attempt" -eq 180 ] && {
    echo "ERROR: pod ${NAMESPACE}/${POD} was never created (ArgoCD sync pending?)" >&2
    exit 1
  }
  sleep 5
done

# The vault-tls Secret is issued by cert-manager (sca-ca chain). On a fresh,
# loaded cluster issuance can lag pod creation, and Vault refuses to serve TLS
# without its cert, so the API below would never answer. Wait for the Secret
# BEFORE the Running probe: the pod mounts vault-tls as a volume, so a missing
# Secret leaves it ContainerCreating for as long as cert-manager takes.
echo "── Waiting for Vault TLS secret ${NAMESPACE}/vault-tls (cert-manager)"
for attempt in {1..120}; do
  if kubectl -n "$NAMESPACE" get secret vault-tls >/dev/null 2>&1; then
    break
  fi
  [ "$attempt" -eq 120 ] && {
    echo "ERROR: Vault TLS secret ${NAMESPACE}/vault-tls was never created by cert-manager" >&2
    kubectl -n "$NAMESPACE" get certificate,secret -o wide >&2 2>/dev/null || true
    kubectl -n "$NAMESPACE" get pod "$POD" -o wide >&2 2>/dev/null || true
    kubectl -n cert-manager get clusterissuer,secret -o wide >&2 2>/dev/null || true
    kubectl get events -A --field-selector type=Warning --sort-by=.lastTimestamp | tail -30 >&2 || true
    exit 1
  }
  sleep 5
done

kubectl -n "$NAMESPACE" wait --for=jsonpath='{.status.phase}'=Running pod/"$POD" --timeout="$POD_WAIT"

# phase=Running only means the container started; the TLS listener may not be up
# yet, so the exec-based vault commands below can hit "connection refused".
# Poll until the API answers. Note: `vault status` exits 2 while sealed, so we
# capture the output (with || true) and test the JSON alone rather than letting
# pipefail turn a sealed Vault into a failure. Budget is generous: on a loaded
# CI node the listener can take minutes to come up.
echo "── Waiting for Vault API to accept connections"
for attempt in {1..150}; do
  status_json="$(vault_pod_exec "$POD" status -format=json 2>/dev/null || true)"
  if [ -n "${status_json}" ] && printf '%s' "${status_json}" | jq -e 'has("sealed")' >/dev/null 2>&1; then
    echo "  Vault API is up (sealed: $(printf '%s' "${status_json}" | jq -r '.sealed'))"
    break
  fi
  [ "$attempt" -eq 150 ] && {
    echo "ERROR: Vault API did not come up in time" >&2
    echo "  last status output: ${status_json:-<empty>}" >&2
    kubectl -n "$NAMESPACE" get pod "$POD" -o wide >&2 2>/dev/null || true
    kubectl -n "$NAMESPACE" describe pod "$POD" | tail -40 >&2 2>/dev/null || true
    kubectl -n "$NAMESPACE" logs "$POD" --tail=40 >&2 2>/dev/null || true
    exit 1
  }
  sleep 2
done

# Init material is per Vault instance. A fresh cluster (initialized=false) with
# a leftover init-keys.json from a previous cluster would otherwise skip
# `operator init` and try to unseal with the wrong key, leaving Vault sealed and
# every ExternalSecret unsynced. Detect the mismatch and archive the stale file.
live_initialized="$(printf '%s' "${status_json:-}" | jq -r 'if .initialized == true then "true" else "false" end' 2>/dev/null || echo false)"
if [ "${live_initialized}" != "true" ] && [ -e "$INIT_FILE" ]; then
  echo "WARNING: the live Vault is uninitialized but ${INIT_FILE} exists (stale material from a previous cluster); archiving it"
  archive_secret_file "$INIT_FILE"
  archive_secret_file "$ROOT_FILE"
fi
if [ "${live_initialized}" = "true" ] && [ ! -s "$INIT_FILE" ]; then
  echo "ERROR: the live Vault is initialized but ${INIT_FILE} is missing; cannot unseal it." >&2
  echo "       Restore the init material or recreate the substrate: make eks-down && make eks-up" >&2
  exit 1
fi

if [ ! -s "$INIT_FILE" ]; then
  echo "── Initializing Vault (on ${POD})"
  vault_pod_exec "$POD" operator init -key-shares=1 -key-threshold=1 -format=json > "$INIT_FILE"
  chmod 600 "$INIT_FILE"
fi

UNSEAL_KEY="$(jq -r '.unseal_keys_b64[0]' "$INIT_FILE")"
ROOT_TOKEN="$(jq -r '.root_token' "$INIT_FILE")"
[ "$UNSEAL_KEY" != "null" ] && [ "$ROOT_TOKEN" != "null" ] || {
  echo "ERROR: invalid Vault init material in ${INIT_FILE}"
  exit 1
}
printf '%s\n' "$ROOT_TOKEN" > "$ROOT_FILE"
chmod 600 "$ROOT_FILE"
export VAULT_TOKEN="$ROOT_TOKEN"

# HA raft: every node must be unsealed with the same key to reach quorum. The
# non-initialized peers auto-join the cluster via their storage retry_join
# block once the first node answers, then accept their unseal key.
for ordinal in $(seq 0 $((VAULT_REPLICAS - 1))); do
  replica="vault-${ordinal}"
  sealed_json="$(vault_pod_exec "$replica" status -format=json 2>/dev/null || true)"
  if printf '%s' "${sealed_json}" | jq -e '.sealed == false' >/dev/null 2>&1; then
    echo "  (${replica} already unsealed)"
    continue
  fi
  # A fresh peer is not initialized until it auto-joins the raft cluster; only
  # then does it accept the unseal key (400 "not initialized" otherwise).
  for join_attempt in {1..30}; do
    if printf '%s' "${sealed_json}" | jq -e '.initialized == true' >/dev/null 2>&1; then
      break
    fi
    [ "$join_attempt" -eq 30 ] && {
      echo "ERROR: ${replica} never joined the raft cluster (still not initialized)" >&2
      exit 1
    }
    sleep 2
    sealed_json="$(vault_pod_exec "$replica" status -format=json 2>/dev/null || true)"
  done
  echo "── Unsealing Vault (${replica})"
  if ! unseal_err="$(vault_pod_exec "$replica" operator unseal "$UNSEAL_KEY" 2>&1)"; then
    printf '%s\n' "${unseal_err}" | tail -n 5 | sed 's/^/  /' >&2
    echo "ERROR: failed to unseal ${replica} with ${INIT_FILE}; the material likely belongs to a different Vault." >&2
    echo "       Recreate the substrate (make eks-down && make eks-up) or restore the correct init material." >&2
    exit 1
  fi
done

for attempt in {1..60}; do
  if vault_exec status -format=json 2>/dev/null | jq -e '.sealed == false and .initialized == true and (.leader_address != null)' >/dev/null; then
    break
  fi
  [ "$attempt" -eq 60 ] && { echo "ERROR: Vault cluster did not become unsealed/active"; exit 1; }
  sleep 2
done

if ! vault_exec secrets list -format=json | jq -e 'has("secret/")' >/dev/null; then
  echo "── Enabling KV-v2"
  vault_exec secrets enable -path=secret kv-v2 >/dev/null
fi

if ! vault_exec auth list -format=json | jq -e 'has("kubernetes/")' >/dev/null; then
  echo "── Enabling Kubernetes auth"
  vault_exec auth enable kubernetes >/dev/null
fi

echo "── Configuring Kubernetes auth"
kubectl -n "$NAMESPACE" exec "$POD" -- env \
  VAULT_ADDR="$VAULT_HTTPS" \
  VAULT_CACERT=/vault/userconfig/vault-tls/ca.crt \
  VAULT_TOKEN="$VAULT_TOKEN" sh -c 'vault write auth/kubernetes/config \
    token_reviewer_jwt="$(cat /var/run/secrets/kubernetes.io/serviceaccount/token)" \
    kubernetes_host=https://kubernetes.default.svc:443 \
    kubernetes_ca_cert=@/var/run/secrets/kubernetes.io/serviceaccount/ca.crt' >/dev/null

kubectl -n "$NAMESPACE" exec -i "$POD" -- env \
  VAULT_ADDR="$VAULT_HTTPS" \
  VAULT_CACERT=/vault/userconfig/vault-tls/ca.crt \
  VAULT_TOKEN="$VAULT_TOKEN" vault policy write external-secrets - >/dev/null <<'POLICY'
path "secret/data/*" {
  capabilities = ["read"]
}
path "secret/metadata/*" {
  capabilities = ["read", "list"]
}
POLICY

vault_exec write auth/kubernetes/role/external-secrets \
  bound_service_account_names=external-secrets \
  bound_service_account_namespaces=external-secrets \
  policies=external-secrets \
  ttl=1h >/dev/null

kubectl -n "$NAMESPACE" exec -i "$POD" -- env \
  VAULT_ADDR="$VAULT_HTTPS" \
  VAULT_CACERT=/vault/userconfig/vault-tls/ca.crt \
  VAULT_TOKEN="$VAULT_TOKEN" vault policy write vault-snapshot - >/dev/null <<'POLICY'
path "sys/storage/raft/snapshot" {
  capabilities = ["read"]
}
POLICY

vault_exec write auth/kubernetes/role/vault-snapshot \
  bound_service_account_names=vault-snapshot \
  bound_service_account_namespaces=vault \
  policies=vault-snapshot \
  ttl=1h >/dev/null

echo "── Seeding local platform values (idempotent; SEED_ROTATE=1 to rotate)"
kv_seed "secret/postgres-app/${ENV}" username=app password="$(openssl rand -hex 24)"
# ADR-004 E1: Zitadel reads the DSN from the same path that seeds CNPG, so the
# password must be generated once and reused verbatim. SEED_ROTATE=1 rotates
# the masterkey, session secret and login service key too; do not use it on an
# initialized Zitadel.
ZITADEL_DB_PASSWORD="$(openssl rand -hex 24)"
zitadel_seed "secret/zitadel/${ENV}"
kv_seed "secret/zitadel-db/${ENV}" \
  username=zitadel \
  password="${ZITADEL_DB_PASSWORD}" \
  dsn="host=zitadel-db-rw.data.svc.cluster.local port=5432 user=zitadel password=${ZITADEL_DB_PASSWORD} dbname=zitadel sslmode=disable"
for role in app_migrator app_rw app_ro vault_admin; do
  kv_seed "secret/postgres-app/${ENV}/roles/${role}" \
    username="${role}" password="$(openssl rand -hex 24)"
  kv_seed "secret/zitadel-db/${ENV}/roles/${role}" \
    username="${role}" password="$(openssl rand -hex 24)"
done
# ADR-005 messaging contract. Consumers project this path through ESO; `mode`
# selects the backend. NATS is the local default; SNS/SQS coordinates and
# credentials are provisioned out of band when that mode is enabled.
kv_seed "secret/messaging/${ENV}" \
  mode=nats \
  nats_url="nats://nats.data.svc.cluster.local:4222"
kv_seed "secret/redis/${ENV}" password="$(openssl rand -hex 24)"
kv_seed secret/grafana/admin username=admin password="$(openssl rand -hex 24)"
kv_seed secret/unleash/admin username=admin password="$(openssl rand -hex 24)"
kv_seed secret/unleash/db username=unleash password="$(openssl rand -hex 24)"

# Velero's local backend is Floci's S3 emulator, which accepts its fixed dummy
# credentials. Pin the pair instead of letting an old object-store value
# survive on an existing cluster.
vault_exec kv put secret/velero/credentials \
  access_key=test secret_key=test >/dev/null
echo "  (seeded) secret/velero/credentials"

# Object-store credentials for the datastore/vault backup jobs. Local uses
# Floci's fixed dummy pair; dev/qa/prod provision real credentials at the same
# Vault paths out of band (the bootstrap must never invent cloud credentials).
if [ "$ENV" = "local" ]; then
  vault_exec kv put "secret/cnpg/${ENV}" \
    access_key=test secret_key=test region=us-east-1 >/dev/null
  echo "  (seeded) secret/cnpg/${ENV}"
  vault_exec kv put "secret/vault-snapshot/${ENV}" \
    access_key=test secret_key=test region=us-east-1 >/dev/null
  echo "  (seeded) secret/vault-snapshot/${ENV}"
  vault_exec kv put "secret/loki/${ENV}" \
    access_key=test secret_key=test >/dev/null
  echo "  (seeded) secret/loki/${ENV}"
else
  # CNPG backups have no secret here: they use EKS Pod Identity (docs/backups.md).
  echo "  (expected) secret/vault-snapshot/${ENV} and secret/loki/${ENV} are provisioned out of band"
fi

# Alertmanager routing config: local/CI seeds the example (whose radar-webhook
# points at the ephemeral in-cluster sink created by the smoke), idempotently.
# dev/qa/prod must provision their own external webhook URL out of band; never
# rotate those paths with SEED_ROTATE=1.
ALERTMANAGER_CONFIG_SRC="infrastructure/kube-prometheus-stack/alertmanager.config.example.yaml"
if [ "$ENV" = "local" ]; then
  if [ -f "$ALERTMANAGER_CONFIG_SRC" ]; then
    kv_seed secret/platform/alertmanager config="$(cat "$ALERTMANAGER_CONFIG_SRC")"
  else
    echo "  (skipped) Alertmanager seed: ${ALERTMANAGER_CONFIG_SRC} is missing"
  fi
else
  echo "  (expected) secret/platform/alertmanager is provisioned out of band with the ${ENV} radar webhook URL"
fi

echo "Vault initialized, unsealed and seeded. Init material remains in ${SECRETS_DIR}."
