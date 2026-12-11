# Project: Implement legacy edge gateway

Area: Edge & Mesh · Wave 20 · Environments: local→dev→qa→prod
Depends on: cert-manager (#6) — TLS for the gateway edge.
Project done when: legacy edge gateway serves a route with TLS via cert-manager; DB-less
config is in git; the dedicated Application has no SSA (`ServerSideApply`: off).

## Milestone M1 — Gateway deployment

M1 done when: pod `Running`, app `Synced`/`Healthy`.

- [x] Issue #13 · Deploy `legacy edge gateway/legacy edge gateway` (DB-less, dedicated Application, no SSA)
  Depends on: cert-manager (#6)
  - [x] `infrastructure/legacy edge gateway/` values-base + overlays for 4 envs
        - [x] envs/local, dev, qa, prod
        - Commits: `feat(legacy edge gateway): add chart reference and per-env overlays`
  - [x] dedicated Application with `syncOptions` SSA disabled
        Commits: `feat(legacy edge gateway): dedicated application without SSA`
  - [x] DB-less config (declarative routes) in git
        Commits: `feat(legacy edge gateway): declarative db-less configuration`
  - [x] smoke: Gateway receives a route + TLS certificate served
        Commits: `test(legacy edge gateway): route and tls smoke`
  - [x] docs: Work Log row + catalog Status → deployed
        Commits: `docs(legacy edge gateway): mark deployed`
  Issue done when: gateway route works + TLS via cert-manager.

No natural further phases → issues stay under M1.

Rollout notes:

- Chart pinned at 3.4.1 (`legacy edge gateway/legacy edge gateway` from `https://charts.konghq.com`) across all
  4 envs, with the gateway image pinned `legacy edge gateway:3.9.4` and the bundled Kubernetes
  Ingress Controller `legacy edge gateway/kubernetes-ingress-controller:3.5.5` (both would
  otherwise float on the chart's `3.9`/`3.5` defaults, which the image policy
  forbids). `fullnameOverride: legacy edge gateway` keeps the Services `edge proxy (historical)` /
  `legacy edge gateway-admin` and runs the gateway + controller as one Deployment (`legacy edge gateway`).
- legacy edge gateway runs **DB-less** (`env.database: off`): no Postgres, no migrations, no
  drift — routing is declared in git and programmed by the Ingress Controller.
- **Dedicated `Application` per env (`legacy edge gateway-<env>`), no `ServerSideApply`.** The
  platform `ApplicationSet` forces `ServerSideApply=true`, which breaks the
  structured-merge diff on legacy edge gateway's flat-schema `configuration.konghq.com` CRDs;
  the dedicated app leaves SSA off and otherwise mirrors the catalog template
  (multi-source: chart + `$values` ref + `infrastructure/legacy edge gateway/manifests`, the
  standard CRD `ignoreDifferences`, per-env sync policy). See
  [architecture.md](../architecture.md#deviations-log).
- `ingressController.installCRDs: false`: the chart's templated CRD copy stays
  off and ArgoCD applies the chart's `crds/` bundle via `--include-crds`
  (enabling it would emit every CRD twice). `certificates.proxy` wires a
  cert-manager leaf `edge proxy (historical)` / `edge proxy (historical)-cert` from the `sca-ca`
  ClusterIssuer (SANs `legacy edge gateway.local` + `localhost`); `certificates.admin` and
  `certificates.cluster` stay off (the admin listener is plaintext and there is
  no hybrid CP/DP pair).
- The declarative route reference (`infrastructure/legacy edge gateway/manifests/`) is a
  committed `Ingress` on `ingressClassName: legacy edge gateway` plus a `request-termination`
  `KongPlugin` — a pure echo (no backing workload, no extra image), and the
  pattern service charts follow (`charts/service-template` uses
  `ingress.className: legacy edge gateway`). The admin Service the Ingress names is never
  reached (the plugin terminates the request first).
- Footprint: `local` 1 replica / NodePort 30080/30443 (on the local node the
  ports are reached from the host via a port-forward); `dev` 1 replica / LoadBalancer; `qa`/`prod` 2 replicas /
  LoadBalancer with a PodDisruptionBudget (`maxUnavailable: 1`) and soft
  anti-affinity. The gateway is stateless, so prod differs from qa only by its
  manual sync tier.
- Smoke (`make smoke COMPONENT=legacy edge gateway`): gateway Deployment Ready + DB-less
  (`KONG_DATABASE=off`) + IngressClass `legacy edge gateway` + `configuration.konghq.com` CRDs
  `Established` + the `edge proxy (historical)` Certificate Ready + a TLS request to
  `https://legacy edge gateway.local/demo` returning 200, validated against the `sca-ca` chain.
