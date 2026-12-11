# Observability Radar

The metrics pipeline and the alerting "radar" for the platform. Status: the
kube-prometheus-stack M1 is deployed (Phase 14); the radar alerts and routing
in this document remain `planned` as M2 (#29). See
[architecture.md](architecture.md) for the sync-wave (60) and
[workflow.md](workflow.md) for the prod deploy window it serves.

The design has no service-mesh golden-signal dependency: the selected Calico +
WireGuard substrate authenticates node-to-node transport but exposes no
per-workload identity or L7 request metrics. Phase 14 M1 therefore scrapes
native component and Kubernetes targets only; Felix/WireGuard metrics remain
substrate telemetry, not workload SLOs. See
[ADR-008](adr/adr-008-cni-native-mtls.md).

## Pipeline

```mermaid
graph LR
    A[Exporters/ServiceMonitors] --> P[kube-prometheus-stack Prometheus]
    P --> R[PrometheusRules]
    R --> G[Grafana]
    P --> AM[Alertmanager]
    AM --> N[Notification channel]
```

- **kube-prometheus-stack** brings Prometheus, Grafana, Alertmanager and the
  `ServiceMonitor`/`PodMonitor`/`PrometheusRule` CRDs. It selects custom objects
  by label, not Helm values: `serviceMonitorSelectorNilUsesHelmValues: false` /
  `ruleSelectorNilUsesHelmValues: false`, so the radar M2 objects will be picked
  up by the `app.kubernetes.io/name` label.
- **Radar ServiceMonitors**: component-level `ServiceMonitor`s (Envoy Gateway, Vault,
  etc.) are designed to feed platform dashboards; the manifests are M2 (#29),
  not part of the deployed M1 stack.
- **Radar PrometheusRules**: the alert set described below, still M2 (#29).

## Radar alerts (as designed)

Severity `info` by design: the radar **flags**, it never pages and never
auto-syncs. Production still requires a human.

| Alert | Fires when | Severity | Action |
| --- | --- | --- | --- |
| `ProdSyncPending` | a prod app is OutOfSync/pending | info | start the deploy-window review |
| `DeploymentWindowOpen` | the prod deploy window is open | info | trigger the human go/no-go, unless tracking issues are present |
| Tracking-issue coalescence | any tracking issue present at window open | info | block the window, resolve first |

Alertmanager routing lives in Vault (`secret/platform/alertmanager`,
`useExistingSecret`), so recipients are fast-lived data editable without a PR
(see [secrets.md](secrets.md) and the [deviations log](architecture.md#deviations-log)).

## Status

- CRDs (`ServiceMonitor`, `PodMonitor`, `PrometheusRule`): deployed and
  `Established` with Phase 14 M1; native `node-exporter` and
  `kube-state-metrics` targets are up.
- Radar YAML manifests: not written yet — they ship with M2 (#29), which
  depends on the CRDs already delivered by M1.
- The `argocd_app_info` metric (from `controller.metrics.enabled` /
  `repoServer.metrics.enabled`) is intended to feed `ProdSyncPending`; those
  flags are part of the ArgoCD install (Phase 0.0), but the rule is M2.
- `make port-forward APP=prometheus|grafana` is the local way to reach the UI;
  Grafana and Alertmanager are also served through the platform edge with `sca-ca` TLS.
