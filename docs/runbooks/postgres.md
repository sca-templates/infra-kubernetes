# PostgreSQL Alert Runbook

What to do when an alert from `PrometheusRule/sca-postgres` or the Loki audit
rules fires. Every alert links to its section here;
`bootstrap/test-alert-rules.sh` fails if a link breaks.

Commands use `postgres-app`; replace it with `zitadel-db` when the `cluster`
label says so. Set these first:

```bash
C=postgres-app
P="$(kubectl -n data get cluster "$C" -o jsonpath='{.status.currentPrimary}')"
sql() { kubectl -n data exec "$P" -c postgres -- psql -X -c "$1"; }
```

`kubectl exec` into `data` needs [break-glass access](../security.md#postgresql-break-glass-access)
outside `local`.

## Primary down

**Alert:** `PostgresPrimaryMissing`. No instance reports itself as primary, or
its metrics are gone.

1. See what the operator thinks:
   `kubectl -n data get cluster "$C" -o wide` and
   `kubectl -n data get pods -l cnpg.io/cluster="$C" -o wide`.
2. `Pending` pod: read its events. The usual causes are no node with
   `workload=database` or a volume bound to another zone.
3. `CrashLoopBackOff`: `kubectl -n data logs <pod> -c postgres --tail=50`. If it
   mentions space, go to [Disk full](#disk-full).
4. In `qa`/`prod` CNPG promotes a replica by itself. If it has not after a few
   minutes, check the operator:
   `kubectl -n cloudnative-pg logs deployment/cnpg-cloudnative-pg --tail=50`.
5. In `local`/`dev` there is one instance: it must come back or be
   [restored](../restore.md#disaster-restore-procedure).
6. All pods healthy but the alert stays: metrics are missing. Check the
   `observability/cnpg-instances` target in Prometheus.

Never delete a PVC to "unstick" a pod: it may hold the only copy of recent WAL.

## Disk full

**Alerts:** `PostgresDiskUsageHigh` (70%), `PostgresDiskUsageCritical` (85%).

1. Find what is growing:

   ```bash
   sql "select pg_size_pretty(sum(size)) as wal from pg_ls_waldir()"
   sql "select datname, pg_size_pretty(pg_database_size(datname)) from pg_database"
   sql "select slot_name, active, pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) as retained from pg_replication_slots"
   ```

2. Large WAL with failed archiving: go to
   [WAL archiving stopped](#wal-archiving-stopped). PostgreSQL keeps every
   segment until it is archived.
3. Large WAL held by an inactive slot: confirm with its owner that the consumer
   is gone, then `select pg_drop_replication_slot('<slot>')`.
4. Large data: raise `spec.storage.size` of the `Cluster` in Git. CNPG expands
   the volume online if the `StorageClass` allows it; it can never shrink.

Never delete files from `pg_wal` by hand.

These alerts need `kubelet_volume_stats_*`, which `local` does not expose
because `local-path` volumes are plain directories.

## WAL archiving stopped

**Alerts:** `PostgresWalArchiveFailing`, `PostgresWalArchiveStale` (nothing
archived for 15 minutes with segments waiting; the RPO is 5 minutes).

1. Read the error:

   ```bash
   sql "select last_archived_time, last_failed_wal, last_failed_time from pg_stat_archiver"
   kubectl -n data logs "$P" -c plugin-barman-cloud --tail=30
   ```

2. `AccessDenied`, or no credentials found: outside `local`, check the EKS Pod
   Identity association of this service account
   ([backups.md](../backups.md#eks-pod-identity)). It must exist **before** the
   pod starts; restart the instance after creating it.
3. `NoSuchBucket` on `local`: Floci was restarted. Re-sync `velero-local`.
4. Timeouts: check the egress rules in `cnpg-networkpolicies-<env>.yaml` and the
   S3 endpoint.
5. Once fixed, PostgreSQL retries alone. Confirm that `last_archived_time` moves
   and take a base backup if the gap was long.

## Backup failed or too old

**Alerts:** `PostgresBackupFailed`, `PostgresBackupTooOld` (36 h),
`PostgresBackupCriticallyOld` (72 h), `PostgresBackupNeverCompleted`.

1. `kubectl -n data get backup --sort-by=.metadata.creationTimestamp | tail -5`,
   then `kubectl -n data describe backup <name>` for the error.
2. Credential, bucket and network causes are the same as in
   [WAL archiving stopped](#wal-archiving-stopped).
3. No recent `Backup` object at all: check that the schedule is not suspended
   with `kubectl -n data get scheduledbackup`.
4. After fixing it, take one now:

   ```bash
   kubectl -n data create -f - <<EOF
   apiVersion: postgresql.cnpg.io/v1
   kind: Backup
   metadata:
     generateName: ${C}-manual-
   spec:
     cluster:
       name: ${C}
     method: plugin
     pluginConfiguration:
       name: barman-cloud.cloudnative-pg.io
   EOF
   ```

## Replication lag

**Alerts:** `PostgresReplicationLagHigh` (30 s), `PostgresReplicationLagCritical`
(5 min), `PostgresReplicaDisconnected`. Only `qa` and `prod` have replicas.

1. `sql "select application_name, state, replay_lag, pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)) as behind from pg_stat_replication"`.
2. Replica missing from the list: read its log. If it asks for WAL that no
   longer exists, it fetches it from the archive, so archiving must work.
3. One replica behind: look at its node (CPU, disk). All behind: a bulk write or
   a long transaction on the primary.
4. Do not trigger a switchover while lag is high.

## Connection saturation

**Alerts:** `PostgresConnectionsHigh` (70% of `max_connections`),
`PostgresConnectionsCritical` (90%).

1. `sql "select usename, application_name, state, count(*) from pg_stat_activity group by 1,2,3 order by 4 desc limit 15"`.
2. Many `idle`: a service has oversized pools. Lower its pool size.
3. Many `idle in transaction`: go to
   [Long or idle transactions](#long-or-idle-transactions).
4. Real demand: move the busiest service to the pooler, which is a host change
   ([onboarding](../onboarding-new-service.md#33-connect-through-the-pooler-opt-in)).
5. Raise `max_connections` last: it needs a restart and more memory.

## Long or idle transactions

**Alerts:** `PostgresLongRunningTransaction` (15 min),
`PostgresIdleInTransaction` (5 min).

1. `sql "select pid, usename, application_name, state, now()-xact_start as age, left(query,80) from pg_stat_activity where xact_start is not null order by xact_start limit 10"`.
2. Ask the service owner. A migration or a report may be legitimate.
3. Cancel the statement with `select pg_cancel_backend(<pid>)`. If the session
   is idle, `select pg_terminate_backend(<pid>)`: its work is rolled back.
4. If it repeats, set a limit on the role
   (`ALTER ROLE <role> SET idle_in_transaction_session_timeout = '60s'`).

## Transaction ID age

**Alerts:** `PostgresXidAgeHigh` (1,000 million), `PostgresXidAgeCritical`
(1,500 million). PostgreSQL refuses writes near 2,100 million.

1. Find what stops the cleanup: an old transaction (previous section), an
   inactive replication slot ([Disk full](#disk-full)), or a prepared
   transaction (`select * from pg_prepared_xacts`).
2. Remove the blocker, then find the oldest tables of the database:
   `select oid::regclass, age(relfrozenxid) from pg_class where relkind in ('r','m','t') order by 2 desc limit 10`.
3. Run `VACUUM (FREEZE, VERBOSE) <table>` on them, one at a time. It does not
   block reads or writes, but it does use I/O.

## Pooler

**Alerts:** `PgBouncerDown`, `PgBouncerClientsWaiting`.

1. `kubectl -n data get pods -l cnpg.io/poolerName=postgres-app-pooler-rw -o wide`
   and `kubectl -n data logs deployment/postgres-app-pooler-rw --tail=30`.
2. Pooler down: services that use it can go back to `postgres-app-rw` with the
   same host change. Services with direct connections are not affected.
3. Clients waiting: every server connection is busy. Look for slow or long
   transactions first; raise `default_pool_size` only if the
   [connection budget](../onboarding-new-service.md#33-connect-through-the-pooler-opt-in)
   allows it.

## Compromised credential

**Alerts:** `PostgresRoleCreatedOutsideVault` (critical),
`PostgresUnexpectedDdlOrGrant` (warning). Also use this section when a password
leaks.

1. Find who did it. In Grafana, open *PostgreSQL operations → Audit trail*, or
   query Loki:
   `{namespace="data", container="postgres"} |= "\"logger\":\"pgaudit\""`.
2. If someone on the team made an approved break-glass change, note it in the
   ticket and stop here.
3. Otherwise contain it: `ALTER ROLE <role> NOLOGIN`, then
   `select pg_terminate_backend(pid) from pg_stat_activity where usename='<role>'`.
   For the roles declared as `DatabaseRole`, change them in Git too or CNPG
   will enable them again.
4. Rotate the password in Vault. ESO projects it and CNPG applies it. Restart
   the consumers.
5. Drop roles that nobody can explain, after reviewing what they own.
6. Compare the schema and grants with the migrations. If data was changed,
   restore to a point before it
   ([point-in-time restore](../backups.md#point-in-time-restore)).

The audit trail has a limit: a superuser can turn `pgaudit` off for its own
session. The rules catch mistakes and ordinary misuse, not a careful attacker
who already is a superuser.

## Zone loss

No single alert: expect [Primary down](#primary-down) and
[Replication lag](#replication-lag) at the same time as unready nodes.

1. `kubectl get nodes -L topology.kubernetes.io/zone` to confirm the zone.
2. `qa`/`prod`: CNPG promotes a replica in a surviving zone. Confirm that
   `currentPrimary` changed and that archiving still works.
3. EBS volumes cannot move between zones, so the lost instance stays `Pending`
   until its zone returns. If the zone will not return, remove that instance and
   its PVC with `kubectl cnpg destroy "$C" <instance-number>`; CNPG clones a new
   one. Only do it with a healthy primary and a recent backup.
4. If every instance was in the lost zone (always the case in `dev`),
   [restore from the object store](../restore.md#disaster-restore-procedure).

Anti-affinity is `preferred`, so CNPG tries to spread the instances but does not
guarantee it. Check the current placement before you need it.
