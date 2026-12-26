# Project: Implement kube-prometheus-stack

Area: Observability · Wave 60 · Environments: local→dev→qa→prod
Depends on: cert-manager (#6) for TLS.
Project status: M1 deployed (Phase 14); M2 deployed (issue #29); project done.
See [observability-radar.md](../observability-radar.md).

## Milestone M1 — Stack

M1 done when: Prometheus `ProbablyHealthy`, Grafana reachable, Alertmanager ok.
M1 landed at wave `60` with chart `prometheus-community/kube-prometheus-stack`
`94.2.0`; the local gate is `make smoke COMPONENT=kube-prometheus-stack` green.

- [x] Issue #19 · Deploy `kube-prometheus-stack`
  Depends on: cert-manager (#6)
  - [x] `infrastructure/kube-prometheus-stack/` values-base + overlays 4 envs
        - [x] envs/local, dev, qa, prod
        - Commits: `aa5daf7`
  - [x] alertmanager + Grafana ingress via Gateway API (Envoy Gateway) with TLS
        Commits: `94d9614`
  - [x] smoke: Prometheus target up; Grafana dashboard loads
        Commits: `153991a`, `91c35fa`, `ed17fe7`, `2a1dc21`, `dd7fcbc`
  - [x] docs: Work Log row + catalog Status → deployed
        Commits: `docs(kube-prometheus-stack): mark deployed` (branch/PR)
  Issue done when: Prometheus `ProbablyHealthy` + Grafana reachable.

## Milestone M2 — Radar

M2 done when: radar alert rules evaluated; notifications reach the configured
receiver.

- [x] Issue #29 · Radar alerts + notification routing + Grafana correlation
  - [x] radar alert rules per [observability-radar.md](../observability-radar.md)
        Commits: `feat(kube-prometheus-stack): radar alert rules`
  - [x] route/notification to the configured receiver
        Commits: `feat(kube-prometheus-stack): alert routing`
  - [x] component ServiceMonitors/PodMonitors (ArgoCD, Envoy Gateway, CNPG
        operator + instances, Redis operator + exporter)
        Commits: `feat(kube-prometheus-stack): component monitors`
  - [x] Grafana Loki/Tempo datasources and `traceID` correlation
        Commits: `feat(kube-prometheus-stack): grafana correlation`
  - [x] smoke: alert rule metric evaluates; receiver gets a test notification;
        component monitors up; trace/log correlation through Grafana proxy
        Commits: `test(kube-prometheus-stack): radar alert smoke`
  Issue done when: a radar alert fires and reaches the receiver.
  Commit messages are proposed (not yet committed); live gate is the user's `make smoke COMPONENT=kube-prometheus-stack`.
