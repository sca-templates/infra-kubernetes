# Secrets: Vault + External Secrets Operator

Vault is the **single source of truth** for secrets; External Secrets Operator
(ESO) projects Vault KV into native Kubernetes `Secret`s. The cluster stores
only projected copies, never the originals. This is a state document — Vault is
deployed (Phase 2); the design below is normative for the phases that consume
it.

In addition to the cluster plane below there is a **repository plane**: the CI
release secrets stored as GitHub Actions secrets, documented at the end of this
file (the two planes never touch).

## Design

```mermaid
graph LR
    A[Vault KV-v2] --> B[Vault Kubernetes auth]
    B --> C[External Secrets Operator]
    C --> D[K8s Secrets]
    D --> E[Application Pods]
    D --> F[CNPG Clusters / Zitadel / NATS consumers]
```

- **Vault**: KV-v2 secrets engine, HA raft storage, sealed/initialized by the
  Phase 2 runbook. TLS certificates for the Vault pod come from cert-manager
  (Phase 1).
- **Kubernetes auth**: Vault authenticates ESO with the service account token;
  ESO is bound to a role scoped to the `secret/<service>/<env>` paths.
- **ESO**: one `ClusterSecretStore` back to Vault plus one `ExternalSecret`
  per consumed secret. `refreshInterval` is short (~5 min) in `local`.
- **`.secrets/`**: gitignored, disk only — used by `seed-vault.sh` inputs and
  never committed. `init-keys.json`/`root-token` belong to one Vault instance:
  `seed-vault.sh` archives stale keys when the live Vault is uninitialized, and
  `make eks-down`/cluster recreation archives them under `.secrets/archive/`.

## KV path inventory

Paths are structured `secret/<service>/<env>`. The inventory below is **as
designed**; each path is only written by the phase that needs it (the seed
script adapts as components land).

| Path | Written by | Consumed by |
| --- | --- | --- |
| `secret/cert-manager/acme` | Phase 1 seed | cert-manager (ACME/issuer creds, if any) |
| `secret/vault/unseal` | Phase 2 | Vault unseal workflow |
| `secret/external-secrets/k8s-auth` | Phase 2 | k8s auth role/SA binding |
| `secret/legacy edge gateway/admin` | — (reserved) | **not consumed**: legacy edge gateway runs DB-less with a plaintext `ClusterIP` admin listener, so no admin credential is projected; the path is reserved for a future admin-auth use |
| `secret/postgres-app/<env>` | Phase 10 | postgres-app `Cluster` via CNPG |
| `secret/zitadel/<env>` | ADR-004 E1 seed | Zitadel `masterkey` + Login `session_cookie_secret` via ESO; do not rotate an initialized masterkey in place |
| `secret/zitadel-db/<env>` | ADR-004 E1 seed | `zitadel-db` `Cluster` via CNPG (basic-auth) and the Zitadel DSN (`dsn`) via ESO; the password is generated once and reused in both properties |
| `secret/redis/<env>` | Phase 12 seed (`seed-vault.sh`) | Redis `Secret` auth via ESO → `redis-password` |
| `secret/messaging/<env>` | NATS migration C2 seed (`local`); out of band elsewhere | Messaging contract: `mode` + `nats_url` or SNS/SQS coordinates, projected by each consumer via ESO; see [messaging.md](messaging.md) |
| `secret/grafana/admin` | Phase 14 M1 seed | Grafana admin credentials via ESO |
| `secret/velero/credentials` | Phase 18 seed | Velero object-store credentials; `local` pins Floci's dummy `test/test` pair |
| `secret/cnpg/local` | Phase B seed | CNPG backup credentials for Floci (Barman S3 access key, secret key, region); the other environments use [EKS Pod Identity](backups.md#eks-pod-identity) and have no secret |
| `secret/vault-snapshot/<env>` | Phase B seed (`local`); out of band elsewhere | Vault Raft snapshot S3 credentials (access key, secret key, region) |
| `secret/platform/alertmanager` | Phase 14 M2 seed (`local` idempotent via `kv_seed`); out of band in dev/qa/prod | Alertmanager routing config (`useExistingSecret`): root `noop` + `radar="true"` → `radar-webhook` URL (external receiver in dev/qa/prod, ephemeral in-cluster sink in local/CI); see [observability-radar.md](observability-radar.md) |

Former Keycloak paths (`secret/keycloak/*` and `secret/keycloak-db/*`) were
removed from the seed inventory in ADR-004 E4; any residual live paths are
cluster cleanup, not part of this catalog.

Nothing above is written by Vault itself yet — Vault arrives at Phase 2 and
`bootstrap/seed-vault.sh` populates the catalog's placeholder secrets on the
`local` profile (see below); each consuming component's real, env-scoped path is
written by the phase that lands it.

legacy edge gateway (Phase 8) is the first component whose KV path is deliberately **not
consumed**: it runs DB-less and its admin listener is a plaintext `ClusterIP`
(port-forward only), so `secret/legacy edge gateway/admin` stays reserved and is not seeded.

## Seed script

`bootstrap/seed-vault.sh` populates Vault after the pod is `Running` (wave 10;
CI/manual, **not** an ArgoCD hook). Since Phase 2 it is **HA-aware**: it
initializes on one concrete node, unseals every raft peer (waiting for each to
auto-join), and directs writes at the elected leader via the `vault-active`
service. It is also:

- **Idempotent**: re-runs converge to the same state and do not rotate
  credentials already consumed by workloads; `SEED_ROTATE=1` forces rotation.
- **Adaptive**: it seeds a path only when the consuming component's files
  exist (e.g. the Alertmanager config key was skipped until
  kube-prometheus-stack landed in Phase 14 M1).
- Inputs come from `.secrets/` on disk — never from git.

## ESO short-refresh rationale

The previous attempt wedged every `ExternalSecret` because Vault was sealed and
the refresh interval kept them in `Error` forever. In `local`, `refreshInterval`
is short (~5 min) so a path that appears late is picked up automatically.
Consequence: **no manual ESO restarts** — if a secret is missing, fix the path
or the role, not the pod (see [workflow.md](workflow.md)).

## Per-component secret flow

Each phase that consumes secrets ships, next to the component, exactly one
`ExternalSecret` per secret plus the k8s-auth role grant:

1. Vault path exists (`bootstrap/seed-vault.sh`).
2. `ExternalSecret` targets `secret/<service>/<env>` via the
   `ClusterSecretStore`.
3. Pods reference the projected `Secret` by name; the raw value never appears
   in a manifest.
4. DoD for that phase includes `make status` showing `SecretSynced`.

Zitadel (ADR-004 E1) has **three** projections in the `zitadel` namespace:
`zitadel-masterkey` (`masterkey`, immutable after first boot),
`zitadel-login-session` (`ZITADEL_SESSION_COOKIE_SECRET`, Login UI v4.19.2+) and
`zitadel-db-credentials` (`dsn`, paired with the `zitadel-db` basic-auth Secret
in `data`). `bootstrap/seed-vault.sh` seeds `secret/zitadel/<env>` and
`secret/zitadel-db/<env>` from one generated password so the DSN and CNPG
credentials cannot drift. See [ADR-004](adr/adr-004-keycloak-to-zitadel.md).

Velero diverges only in *target*:
 `local` uses Floci's S3 emulator, while
`dev`/`qa`/`prod` use external S3 with credentials injected via Vault/ESO.
In `local`, `bootstrap/seed-vault.sh` writes the dummy `test/test` pair to
`secret/velero/credentials`, `secret/cnpg/local`, and
`secret/vault-snapshot/local`; the `floci-buckets` Job uses the same fixed pair
directly, so it does not depend on ESO. The same script creates the Vault policy
and Kubernetes-auth role `vault-snapshot` (bound to ServiceAccount
`vault-snapshot` in namespace `vault`). On `dev`/`qa`/`prod`, provision the CNPG
and Vault snapshot paths and their external buckets out of band; the seed script
never invents cloud credentials.
See [backups.md](backups.md), [architecture.md](architecture.md) and
[observability-radar.md](observability-radar.md).

## Repository secrets (GitHub Actions)

A different secret plane from Vault/ESO: the **release** secrets are stored as
**GitHub Actions secrets** at the **repository** level (not org, not
environment) and consumed only by the two **release** workflows: the `Release`
wrapper over the org shared `shared-release-flow.yml` plus one local `hold` job
([.github/workflows/release.yml](../.github/workflows/release.yml)), and the
manual `Release promote` promotion step
([release-publish.yml](../.github/workflows/release-publish.yml)). Vault stays
the SSOT for *cluster* secrets; this is where CI *automation* secrets live.

| Secret | Purpose |
| --- | --- |
| `APP_ID` | `sca-bot-release` GitHub App ID (org-owned) |
| `APP_PRIVATE_KEY` | `sca-bot-release` GitHub App private key, PEM with newlines (base64 single-line also accepted) |
| `RELEASE_GPG_PRIVATE_KEY` | Release-bot signing key armor (see [versioning.md](versioning.md)) |

Inside the shared flow, per-run installation tokens are minted from `APP_ID` +
`APP_PRIVATE_KEY` via the `mint-app-token` composite action
([CI-CD-Templates](https://github.com/sca-templates/CI-CD-Templates), scoped to
`infra-kubernetes`, `owner: sca-templates`), so the release PR and the
tag push
authenticate as `sca-bot-release[bot]` — a GitHub App, not a PAT — triggering
the required CI checks on the release PR (see [versioning.md](versioning.md),
[ci-cd.md](ci-cd.md)). The local `hold` job and `Release promote` mint their
tokens the same way, so every release-related write is attributed to that App
rather than to a PAT. The old dedicated PAT (`RELEASE_PLEASE_TOKEN`) was
removed in the swap.

Storage model (GitHub):

- GitHub keeps a **per-repository keypair**. The public half is exposed via
  `GET /repos/{owner}/{repo}/actions/secrets/public-key`; the plaintext never
  touches the API.
- Setting a secret means encrypting the value **client-side** as a libsodium
  **sealed box** (`crypto_box_seal`) with that public key and `PUT`/`PATCH`ing
  it to `actions/secrets/{name}`. GitHub decrypts in its backend and stores the
  secret **encrypted at rest**; the API returns only `name` / `created_at` /
  `updated_at` — never the value.
- The secrets are available in CI **only** through
  `${{ secrets.<NAME> }}` inside the release workflows, are handed to the
  runner only for the jobs that reference them, and are masked (`***`) in the
  logs.
- **Rotating a value** (e.g. regenerating the App private key and replacing
  `APP_PRIVATE_KEY`) changes only the value: fetch the current public key,
  re-encrypt, `PATCH` the secret — or use Settings → Secrets → Actions. No
  workflow change is involved (the minting step only reads `APP_ID` +
  `APP_PRIVATE_KEY`).
- Plaintext never lands in git, in the API, or on runner disk. The local
  counterpart `.secrets/` (disk, gitignored) feeds
  `bootstrap/seed-vault.sh` and is never used for release secrets.
