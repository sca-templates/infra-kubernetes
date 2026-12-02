# Tempo

Grafana Tempo distributed tracing for the platform catalog.

- Upstream chart: [grafana-community/tempo](https://grafana-community.github.io/helm-charts) (`3.2.1`; image `grafana/tempo:3.1.1`)
- Mode: monolithic single-binary (`-target=all`); no Kafka is required
- Purpose: ingest OTLP traces and make them queryable (Grafana correlation is follow-up, tracked in [#29](https://github.com/sca-templates/infra-kubernetes/issues/29))
- Namespace: `tempo`
- Wave: 60 (via ApplicationSet `platform-<env>` entry)
- Retention: `24h` (chart 3.2.x enforces `tempo.retention`)

## Storage notes

This repo does **not** deploy MinIO. Storage is environment-specific:

- `local`: ephemeral local storage for smoke/round-trip validation only (data is not durable).
- `dev`/`qa`/`prod`: persistence sizes are set, but object storage backends remain environment-specific/TBD. Values must be set before relying on durability.

OTLP ingestion is exposed inside the cluster via the Tempo service (gRPC/HTTP receivers enabled in base values).

## Scaling note

The monolithic profile is the default. Move to `tempo-distributed` only when there is a concrete trigger: sustained ingestion around 25–35 MB/s (roughly 55k–80k spans/s), memory pressure, multi-zone HA, or independent scaling of write/read/backend components. Distributed mode requires Kafka-compatible storage plus object storage; this platform uses NATS, not Kafka, so that prerequisite must be resolved first.

## Grafana correlation

Datasource/correlation wiring (Tempo + Loki, `tracesToLogsV2`, derived fields and `traceID` propagation in app logs) is not part of #21; it is tracked as a follow-up in [#29](https://github.com/sca-templates/infra-kubernetes/issues/29).
