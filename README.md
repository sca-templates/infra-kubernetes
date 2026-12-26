# infra-kubernetes

[![OpenSSF Best Practices](https://www.bestpractices.dev/projects/14423/badge)](https://www.bestpractices.dev/projects/14423)
[![Validate](https://github.com/sca-templates/infra-kubernetes/actions/workflows/validate.yml/badge.svg)](https://github.com/sca-templates/infra-kubernetes/actions/workflows/validate.yml)
[![Security](https://github.com/sca-templates/infra-kubernetes/actions/workflows/security.yml/badge.svg)](https://github.com/sca-templates/infra-kubernetes/actions/workflows/security.yml)
[![CodeQL](https://github.com/sca-templates/infra-kubernetes/actions/workflows/codeql.yml/badge.svg)](https://github.com/sca-templates/infra-kubernetes/actions/workflows/codeql.yml)
[![Release](https://github.com/sca-templates/infra-kubernetes/actions/workflows/release.yml/badge.svg)](https://github.com/sca-templates/infra-kubernetes/actions/workflows/release.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

Portable GitOps source of truth for the `sca` infrastructure platform on
Kubernetes. ArgoCD reconciles this repository; **nothing is deployed by hand**.
This is a clean restart after the previous `infra-kubernetes` churned in
`fix(...)` commits — one component, one commit, one reviewed gate per phase.
ArgoCD is deployed (Phase 0); cert-manager (Phase 1), Vault (Phase 2),
external-secrets (Phase 3), cloudnative-pg
(Phase 5), redis-operator (Phase 7), Envoy Gateway + Edge (Gateway API),
postgres-app/zitadel-db (Phase 10 + ADR-004), Redis (Phase 12), Zitadel
(ADR-004; edge via Envoy Gateway), NATS + NACK (the ADR-005 event backbone; idle) and
Velero (Phase 18) are deployed; the four observability components (Phases
14-16) are `planned`. The delivery plan lives in
[docs/roadmap.md](docs/roadmap.md) and what is actually deployed lives in
[docs/status.md](docs/status.md).

## Quick Start (local)

```bash
make prereqs
make eks-up
make bootstrap
make status
```

- `make prereqs` installs pinned, checksum-verified kubectl/helm into
  `~/.local/bin` (idempotent; docker is required for the Floci emulator).
- `make eks-up` starts Floci in EKS mode — the emulated EKS substrate (a real
  single-node k3s container + ECR), the only local cluster target. It writes
  throwaway IAM credentials to `.secrets/eks-admin.env`; the Makefile loads
  them automatically so later targets can authenticate.
- On WSL2, `*.localhost` does not resolve: run `make eks-hosts` once per WSL
  restart (it maps the emulated ECR hostname to `127.0.0.1` in `/etc/hosts` and
  needs sudo). Linux/macOS/CI resolve it natively, and a real ECR registry uses
  DNS — no hosts entry is needed there.
- `make bootstrap` installs ArgoCD, seeds the platform catalog wiring
  (`argocd/apps-<env>.yaml`, the optional `argocd/messaging-<env>.yaml`, dedicated
  `envoy-gateway-<env>`, `edge-<env>`, `postgres-app-<env>`,
  `redis-<env>` and `zitadel-<env>` Applications) and applies the
  environment root Application (services registry). `GIT_REPO_URL` comes from
  `.env` (see `.env.example`); a live URL is a Phase 1 requirement. In `local`
  the component Applications can reconcile a fully-local in-cluster git serve
  (`make local-git-up`) instead of GitHub — see [docs/ci-cd.md](docs/ci-cd.md).
- From then on, changes land via git push → ArgoCD reconcile.

Before opening a pull request, run the validation suite
(`make validate-static`, or `make validate` with a live cluster):
each check is invocable via its own standard CLI (markdownlint-cli2,
yamllint, `bash -n`, kubeconform, helm lint, kube-linter, actionlint).
GitHub Actions runs the same suite in CI on every push and pull request
(the `Validate` and `Security` badges above link to the latest runs).

## Environments

| Environment | Profile | ArgoCD sync policy | Substrate |
| --- | --- | --- | --- |
| `local` | Full platform catalog, one replica, minimal | Auto-sync + prune | Floci emulated EKS (**platform-only, no services**) |
| `dev` | Reduced HA | Auto-sync + prune | Kubernetes cluster |
| `qa` | HA, PDBs, anti-affinity | Auto-sync, **no prune** | Kubernetes cluster |
| `prod` | Full HA, real storage | **Manual sync** | Kubernetes cluster |

Select an environment with `ENV=local|dev|qa|prod`. Environment values live
under `envs/<environment>/` (Phase 1 onward); the per-environment component
registry is `argocd/apps-<env>.yaml`. Promotion between environments passes a
`promote-test` on local (see [docs/workflow.md](docs/workflow.md)).

**Services (app-repo-as-source)**: microservices are **not** in this catalog —
each service owns its manifests (`deploy/`) in its own repository; dev/qa
deploy when the service's `promote` workflow syncs the environment's ArgoCD
Application to a selected commit (scoped ArgoCD API token — no git refs, no PR),
and prod by bumping the **version tag pin** in `argocd/services-prod.yaml` via a
reviewed `chore(services)` PR (go/no-go; the bot only marks a tag `latest`
after prod adopted it). The feature PR to the service `main` happens after dev
and qa. See
[docs/onboarding-new-service.md](docs/onboarding-new-service.md).

## Platform Components

The catalog is **18 components** plus ArgoCD (including Envoy Gateway and Edge). `local` runs the full set;
`dev`/`qa`/`prod` run the operator/security core, the gateway and Zitadel.
**Currently deployed: ArgoCD (Phase 0), cert-manager (Phase 1), Vault
(Phase 2), external-secrets (Phase 3), cloudnative-pg
(Phase 5), redis-operator (Phase 7), Envoy Gateway + Edge (Gateway API),
postgres-app/zitadel-db (Phase 10 + ADR-004), Redis (Phase 12),
Zitadel (ADR-004 E1/E2, edge via Envoy Gateway), NATS + NACK
(NATS migration C1/C2/C3, idle) and Velero (Phase 18);
the four observability components (Phases 14-16) are `planned`.**
The status column in
[docs/architecture.md](docs/architecture.md) is the source of truth for what is
live.

| Area | Components |
| --- | --- |
| Security and identity | cert-manager (deployed), Vault (deployed), External Secrets Operator (deployed), Zitadel (deployed; edge validated) |
| Edge and mesh | Envoy Gateway (deployed), Edge `sca-edge` (deployed, Gateway API) |
| Data | CloudNativePG (deployed), redis-operator (deployed), postgres-app/zitadel-db (deployed), NATS JetStream (deployed, idle), NACK (deployed), Redis (deployed) |
| Observability | kube-prometheus-stack (deployed, Phase 14 M1/M2 radar), Loki (deployed), Alloy (deployed), Tempo (deployed, monolithic) |
| Delivery and resilience | Velero (deployed) |

Velero is **local-only** and uses Floci's S3 emulator; `dev`/`qa`/`prod` will
point Velero at external S3 via Vault/ESO credentials. All images and charts are
pinned to explicit upstream versions — this repository builds no images.
Services use app-repo-as-source (see
[docs/onboarding-new-service.md](docs/onboarding-new-service.md)).
Consul, Unleash, KafkaConnect/Debezium and kafka-ui are intentionally excluded.

## Commands

| Command | Description |
| --- | --- |
| `make prereqs` | Install the pinned local CLI toolchain (kubectl, helm) |
| `make doctor` | Read-only platform health check (toolchain, cluster, ArgoCD apps, seam) |
| `make install-cli` | Symlink `bootstrap/sca.sh` → `~/.local/bin/sca` |
| `make eks-up` | Start Floci in EKS mode: create the emulated EKS cluster and point kubectl at it |
| `make eks-hosts` | WSL2 only: map the emulated ECR hostname to `127.0.0.1` in `/etc/hosts` |
| `make eks-status` | Report the emulated EKS cluster status, its nodes and the CNI substrate |
| `make cni-up` | Install the bootstrap-managed Calico + WireGuard + kube-proxy substrate in the emulated EKS cluster |
| `make cni-down` | Remove the bootstrap-managed CNI resources from the emulated EKS cluster |
| `make cni-status` | Report bootstrap-managed CNI DaemonSets, WireGuard config and node keys |
| `make eks-down` | Delete the emulated EKS cluster, IAM user and kubeconfig context |
| `make bootstrap` | Install ArgoCD, seed the catalog wiring and apply the root Application |
| `make status` | Show nodes, ArgoCD Applications and pod health |
| `make validate-static` | Run Markdown, YAML and shell validation without a cluster |
| `make validate` | Run static validation plus live cluster checks |
| `make smoke COMPONENT=<name>` | Smoke a deployed component against a live cluster |
| `make local-git-up` | Stand up the fully-local git serve (local only) |
| `make local-git-update` | Mirror local HEAD into the local git serve |
| `make local-git-down` | Stop the local git serve |
| `make port-forward APP=<name>` | Reach a platform UI/API locally (argocd, vault, zitadel, grafana, prometheus, …) |
| `make clean` | Remove local state (`.env`, `.secrets/`, generated artifacts) |

The Makefile is a thin wrapper: after bootstrap, deployments happen exclusively
via `git push` → ArgoCD.

## Documentation

This repository ships a complete knowledge base in
[docs/INDEX.md](docs/INDEX.md) — and from Phase 1 onward those docs are the
**source of truth**: architecture, the GitOps workflow, CI/CD, the Vault + ESO
secret strategy, the security posture, the radar alerts, service onboarding, a
glossary and an honest status page with the 18-phase
[roadmap](docs/roadmap.md). Readers new to
Kubernetes start with [docs/kubernetes-basics.md](docs/kubernetes-basics.md).
See [AGENTS.md](AGENTS.md) for the repository guide.

## Repository Rules

- Vault is the secrets source of truth; never commit `.env`, `.secrets/`,
  kubeconfigs, tokens or generated artifacts.
- One component = one commit, one PR, one review. A component that does not
  turn green rolls back — no `fix` chains, no ad-hoc `ignoreDifferences`/SSA
  patches, nothing deployed by hand after bootstrap.
- Sync-waves must preserve operator, datastore and consumer dependencies.
- Content, commits and pull requests are in English.
- No floating image tags or chart versions; pins are enforced by CI
  (`Security` guards). See [docs/security.md](docs/security.md).
- Releases, tags and the `CHANGELOG.md` are automated (release-please) and
  release tags are signed by a dedicated bot key. See
  [docs/versioning.md](docs/versioning.md).

## Agent tooling & MCP servers

This repository is preconfigured for AI coding agents (Claude Code, opencode,
Codex, VS Code) with shared **skills** and a repository **MCP server**.

### What is preconfigured

- **CodeGraph MCP** — a repo-local SQLite graph of this codebase's symbols and
  edges. Query it instead of grepping when you need to understand or locate
  code: `codegraph_explore` returns the relevant symbols' verbatim source plus
  the call paths between them in one call. Indexing is the **user's decision**:
  index with `codegraph init` in this directory (a new index is picked up
  live, no restart). Until a `.codegraph/` directory exists, CodeGraph is
  skipped and normal search tools are used.
- **Skills** — `.claude/skills/` is the shared location: `platform-lifecycle`
  (bootstrap, add-a-component checklist, health checks, troubleshooting and
  the armor rules) and `sca-docs` (documentation conventions). The same files
  are read by Claude Code, opencode (via `skills.paths` in `opencode.jsonc`),
  Codex and VS Code.
- **Slash commands** (opencode) — `.opencode/command/` (`bootstrap`,
  `status`, `validate`, `check`) wrap the Makefile targets for quick
  invocation inside the agent.
- **VSCode tasks** — `.vscode/tasks.json` exposes `platform: bootstrap /
  status / validate / validate-static`.

### How each agent discovers the MCP server

- **Claude Code** — reads `.mcp.json` at the repo root (stdio `codegraph
  serve --mcp`) and is granted the `mcp__codegraph__*` permission in
  `.claude/settings.json` (also enabled in the tool's MCP menu).
- **opencode** — reads the `mcp` block in `opencode.jsonc` (`type: "local"`,
  command `["codegraph","serve","--mcp"]`, `enabled: true`). Verify with
  `/mcp` inside opencode.
- **Cross-project servers** (e.g. GitHub) are **not** repo-scoped: they go in
  the **global** opencode config `~/.config/opencode/opencode.json` rather
  than the repo `opencode.jsonc`, so they are available in every project.

### Adding another MCP server

Every server has two config homes — declare it in the agent you use:

Claude Code, `.mcp.json` (repo-scoped; or the global
`~/.claude.json` for all projects) + an allow-rule in `.claude/settings.json`:

```jsonc
// .mcp.json
{
  "mcpServers": {
    "my-server": {
      "type": "stdio",
      "command": "/usr/local/bin/my-server",
      "args": ["--flag"]
    }
  }
}
```

```jsonc
// .claude/settings.json — allow the tool the server exposes
{
  "permissions": {
    "allow": ["mcp__my-server__*"]
  }
}
```

opencode, `opencode.jsonc` (repo) or `~/.config/opencode/opencode.json`
(global):

```jsonc
{
  "mcp": {
    "my-server": {
      "type": "local",            // "local" = stdio; "remote" = URL server
      "command": ["/usr/local/bin/my-server", "--flag"],
      "enabled": true
    }
  }
}
```

Verify with `/mcp` in opencode or the MCP menu in Claude Code; then test a
tool call from the agent.
