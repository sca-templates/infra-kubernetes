# Status: Current State and Known Gaps

An honest picture of the platform today: what is deployed where, what is being
worked on, what is intentionally absent. Anything not listed here is either in
the component catalog ([architecture.md](architecture.md)) or does not exist.

The **delivery plan** (the 18 phases, their gates and the Work Log) now lives
in [roadmap.md](roadmap.md) and is tracked on the GitHub Projects board,
Milestones and Issues.

## Current state

**ADR-004 E4 — Keycloak retired and Zitadel is the sole OIDC identity provider;
the NATS migration (C1–C4) completed with Kafka/Strimzi removed; Phase B — backup
layer landed and live restore-validated on 2026-11-14 (Velero, CloudNativePG PITR,
Vault Raft snapshots).**
Phase 0 delivered the scaffold
(Makefile, `bootstrap/`, `argocd/` with the app-of-apps pattern, the CI
workflows, the service template, this docs set) and brought the local Floci
emulated EKS cluster up with ArgoCD. **Phase 1** lands cert-manager on the `local` profile
(fully-local: ArgoCD reconciles an in-cluster git serve instead of GitHub) and
ships the cluster smoke. **Phase 2** lands Vault — the secrets SSOT — as an HA
raft trio with TLS via a cert-manager leaf, an idempotent HA-aware seed, and a
green smoke. **Phase 3** lands External Secrets Operator: it projects Vault KV
into native Kubernetes `Secret`s through the `ClusterSecretStore vault`
(k8s-auth, TLS via the `vault-tls` leaf) with a short ~5 min refresh, and ships
a smoke proving a projected secret reaches `SecretSynced`. **Phase 4** landed
linkerd-crds, a CRD-only mesh base that was removed in D4 after the CNI-native
mTLS cutover. **Phase 5** lands CloudNativePG — the
PostgreSQL operator — at wave -10 in the `cloudnative-pg` namespace: chart
pinned 0.29.0 (operator 1.30.0), cluster-wide watch (`config.clusterWide`) so
the datastores can run in `data` at Phase 10; `monitoring.podMonitorEnabled`
is on (operator PodMonitor) and the CNPG instance PodMonitor lands with radar M2
(#29), with the 11 `postgresql.cnpg.io` CRDs all `Established`. **Phase 7** lands
redis-operator — the Redis operator — at wave
-10 in the `data` namespace (shared with the datastores it will manage, unlike
the dedicated `cloudnative-pg` namespace): chart pinned 0.26.1
(operator 0.26.0, `quay.io/opstree/redis-operator`), cluster-wide watch
(`watchNamespace: ""` renders no `WATCH_NAMESPACE`) so the Redis datastores can
run in `data` at Phase 12, webhook off, no PDB, with the 4
`redis.redis.opstreelabs.in` CRDs all `Established`. Its smoke goes one step
further than the other operators: a throwaway `Redis` CR in a scratch namespace
must produce a Ready StatefulSet and answer `PING` → `PONG`, which is the
honest proof that the CR is honored (the `Redis` CRD declares an empty status
object, so no condition can be asserted). The `Redis` CR lands at Phase 12.
**Phase 8** lands legacy edge gateway — the
edge gateway — as a **dedicated `Application` per environment (`legacy edge gateway-<env>`)** at
wave 20 in the `legacy edge gateway` namespace, deliberately *outside* the `ApplicationSet`:
chart pinned 3.4.1 (`legacy edge gateway/legacy edge gateway`), gateway `legacy edge gateway:3.9.4` plus the bundled
Kubernetes Ingress Controller (`kubernetes-ingress-controller:3.5.5`), DB-less
(`env.database: off`) with `installCRDs: false` (ArgoCD applies the chart's
`crds/` bundle) and, critically, **no `ServerSideApply`** — the appset's SSA
breaks the structured-merge diff on legacy edge gateway's flat-schema `configuration.konghq.com`
CRDs, which is why the gateway is the one catalog component with a dedicated app
per env. Routing is declarative in git (`infrastructure/legacy edge gateway/manifests/`: an
`Ingress` on `ingressClassName: legacy edge gateway` plus a `request-termination` `KongPlugin`)
and the proxy serves TLS from a cert-manager leaf (`edge proxy (historical)` /
`edge proxy (historical)-cert` off the `sca-ca` ClusterIssuer). See
[ci-cd.md](ci-cd.md) for the smoke design. **Phase 9** landed the Linkerd
control plane as a dedicated `Application` per environment with an in-cluster
identity PKI; both it and its CRDs were removed in D4. **Phase 10** lands the PostgreSQL
datastores: two CNPG `Cluster`s in `data` at wave 40 across **all four**
environments — `postgres-app` (`app`/`app`) and `zitadel-db`
(`zitadel`/`zitadel`, ADR-004 E1) on official
`ghcr.io/cloudnative-pg/postgresql:18.4-standard-trixie`; the deprecated
`system` flavor is rejected by a CI guard and the plugin sidecar supplies the
Barman Cloud binaries.
They are raw CRs, so
they ship through a **dedicated `Application` per environment**
(`argocd/postgres-app-<env>.yaml`, `directory.include: "*-<env>.yaml"`) rather
than the Helm `ApplicationSet`; `local`/`dev` run 1 instance, `qa`/`prod` run 3
with `preferred` anti-affinity (schedulable on the single-node promote
substrate). ESO projects the bootstrap credentials from
`secret/postgres-app/<env>` and `secret/zitadel-db/<env>`.
`postgres-app` carries `pgvector` + `pg_stat_statements` + `pgaudit`
(`pg_stat_statements.track: all`; `pgaudit.log: "ddl, role"`; CNPG manages
`shared_preload_libraries`) and `wal_level=logical`; `zitadel-db` carries
`pgaudit` and backs Zitadel (ADR-004 E1). Four Vault-backed `DatabaseRole`s
(`app_migrator`, `app_rw`, `app_ro`, `vault_admin`) are reconciled on both
running clusters, with idempotent wave-40 SQL Jobs granting schema privileges.
`requests` equal `limits` in all four envs (`local` 100m/256Mi, `dev`/`qa`
1 CPU/1Gi, `prod` 2 CPU/2Gi) so the pods are `Guaranteed`; `local` keeps no
`workload=database` selector and uses the smaller profile because the emulated
EKS has one unlabelled node with a tight CPU budget.
The catalog preload resolves the CNPG image from the raw manifests, and
`make smoke COMPONENT=postgres-app` validates the clusters, projected users, the
extensions, roles, QoS, `sslmode=verify-full`, logical WAL, the plugin
`ObjectStore`s, PITR and latest-backup restore.

**Phase 12** lands the Redis cache: a `RedisReplication` in `data` at wave 40 across all four
environments — 1 replica in local/dev, 3 in qa/prod with embedded Sentinel 3 (quorum 2,
master group `mymaster`). Images are pinned to `quay.io/opstree/redis:v7.4.11`,
`quay.io/opstree/redis-sentinel:v7.4.11` and `quay.io/opstree/redis-exporter:v1.44.0`.
The password is projected by ESO from `secret/redis/<env>` into `redis-password` and
consumed through `kubernetesConfig.redisSecret`; persistence is AOF on a PVC, the
exporter is enabled now (operator + exporter monitors land with radar M2 #29), and qa/prod add PDB + preferred
anti-affinity. Like postgres-app, the CRs ship through a **dedicated
`Application` per environment** (`argocd/redis-<env>.yaml`, `directory.include:
"*-<env>.yaml"`); `make smoke COMPONENT=redis` waits for the ExternalSecret and
StatefulSets, then exercises PING/SET/GET, AOF and (when present) Sentinel quorum.

**Phase 13 (historical; retired in ADR-004 E4).** Keycloak once ran as a
dedicated multi-source Application per environment with its own namespace, DB and
Vault paths. E3 closed with no OIDC clients or service deployments to cut over,
and E4 removed the runtime, `keycloak-db`, secrets and all platform wiring. See
[ADR-004](adr/adr-004-keycloak-to-zitadel.md) and the Work Log in
[roadmap.md](roadmap.md#work-log-global-reverse-chronological).

**ADR-004 E1 (Zitadel, internal-only).** Zitadel is deployed as a dedicated
multi-source Application per env (`argocd/zitadel-<env>.yaml`, wave 50) from
chart `zitadel/zitadel` 10.5.0 (`ghcr.io/zitadel/zitadel:v4.19.2` and
`zitadel-login:v4.19.2`). It uses a new CNPG `zitadel-db` cluster (wave 40,
namespace `data`) and Vault paths `secret/zitadel/<env>` (masterkey, login
session secret and pinned login service key pair) and `secret/zitadel-db/<env>`
(username/password + DSN). legacy edge gateway
terminates TLS at `https://zitadel.local` with the `cert-manager` leaf
`zitadel-tls` and proxies the h2c `zitadel` Service via
`konghq.com/protocol: grpc`; `/ui/v2/login` has its own Ingress to
`zitadel-login`. The smoke port-forwards `edge proxy (historical)` and asserts OIDC discovery
plus the login UI route; service login flows will be covered when services land.
The issuer is canonical `https://zitadel.local` (port 443); Zitadel `v4.19.2`
ignores non-standard `ExternalPort` in discovery (`zitadel#11380`). Profiles: 1
replica local/dev, 3 qa/prod with PDB and preferred anti-affinity. E1 and E2 live
gates passed on 2026-11-24; E3 closed with no clients or deployments, and E4
retired Keycloak so Zitadel is now the sole identity plane.

**NATS migration (C1–C4).**
 NATS and NACK are deployed **idle** as the
ADR-005 event backbone; Kafka and Strimzi were removed in C3. `nats`
(chart/appVersion `2.15.2`, namespace `data`, wave 40) runs a single JetStream
node in `local`/`dev` and a 3-node
JetStream cluster with a PDB and preferred anti-affinity in `qa`/`prod`; it
ships **no** `Stream`/`Consumer` CRs. `nack` (chart `0.35.0` / controller
`0.24.0`, namespace `nats`, wave 50) installs the six JetStream CRDs and watches
all namespaces, so it starts after the server it connects to. Both are generated
by the optional `messaging-<env>` ApplicationSet from
`argocd/messaging/<env>/{nats,nack}.yaml`: remove those descriptors to switch the
environment to SNS/SQS mode, where nothing is deployed in-cluster. The runtime
contract is Vault KV-v2 `secret/messaging/<env>` (`mode` + endpoints);
`bootstrap/seed-vault.sh` seeds local `mode=nats`. The toggle and service-owned
topology are documented in [messaging.md](messaging.md). Kafka/Strimzi were removed in
C3, taking their CRs, dedicated Applications, values and smokes with them.
`make smoke COMPONENT=nack` (CRDs `Established`,
cluster-wide watch) and `make smoke COMPONENT=nats` (JetStream enabled, zero
streams) are the convergence gates.

**Phase 14 M1/M2 (kube-prometheus-stack).** The stack is deployed at wave `60`
in `observability` from chart `prometheus-community/kube-prometheus-stack`
`94.2.0` across all four envs, with official image pins and cert-manager-issued
operator webhook certificates. `ServiceMonitor`, `PodMonitor` and
`PrometheusRule` CRDs are `Established` and Prometheus selects all such objects;
M2 (#29) adds `PrometheusRule/sca-radar` (`ProdSyncPending`, `RadarCanary`) at
wave `10`, component monitors for ArgoCD, Envoy Gateway, CNPG operator + instances
and Redis operator + exporter, Alertmanager routing (`noop` root, `radar="true"`
→ `radar-webhook` via `secret/platform/alertmanager`, seeded idempotently only on
`local`; dev/qa/prod external URL out of band), and Grafana Loki/Tempo correlation
(`tracesToLogsV2`, `derivedFields`, exemplars). Grafana admin credentials and
Alertmanager config are projected by ESO and the two UIs are served through
legacy edge gateway at `https://grafana.local` and `https://alertmanager.local` with `sca-ca`
leaves. The gradient is 1/1/1 in local and dev, 2/3/2 in qa and 2/3/3 in prod
(Prometheus/Alertmanager/Grafana) with PDBs + preferred anti-affinity in
qa/prod, 2Gi/5Gi/10Gi/20Gi Prometheus PVCs and minimal local resources;
`make smoke COMPONENT=kube-prometheus-stack` (M1 green; M2 extended locally,
pending the user's live gate) covers rule evaluation, webhook delivery,
monitor scrapes and trace/log correlation.

**Phase 15 (Loki + Alloy).** Loki runs as a monolithic
`grafana-community/loki` `21.6.4` release (upstream `3.7.11`) in namespace
`loki` at wave `60` across all four envs, backed by S3 (`tsdb`/`s3`/`v13`)
with credentials projected from Vault `secret/loki/<env>` through ESO and
expanded into the chart config. Alloy runs as an `observability` DaemonSet at
wave `70` from chart `grafana/alloy` `1.16.0` / image `v1.22.0`: it discovers
pods on its node through the Kubernetes API, relabels namespace/pod/container,
adds the env's `ALLOY_CLUSTER` label and writes to
`loki.loki.svc.cluster.local:3100` without host-path mounts. Local uses the
Floci `loki` bucket; dev/qa/prod buckets are provisioned out of band. The
smokes push a log line with `curl` and query it from a pinned `logcli` Job
(`loki`), then emit a fresh cross-namespace pod log and query it back (`alloy`);
both component smokes are green on the fresh local EKS substrate.

**Phase 16 (Tempo).** Deployed via ApplicationSet entry `tempo` (chart `grafana-community/tempo` `3.2.1`, image `grafana/tempo:3.1.1`, namespace `tempo`, wave `60`) across all four envs with OTLP gRPC/HTTP receivers enabled and monolithic/single-binary mode (no Kafka). Base retention is `24h` (enforced by chart 3.2.x). `local` uses ephemeral local persistence for smoke/round-trip validation with a `10m` CPU request (`250m` limit) so the transient smoke Jobs stay schedulable on the single node; `dev`/`qa`/`prod` set persistence sizes and larger requests (durable object storage backends remain environment-specific/TBD). Smoke: `make smoke COMPONENT=tempo` (send trace via `telemetrygen`, query `GET /api/search`). Grafana datasource/correlation wiring landed in radar M2 (#29); the `tempo-distributed` profile is deferred until a documented trigger (sustained ~25–35 MB/s ingestion, HA/multi-zone, or memory pressure; requires Kafka-compatible storage).

**Linkerd replacement (D0–D5 complete).** The
static inventory and option evaluation are complete in
[ADR-008](adr/adr-008-cni-native-mtls.md). D1 added the
[Cilium PoC harness](../poc/cni-mtls/README.md); D2 ran it seven times and
stabilized the substrate, chart source, values and BPF mount, but cross-node
HTTP still timed out with no WireGuard handshake or tunnel traffic. Both tunnel
and native routing were tried. [ADR-009](adr/adr-009-calico-wireguard-fallback.md)
opened the Calico fallback and the
[Calico PoC harness](../poc/calico-wireguard/README.md) passed its D2 gate on
2026-11-17: both nodes Ready, cross-node HTTP, one WireGuard peer per node, a
recent handshake and positive byte counters. D3 landed the bootstrap-managed
Calico `v3.31.7` + WireGuard + pinned kube-proxy substrate, per-env CNI profiles
and a single-node smoke; `make eks-up` and `make smoke COMPONENT=cni` passed on
2026-11-20. The full platform gate also passed that day via `make bootstrap
ENV=local` and `make validate`: 13 local Applications converged
`Synced`/`Healthy` on `feature/decisions` with the optional messaging tier
enabled, and the component smoke sweep was green. D4 removed the Linkerd
Applications, CRDs, identity PKI, smokes, annotations and repository wiring; D5
closed the docs. The `main` catalog has 11 Applications because `nats`/`nack`
are absent there. WireGuard is node-to-node transport encryption, not workload
mTLS.

| Fact | Value |
| --- | --- |
| Repository | `infra-kubernetes` (local, fully-local git serve; published to GitHub before promotion) |
| Deployed components | ArgoCD (bootstrap), cert-manager (Phase 1), Vault (Phase 2), external-secrets (Phase 3), cloudnative-pg (Phase 5), plugin-barman-cloud (#121), redis-operator (Phase 7), legacy edge gateway (Phase 8), postgres-app/zitadel-db (Phase 10 + ADR-004), Redis (Phase 12), Zitadel (ADR-004 E1/E2), NACK/NATS (NATS migration C1–C4, idle, optional per env), kube-prometheus-stack (Phase 14 M1/M2), Loki (Phase 15 M1), Alloy (Phase 15 M2), Velero (Phase 18; backup layer expanded in Phase B, live restore-validated 2026-11-14) |
| `platform-root-local` | not used — `local` runs no services, so there is no root Application; `make bootstrap ENV=local` seeds the catalog wiring (`apps-local` + `messaging-local` + `envoy/edge local (historical ref)` + `postgres-app-local` + `redis-local` + `zitadel-local`) host-side |
| `platform-local` ApplicationSet | present, ten mandatory elements (`cert-manager` wave -20, `external-secrets` + `cloudnative-pg` + `redis-operator` wave -10, `vault` wave 0, `plugin-barman-cloud` wave 10, `kube-prometheus-stack` + `loki` wave 60, `alloy` wave 70, `velero` wave 80) |
| `messaging-local` ApplicationSet | present, optional `nats` (wave 40) + `nack` (wave 50) generated by the git files generator over `argocd/messaging/local/*.yaml`; remove the two descriptors for SNS/SQS mode |
| cert-manager app | `cert-manager-local` `Synced` + `Healthy`; `sca-ca` ClusterIssuer `Ready`; leaf Certificate smoke green |
| vault app | `vault-local` `Synced` + `Healthy`; HA raft trio, TLS via `vault-tls` leaf; `make smoke COMPONENT=vault` → initialized=true sealed=false; seed idempotent and HA-aware |
| external-secrets app | `external-secrets-local` `Synced` + `Healthy`; `ClusterSecretStore vault` Ready (k8s-auth `external-secrets`, TLS via `vault-tls`); short `refreshInterval` (5m); `make smoke COMPONENT=external-secrets` → throwaway ExternalSecret `SecretSynced` + data verified |
| cloudnative-pg app | `cloudnative-pg-local` `Synced` + `Healthy`; operator Deployment `cloudnative-pg` Ready (chart 0.29.0 / operator 1.30.0); 11 `postgresql.cnpg.io` CRDs present + `Established`; `make smoke COMPONENT=cloudnative-pg` green |
| plugin-barman-cloud app | `plugin-barman-cloud-local` `Synced` + `Healthy` in namespace `cloudnative-pg` (chart 0.9.0 / images v0.16.0); Deployment `plugin-barman-cloud` Ready, `barman-cloud` Service present, `objectstores.barmancloud.cnpg.io` `Established`; `make smoke COMPONENT=plugin-barman-cloud` green |
| redis-operator app | `redis-operator-local` `Synced` + `Healthy` in namespace `data`; operator Deployment `redis-operator` Ready (chart 0.26.1 / operator 0.26.0); watches all namespaces (no `WATCH_NAMESPACE` env); 4 `redis.redis.opstreelabs.in` CRDs present + `Established`; `make smoke COMPONENT=redis-operator` → throwaway `Redis` CR honored (StatefulSet ready + `PING` → `PONG`) |
| legacy edge app | `envoy/edge local (historical ref)` `Synced` + `Healthy` in namespace `legacy edge gateway` (dedicated Application, **no SSA**); chart 3.4.1, gateway Deployment `legacy edge gateway` Ready (containers `ingress-controller` KIC 3.5.5 + `proxy` legacy edge gateway 3.9.4), DB-less (`KONG_DATABASE=off`); IngressClass `legacy edge gateway`; `configuration.konghq.com` CRDs `Established`; `Certificate/edge proxy (historical)` Ready (leaf off `sca-ca`); declarative `Ingress legacy edge gateway-demo` + `KongPlugin demo-termination`; `make smoke COMPONENT=legacy edge gateway` → `GET https://legacy edge gateway.local/demo` → 200 |
| postgres-app app | `postgres-app-local` `Synced` + `Healthy` (dedicated Application, raw CRs); CNPG `Cluster postgres-app` Ready (1 instance local; image `18.4-standard-trixie`) and `zitadel-db` Ready (1 instance local); ESO `postgres-app-credentials` + `zitadel-db-credentials` and all eight role credentials `SecretSynced`; `pg_stat_statements` + `vector` + `pgaudit` + `wal_level=logical` verified through `app@app`; PSA `enforce: baseline` with `warn`/`audit: restricted` on `data`, `Prune=false,Delete=false` and CNPG-native hardened defaults on both clusters with `workload=database` scheduling under `spec.affinity` in `dev`/`qa`/`prod` and no selector in `local`; `app_migrator`/`app_rw`/`app_ro`/`vault_admin` `DatabaseRole`s with `retain`, four Vault passwords per service, bootstrap SQL Jobs (`Replace=true,Force=true`) that wait for the reconciled roles before granting (including `CONNECT` for `cnpg_metrics_exporter`), read credentials from mounted files through a 0600 pgpass, run as UID 10001 with a pinned image digest and keep a one-year `ttlSecondsAfterFinished` so kube-linter and Checkov pass without short-lived ArgoCD drift, and `requests=limits` for both instances and plugin sidecars (`Guaranteed`; instances `local` 100m/256Mi, `dev`/`qa` 1 CPU/1Gi, `prod` 2 CPU/2Gi; sidecars `local` 50m/256Mi, `dev`/`qa` 100m/256Mi, `prod` 250m/256Mi) in all four envs; internal waves credentials 10 → ObjectStore 20 → Cluster + DatabaseRole 30 → Job + ScheduledBackup 40, WAL archiving through `barman-cloud.cloudnative-pg.io`, pod-scoped CNPG `NetworkPolicy`s with a podSelector exception for the two exact `role-bootstrap-*` Job labels per env and the `db-access=true` label on `zitadel`, with break-glass RBAC for all four environments bound to the conventional `sca-db-breakglass` group; external egress stays on a single `0.0.0.0/0:443` rule until API/S3 CIDRs exist, with a `local`-only `172.16.0.0/12:6443` rule for the DNATed k3s API endpoint; `gp3-encrypted`/KMS and `walStorage` are deferred because there is no Terraform repo or external cluster yet, so `local` keeps `local-path`; `make smoke COMPONENT=postgres-app` green against the local git serve with `verify-full` accepted only from a labelled namespace |
| CNPG plugin migration | `data` has one `ObjectStore` per service/environment at wave 20; both local `Cluster`s archive WAL through `barman-cloud.cloudnative-pg.io` at wave 30 and `ScheduledBackup`s use `method: plugin` at wave 40; `make smoke COMPONENT=postgres-app` re-validated PITR and latest restore after the migration |
| nats app | `nats-local` `Synced` + `Healthy` (optional `messaging-local` ApplicationSet element); chart/appVersion `nats/nats` 2.15.2 with JetStream enabled and a file-store PVC (1 node local/dev, 3-node JetStream cluster qa/prod); no `Stream`/`Consumer` CRs; `make smoke COMPONENT=nats` → server Ready, JetStream enabled, zero streams |
| nack app | `nack-local` `Synced` + `Healthy` (optional `messaging-local` ApplicationSet element, namespace `nats`); chart `nats/nack` 0.35.0 / controller 0.24.0; six `*.jetstream.nats.io` CRDs `Established`; watches all namespaces; `make smoke COMPONENT=nack` green |
| messaging contract | Vault KV-v2 `secret/messaging/local` `mode=nats` + `nats_url`; consumers project it through ESO. SNS/SQS coordinates (topic/queue/region, optional endpoint/credentials) are provisioned out of band when that mode is enabled |
| redis app | `redis-local` `Synced` + `Healthy` (dedicated Application, raw CRs); `RedisReplication/redis` (1 replica local/dev) with embedded Sentinel only in qa/prod (3/3, mymaster); password from ESO `redis-password` via `secret/redis/<env>`; AOF on PVC, `redisExporter` enabled; `make smoke COMPONENT=redis` → PING/SET/GET and AOF verified; Sentinel checked in qa/prod |
| zitadel app | `zitadel-local` `Synced` + `Healthy` (dedicated multi-source Application, E1/E2 validated); chart `zitadel/zitadel` 10.5.0 / app `v4.19.2`; local keeps app/login/setup requests at 50m/25m/10m per container so the three-container setup Job schedules on the single-node substrate, with `setupJob` limits `500m/512Mi` and `Eventstore.PushTimeout: "120s"` (see [Deviations log](architecture.md#deviations-log)); four ExternalSecrets `SecretSynced` (including the pinned login service key); runtime ConfigMap applied as a normal resource at wave `-6`; `zitadel-init` and `zitadel-setup` run as ArgoCD `Sync` hooks (`BeforeHookCreation`) at waves `-5`/`-4` and Complete before wave `0` (see [Deviations log](architecture.md#deviations-log)); Deployments `zitadel` + `zitadel-login` Ready; `Certificate/zitadel-tls` Ready; legacy edge Ingress(es) `zitadel-api` + `zitadel-login` (`class=legacy edge gateway`, upstream `grpc`); `make smoke COMPONENT=zitadel` green → `discovery=https://zitadel.local` + login UI routed |
| git-local-serve | in-cluster git daemon (`git://<node>:9418/sca-infra.git`) `Ready` |
| kube-prometheus-stack app | `kube-prometheus-stack-local` `Synced` + `Healthy` (ApplicationSet wave 60, ns `observability`); chart 94.2.0 with pinned upstream images; five monitoring CRDs `Established`; two ExternalSecrets `SecretSynced` (`grafana-admin`, `alertmanager-sca`) and chart Secrets carry `admin-user`/`admin-password` and `alertmanager.yaml`; `Certificate/grafana-tls` + `Certificate/alertmanager-tls` Ready; operator, Grafana, kube-state-metrics Deployments and node-exporter DaemonSet Ready; Prometheus and Alertmanager CRs `Available`; legacy edge Ingress(es) for `grafana.local` and `alertmanager.local`; native `up` targets and authenticated Grafana `/api/health`/`/api/search` + Alertmanager `noop` verified; Grafana limit 512Mi to avoid local OOMKills; `make smoke COMPONENT=kube-prometheus-stack` green |
| loki app | `loki-local` `Synced` + `Healthy` (ApplicationSet wave 60, ns `loki`); chart `grafana-community/loki` 21.6.4 / upstream 3.7.11, monolithic StatefulSet `loki` Ready with S3 `tsdb`/`s3`/`v13` backend; ESO `loki-s3-credentials` `SecretSynced` from `secret/loki/local`; local Floci bucket `loki`; port-forwarded `/ready` and `/loki/api/v1/push` verified; `make smoke COMPONENT=loki` green on local: a pushed marker is returned by pinned `logcli` |
| alloy app | `alloy-local` `Synced` + `Healthy` (ApplicationSet wave 70, ns `observability`); chart `grafana/alloy` 1.16.0 / image `v1.22.0` DaemonSet Ready with `ALLOY_CLUSTER=local`, Kubernetes API pod discovery and no host-path mounts; writes to `loki.loki.svc.cluster.local:3100`; `make smoke COMPONENT=alloy` green on local: a fresh pod log in a throwaway namespace is queried back with pinned `logcli` |
| Observability / smoke CI | cluster smoke `pr-cluster.yml` **shipped** (Phase 1): selective on PRs as the **required `Smoke` check** on `main` + manual `workflow_dispatch`; no `push` smoke. Multi-component PRs smoke every touched component in one run (one boot/cloud/teardown); changes to the smoke framework (`bootstrap/smoke-*`, `argocd/**`, `Makefile`) resolve to `cert-manager` so the machinery is self-validated; CNI substrate changes resolve to `cni`; the framework waits for `external-secrets-webhook` endpoints before the catalog convergence gate so a temporary webhook outage cannot wedge credential waves; the pinned toolchain is cached (`actions/cache`, keyed on `versions.sh`) (see [ci-cd.md](ci-cd.md)) |
| CNI substrate (dev/CI tooling) | D3 implementation landed with **local substrate smoke passed** on 2026-11-20: `make eks-up` starts Floci with bundled CNI disabled and k3s pinned to `v1.34.1-k3s1`, then `bootstrap/cni-emulator.sh` installs Calico `v3.31.7` (iptables + VXLAN + WireGuard, `MTU=1440`) and pinned kube-proxy `v1.34.1` with `--conntrack-max-per-core=0`; `make smoke COMPONENT=cni` runs before `make bootstrap` on every smoke. The first full-platform attempt failed because the D3 kube-proxy tried to write read-only `/proc/sys/net/netfilter`, breaking ClusterIP and the ArgoCD pre-install hook; the internal API probe now fails fast on that condition. `envs/<env>/cni.yaml` enforces `local` and documents the external contract. **Not a catalog Application**; rollback is a D3 revert plus `make eks-down` (see [ci-cd.md](ci-cd.md)) |
| Cloud integration smoke | every smoke run also proves the cluster reaches the local cloud emulator (Floci): `make cloud-up` / `make smoke COMPONENT=cloud` green — bucket created and object round-tripped from an in-cluster Job; on by default, `--no-cloud` / `SMOKE_CLOUD=0` opts out. **Dev/CI tooling, not a platform component** (see [ci-cd.md](ci-cd.md)) |
| EKS substrate smoke | the required `Smoke` job boots the **full platform** on Floci's emulated **EKS** (real single-node k3s + ECR), the platform's only cluster substrate: `make eks-up` → `make smoke COMPONENT=cni` (substrate gate) → `make bootstrap ENV=local` → Vault seeded before the health gate → every `<name>-local` Application `Synced`/`Healthy` → `make smoke COMPONENT=eks` green (ECR push + in-cluster pull round-trip via the node registry mirror) → endpoint smoke. Proves EKS integration (IAM kubeconfig) + the ECR image path. **Dev/CI tooling, not a platform component** (see [ci-cd.md](ci-cd.md)) |
| Security CI | checkov **baseline gate** active (Phase 1): `.github/checkov-baseline.json` documents the local-git-server pod findings; new IaC findings fail the PR; re-evaluated at Phase 18 (see [security.md](security.md)) |
| Release automation | **path-scoped** triggers active (see [versioning.md](versioning.md)): only `feat`/`fix` commits touching the platform surface open release PRs (`exclude-paths` in `.release-please-config.json`); release-please runs on `push: main` only via the shared `shared-release-flow.yml` wrapper; tag signing runs when a release is created (manual dispatch re-sign removed) |
| Release promotion | tags are cut automatically and the release goes out as a **full release held off `latest`**; `release-publish.yml` (manual) is the only step that moves the `latest` pointer, on a human go/no-go (see [versioning.md](versioning.md)) |
| dev / qa / prod clusters | pending (provisioned by terraform/ansible, outside this repo) |

**PostgreSQL hardening · backup and restore (#123, #124).** All eight CNPG
`Cluster`s bound WAL archive lag to `archive_timeout: "5min"` outside `local`
(`60s` on `local` for the PITR smoke) and label their PVCs
`velero.io/exclude-from-backup: "true"` (via `inheritedMetadata`), which Velero
skips natively. `local` provisions a `cnpg-objectlock-test` scratch bucket
with versioning, Governance Object Lock (14d) and non-current version lifecycle
expiration, validated by the smoke. A dormant monthly
`CronJob/postgres-restore-verify` (`0 4 1 * *`) in `db-restore-test` restores
`postgres-app` into a temporary `Cluster`, checks `SELECT 1`/row counts,
records the RTO on the `Job` and always cleans up; radar rules flag failure,
overdue runs and RTO > 2h. See [restore.md](restore.md). External
bucket Object Lock/KMS and the IAM roles are created by Terraform; the first
live run on `local` (2026-12-30) measured an RTO of 84 s on a practically empty
database (see [backups.md](backups.md#validation-status)).

**PostgreSQL pooler, observability and backup IAM (#125, #126, #148).** These
close epic #118.

- `Pooler/postgres-app-pooler-rw` (PgBouncer, transaction mode) runs in all four
  environments. No service uses it by default; moving one is a host change
  ([onboarding](onboarding-new-service.md#33-connect-through-the-pooler-opt-in)).
- 20 metric alerts and 2 audit alerts, two Grafana dashboards and a
  [runbook](runbooks/postgres.md) per alert
  ([observability-radar.md](observability-radar.md#postgresql-alerts)).
- `dev`/`qa`/`prod` back up with EKS Pod Identity instead of static keys, and the
  policies forbid destroying protected backups
  ([backups.md](backups.md#eks-pod-identity)).

Not verified yet, because no such environment exists: Pod Identity, KMS and
Object Lock on real AWS; a real service with its K6 load test through the
pooler; and the disk alerts on a real volume.

## Known accepted limitations

| # | Limitation | Current behavior | To close |
| --- | --- | --- | --- |
| 1 | **Fully-local git serve (dev, not GitHub)** | Local **dev** ArgoCD can reconcile an in-cluster git serve (`git://<node>:9418`) instead of GitHub: `make local-git-up` mirrors this repo's HEAD verbatim onto the serve (`bootstrap/render-served-apps.sh`), while `make bootstrap` seeds the ArgoCD wiring (`argocd/apps-local.yaml`, `argocd/messaging-local.yaml`, `argocd/envoy/edge local (historical ref).yaml`) host-side with the placeholders resolved. The CI cluster smoke does **not** use the serve — it seeds the wiring host-side via `make bootstrap` | Publish the repo and swap `GIT_REPO_URL` back to GitHub to exercise the real source-of-truth path; the git serve stays dev-only tooling |
| 2 | **dev / qa / prod clusters pending** | Not provisioned (terraform/ansible outside this repo) | Provision per env; promote via `promote-test` (see [workflow.md](workflow.md)) |
| 3 | **OpenSSF Best Practices badge — silver blocked** | All silver criteria are met except `contributors_unassociated` and `bus_factor` (≥2): the project has a single maintainer (`CODEOWNERS` = `@Santiago1010`) | Achieved once a second **unassociated** contributor joins and is reflected in `CODEOWNERS` + `.github/GOVERNANCE.md`; passing badge is already achievable (see [.github/GOVERNANCE.md](../.github/GOVERNANCE.md), [docs/ci-cd.md](ci-cd.md)) |
| 4 | **OpenSSF Best Practices badge — gold blocked** | Beyond the silver gaps, gold requires `two_person_review` (≥50% of changes reviewed by someone other than the author), which is unrealisable while there is a single maintainer; all other gold criteria are Met or N/A (see [.github/SECURITY.md](../.github/SECURITY.md) security review, SPDX + copyright headers per source file) | Unblocked together with silver once a second, **unassociated** reviewer/maintainer exists; `two_person_review` then requires an explicit second reviewer on gold PRs |
| 5 | **NATS JetStream is idle and unauthenticated** | The ready-but-idle tier ships no `Stream`/`Consumer` CRs and no client auth; the server is reachable only in-cluster (`nats.data.svc.cluster.local:4222`). The `secret/messaging/<env>` contract exists, but no consumer uses it yet | Add NATS accounts/credentials with the first consumer, wire them through ESO and extend the contract; see [ADR-005](adr/adr-005-kafka-to-nats-jetstream.md) and [messaging.md](messaging.md) |
| 6 | **No service-mesh L7 features or golden signals** | The CNI substrate provides authenticated node-to-node transport only; there is no workload identity, retry/timeout/traffic split or mesh request metrics. Phase 14 M1/M2 monitors native component targets only (no mesh L7 metrics) | Requires a separate ADR before reintroducing a mesh or L7 observability; see [ADR-008](adr/adr-008-cni-native-mtls.md) and [observability-radar.md](observability-radar.md) |

## Intentional exclusions

- **No MinIO, no Unleash, no KafkaConnect/Debezium, no kafka-ui in-cluster.**
  They are deliberate scope cuts of the restart plan; Velero's local backend is
  the Floci S3 emulator.
- **No Consul and no Consul-k8s in-cluster** (ADR-001): native Kubernetes DNS
  replaces it.
- **No `latest` tags, no image builds**: infrastructure pins upstream
  releases; this repo builds nothing.
- **No cloud in-cluster.** The cloud emulator (Floci) is smoke/CI tooling
  ([ci-cd.md](ci-cd.md)): it runs on the runner and is published to a scratch
  namespace for the duration of a smoke run — it is never part of the platform
  catalog, and no real cloud account, IAM or per-cloud configuration is used.
  The same holds for its **EKS substrate** (`eks-emulator.sh`): the emulated EKS
  cluster and ECR registry *are* the local cluster substrate for a smoke run, are
  never members of the platform catalog, and the IAM key it mints is throwaway
  (deleted on `make eks-down`).

## Read this doc

- Before any change, check the [roadmap](roadmap.md) and the [deviations
  log](architecture.md#deviations-log): they are the normative record.
- `local` is the demo/CI substrate; treat everything it runs as the minimal
  but *complete* platform, not as a reduced copy.

## Migration Status (Phase A)

| Component/Migration | Status | Notes |
| --- | --- | --- |
| Keycloak → Zitadel | **Done (E1–E4)** | E0 inventoried dependencies; E1 deployed Zitadel with a dedicated `zitadel-db`, and E2 exposed the validated Envoy Gateway edge at `https://zitadel.local`. E3 closed with no OIDC clients or service deployments to migrate; E4 removed Keycloak, `keycloak-db`, Vault paths and all platform wiring. Zitadel is the sole IdP; the [runbook](zitadel-cutover.md) remains as the historical per-client procedure. See [ADR-004](adr/adr-004-keycloak-to-zitadel.md). |
| Kafka/Strimzi → NATS JetStream | **Done (C1–C4)** | NATS + NACK deployed idle (no `Stream`/`Consumer` CRs) via the optional `messaging-<env>` ApplicationSet; remove `argocd/messaging/<env>/{nats,nack}.yaml` for SNS/SQS mode. Contract `secret/messaging/<env>` carries `mode` + endpoints. Kafka/Strimzi removed in C3; the C4 runbook for the toggle and service-owned topology is in [messaging.md](messaging.md). |
| Linkerd → CNI-native mTLS | **Done (D0–D5)** | Static inventory and option evaluation in [ADR-008](adr/adr-008-cni-native-mtls.md); [poc/cni-mtls](../poc/cni-mtls/README.md) records the failed Cilium `1.20.5` gate. [ADR-009](adr/adr-009-calico-wireguard-fallback.md) and [poc/calico-wireguard](../poc/calico-wireguard/README.md) pin the Calico `v3.31.7` fallback, whose D2 gate passed on 2026-11-17 with cross-node HTTP and WireGuard peer/handshake/counter evidence. D3 landed `bootstrap/cni-emulator.sh`, `envs/<env>/cni.yaml` and `bootstrap/smoke-cni.sh` as bootstrap substrate (not a catalog Application); D4 removed Linkerd and D5 closed the docs. |
| Velero + Backups | **Done** | The three layers are implemented and live restore-validated on 2026-11-14: Velero scheduled backups, CNPG Barman base backups + WAL/PITR, and Vault Raft snapshot CronJob. `local` uses Floci S3; `dev`/`qa`/`prod` expect external buckets and Vault-provisioned credentials. See [backups.md](backups.md#validation-status). |
| CNPG RDS replacement | **Done** | The PITR + latest-backup restore smoke (`bootstrap/smoke-postgres-app.sh`) passed live on 2026-11-14, closing the RDS replacement gate. |

## Phase B additions (backup layer)

| Component | Namespace | Status | Notes |
| --- | --- | --- | --- |
| velero | velero | deployed (schedule + restore live-validated 2026-11-14) | Scheduled Kubernetes-object backup configs in all four envs; `local` uses Floci S3, external environments use their own bucket. The `floci-buckets` Job creates the local buckets. The schedule template re-ran to `Completed` (639 items; `velero-critical-namespaces-manual-20261114154830`) after the Floci bucket was recreated, and `bootstrap/smoke-velero.sh` performs a backup → delete namespace → restore round-trip. |
| CNPG backups + PITR | data | deployed (live restore validated 2026-11-14) | Both `Cluster`s (`postgres-app`, `zitadel-db`) are configured to write Barman base backups + WAL to object storage; daily `ScheduledBackup`s; credentials via `secret/cnpg/local` on `local` and EKS Pod Identity elsewhere (not yet run on real AWS). `bootstrap/smoke-postgres-app.sh` exercises PITR on `postgres-app` and latest-backup restore on `zitadel-db`. |
| Vault Raft snapshots | vault | deployed (restore drill validated 2026-11-14) | `CronJob/vault-raft-snapshot` is configured to save/validate/upload a Raft snapshot and apply retention; credentials via `secret/vault-snapshot/<env>`. `bootstrap/smoke-vault.sh` triggers a real Job and asserts `VAULT_SNAPSHOT_OK` + `VAULT_SNAPSHOT_UPLOADED`; the manual Raft restore drill recovered a canary KV. |

The backup operations, schedules, retention values, and restore runbooks live in
[backups.md](backups.md). Live restore validation completed on 2026-11-14 (see
[Validation status](backups.md#validation-status)).
