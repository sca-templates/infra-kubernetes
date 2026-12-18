---
name: platform-lifecycle
description: Bootstrap, validate and troubleshoot the sca Kubernetes platform (Floci emulated EKS + ArgoCD app-of-apps). Use when the user asks to run prereqs/eks-up/bootstrap/status/validate, add a component to the platform, inspect ArgoCD sync health, or fix OutOfSync apps, ExternalSecret failures or CrashLoopBackOff after a sync-wave change.
---

# Platform lifecycle

End-to-end bootstrap (local environment):

1. `make prereqs` — install pinned kubectl/helm into `~/.local/bin` (idempotent; docker required for the Floci emulator).
2. `make eks-up` — boot the Floci emulated EKS substrate (a real single-node k3s node + ECR) and point kubectl at it.
3. `make bootstrap` — install ArgoCD, seed the catalog wiring
   (`argocd/apps-${ENV}.yaml` ApplicationSet and the dedicated edge/gateway Applications defined in `docs/architecture.md`) with
   `{{GIT_REPO_URL}}`/`{{GIT_TARGET_BRANCH}}` resolved host-side, then apply the
   root Application (`argocd/root-app-${ENV}.yaml`, `dev`/`qa`/`prod` only).
   ArgoCD syncs every component in sync-wave order. Watch with `make status`.

After bootstrap, changes deploy exclusively via `git push` — never
`kubectl apply` by hand. **Docs are the source of truth from Phase 1**: read
`docs/status.md` and `docs/architecture.md` before any platform work.

## How to add a component (checklist)

> Two different flows: **platform components** (catalog, centralized, below)
> versus **services** (app-repo-as-source: the service owns its `deploy/` in
> its own repo and is registered in `argocd/services-<env>.yaml`, with no
> `envs/local` — see `docs/onboarding-new-service.md`). This checklist is for
> platform components.

The docs define the target state — read them first:

1. Read `docs/architecture.md` (catalog, sync-waves, deviations log),
   `docs/roadmap.md` (the 18-phase plan + per-component gate) and
   `docs/onboarding-new-service.md` (add checklist). `docs/status.md` tells
   you what is actually deployed today.
2. Create `infrastructure/<name>/` with `README.md` (purpose, upstream chart,
   provenance links) and `values-base.yaml` (cross-env defaults).
3. Add per-env overlays: `envs/local/<name>.yaml`, `envs/dev/…`, `envs/qa/…`,
   `envs/prod/…` (all four, even if an empty-stub with a comment).
4. Add one element to the list generator of **every** `argocd/apps-<env>.yaml`
   that must run the component: `{ name, namespace, chartRepo, chart,
   targetRevision, wave, path }`.
5. Assign a `sync-wave` ≥10 apart from neighbors; operators/CRDs before CRs,
   Vault before ESO consumers, datastores before their consumers (see
   `docs/architecture.md`).
6. If it needs secrets: seed the Vault path `secret/<service>/<env>` in
   `bootstrap/seed-vault.sh` and add an `ExternalSecret` in the component dir.
7. Validate: `make validate-static`, then on a fresh cluster
   `make eks-up && make bootstrap` and confirm the new Application is
   Synced/Healthy.
8. Update the docs in the **same commit**: append the roadmap Work Log row in
   `docs/roadmap.md`, flip the component's Status column to `deployed` in
   `docs/architecture.md`, and note any deviation. Docs are updated as
   components land; link the phase to its GitHub issue/milestone.

## Health checks (plain kubectl + helm mental model; no rollouts CLI)

- `kubectl get applications -n argocd` — every app `Synced` / `Healthy`.
- `kubectl get pods -A` — no `CrashLoopBackOff` / `ImagePullBackOff`.
- `kubectl get externalsecret -A` — every one `Ready` / `SecretSynced`.
- `helm list -A` — releases deployed at the pinned revisions.
- Per component: `kubectl -n <ns> get pods` and the component table in
  `docs/architecture.md` for namespaces.

## Troubleshooting

Mirrors `AGENTS.md` §9 and `docs/workflow.md`:

- App `OutOfSync`: drift or failed wave — inspect
  `kubectl get application <name> -n argocd -o yaml` `status.conditions`;
  sync manually only for prod-style flows.
- ExternalSecret `SecretSyncedError`: Vault path or kubernetes-auth role —
  check `ClusterSecretStore vault` Ready, verify the path under
  `secret/<service>/<env>`, re-run `bootstrap/seed-vault.sh` (local).
- `CrashLoopBackOff` after a wave bump: dependency ordering — consumers must
  be ≥10 above their datastore/operator.
- EKS node OOM: stop the Docker Compose stack first; the `local` profile is
  1-replica minimal by design.
- `ImagePullBackOff`: bad pin or unreachable registry — verify the tag exists
  upstream; never float `latest`.
- ESO wedge (local): do **not** restart ESO by hand; the short
  `refreshInterval` (~5 min) prevents the wedge.

## Armor rules (verbatim)

- **Changes land via reviewed PRs.** A component often ships as a single PR,
  but the number of PRs/commits is a judgment call driven by the change. A
  component that does not turn green **rolls back** — no `fix` chains, no
  ad-hoc `ignoreDifferences`/SSA patches.
- **No global `ServerSideApply`.** Follow the per-application strategy in `docs/architecture.md`.
- **ESO uses a short (`~5 min`) `refreshInterval` in local** — never restart
  ESO by hand.
- **Nothing is deployed by hand after `make bootstrap`** — never `kubectl
  apply` by hand.
