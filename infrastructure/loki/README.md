# Loki

Grafana Loki log aggregation for the platform catalog.

- Upstream chart: [grafana-community/loki](https://grafana-community.github.io/helm-charts)
- Purpose: Receive and query pod logs shipped by Alloy
- Namespace: `loki`
- Wave: 60
- Alerting rules: `manifests/loki-rules.yaml`, loaded by the ruler and sent to Alertmanager (see [observability-radar.md](../../docs/observability-radar.md#postgresql-alerts))
