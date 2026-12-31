# PostgreSQL Restore and RTO Runbook

CloudNativePG (CNPG) restores **always bootstrap a new `Cluster`** from the
Barman Cloud plugin's `ObjectStore`; they never overwrite a live `Cluster` in
place. Velero restores the surrounding Kubernetes objects, not PostgreSQL data
([backups.md](backups.md) explains the three complementary layers).

## Recovery objectives

| Objective | Target | Where enforced |
| --- | --- | --- |
| RPO | **5 minutes** outside `local` | `archive_timeout: "5min"` in all eight `Cluster`s; `local` keeps `60s` so the PITR smoke does not wait for a full WAL segment |
| RTO | **2 hours (7200s)** | `PostgresRestoreRtoExceeded` radar alert; measured monthly by `CronJob/db-restore-test/postgres-restore-verify` |
| Verification cadence | Monthly, `0 4 1 * *` (1st at 04:00 UTC) | `concurrencyPolicy: Forbid`, `startingDeadlineSeconds: 300` |

`local`, `dev`, `qa` and `prod` retain their deliberate Barman retention
policies (7d / 30d / 30d / 90d). Object Lock uses a **14-day Governance** period
on a scratch bucket shorter than those retentions so Barman's own retention
policy can still expire old WAL/base backups.

## Monthly restore verification Job

`CronJob/postgres-restore-verify` in `db-restore-test` is dormant by default so
it never consumes CPU on the single-node local substrate during the smoke.
Each run:

1. Deletes any leftover `Cluster/postgres-app-restore-verify` and its PVCs.
2. Creates a temporary CNPG `Cluster` with `bootstrap.recovery` pointing at
   `ObjectStore/postgres-app-restore-<env>` in the **same** namespace (the
   Barman Cloud plugin does not resolve `barmanObjectName` across namespaces).
   Set `RESTORE_TARGET_TIME` (RFC3339) on the CronJob to exercise PITR instead
   of latest-backup recovery.
3. Waits for `Ready`, then the `verify` container runs `SELECT 1`, counts `app`
   schema tables/rows and prints the check timestamp over `verify-full` TLS.
   Set `EXPECTED_MIN_ROWS` when services onboard and publish row expectations.
4. Records `sca.io/restore-rto-seconds` and `sca.io/restore-result` on the
   `Job`, prints `RESTORE_RTO_SECONDS=<s> result=ok|fail`, and **always**
   deletes the temporary `Cluster` and its PVCs in a `finally` block, including
   on failure.

RBAC is a namespace-scoped `Role` in `db-restore-test` (create/get/list/watch/
patch/delete `Cluster`s, deletecollection PVCs, get/patch `Job`s); there is no
access to `data`, no Service and no ingress except the temporary database
port `5432` from pods inside `db-restore-test`.

### Trigger a verification run and read a compact report

```bash
# Trigger one run (normally fired by the monthly schedule).
job="postgres-restore-verify-$(date +%Y%m%d%H%M%S)"
kubectl -n db-restore-test create job --from=cronjob/postgres-restore-verify "$job"

# Wait and print only the RESTORE_* markers and the RTO annotations.
kubectl -n db-restore-test wait --for=condition=complete "job/${job}" --timeout=2h
for c in orchestrator verify; do
  kubectl -n db-restore-test logs "job/${job}" -c "$c" | grep -E 'RESTORE_|K8S_API_ERROR' || true
done
kubectl -n db-restore-test get job "$job" \
  -o jsonpath='{range .metadata.annotations}{@}{"\n"}{end}' | grep 'sca.io/restore-'
```

The cluster smoke can run the same check on demand with
`SMOKE_CNPG_RESTORE_JOB=1 make smoke COMPONENT=postgres-app`; it prints only
the `RESTORE_*` markers and the RTO annotation (no full pod logs). The measured
value and run date belong in issue #124 and in
[backups.md](backups.md#validation-status).

### Radar alerts

`PrometheusRule/sca-radar` in `observability` evaluates:

| Rule | Condition | Radar action |
| --- | --- | --- |
| `sca:postgres_restore_rto_seconds:max` | `kube_job_status_completion_time - kube_job_status_start_time` for `db-restore-test` restore Jobs | RTO series for dashboards |
| `PostgresRestoreJobFailed` | `kube_job_status_failed > 0` | check container logs and rerun the drill |
| `PostgresRestoreOverdue` | >32 days since `kube_cronjob_status_last_schedule_time` | check CronJob suspension, schedule and kube-state-metrics |
| `PostgresRestoreRtoExceeded` | measured RTO > `7200s` | investigate object-store transfer and CNPG bootstrap timings |

All three alerts carry `radar="true"` and `severity: info`: they flag, never
page and never auto-sync.

## Disaster restore procedure

Use this when a live database must be recovered. Do **not** restore in place and
do **not** delete the source `Cluster` or its object-store prefix.

1. **Freeze writes** to the affected service and record the target time (UTC,
   RFC3339) if PITR is needed. Check the newest available base backup and WAL
   archive on the `ObjectStore` first:

   ```bash
   kubectl -n data describe cluster postgres-app objectstore postgres-app-<env>
   ```

2. **Bootstrap a new `Cluster`** in `data` (or in an isolated scratch namespace
   with a same-namespace `ObjectStore` and the credentials from
   `secret/postgres-app/<env>`). Set `database`/`owner` to `app`/`app` for
   `postgres-app` and `zitadel`/`zitadel` for `zitadel-db`.

   Outside `local`, **first create a Pod Identity association for the new
   cluster**. CNPG names the service account after the `Cluster`, so
   `postgres-app-recovery` does not inherit the access of `postgres-app` and
   cannot read the backups without its own:

   ```bash
   aws eks create-pod-identity-association --cluster-name <cluster> \
     --namespace data --service-account postgres-app-recovery \
     --role-arn <restore-reader-role-arn>
   ```

   Use the writer role instead if the recovered cluster will stay in service,
   because it must then archive its own WAL.

   ```bash
   kubectl -n data apply -f - <<EOF
   apiVersion: postgresql.cnpg.io/v1
   kind: Cluster
   metadata:
     name: postgres-app-recovery
   spec:
     instances: 1
     imageName: ghcr.io/cloudnative-pg/postgresql:18.4-standard-trixie
     storage:
       size: 10Gi
     bootstrap:
       recovery:
         source: barman-cloud
         secret:
           name: postgres-app-credentials
         database: app
         owner: app
         recoveryTarget:
           targetTime: "2026-12-29T04:00:00Z"
     externalClusters:
       - name: barman-cloud
         plugin:
           name: barman-cloud.cloudnative-pg.io
           parameters:
             barmanObjectName: postgres-app-prod
             serverName: postgres-app
   EOF
   kubectl -n data wait --for=condition=Ready cluster/postgres-app-recovery --timeout=2h
   ```

   Omit `recoveryTarget` for latest-backup recovery. Adjust `storage.size` and
   `barmanObjectName` to the environment profile; for `local` add the Floci
   checksum env vars shown in `objectstore-postgres-app-local.yaml`.

3. **Verify data** on the new primary before pointing consumers at it
   (`SELECT 1`, row counts, newest record timestamp, application-level checks).

4. **Repoint consumers** (in service repos, via GitOps) to
   `postgres-app-recovery-rw.data.svc.cluster.local`, or swap the source
   `Cluster` only after the recovered one is verified and backed up.

5. **Record the elapsed time** from incident start to verified data, compare it
   against the 2h RTO, and note any gap in the incident log.

## Object Lock verification

The `local` `floci-buckets` `PreSync` Job creates `cnpg-objectlock-test` with
versioning, Governance Object Lock (14 days) and `NoncurrentVersionExpiration`
(7 days) for non-current versions. `make smoke COMPONENT=postgres-app` runs a
short AWS CLI Job that puts an object, asserts `GetObjectRetention` reports
`GOVERNANCE`, proves deleting the protected version fails, verifies the lifecycle rule
and removes its scratch object with `--bypass-governance-retention`.

On `dev`/`qa`/`prod`, Object Lock and KMS encryption are provisioned by
Terraform together with the bucket and IAM roles. The policies in
`infrastructure/postgres-app/iam/` deny `s3:BypassGovernanceRetention` to the
CNPG role, so a compromised workload cannot destroy protected backups. They are
tested on an emulator, not yet on real AWS (see
[backups.md](backups.md#eks-pod-identity)).

## Related

- [backups.md](backups.md) — schedules, credentials, retention, EKS Pod Identity
- [observability-radar.md](observability-radar.md) — radar alert contract
