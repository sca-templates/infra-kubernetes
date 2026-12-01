# Project: Implement Loki + Alloy

Area: Observability · Wave 60 (Loki) / 70 (Alloy) · Environments: local→dev→qa→prod
Depends on: cert-manager (#6); local object storage is Floci S3, dev/qa/prod
buckets are provisioned out of band.
Project done when: Loki ingests; Alloy ships pod logs to Loki; logs queryable
across namespaces.

## Milestone M1 — Loki

M1 done when: Loki `Running`, a log line is queryable.

- [x] Issue #20 · Deploy `grafana-community/loki` 21.6.4 (upstream 3.7.11)
  Depends on: cert-manager (#6)
  - [x] `infrastructure/loki/` values-base + overlays for 4 envs
        - [x] envs/local, dev, qa, prod
        - Commits: `feat(loki): add loki log aggregation to platform catalog`
  - [x] storage: Floci S3 (local), out-of-band S3 buckets (dev/qa/prod)
        Commits: `feat(loki): configure s3 storage and per-env credentials`
  - [x] smoke: `logcli query` returns a pod log line
        Commits: `a8ffe7a` (ingest/query smoke), `b59db60` (logcli flag/output fix)
  - [x] docs: Work Log row + catalog Status → deployed
        Commits: `docs(loki): mark deployed`
  Issue done when: Loki queries a shipped log line.

## Milestone M2 — Alloy

M2 done when: pod logs appear in Loki across namespaces.

- [x] Issue #20 · Deploy `grafana/alloy` 1.16.0 (log shipping)
  - [x] `infrastructure/alloy/` values-base + overlays for 4 envs
        Commits: `feat(alloy): add alloy log shipping to loki`
  - [x] pod-log wiring to Loki
        Commits: `feat(alloy): ship pod logs to loki`
  - [x] smoke: a freshly written pod log is queryable in Loki
        Commits: `b41987d` (pod-log smoke), `b59db60` (logcli flag/output fix)
  Issue done when: cross-namespace logs land in Loki.
