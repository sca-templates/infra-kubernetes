# infra-kubernetes — Platform Guide

GitOps source of truth for the `sca` infrastructure platform on Kubernetes.
ArgoCD reconciles this repository: **nothing is deployed by hand** — every
change lands through git. The Docker Compose sibling repositories
(`sca-templates/infra-*`) remain the local-dev counterpart only, outside this
repo.

## 1. What this repo is

- Single source of truth for the **platform components**: environments, secret
  projections. Services do **not** live here — each service owns its `deploy/`
  in its own repo (app-repo-as-source, [docs/onboarding-new-service.md](docs/onboarding-new-service.md)).
- ArgoCD app-of-apps: `make bootstrap` seeds the platform catalog
  (`apps-<env>.yaml` ApplicationSet, the optional `messaging-<env>.yaml`
  ApplicationSet, dedicated `envoy-gateway-<env>.yaml`, `edge-<env>.yaml`,
  `postgres-app-<env>.yaml` and related per-architecture apps) with
  `{{GIT_REPO_URL}}`/`{{GIT_TARGET_BRANCH}}` resolved host-side; the root
  Application (`root-app-<env>.yaml`, `dev`/`qa`/`prod` only) owns the services
  registry (`services-<env>.yaml`, never `local`).
- A **clean restart** of the previous `infra-kubernetes` (which churned in
  `fix` commits): a human-reviewed gate per logical change, rollback over
  forward-fix.
- A **template**: it must be clonable standalone. Zero references to local
  paths outside the repo; sibling knowledge is always an external link.

**Knowledge base**: this guide is the rules of engagement; the file-accurate
documentation set lives in `docs/` (start at [docs/INDEX.md](docs/INDEX.md)).
From Phase 1 onward the docs are the **source of truth**: phase prompts read
them first, execute against their gates, and update `status.md` /
`architecture.md` as components land. Prefer the docs over recollection.

## 2. Environment model

`local` is a **platform-only** sandbox (Floci's emulated EKS — a real
single-node k3s container): the full catalog for iteration
and CI smoke, but **no services**. Services deploy from `dev` upward: dev/qa
promoted by syncing the ArgoCD Application of their own repo from the service
`promote` workflow, prod by bumping the **version tag pin** in the services
registry (`chore(services)` PR = go/no-go).

| Environment | Profile | Sync policy | Purpose |
| --- | --- | --- | --- |
| `local` | 1 replica, full platform catalog, minimal resources | auto-sync + prune | Developer machine (Floci emulated EKS); platform-only, no services |
| `dev` | reduced HA | auto-sync + prune (platform); services synced on demand by the `promote` workflow | Shared integration; services via the `promote` workflow → `<service>-dev` app sync |
| `qa` | HA (3 replicas, PDBs, anti-affinity) | auto-sync, **no prune** (platform); services synced by the `promote` workflow against the `qa` approval gate | Pre-production validation; services via the `promote` workflow → `<service>-qa` app sync |
| `prod` | full HA, real storage | **manual sync** | Production; services via the `version` pin in `services-prod.yaml`, go/no-go |

Sync policies follow ADR-003. Platform-component promotion is gated by the
`promote-test`; services promote by ArgoCD app syncs (dev/qa) and a verified
version bump (prod), and a service PR to its `main` only happens **after** dev
and qa ([docs/workflow.md](docs/workflow.md#services-app-repo-as-source)).

## 3. Component catalog

**17 components + ArgoCD.** Status column is the source of truth
(`planned (Phase N)` until the phase lands;
`deployed` from then on). Chart and image pins are set inside each phase and
live under `infrastructure/<component>/` + `envs/<env>/`.

| Component | Namespace | Upstream chart | Role | Provenance | Status |
| --- | --- | --- | --- | --- | --- |
| cert-manager | `cert-manager` | jetstack/cert-manager | In-cluster TLS issuers | — | **deployed** (Phase 1) |
| Vault | `vault` | hashicorp/vault | Secrets SSOT (KV-v2 + k8s auth) | [infra-vault](https://github.com/sca-templates/infra-vault) | **deployed** (Phase 2) |
| External Secrets | `external-secrets` | external-secrets/external-secrets | Projects Vault KV → native Secrets | — | **deployed** (Phase 3) |
| CloudNativePG | `cloudnative-pg` | cloudnative-pg/cloudnative-pg | PostgreSQL operator | — | **deployed** (Phase 5) |
| Barman Cloud plugin | `cloudnative-pg` | cloudnative-pg/plugin-barman-cloud | CNPG-I backup/WAL archiving plugin (`ObjectStore`) | — | **deployed** (#121) |
| redis-operator | `data` | ot-container-kit/redis-operator | Redis operator | [infra-redis](https://github.com/sca-templates/infra-redis) | **deployed** (Phase 7) |
| Envoy Gateway | `envoy-gateway-system` | gateway-helm (packaged) | Gateway API control plane (dedicated Application) | — | **deployed** (Envoy Gateway migration) |
| Edge (`sca-edge`) | `edge` | Gateway API (Envoy) | Gateway + HTTPRoutes for platform/apps (dedicated Application) | — | **deployed** (Envoy Gateway migration) |
| postgres-app (+ zitadel-db) | `data` | CNPG `Cluster` CRs (raw) | App + Zitadel databases; all 4 envs | [infra-postgres](https://github.com/sca-templates/infra-postgres) | **deployed** (Phase 10 + ADR-004 E1/E4) |
| NATS JetStream | `data` | nats/nats (JetStream) | Event backbone (idle; no Stream/Consumer CRs); optional per env | — | **deployed** (NATS migration C1–C4) |
| NACK | `nats` | nats/nack | JetStream controller (Stream/Consumer CRDs); optional per env | — | **deployed** (NATS migration C1–C4) |
| Redis | `data` | `RedisReplication` CR | Cache | [infra-redis](https://github.com/sca-templates/infra-redis) | **deployed** (Phase 12) |
| Zitadel | `zitadel` | zitadel/zitadel (h2c behind Envoy Gateway TLS) | OIDC IdP (ADR-004 E1/E2); edge via Gateway API | — | **deployed** (E1/E2 validated, Envoy Gateway) |
| kube-prometheus-stack | `observability` | prometheus-community/kube-prometheus-stack | Metrics + Grafana + Alertmanager (M1) | [infra-prometheus](https://github.com/sca-templates/infra-prometheus) | **deployed** (Phase 14 M1; radar M2 #29 planned) |
| Loki | `loki` | grafana-community/loki | Log aggregation | [infra-loki](https://github.com/sca-templates/infra-loki) | **deployed** (Phase 15 M1) |
| Alloy | `observability` | grafana/alloy | Ships pod logs to Loki | — | **deployed** (Phase 15 M2) |
| Tempo | `tempo` | grafana-community/tempo | Distributed tracing (OTLP), monolithic (no Kafka) | [infra-tempo](https://github.com/sca-templates/infra-tempo) | **deployed** (Phase 16) |
| Velero | `velero` | vmware-tanzu/velero | Cluster backup/restore (local: Floci S3) | [infra-velero](https://github.com/sca-templates/infra-velero) | **deployed** (Phase 18) |
| ArgoCD | `argocd` | argoproj/argo-cd (Makefile) | GitOps engine | — | **deployed** (Phase 0.0) |

**Intentional exclusions** (per the restart plan): no Consul in-cluster
(ADR-001; native DNS replaces it), no MinIO, no Unleash, no
KafkaConnect/Debezium, no kafka-ui, no cloud in-cluster. No `latest` tags; this repo builds nothing. **Services are not part
of this catalog** — each service owns its `deploy/` and is registered in
`argocd/services-<env>.yaml`
([docs/onboarding-new-service.md](docs/onboarding-new-service.md)). The cloud
emulator (Floci) is **smoke/CI tooling** for the cluster smoke — including its
**EKS substrate** (emulated EKS k3s + ECR), which boots the full platform on an
EKS-shaped cluster — not a component: no sync-wave, no catalog row
([docs/ci-cd.md](docs/ci-cd.md)).

## 4. Dependency order (sync-waves)

ArgoCD `sync-wave` annotations, integers spaced ≥10 apart. Operators/CRDs
before CRs; Vault before ESO syncs; datastores before consumers.

| Wave | Content |
| --- | --- |
| -30 | Root Application per env |
| -20 | ApplicationSet, namespaces, cert-manager (+CRDs) |
| -10 | Pure operators/CRDs: external-secrets, cloudnative-pg, redis-operator |
| 0 | Vault |
| 10 | Vault seeded by `bootstrap/seed-vault.sh` after pod `Running` (CI/manual, not an ArgoCD hook) |
| 10 | plugin-barman-cloud (CNPG-I backup plugin, after the operator at -10 and before datastores at 40) |
| 20 | Envoy Gateway (`envoy-gateway-<env>`) |
| 21 | Edge Gateway API (`edge-<env>`) |
| 40 | Datastores: postgres-app, zitadel-db (CNPG), nats (JetStream), redis CRs |
| 50 | Consumers: zitadel (after `zitadel-db` at 40); nack (JetStream controller, after `nats` at 40) |
| 60 | Observability: kube-prometheus-stack, loki, tempo |
| 60 | Service apps (registry `services-<env>.yaml`) — consumers of the catalog, wave set per service |
| 70 | Alloy (pod-log shipper, after Loki at 60) |
| 80 | Velero (local: Floci S3) |

Platform Applications are not children of a root app, so `sync-wave` orders
resources **inside one Application**; cross-Application waves are best-effort and
the components must tolerate retries. The normative map with rationale lives in
`docs/architecture.md`.

## 5. Image policy (strict)

Infrastructure uses **official upstream images pinned by version**. This repo
builds nothing. No floating tags, no `latest`, ever — enforced by the CI pin
guards ([docs/security.md](docs/security.md)).

## 6. Commands

| Command | What it does |
| --- | --- |
| `make prereqs` | Install pinned kubectl/helm into `~/.local/bin` (idempotent, sha256-verified; docker required for the Floci emulator) — `bootstrap/sca.sh prerrequisites` |
| `make doctor` | Read-only platform health check (toolchain, PATH, docker, cluster, ArgoCD apps, `.env` seam, git source) |
| `make install-cli` | Symlink `bootstrap/sca.sh` → `~/.local/bin/sca` for direct `sca prereqs` / `sca doctor` / `sca version` |
| `make bootstrap` | Install ArgoCD + seed the catalog wiring (`apps-`/dedicated apps) and the root Application (services registry) for `$ENV` |
| `make status` | Cluster, ArgoCD apps and pod health overview |
| `make validate` | Static suite + live cluster checks |
| `make validate-static` | Static suite only: markdownlint, yamllint, YAML parse, `bash -n` |
| `make cloud-up` | Start the cloud emulator (Floci) and publish it into the cluster — dev/CI tooling, not a component |
| `make cloud-down` | Stop the cloud emulator and unpublish it from the cluster |
| `make cloud-status` | Report cloud-emulator reachability (host edge + in-cluster Service) |
| `make eks-up` | Start Floci in EKS mode: create the emulated EKS cluster (k3s) and point kubectl at it — the only local cluster substrate (dev/CI tooling, not a component) |
| `make eks-hosts` | WSL2 only: map the emulated ECR hostname to `127.0.0.1` in `/etc/hosts` (sudo; re-run after a WSL restart) |
| `make eks-down` | Delete the emulated EKS cluster, IAM user and kubeconfig context |
| `make eks-status` | Report the emulated EKS cluster status, its nodes and the CNI substrate |
| `make cni-up` | Install the bootstrap-managed Calico + WireGuard + kube-proxy substrate in the emulated EKS cluster (dev/CI tooling, not a component) |
| `make cni-down` | Remove the bootstrap-managed CNI resources from the emulated EKS cluster |
| `make cni-status` | Report bootstrap-managed CNI DaemonSets, WireGuard config and node keys |
| `make port-forward APP=<name>` | Reach a platform UI/API locally (argocd, vault, zitadel, grafana, prometheus, …) |
| `make clean` | Remove local state (`.env`, `.secrets/`, generated artifacts) |

The Makefile is a **thin wrapper**: after bootstrap, deployments happen
exclusively via `git push` → ArgoCD.

**OS support**: Linux (any distro) and macOS for the toolchain; **Windows is
only supported via WSL2** (this platform is POSIX — no native Windows shell
support; `sca` fails fast with a pointer to WSL2).

## 7. Conventions (strict)

- English only: content, commits, PR descriptions.
- Conventional commits: `feat(platform): …`, `feat(vault): …`,
  `docs(readme): …`.
- **Changes land via reviewed PRs.** A component often ships as a single PR,
  but the number of PRs and commits is a judgment call driven by the change —
  the work is dynamic and grouping is not a rule. A blocked change rolls back
  rather than being patched forward with `fix` chains; nothing is deployed by
  hand after `make bootstrap`.
- Changes land through PRs (initial population excepted, straight to `main`).
- **Git writes are the user's, including AI agents**: do not `git commit`,
  `git push`, reset, amend or stage anything on your own. Draft commits/messages
  only; ask before any git mutation. The user commits and pushes (see §7.1).
- **Never commit** `.env`, `.secrets/`, kubeconfigs, unseal keys, tokens,
  dumps. Vault is the secrets SSOT; `.secrets/` lives only on disk.
- Shared values changed must be mirrored across all `envs/<env>/<c>.yaml`.
- Respect sync-waves: a new component gets a wave ≥10 apart from its
  dependencies.
- From Phase 1, the commit that lands a component also updates
  `docs/roadmap.md` (Work Log row) and `docs/architecture.md` (Status,
  deviations log) / `docs/status.md`. Docs are updated as components land.
  The roadmap is tracked on the GitHub Projects board, Milestones and Issues
  and linked from `docs/roadmap.md`.
- Consult the sca-docs notes below before touching topology, ports or networks.

### 7.1 AI agent workflow

- **Commands are the user's**: AI agents provide commands for the user to run
  and analyze the output the user pastes back. Do not run cluster, smoke,
  validation or other token-heavy commands unless the user explicitly asks;
  read-only file inspection and already-captured logs are fine.
- **No git writes**: the rule in §7 applies to AI agents without exception.
  Never commit, push, stage, reset or amend; draft messages only and ask before
  any git mutation.
- **Stop and ask when unsure**: if the request is ambiguous, a tradeoff is
  unresolved, or an action could change gates/topology, present the options and
  wait for the user's decision; do not assume.
- **Plan mode is read-only**: while planning, inspect and propose only; no file
  edits, shell mutations or cluster operations until the user approves.
- **Respect the requested scope**: answer production questions with production
  facts and defer smoke/CI topics until asked; do not broaden the task with
  adjacent work.
- **Do not gold-plate gates**: the cluster smoke is the minimum sufficient
  correctness gate, not a production simulator. Do not add coverage, relax
  gates or spend time/tokens on low-payoff optimizations (for example a 1–6
  minute saving that needs new infrastructure) unless the user asks.

## 8. Documentation to consult (always)

Fetch from the [sca-docs](https://github.com/sca-templates/sca-docs) vault
(raw URLs, no local checkout assumed):

- `00-ecosystem/platform-overview.md` — ecosystem vision
- `00-ecosystem/conventions.md` — naming, links, catalogs
- `06-decisions/adr-001` … `adr-007` — locked architecture decisions
  (ADR-001 no in-cluster Consul, ADR-003 sync policies)
- `04-infrastructure/<component>.md` — per-component canonical notes

Base URL: `https://raw.githubusercontent.com/sca-templates/sca-docs/main/<path>`

## 9. Troubleshooting quick refs

| Symptom | Probable cause | Fix |
| --- | --- | --- |
| ArgoCD app `OutOfSync` | Drift or failed sync-wave | `kubectl get application <name> -n argocd`; check `status.conditions`; sync manually if prod |
| ExternalSecret `SecretSyncedError` | Vault path missing or k8s-auth role wrong | Check `ClusterSecretStore vault` Ready; verify path under `secret/<service>/<env>`; re-run `bootstrap/seed-vault.sh` (local) |
| Pods CrashLoopBackOff after a wave bump | Dependency started before its datastore/operator | Re-check wave assignment; consumers must be ≥10 above their dependency |
| `smoke COMPONENT=cni` fails | Calico/kube-proxy substrate did not converge on the Floci node | `make cni-status`; check `calico-node`/`kube-proxy` in `kube-system`, `FelixConfiguration/default` and node WireGuard annotations; revert D3 + `make eks-down` for rollback, do not flip dataplanes in place |
| EKS node OOM | Host RAM exhausted | Stop the Compose stack before bootstrapping; 1-replica local profile |
| EKS smoke: ECR hostname does not resolve | WSL2 does not resolve `*.localhost` | `make eks-hosts` (sudo; re-run after a WSL restart); Linux/macOS/CI resolve it natively |
| `ImagePullBackOff` | Bad pin or unreachable registry | Verify the pinned tag exists upstream; check node images; never float `latest` |
| ESO wedge (local) | Old long-refresh pattern | Do not restart ESO by hand; short refresh (~5 min) prevents recurrence |
| Cloud smoke fails / no endpoint | Emulator not up, or wrong Docker network | `make cloud-status`; `make cloud-up` (needs the cluster up); check `Service/floci` + EndpointSlice in ns `cloud` |

Full runbooks live in `docs/workflow.md`.

<!-- CODEGRAPH_START -->
## CodeGraph

In repositories indexed by CodeGraph (a `.codegraph/` directory exists at the repo root), reach for it BEFORE grep/find or reading files when you need to understand or locate code:

- **MCP tool** (when available): `codegraph_explore` answers most code questions in one call — the relevant symbols' verbatim source plus the call paths between them, including dynamic-dispatch hops grep can't follow. Name a file or symbol in the query to read its current line-numbered source. If it's listed but deferred, load it by name via tool search.
- **Shell** (always works): `codegraph explore "<symbol names or question>"` prints the same output.

If there is no `.codegraph/` directory, skip CodeGraph entirely — indexing is the user's decision.
<!-- CODEGRAPH_END -->
