# Project: Implement Tempo

Area: Observability · Wave 60 · Environments: local→dev→qa→prod
Depends on: cert-manager (#6); local storage is TBD (MinIO retired).
Project done when: Tempo ingests OTLP traces; a trace is queryable; Grafana shows
traces correlated with logs/metrics.

No natural phases → issues directly under the project.

- [x] Issue #21 · Deploy `grafana/tempo`
  Depends on: cert-manager (#6)
  - [x] `infrastructure/tempo/` values-base + overlays for 4 envs
        - [x] envs/local, dev, qa, prod
        - Commits: `feat(tempo): add chart reference and per-env overlays`
  - [x] OTLP ingestion + storage
        Commits: `feat(tempo): otlp ingestion`
  - [x] smoke: send a test trace, query it back
        Commits: `test(tempo): trace query smoke`
  - [x] docs: Work Log row + catalog Status → deployed
        Commits: `docs(tempo): mark deployed`
  Issue done when: test trace round-trips through Tempo.
