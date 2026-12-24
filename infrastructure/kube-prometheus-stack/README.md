# kube-prometheus-stack

Metrics, dashboards and Alertmanager for the `sca` platform. The component owns the `observability` namespace and is installed by the per-environment ApplicationSet at wave `60`, after the platform operators and datastores.

The upstream chart is `prometheus-community/kube-prometheus-stack`. The version pin lives in `argocd/apps-<env>.yaml` (`targetRevision`); this directory carries shared values and environment overlays only.

| Environment | Prometheus | Alertmanager | Grafana | Storage | Profile |
| --- | --- | --- | --- | --- | --- |
| `local` | 1 | 1 | 1 | 2Gi `local-path` | single-node Floci EKS, minimal resources, optional scrapes off |
| `dev` | 1 | 1 | 1 | 5Gi default class | reduced footprint, shared integration |
| `qa` | 2 | 3 | 2 | 10Gi default class | HA with PDBs and preferred anti-affinity |
| `prod` | 2 | 3 | 3 | 20Gi default class | full HA with PDBs and preferred anti-affinity |

Prometheus selects all `ServiceMonitor`, `PodMonitor`, `PrometheusRule`, `Probe` and `ScrapeConfig` objects in the cluster. Native Kubernetes/component targets are in scope; mesh golden signals remain excluded by ADR-008/ADR-009. The service-level radar (including `DeploymentWindowOpen` and tracking-issue coalescence) is tracked in issue #29.

Alertmanager ships with a no-op receiver in `secret/platform/alertmanager`; real routing is follow-up work. Grafana admin credentials come from `secret/grafana/admin`. Both secrets and the edge TLS (Gateway API/HTTPRoute, `grafana.local`, `alertmanager.local`) are projected from `manifests/`.

Official upstream images are pinned by version in `values-base.yaml`; this repository builds nothing and uses no floating tags. The CRD upgrade job and the Grafana test framework are disabled to avoid `latest` images and test-only hooks in GitOps syncs. Operator webhook certificates are issued by cert-manager, so the chart's short-lived certgen Jobs are disabled to prevent ArgoCD drift.
