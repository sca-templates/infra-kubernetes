# Tempo

Grafana Tempo distributed tracing for the platform catalog.

- Upstream chart: [grafana/tempo](https://grafana.github.io/helm-charts)
- Purpose: Ingest OTLP traces and make them queryable (Grafana correlation is follow-up)
- Namespace: `tempo`
- Wave: 60 (via ApplicationSet `platform-<env>` entry)

## Storage notes

This repo does **not** deploy MinIO. Storage is environment-specific:

- `local`: ephemeral local storage for smoke/round-trip validation only (data is not durable).
- `dev`/`qa`/`prod`: object storage is TBD (out of band). Values must be set before relying on durability.

OTLP ingestion is exposed inside the cluster via the Tempo service (gRPC/HTTP receivers enabled in base values).