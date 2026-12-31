# Changelog

## [8.3.0](https://github.com/sca-templates/infra-kubernetes/compare/v8.2.0...v8.3.0) (2026-12-31)


### Features

* **db:** add pooler, alerts and IAM-role backups for PostgreSQL ([#149](https://github.com/sca-templates/infra-kubernetes/issues/149)) ([be0006d](https://github.com/sca-templates/infra-kubernetes/commit/be0006db1a215895d7f339d728c050c4f138fe86))

## [8.2.0](https://github.com/sca-templates/infra-kubernetes/compare/v8.1.0...v8.2.0) (2026-12-30)


### Features

* **db:** add monthly restore verification and backup hardening ([#146](https://github.com/sca-templates/infra-kubernetes/issues/146)) ([622551f](https://github.com/sca-templates/infra-kubernetes/commit/622551f69740b6d428b17403dd7c936f3485502c))

## [8.1.0](https://github.com/sca-templates/infra-kubernetes/compare/v8.0.0...v8.1.0) (2026-12-28)


### Features

* **kube-prometheus-stack:** add radar alerts and trace correlation ([#144](https://github.com/sca-templates/infra-kubernetes/issues/144)) ([84780ef](https://github.com/sca-templates/infra-kubernetes/commit/84780ef9929e3871e021f2124e4525f7b776b6ca))

## [8.0.0](https://github.com/sca-templates/infra-kubernetes/compare/v7.3.0...v8.0.0) (2026-12-24)


### ⚠ BREAKING CHANGES

* **edge:** service-template chart values no longer support `ingress`; use `httpRoute` and target the `sca-edge` Gateway.

### Features

* **edge:** replace Kong with Envoy Gateway (Gateway API) ([#140](https://github.com/sca-templates/infra-kubernetes/issues/140)) ([f705415](https://github.com/sca-templates/infra-kubernetes/commit/f70541593e311d62dbc7a33651cac779e861d582))

## [7.3.0](https://github.com/sca-templates/infra-kubernetes/compare/v7.2.0...v7.3.0) (2026-12-04)


### Features

* **tempo:** deploy monolithic OTLP tracing ([#137](https://github.com/sca-templates/infra-kubernetes/issues/137)) ([c59151a](https://github.com/sca-templates/infra-kubernetes/commit/c59151a48fe060c17971a023488a2ce49b79c086))

## [7.2.0](https://github.com/sca-templates/infra-kubernetes/compare/v7.1.0...v7.2.0) (2026-12-01)


### Features

* **observability:** deploy Loki and Alloy for Phase 15 ([#135](https://github.com/sca-templates/infra-kubernetes/issues/135)) ([3f6cd6f](https://github.com/sca-templates/infra-kubernetes/commit/3f6cd6f45e4462e66ea0bb25afa0f990eb5154a3))

## [7.1.0](https://github.com/sca-templates/infra-kubernetes/compare/v7.0.0...v7.1.0) (2026-11-28)


### Features

* **observability:** deploy kube-prometheus-stack M1 ([#133](https://github.com/sca-templates/infra-kubernetes/issues/133)) ([59c59c6](https://github.com/sca-templates/infra-kubernetes/commit/59c59c6f908c20ab2c437ab31b6da43486c6eb33))

## [7.0.0](https://github.com/sca-templates/infra-kubernetes/compare/v6.0.0...v7.0.0) (2026-11-28)


### ⚠ BREAKING CHANGES

* **db:** Database PUBLIC privileges are revoked; clients must use the new least-privilege roles.

### Features

* **db:** harden CNPG clusters with pgaudit and least-privilege roles ([#131](https://github.com/sca-templates/infra-kubernetes/issues/131)) ([0095f0a](https://github.com/sca-templates/infra-kubernetes/commit/0095f0a2205dc3d5c621b9dc45c9afedc6eafe60))

## [6.0.0](https://github.com/sca-templates/infra-kubernetes/compare/v5.0.0...v6.0.0) (2026-11-26)


### ⚠ BREAKING CHANGES

* **cnpg:** restores no longer reference a Backup object; recovery now uses the ObjectStore via the barman-cloud plugin and externalClusters

### Features

* **cnpg:** migrate backups to Barman Cloud plugin ([#129](https://github.com/sca-templates/infra-kubernetes/issues/129)) ([c899aeb](https://github.com/sca-templates/infra-kubernetes/commit/c899aeb6756dbf5a10ff13eb046e1abf1a24382c))

## [5.0.0](https://github.com/sca-templates/infra-kubernetes/compare/v4.0.0...v5.0.0) (2026-11-25)


### ⚠ BREAKING CHANGES

* **data:** PostgreSQL access now requires db-access=true on the client namespace Closes #119, #120

### Features

* **data:** harden postgres-app and zitadel-db baseline ([#127](https://github.com/sca-templates/infra-kubernetes/issues/127)) ([120a671](https://github.com/sca-templates/infra-kubernetes/commit/120a67192c8bfffc96450b8509a2895669c2c8a5))

## [4.0.0](https://github.com/sca-templates/infra-kubernetes/compare/v3.3.1...v4.0.0) (2026-11-25)


### ⚠ BREAKING CHANGES

* **platform:** Kafka and Strimzi are removed; NATS/NACK are the sole event backbone.

### Features

* **platform:** complete architecture decisions ([#116](https://github.com/sca-templates/infra-kubernetes/issues/116)) ([a97274f](https://github.com/sca-templates/infra-kubernetes/commit/a97274f701fc049d5d04a735122af2de126a33e3))

## [3.3.1](https://github.com/sca-templates/infra-kubernetes/compare/v3.3.0...v3.3.1) (2026-11-14)


### Bug Fixes

* **ci:** green the cluster smoke on the EKS substrate ([#112](https://github.com/sca-templates/infra-kubernetes/issues/112)) ([15f7c79](https://github.com/sca-templates/infra-kubernetes/commit/15f7c79273d20da5748365d22489fc26f872b72b))

## [3.3.0](https://github.com/sca-templates/infra-kubernetes/compare/v3.2.0...v3.3.0) (2026-10-30)


### Features

* **backups:** add minio velero cnpg and vault snapshots ([#109](https://github.com/sca-templates/infra-kubernetes/issues/109)) ([ada2225](https://github.com/sca-templates/infra-kubernetes/commit/ada2225f7a8426dc79c72f855dd9d4ffde35095e))

## [3.2.0](https://github.com/sca-templates/infra-kubernetes/compare/v3.1.0...v3.2.0) (2026-10-25)


### Features

* **keycloak:** deploy the OIDC identity provider (Phase 13) ([#102](https://github.com/sca-templates/infra-kubernetes/issues/102)) ([0801439](https://github.com/sca-templates/infra-kubernetes/commit/0801439284efb196eedf8b030e33a49981f6f3f8))

## [3.1.0](https://github.com/sca-templates/infra-kubernetes/compare/v3.0.0...v3.1.0) (2026-10-25)


### Features

* **redis:** deploy RedisReplication with Sentinel and Vault auth (Phase 12) ([#100](https://github.com/sca-templates/infra-kubernetes/issues/100)) ([489091c](https://github.com/sca-templates/infra-kubernetes/commit/489091c8514f076479a85ed1667dcc04c6eae916))

## [3.0.0](https://github.com/sca-templates/infra-kubernetes/compare/v2.0.0...v3.0.0) (2026-10-23)


### ⚠ BREAKING CHANGES

* **kafka:** Vault KV path for Kafka credentials is now secret/kafka/<env>; the former secret/kafka/scram-admin and secret/kafka/connect paths are no longer seeded.

### Features

* **kafka:** deploy Kafka event backbone with SCRAM (Phase 11) ([#98](https://github.com/sca-templates/infra-kubernetes/issues/98)) ([0a95f0a](https://github.com/sca-templates/infra-kubernetes/commit/0a95f0ae22929524060759c2668fabd39ba0d68b))

## [2.0.0](https://github.com/sca-templates/infra-kubernetes/compare/v1.1.0...v2.0.0) (2026-10-23)


### ⚠ BREAKING CHANGES

* **db:** Vault KV paths for postgres-app and keycloak DB credentials now include the environment suffix; update consumers still reading the old paths.

### Features

* **db:** deploy postgres-app and keycloak-db on CNPG (Phase 10) ([#96](https://github.com/sca-templates/infra-kubernetes/issues/96)) ([1eb8082](https://github.com/sca-templates/infra-kubernetes/commit/1eb8082dff07d262627c7ecdf043d0891eb64bc7))

## [1.1.0](https://github.com/sca-templates/infra-kubernetes/compare/v1.0.0...v1.1.0) (2026-10-23)


### Features

* **linkerd:** deploy the control plane as a dedicated ArgoCD app (Phase 9) ([#94](https://github.com/sca-templates/infra-kubernetes/issues/94)) ([22d74a4](https://github.com/sca-templates/infra-kubernetes/commit/22d74a40bb915b82627ac32fd6bf0a78d13f5183))

## [1.0.0](https://github.com/sca-templates/infra-kubernetes/compare/v0.11.0...v1.0.0) (2026-10-21)


### ⚠ BREAKING CHANGES

* **ci:** `make cluster-up` and `make cluster-down` are removed; use `make eks-up` and `make eks-down`. KIND_CLUSTER_NAME is no longer used.

### Features

* **ci:** add emulated EKS smoke substrate ([#91](https://github.com/sca-templates/infra-kubernetes/issues/91)) ([fb512b4](https://github.com/sca-templates/infra-kubernetes/commit/fb512b4177bff30901628c15fd0c71337426f813))

## [0.11.0](https://github.com/sca-templates/infra-kubernetes/compare/v0.10.2...v0.11.0) (2026-10-14)


### Features

* **edge:** deploy edge gateway (historical entry) ([#88](https://github.com/sca-templates/infra-kubernetes/issues/88)) ([ca279e1](https://github.com/sca-templates/infra-kubernetes/commit/ca279e1cb817e5f00511c1d1469ee260dee65263))

## [0.10.2](https://github.com/sca-templates/infra-kubernetes/compare/v0.10.1...v0.10.2) (2026-10-02)


### Bug Fixes

* **ci:** re-designate the previous release to hold off latest ([#82](https://github.com/sca-templates/infra-kubernetes/issues/82)) ([6ed62d4](https://github.com/sca-templates/infra-kubernetes/commit/6ed62d4646e48b9373e0373515c0443ea0a5f107))

## [0.10.1](https://github.com/sca-templates/infra-kubernetes/compare/v0.10.0...v0.10.1) (2026-09-30)


### Bug Fixes

* **ci:** hold releases off latest until manual promotion ([#80](https://github.com/sca-templates/infra-kubernetes/issues/80)) ([60d6afc](https://github.com/sca-templates/infra-kubernetes/commit/60d6afc50efa9fcace3cd8b26c25176bc118a029))

## [0.10.0](https://github.com/sca-templates/infra-kubernetes/compare/v0.9.0...v0.10.0) (2026-09-28)


### Features

* **redis-operator:** deploy ot-container-kit/redis-operator (Phase 7) ([#78](https://github.com/sca-templates/infra-kubernetes/issues/78)) ([24bef44](https://github.com/sca-templates/infra-kubernetes/commit/24bef4494ed240f5af7992a7595a24fb35288a8e))

## [0.9.0](https://github.com/sca-templates/infra-kubernetes/compare/v0.8.0...v0.9.0) (2026-09-27)


### Features

* **strimzi:** deploy kafka operator across all environments ([#70](https://github.com/sca-templates/infra-kubernetes/issues/70)) ([96fba13](https://github.com/sca-templates/infra-kubernetes/commit/96fba137a3f8a06b336d49dfe408979df327c768))


### Bug Fixes

* **ci:** grant pull-requests: write to the Release wrapper job ([#71](https://github.com/sca-templates/infra-kubernetes/issues/71)) ([bf151bf](https://github.com/sca-templates/infra-kubernetes/commit/bf151bf0556e228c89153263faa16816ca413658))

## [0.8.0](https://github.com/sca-templates/infra-kubernetes/compare/v0.7.0...v0.8.0) (2026-09-21)


### Features

* **ci:** deploy service-template over the EKS-parity pipeline ([#61](https://github.com/sca-templates/infra-kubernetes/issues/61)) ([9007d2e](https://github.com/sca-templates/infra-kubernetes/commit/9007d2e227020a0d3ee39f4480a5ae904541883c))

## [0.7.0](https://github.com/sca-templates/infra-kubernetes/compare/v0.6.0...v0.7.0) (2026-09-19)


### Features

* **services:** app-repo-as-source with version-pinned prod registry ([#58](https://github.com/sca-templates/infra-kubernetes/issues/58)) ([e05bcf5](https://github.com/sca-templates/infra-kubernetes/commit/e05bcf502ab85ea1f887720034e4f8511706aa58))

## [0.6.0](https://github.com/sca-templates/infra-kubernetes/compare/v0.5.0...v0.6.0) (2026-09-09)


### Features

* **cloudnative-pg:** Phase 5 — deploy CloudNativePG operator via ArgoCD ([#55](https://github.com/sca-templates/infra-kubernetes/issues/55)) ([128a3ff](https://github.com/sca-templates/infra-kubernetes/commit/128a3ffbef6586b492acde2c4544e03db75ed150))

## [0.5.0](https://github.com/sca-templates/infra-kubernetes/compare/v0.4.0...v0.5.0) (2026-09-09)


### Features

* **linkerd-crds:** Phase 4 — deploy Linkerd mesh CRDs via ArgoCD ([#53](https://github.com/sca-templates/infra-kubernetes/issues/53)) ([a888872](https://github.com/sca-templates/infra-kubernetes/commit/a888872877d585287b2a70f9bf2c22d92fd1b335))

## [0.4.0](https://github.com/sca-templates/infra-kubernetes/compare/v0.3.0...v0.4.0) (2026-09-08)


### Features

* **external-secrets:** deploy operator with vault cluster secret store ([#51](https://github.com/sca-templates/infra-kubernetes/issues/51)) ([efa238d](https://github.com/sca-templates/infra-kubernetes/commit/efa238d07bd1b59830cad6ebc9c9670c96b5dd41))

## [0.3.0](https://github.com/sca-templates/infra-kubernetes/compare/v0.2.1...v0.3.0) (2026-09-08)


### Features

* **vault:** deploy HashiCorp Vault (Phase 2) — HA raft + TLS + seed ([#49](https://github.com/sca-templates/infra-kubernetes/issues/49)) ([45ec5e5](https://github.com/sca-templates/infra-kubernetes/commit/45ec5e5a5f6530949ec449eacfa1d42c174e16c1))

## [0.2.1](https://github.com/sca-templates/infra-kubernetes/compare/v0.2.0...v0.2.1) (2026-09-08)


### Bug Fixes

* **local-git-serve:** render served apps-local.yaml for local git serve ([#46](https://github.com/sca-templates/infra-kubernetes/issues/46)) ([660a604](https://github.com/sca-templates/infra-kubernetes/commit/660a604b4ce610b3599de6a541c5f6bf593c60e1))

## [0.2.0](https://github.com/sca-templates/infra-kubernetes/compare/v0.1.1...v0.2.0) (2026-09-08)


### Features

* **platform:** deploy cert-manager and cluster smoke CI (Phase 1) ([#42](https://github.com/sca-templates/infra-kubernetes/issues/42)) ([aaa0f75](https://github.com/sca-templates/infra-kubernetes/commit/aaa0f75521bef1366bb24aeb92300a013ede5f27))

## [0.1.1](https://github.com/sca-templates/infra-kubernetes/compare/v0.1.0...v0.1.1) (2026-09-05)


### Bug Fixes

* **ci:** checkout repo before importing release GPG key ([#35](https://github.com/sca-templates/infra-kubernetes/issues/35)) ([f8d50f4](https://github.com/sca-templates/infra-kubernetes/commit/f8d50f440661437ccac15053a17e401a1d7d58b3))

## 0.1.0 (2026-09-05)


### Features

* **agent:** add shared skills, slash commands and MCP config ([c337c5c](https://github.com/sca-templates/infra-kubernetes/commit/c337c5ca3a7d08332ad76013bdaf049fe98381a8))
* **ci:** add security/quality badges and harden workflow dependencies ([#2](https://github.com/sca-templates/infra-kubernetes/issues/2)) ([f18c8e2](https://github.com/sca-templates/infra-kubernetes/commit/f18c8e2cb0d64f775f974764fc4e41810ba51e46))
* **ci:** hash-pin yamllint and bump checkov lockfile ([#3](https://github.com/sca-templates/infra-kubernetes/issues/3)) ([61979e8](https://github.com/sca-templates/infra-kubernetes/commit/61979e815bde0f4a1acbceea228191b88b45cde1))
* **github:** add issue, discussion and PR templates ([8fb0222](https://github.com/sca-templates/infra-kubernetes/commit/8fb0222d1f32ee96546c4bc1e636f322e3d9eb05))
* **platform:** scaffold phase 0 - GitOps skeleton ([4ecc8e6](https://github.com/sca-templates/infra-kubernetes/commit/4ecc8e622cbb3dad3aac02f297a9dfb7f5c85dbc))


### Miscellaneous Chores

* **release:** fix Markdown gate on release PRs ([#34](https://github.com/sca-templates/infra-kubernetes/issues/34)) ([3c658fe](https://github.com/sca-templates/infra-kubernetes/commit/3c658fe4b453afd47965ab1b12dfa779eeb13227))
