# infra-kubernetes Documentation

This is the complete knowledge base for the `sca` platform on Kubernetes. The
aim is that any human **or AI agent** can answer the *what*, the *how* and the
*why* of this repository without leaving it.

**These docs are the source of truth.** From Phase 1 onward, every phase prompt
reads `docs/` first, executes against the gates it defines, and updates
`status.md` and `architecture.md` as each component lands. Prefer the docs over
recollection — every claim here traces to a real file in the repo or to a
documented plan.

Reading order depends on who you are:

| Audience | Start here |
| --- | --- |
| New developer / junior | [README](../README.md) → `kubernetes-basics.md` → `workflow.md` → `glossary.md` |
| Someone new to Kubernetes | `kubernetes-basics.md` (concepts used by this repo, with official links) |
| Platform operator | `architecture.md` → `ci-cd.md` → `security.md` → `versioning.md` → `secrets.md` → `backups.md` → `restore.md` → `observability-radar.md` |
| Onboarding a service | `onboarding-new-service.md` |
| AI agent answering questions | `architecture.md` + `status.md` (both are indexes of truth) |
| Anyone checking current state | `status.md` |

## Prerequisite knowledge

`docs/` teaches the platform *and* the Kubernetes concepts it exercises
(`kubernetes-basics.md` + the glossary). It is **not** a substitute for the
official Kubernetes learning material — a reader entirely new to Kubernetes
should pair it with the linked official docs. Everything beyond that — how this
repository deploys, secret flow, CI/CD, onboarding — is fully self-contained
here.

## Document index

| File | Covers | Key source-of-truth files it references |
| --- | --- | --- |
| [kubernetes-basics.md](kubernetes-basics.md) | K8s concepts exercised by the repo: object model, operators, Helm, GitOps, networking, storage, identity | official kubernetes.io/helm.sh/argo-cd docs + `charts/service-template` |
| [architecture.md](architecture.md) | Layers, component catalog (with status + phase), sync-waves, namespaces, secret flow, environment model, deviations log | `argocd/*`, `envs/*`, `infrastructure/*` (from Phase 1) |
| [status.md](status.md) | Current state, known accepted limitations, intentional exclusions | live cluster + `make status` |
| [roadmap.md](roadmap.md) | The delivery plan index: dependency-graph timeline, shared DoD, project index, global Work Log, and out-of-plan rules; linked to GitHub Projects/Milestones/Issues. Per-project detail lives in [roadmap/](roadmap/), one file per component | GitHub board; [roadmap/](roadmap/) for per-project gates; `docs/status.md` for what is deployed |
| [workflow.md](workflow.md) | GitOps model, change→deploy flow, per-env promotion (platform: promote-test; services: app-repo-as-source ArgoCD syncs), escalation gate, troubleshooting | `argocd/*`, `Makefile` |
| [ci-cd.md](ci-cd.md) | What the shipped GitHub Actions do (thin wrappers over the org `CI-CD-Templates` shared workflows where they fit); cluster-smoke workflow (`pr-cluster.yml`): selective on PRs as a required check, manual dispatch; the cloud-integration smoke (Floci emulator, dev/CI tooling) | `.github/workflows/*.yml`, `Makefile` |
| [versioning.md](versioning.md) | Semver pre-1.0 scheme, release-please flow, signed release tags, CHANGELOG rules | `.github/workflows/release.yml`, `.release-please-*.json`, `.github/release-bot-gpg.pub` |
| [security.md](security.md) | Security controls wired into CI: gitleaks, checkov baseline, pinning guards, settings checklist, leaked-secret runbook | `.github/workflows/security.yml`, `codeql.yml` |
| [secrets.md](secrets.md) | Vault + ESO design, KV path inventory, seed script, short-refresh rationale, per-component secret flow | `bootstrap/seed-vault.sh` |
| [messaging.md](messaging.md) | Messaging contract, NATS/SNS-SQS toggle procedure, service-owned `Stream`/`Consumer` guide, historical Kafka/Strimzi references | `argocd/messaging/<env>/*.yaml`, `secret/messaging/<env>`, [ADR-005](adr/adr-005-kafka-to-nats-jetstream.md) |
| [migration-inventory-phase-a.md](migration-inventory-phase-a.md) | Historical migration inventory: Keycloak/Zitadel (closed E4), Linkerd/CNI and Kafka/Strimzi; checklists stay separated from current status | [ADR-004](adr/adr-004-keycloak-to-zitadel.md), [ADR-005](adr/adr-005-kafka-to-nats-jetstream.md), [ADR-008](adr/adr-008-cni-native-mtls.md), [ADR-009](adr/adr-009-calico-wireguard-fallback.md) |
| [adr/adr-004-keycloak-to-zitadel.md](adr/adr-004-keycloak-to-zitadel.md) | Locked decision and phased plan for the Zitadel migration; E1/E2 validated, E3 closed with no clients, and E4 retired Keycloak | `argocd/zitadel-<env>.yaml`, `infrastructure/zitadel/`, `infrastructure/postgres-app/manifests/zitadel-db-*.yaml`, [status.md](status.md) |
| [zitadel-cutover.md](zitadel-cutover.md) | Historical E3 runbook: per-client migration sheet, dev/qa promotion, prod version-pin gate, validation, rollback and the E4 Keycloak retirement gate | [ADR-004](adr/adr-004-keycloak-to-zitadel.md), [migration-inventory-phase-a.md](migration-inventory-phase-a.md), [workflow.md](workflow.md#services-app-repo-as-source) |
| [backups.md](backups.md) | Three backup layers (Velero, CNPG Barman/PITR, Vault Raft snapshots): schedules, RPO, retention, credentials, Object Lock and EKS Pod Identity, troubleshooting | `envs/*/velero.yaml`, `infrastructure/postgres-app/manifests/`, `infrastructure/vault/backup/manifests/`, `argocd/vault-backup-*.yaml`, `bootstrap/smoke-*.sh` |
| [restore.md](restore.md) | PostgreSQL restore and RTO runbook: monthly verification CronJob, filtered compact report, radar rules, disaster recovery procedure, Object Lock verification | `infrastructure/postgres-app/manifests/restore-verification-*.yaml`, `infrastructure/kube-prometheus-stack/manifests/radar-rules.yaml`, `bootstrap/smoke-postgres-app.sh` |
| [runbooks/postgres.md](runbooks/postgres.md) | What to do for each PostgreSQL alert: primary down, disk full, WAL and backups, connections, compromised credential, zone loss | `infrastructure/kube-prometheus-stack/manifests/postgres-rules.yaml`, `infrastructure/loki/manifests/loki-rules.yaml` |
| [labels.md](labels.md) | Label model: structural grouping lives in board fields (`Domain`/`Wave`/`Status`), labels stay flat and cross-cutting; the only labels that exist | Kubernetes Planning board; `.github/ISSUE_TEMPLATE/*.yml` |
| [observability-radar.md](observability-radar.md) | Metrics pipeline, component monitors, radar alerts and Grafana trace/log correlation (Phase 14 M1/M2, #29) | roadmap in `roadmap.md` |
| [onboarding-new-service.md](onboarding-new-service.md) | Step-by-step to add a new microservice (app-repo-as-source): dev/qa promote by ArgoCD syncs, prod by a version-tag pin bump | `charts/service-template`, `argocd/services-<env>.yaml` |
| [glossary.md](glossary.md) | Every term and component name explained in one place | — |

## Conventions of this documentation

- **Reference-and-explain.** Every document points at the real files
  ("source of truth") and explains them with short excerpts. It deliberately
  does not copy entire manifests: duplication is what caused the historical
  drift between documentation and repository.
- **Truth over aspiration.** The documents describe what the repository
  contains today. Components that are planned but not deployed are explicitly
  marked `planned (Phase N)` in `architecture.md`, `roadmap.md` and
  `status.md`, never silently listed as existing.
- **Docs move with their component.** The commit that lands a component also
  updates `architecture.md` (Status column, deviations log), `roadmap.md`
  (Work Log row) and `status.md`. A doc that says one thing while the repo
  does another is a bug to fix in the same PR.
- **Runbooks** are imperative and safe to copy-paste.
- Content, commits and pull requests are in English (repository rule).
