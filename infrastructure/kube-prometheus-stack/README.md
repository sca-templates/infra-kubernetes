# kube-prometheus-stack

Metrics, dashboards, Alertmanager and the observability radar for the `sca` platform. The component owns the `observability` namespace and is installed by the per-environment ApplicationSet at wave `60`, after the platform operators and datastores.

The upstream chart is `prometheus-community/kube-prometheus-stack`. The version pin lives in `argocd/apps-<env>.yaml` (`targetRevision`); this directory carries shared values, environment overlays and radar manifests only.

| Environment | Prometheus | Alertmanager | Grafana | Storage | Profile |
| --- | --- | --- | --- | --- | --- |
| `local` | 1 | 1 | 1 | 2Gi `local-path` | single-node Floci EKS, minimal resources, optional scrapes off |
| `dev` | 1 | 1 | 1 | 5Gi default class | reduced footprint, shared integration |
| `qa` | 2 | 3 | 2 | 10Gi default class | HA with PDBs and preferred anti-affinity |
| `prod` | 2 | 3 | 3 | 20Gi default class | full HA with PDBs and preferred anti-affinity |

Prometheus selects all `ServiceMonitor`, `PodMonitor`, `PrometheusRule`, `Probe` and `ScrapeConfig` objects in the cluster. Native Kubernetes/component targets plus the M2 radar monitors (ArgoCD, Envoy Gateway, CNPG operator + instances, Redis operator + exporter) are in scope; mesh golden signals remain excluded by ADR-008/ADR-009. The radar design, rules and routing contract live in [docs/observability-radar.md](../../docs/observability-radar.md).

Alertmanager uses an existing Secret (`alertmanager-sca`) projected by ESO from Vault `secret/platform/alertmanager` (`config`). The root `noop` receiver swallows non-radar alerts; `radar="true"` alerts route to `radar-webhook`. `local`/CI seeds the example with a webhook URL pointing at the ephemeral in-cluster sink created by `bootstrap/smoke-kube-prometheus-stack.sh`; `dev`/`qa`/`prod` provision their external webhook URL out of band in Vault (never rotate with `SEED_ROTATE=1`). Grafana admin credentials come from `secret/grafana/admin`. Both secrets and the edge TLS (Gateway API/HTTPRoute, `grafana.local`, `alertmanager.local`) are projected from `manifests/`.

Grafana provisions Loki (`uid: loki`) and Tempo (`uid: tempo`) datasources alongside the chart's Prometheus/Alertmanager ones: `tracesToLogsV2`, Loki `derivedFields` on `traceID=<hex>` and Prometheus `exemplarTraceIdDestinations` (`trace_id`). Alloy supplies the `app`/`namespace` log labels; applications emit `traceID=<32-hex>` in their log lines.

Official upstream images are pinned by version in `values-base.yaml`; this repository builds nothing and uses no floating tags. The CRD upgrade job and the Grafana test framework are disabled to avoid `latest` images and test-only hooks in GitOps syncs. Operator webhook certificates are issued by cert-manager, so the chart's short-lived certgen Jobs are disabled to prevent ArgoCD drift.
