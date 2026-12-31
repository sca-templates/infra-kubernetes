# Observability Radar

The metrics pipeline, component monitors, alerting "radar" and Grafana trace/log
correlation for the platform. Status: kube-prometheus-stack M1 (Phase 14) and M2
(#29) are deployed; see [architecture.md](architecture.md) for the sync-wave
(60) and [workflow.md](workflow.md) for the prod deploy window it serves.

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
    R --> AM[Alertmanager]
    AM --> W[radar-webhook receiver]
    P --> G[Grafana]
    G --> L[Loki]
    G --> T[Tempo]
```

- **kube-prometheus-stack** brings Prometheus, Grafana, Alertmanager and the
  `ServiceMonitor`/`PodMonitor`/`PrometheusRule` CRDs. It selects custom objects
  by label, not Helm values: `serviceMonitorSelectorNilUsesHelmValues: false` /
  `ruleSelectorNilUsesHelmValues: false` /
  `podMonitorSelectorNilUsesHelmValues: false`, so radar objects in
  `infrastructure/kube-prometheus-stack/manifests/` are picked up at wave `10`
  inside the wave-60 Application, after the chart's CRDs at wave `0`.
- **Radar ServiceMonitors/PodMonitors** (verified upstream endpoints, no
  guessing):

| Monitor | Namespace | Target | Port | Prometheus `job` |
| --- | --- | --- | --- | --- |
| `argocd-metrics` | `argocd` | `argocd-application-controller-metrics`, `argocd-repo-server-metrics` | `http-metrics` (8082 / 8084) | `observability/argocd-metrics` |
| `envoy-gateway-metrics` | `envoy-gateway-system` | `Service/envoy-gateway` (`control-plane: envoy-gateway`) | `metrics` (19001) | `observability/envoy-gateway-metrics` |
| `cloudnative-pg` (chart `PodMonitor`) | `cloudnative-pg` | CNPG operator (`monitoring.podMonitorEnabled: true`) | `metrics` | `cloudnative-pg/cnpg-cloudnative-pg` |
| `cnpg-instances` | `data` | `cnpg.io/cluster In [postgres-app, zitadel-db]`, `cnpg.io/podRole: instance` | `metrics` (9187); relabels `cluster` | `observability/cnpg-instances` |
| `cnpg-pooler` | `data` | `cnpg.io/podRole: pooler` | `metrics` (9127); relabels `cluster` | `observability/cnpg-pooler` |
| `redis-operator-metrics` | `data` | `name: redis-operator` | `metrics` (8080) | `observability/redis-operator-metrics` |
| `redis-exporter-metrics` | `data` | `app: redis`, `app.kubernetes.io/component: metrics`, `redis_setup_type: replication`, `role: replication` | `redis-exporter` (9121) | `observability/redis-exporter-metrics` |

  Vault is intentionally **not** monitored yet: its metrics listener requires an
  unauthenticated metrics listener or a token-bearing scrape ConfigMap/Secret,
  so enabling it is an explicit opt-in (documented decision, not an implicit
  credential in git). CNPG `Cluster` CRs are untouched: CNPG 1.30 deprecated
  `spec.monitoring.enablePodMonitor`, so instances are scraped by the
  hand-written `PodMonitor` above.

Every radar monitor pins the Prometheus `job` label in the table above via
endpoint `relabelings` (or `monitoring.podMonitorRelabelings` for the CNPG chart)
instead of relying on `prometheus-operator` defaults (Service name for a
`ServiceMonitor`, `<namespace>/<podmonitor-name>` for a `PodMonitor`); rationale
in the [Deviations log](architecture.md#deviations-log). Because `REVOKE … FROM
PUBLIC` removes default database `CONNECT`, the wave-40 `role-bootstrap` Jobs
explicitly grant `CONNECT` to `cnpg_metrics_exporter` so instance SQL metrics
can connect to `postgres-app` and `zitadel-db`.

## Radar alerts (as designed)

Severity `info` by design: the radar **flags**, it never pages and never
auto-syncs. Production still requires a human. `PrometheusRule/sca-radar` in
`observability` carries:

| Alert | Fires when | Severity | Action |
| --- | --- | --- | --- |
| `ProdSyncPending` | `argocd_app_info{name=~".*-prod",sync_status!="Synced"} == 1` for `5m` | info | start the deploy-window review |
| `RadarCanary` | `vector(1)` (always firing) | info | canary for rule evaluation and webhook routing; distinct from the chart's `Watchdog` (`severity: none`) |
| `PostgresRestoreJobFailed` | `kube_job_status_failed{namespace="db-restore-test",job_name=~"postgres-restore-verify-.*"} > 0` | info | check the monthly restore verification logs; see [restore.md](restore.md) |
| `PostgresRestoreOverdue` | >32 days since `kube_cronjob_status_last_schedule_time` for `db-restore-test/postgres-restore-verify` | info | check CronJob suspension, schedule and kube-state-metrics |
| `PostgresRestoreRtoExceeded` | measured monthly restore RTO > `7200s` (`sca:postgres_restore_rto_seconds:max`) | info | investigate object-store transfer and CNPG bootstrap timings |

The recording rule `sca:postgres_restore_rto_seconds:max` derives the RTO from
`kube_job_status_completion_time - kube_job_status_start_time`
(kube-state-metrics), so no Pushgateway is needed. The monthly Job also writes
`sca.io/restore-rto-seconds` and `sca.io/restore-result` annotations for a
filtered `kubectl get job` report.

`DeploymentWindowOpen` (window schedule) and tracking-issue coalescence (window
block) are **future contracts**, not implemented in M2: they need a deploy-window
source and the tracking-issue API. Alertmanager keeps root `receiver: noop` and
routes `radar="true"` to `radar-webhook` with `group_wait: 0s`. The config is
stored in Vault (`secret/platform/alertmanager`, `useExistingSecret`), so
recipients are fast-lived data editable without a PR (see
[secrets.md](secrets.md) and the [deviations log](architecture.md#deviations-log)).

**Webhook contract:** `radar-webhook` POSTs Alertmanager's standard JSON payload
(`alerts[].labels.alertname`, `status`, `startsAt`, `annotations`) to the
configured URL. `bootstrap/seed-vault.sh` seeds the idempotent example only on
`local`, where `bootstrap/smoke-kube-prometheus-stack.sh` deploys a temporary
`radar-receiver` sink (`nginxinc/nginx-unprivileged:1.27-alpine`, port 8080) in
`observability` (loopback `proxy_pass` to a `127.0.0.1:18080` `return 200` server
so nginx reads `$request_body`), asserts `RadarCanary` arrives in its access
log and cleans it up on exit. Alertmanager `/api/v2/status` redacts webhook URLs
to `<secret>`, so the smoke checks `noop`/`radar-webhook` in `/api/v2/status` and
the webhook URL in the projected `alertmanager-sca` Secret `alertmanager.yaml`
(see the [deviations log](architecture.md#deviations-log)). `dev`/`qa`/`prod`
provision their external receiver URL out of band in Vault; `SEED_ROTATE=1`
must never be used against those paths.

## PostgreSQL alerts

Unlike the radar, these alerts ask for action: `critical` means data or service
at risk now, `warning` means it will be if nobody looks. Each one links to its
section in the [runbook](runbooks/postgres.md).

| Topic | Warning | Critical |
| --- | --- | --- |
| Primary | — | none reported for 2 min |
| Disk (data and WAL) | 70% | 85% |
| WAL archiving | last attempt failed | nothing archived for 15 min with WAL waiting |
| Base backup | over 36 h old, or the last one failed | over 72 h old, or none in the first 26 h |
| Replication (`qa`/`prod`) | 30 s behind, or not streaming | 5 min behind |
| Connections | 70% of `max_connections` | 90% |
| Transactions | active 15 min, or idle 5 min | — |
| Transaction ID age | 1,000 million | 1,500 million |
| Audit (Loki) | DDL or GRANT by an unexpected user | role created outside Vault and the operator |

The metric rules are in `PrometheusRule/sca-postgres`. The audit rules are in
[`loki-rules.yaml`](../infrastructure/loki/manifests/loki-rules.yaml), evaluated
by the Loki ruler over the `pgaudit` lines that Alloy ships, and sent to the same
Alertmanager.

Alertmanager routes `component="postgres"` to `radar-webhook`, grouped by cluster
and topic, repeated every 4 h. A critical silences the warnings of its own
topic, and a missing primary silences the rest of that cluster.

**Existing environments do not get this route by themselves.** The Alertmanager
config lives in Vault and `bootstrap/seed-vault.sh` never overwrites it. Copy the
new route and inhibit rules from
[`alertmanager.config.example.yaml`](../infrastructure/kube-prometheus-stack/alertmanager.config.example.yaml)
into `secret/platform/alertmanager` by hand; until then the alerts are visible
in Prometheus but reach nobody.

`bootstrap/test-alert-rules.sh` runs in CI: every metric alert has a case that
makes it fire, and the audit rules run on a real Loki. The smoke also checks on
the cluster that the metrics the rules use exist, and creates a role by hand to
follow one alert from the database to the webhook. The disk alerts have only
been unit-tested, because `local` does not expose volume metrics.

Grafana provisions two dashboards from ConfigMaps: the official
**CloudNativePG** one (vendored, do not edit) and **PostgreSQL operations**, with
connections, WAL, backup age, pooler, slow queries (over 500 ms, never with bind
values) and the audit trail.

## Grafana correlation

`grafana.sidecar.datasources.exemplarTraceIdDestinations` links Prometheus
exemplars with `trace_id` to Tempo (`uid: tempo`). `grafana.additionalDataSources`
provisions:

- **Loki** (`uid: loki`, `http://loki.loki.svc.cluster.local:3100`) with
  `derivedFields` matching `traceID=(\w+)` → Tempo link (`$${__value.raw}` in
  Helm values, escaped for Grafana provisioning).
- **Tempo** (`uid: tempo`, `http://tempo.tempo.svc.cluster.local:3200`) with
  `tracesToLogsV2` → Loki, `filterByTraceID: true`, ±5m window, tag mapping
  `service.name` → `app` and `k8s.namespace.name` → `namespace`.

**Application contract:** apps emit `traceID=<32-hex>` in log lines and align
`service.name` with `app.kubernetes.io/name`; Alloy ships pod logs with the
`app`/`namespace` labels ([infrastructure/alloy/values-base.yaml](../infrastructure/alloy/values-base.yaml))
and does not inject `traceID`. The smoke sends an OTLP trace via `telemetrygen`,
extracts its `traceID` from Tempo `/api/search`, emits a labelled log carrying
that ID, and verifies both the log (Loki) and the trace (Tempo) through Grafana's
datasource proxy (matching `trace_id` in base64, Tempo's `jsonpb` encoding, not
hex).

## Status

- CRDs (`ServiceMonitor`, `PodMonitor`, `PrometheusRule`): deployed and
  `Established` with Phase 14 M1; native `node-exporter` and
  `kube-state-metrics` targets are up.
- Radar rules, Alertmanager routing and component monitors: deployed with M2
  (#29); `make smoke COMPONENT=kube-prometheus-stack` validates rule evaluation,
  webhook delivery, monitor scrapes and trace/log correlation.
- `argocd_app_info` (from `controller.metrics.enabled` /
  `repoServer.metrics.enabled` in `argocd/install-values.yaml`) feeds
  `ProdSyncPending`.
- `make port-forward APP=prometheus|grafana` is the local way to reach the UI;
  Grafana and Alertmanager are also served through the platform edge with `sca-ca` TLS.
