# Project: Implement Tempo

Area: Observability · Wave 60 · Environments: local→dev→qa→prod
Depends on: cert-manager (#6); storage is environment-specific (local PVC; object storage for dev/qa/prod TBD).
Project done when: Tempo ingests OTLP traces; a trace is queryable; Grafana shows
traces correlated with logs/metrics.

No natural phases → issues directly under the project.

- [x] Issue #21 · Deploy `grafana-community/tempo`
  Depends on: cert-manager (#6)
  - [x] `infrastructure/tempo/` values-base + overlays for 4 envs
        - [x] envs/local, dev, qa, prod
        - Commits: `feat(tempo): add chart reference and per-env overlays`
  - [x] OTLP ingestion + storage
        Commits: `feat(tempo): otlp ingestion`
  - [x] smoke: send a test trace, query it back
        Commits: `test(tempo): trace query smoke`
        Note: the `local` overlay keeps a `10m` CPU request (`250m` limit)
        because the single-node substrate's request budget is nearly fully
        allocated and the transient smoke Jobs must still schedule. The
        `local` Vault raft-snapshot Job init request is lowered to `10m` for
        the same reason.
  - [x] docs: Work Log row + catalog Status → deployed
        Commits: `docs(tempo): mark deployed`
  Issue done when: test trace round-trips through Tempo.
  Note: #21 lands the monolithic/single-binary profile. Grafana correlation is
  a follow-up (see below), so the project-level "Grafana shows traces
  correlated" criterion is tracked separately.

## Follow-ups

- **Grafana correlation:** deployed with radar M2
  (#29) — Tempo and Loki datasources, `tracesToLogsV2`/derived fields, Prometheus
  exemplars and the app `traceID=<32-hex>` log contract; see
  [observability-radar.md](../observability-radar.md).
- **Distributed profile (`tempo-distributed`):** deferred. Trigger it only on a
  documented need — sustained ingestion around 25–35 MB/s (roughly 55k–80k
  spans/s), memory pressure, multi-zone HA, or independent scaling of
  write/read/backend components. Distributed mode requires Kafka-compatible
  storage plus object storage; the platform uses NATS, not Kafka, so that
  prerequisite must be resolved first.
