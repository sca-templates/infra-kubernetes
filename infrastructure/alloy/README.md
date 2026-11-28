# Alloy
Grafana Alloy log shipping for the `sca` platform.

- Upstream chart: [grafana/alloy](https://grafana.github.io/helm-charts)
- Purpose: tail pod logs through the Kubernetes API and write them to Loki
- Namespace: `observability`
- Wave: 70 (after Loki at 60)
- Profile: DaemonSet, one pod per node, no host mounts or privileged access
