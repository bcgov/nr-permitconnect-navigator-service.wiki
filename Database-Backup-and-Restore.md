# Database Backup and Restore

## Table of Contents

- [Overview](#overview)
- [pgBackRest Backup Architecture](#pgbackrest-backup-architecture)
  - [Repository Architecture (repo1 vs repo2)](#repository-architecture-repo1-vs-repo2)
  - [Backup Schedules and Retention](#backup-schedules-and-retention)
  - [S3 Remote Storage Configuration](#s3-remote-storage-configuration)
- [Operational Backup Runbooks](#operational-backup-runbooks)
  - [Verifying and Listing Backups (`pgbackrest info`)](#verifying-and-listing-backups-pgbackrest-info)
  - [Triggering an Ad-Hoc On-Demand Backup](#triggering-an-ad-hoc-on-demand-backup)
- [Restore Procedures](#restore-procedures)
  - [Restore Strategy Overview: Surgical vs In-Place](#restore-strategy-overview-surgical-vs-in-place)
  - [Forensic Discovery: Pinpointing the Corruption Timestamp](#forensic-discovery-pinpointing-the-corruption-timestamp)
  - [Ephemeral Inspection Sandbox (Non-Destructive Clone)](#ephemeral-inspection-sandbox-non-destructive-clone)
    - [Security and Environment Boundary](#security-and-environment-boundary)
    - [Deploying the Ephemeral Sandbox Cluster](#deploying-the-ephemeral-sandbox-cluster)
    - [Connecting and Inspecting Data](#connecting-and-inspecting-data)
  - [Surgical Table Recovery Runbook (Scenario A)](#surgical-table-recovery-runbook-scenario-a)
  - [Complete Teardown and Decommissioning](#complete-teardown-and-decommissioning)
  - [Catastrophic In-Place Cluster Restore (Scenario B)](#catastrophic-in-place-cluster-restore-scenario-b)
- [Backup Pod Taxonomy](#backup-pod-taxonomy)
- [Backup Troubleshooting](#backup-troubleshooting)
  - [Benign CNI "No Route to Host" Race on Batch Pods](#benign-cni-no-route-to-host-race-on-batch-pods)
  - [Benign Configuration Hash Mismatch During Convergence](#benign-configuration-hash-mismatch-during-convergence)
  - [Repo-Host Pod Fails When S3 Secret Is Missing](#repo-host-pod-fails-when-s3-secret-is-missing)
  - [Repo1 PVC Storage Pressure (WAL Archiving)](#repo1-pvc-storage-pressure-wal-archiving)
- [Related Documentation](#related-documentation)

---

## Overview

Permit Connect Navigator Service uses **pgBackRest**, natively managed and orchestrated by the Crunchy PostgreSQL Operator (PGO).

Legacy backup solutions (such as the standalone BCDevOps `backup-container` CronJob) are retired. pgBackRest provides enterprise-grade continuous Write-Ahead Log (WAL) archiving, multi-repository redundancy, and Point-In-Time Recovery (PITR).

---

## pgBackRest Backup Architecture

### Repository Architecture (repo1 vs repo2)

CrunchyDB is configured with up to two pgBackRest repositories:

```mermaid
flowchart LR
    PG[(PostgreSQL Primary)] -->|WAL Streaming & Snapshots| RB[pgBackRest Host]
  RB -->|In-cluster copy| R1[(repo1: NetApp PVC)]
  RB -->|Off-cluster copy| R2[(repo2: S3 Object Storage)]
```

- **`repo1` — In-cluster PVC (`netapp-file-backup`):** Available in every environment and retains seven backup sets plus the WAL needed to recover within that retention window. Because it remains in the OpenShift storage environment, it does not protect against loss of that storage environment.
- **`repo2` — S3 Object Storage (BC Gov Object Storage / Ceph):** Configured in production only and retains 365 full backups. Its value is a longer recovery history stored outside the OpenShift storage environment, not a simpler or faster restore process.

### Backup Schedules and Retention

| Environment | Repository | Storage Class / Bucket | Schedule (Full) | Schedule (Incr) | Retention |
| --- | --- | --- | --- | --- | --- |
| **Dev** | `repo1` (PVC) | `netapp-file-backup` (2Gi) | `0 8 * * *` (08:00 UTC) | `0 0,12,20 * * *` | 7 count |
| **Test** | `repo1` (PVC) | `netapp-file-backup` (2Gi) | `0 8 * * *` | `0 0,12,20 * * *` | 7 count |
| **Prod** | `repo1` (PVC) | `netapp-file-backup` (3Gi) | `0 9 * * *` (09:00 UTC) | `0 1,13,21 * * *` | 7 count |
| **Prod** | `repo2` (S3) | `padprd` (`/crunchy`) | `0 9 * * *` | `0 1,13,21 * * *` | 365 count (Full) |

> [!NOTE]
> The upstream `crunchy-postgres` subchart writes one retention value across both repositories. The `database.yaml` workflow applies a post-deployment patch that sets `repo2-retention-full: "365"`, retaining daily S3 full backups for one year without filling the local NetApp PVC.

### S3 Remote Storage Configuration

Remote S3 repositories connect to BC Gov Object Storage:

- **Endpoint:** `https://nrs.objectstore.gov.bc.ca`
- **Region:** `ca-central-1`
- **URI Style:** `path`
- **Credentials:** Sourced from the Kubernetes secret `s3-pgbackrest` in the target namespace (containing key `s3.conf`).

---

## Operational Backup Runbooks

### Verifying and Listing Backups (`pgbackrest info`)

To verify/inspect all completed backups, stanza health, and available WAL archives:

```bash
export NAMESPACE=<YOURNAMESPACE>
export PRIMARY_POD=$(oc get pod -n "$NAMESPACE" -l postgres-operator.crunchydata.com/cluster=crunchy,postgres-operator.crunchydata.com/role=master -o jsonpath='{.items[0].metadata.name}')
export REPO_POD=$(oc get pods -n "$NAMESPACE" -l postgres-operator.crunchydata.com/cluster=crunchy,postgres-operator.crunchydata.com/data=pgbackrest -o jsonpath='{.items[0].metadata.name}')

# Option 1: Execute directly on the primary pod
oc exec -n $NAMESPACE -c database $PRIMARY_POD -- pgbackrest info

# Option 2: Execute via the dedicated pgBackRest repo-host pod
oc exec -n $NAMESPACE -c pgbackrest $REPO_POD -- pgbackrest info
```

To inspect one repository, add `--repo=<REPOSITORY_NUMBER>` to either command. For example, to inspect S3 (`repo2`):

ex:

```bash
oc exec -n $NAMESPACE -c pgbackrest $REPO_POD -- pgbackrest info --repo=2
```

Expected output resembles:

```log
stanza: db
    status: ok
    cipher: none

    db (current)
        wal archive min/max (18): 000000010000000000000001/000000010000000000000008

        full backup: 20260903-080002F
            timestamp start/stop: 2026-09-03 08:00:02 / 2026-09-03 08:01:14
            wal start/stop: 000000010000000000000002 / 000000010000000000000002
            database size: 48.2MB, database backup size: 48.2MB
            repo1: backup set size: 12.1MB, backup size: 12.1MB
```

> [!NOTE]
> You can also inspect the corresponding Object Storage bucket in [BCBox](https://bcbox-prod-master.apps.silver.devops.gov.bc.ca/). Refresh the bucket and object listing before checking for the latest backup.

### Triggering an Ad-Hoc On-Demand Backup

To trigger an immediate backup outside of scheduled CronJobs (e.g., prior to a major release or cutover):

Patch `spec.backups.pgbackrest.manual` on the `PostgresCluster` resource:

```bash
export NAMESPACE=<YOURNAMESPACE>

# Trigger a manual full backup on repo1
oc patch postgrescluster crunchy -n $NAMESPACE --type=merge -p '{
  "spec": {
    "backups": {
      "pgbackrest": {
        "manual": {
          "repoName": "repo1",
          "options": ["--type=full"]
        }
      }
    }
  }
}'
```

> [!NOTE]
> Set the backup type and repository explicitly, such as `full` and `repo1`.

Verify the backup job starts:

```bash
oc get jobs -n $NAMESPACE -l postgres-operator.crunchydata.com/pgbackrest-backup=manual
```

---

## Restore Procedures

### Restore Strategy Overview: Surgical vs In-Place

When data is corrupted, dropped, or modified erroneously, choosing the right recovery strategy is critical to preventing additional data loss.

| Scenario | Typical Cause | Recommended Strategy | Impact on Live Database |
| --- | --- | --- | --- |
| **Scenario A: Localized / Logical Corruption** | Accidental `UPDATE` / `DELETE` without a `WHERE` clause, bad migration, dropped table, or application logic bug. | **Surgical Table Recovery:** Spin up an ephemeral clone (`crunchy-inspect`), dump *only* the affected tables, and import them into the live database. | **Zero downtime** for unrelated tables; preserves all legitimate transactions that occurred after the corruption event. |
| **Scenario B: Catastrophic / Structural Corruption** | Filesystem corruption, storage loss, ransomware, or entire schema wiped with cascade drops. | **Full In-Place Cluster Restore (PITR):** Stop the live database, reset `PGDATA`, and replay all WAL logs up to the pre-corruption timestamp. | **Downtime required;** permanently rolls back the entire database and discards any transactions committed after the cutoff target. |

> [!WARNING]
> ***NEVER*** perform an in-place restore directly on your primary cluster to "test" whether a backup contains clean data.
> An in-place restore is destructive to all transactions that occurred after the restore target. Always investigate and verify timestamps in an ephemeral sandbox first.

---

### Forensic Discovery: Pinpointing the Corruption Timestamp

Before restoring any data, use the database and platform logging tools to narrow down the corruption window instead of guessing timestamps:

#### 1. PCNS Audit Schema (`audit.logged_actions`)

PCNS records all table mutations via internal database triggers (see [Software Architecture](Software-Architecture#auditing)). Triggers log the exact transaction timestamp (`action_tstamp_tx`), the acting role, and the prior row state.

Connect to the live primary database and query the audit table:

```sql
SELECT action_tstamp_tx, action, table_name, original_data, query
FROM audit.logged_actions
WHERE table_name = 'enquiry'
ORDER BY action_tstamp_tx DESC
LIMIT 20;
```

If a rogue query or bug ran at `2026-09-08 14:32:15.123456+00`, set your recovery target to 1 second prior: `2026-09-08 14:32:14`.

#### 2. OpenShift / Kibana Ingress Logs

Search OpenShift Router or application API logs for error spikes (`500`) or specific mutating requests (`POST`, `PUT`, `DELETE`) matching the user report to isolate the incident to a narrow time window.

#### 3. PostgreSQL Write-Ahead Logs

WAL is a binary record of physical changes; it does not retain the original SQL text. Consequently, `pg_waldump` cannot reliably identify an accidental `DELETE`, `DROP`, or the affected rows. A database administrator may use transaction IDs and commit records to corroborate a time already identified through audit or application logs, but WAL should not be the primary discovery method.

#### 4. Backup Boundaries (`pgbackrest info` and `backup.manifest`)

Run [`pgbackrest info`](#verifying-and-listing-backups-pgbackrest-info) to inspect available full and incremental backup sets and their start/stop timestamps. The `backup.manifest` stored inside each pgBackRest backup records exact `backup-timestamp-start` and `backup-timestamp-stop` values.

---

### Ephemeral Inspection Sandbox (Non-Destructive Clone)

#### Security and Environment Boundary

> [!IMPORTANT]
> Production credentials and production data must ***NEVER*** be placed in the `dev` namespace.
>
> The `dev` namespace hosts ephemeral PR environments, developer permissions are broader, and secrets are more accessible. Transferring raw production backups to `dev` violates BC Gov security and FOIPPA privacy policies.
>
> ***Always*** deploy the ephemeral inspection cluster inside the `prod` namespace:
>
> 1. It securely utilizes the existing `s3-pgbackrest` secret and credentials already scoped to the production namespace.
> 2. It enables cloning from **`repo2`** (long-term S3 object storage), providing up to 365 days of point-in-time recovery without local storage coupling or intra-namespace network restrictions.
> 3. **Production Quota Headroom:** The production namespace quota is **2 CPU / 4 GiB Memory / 32 GiB Storage**. The production cluster requests `150m` CPU, `1Gi` memory, and `6Gi` total storage. A temporary inspection cluster requesting `100m` CPU, `256Mi` memory, and `3Gi` storage fits comfortably within quota headroom.

Set the production namespace before running the commands in this procedure:

```bash
export NAMESPACE=<YOURPRODNAMESPACE>
```

#### Deploying the Ephemeral Sandbox Cluster

> [!NOTE]
> **How pgBackRest Selects the Backup (Looks Backwards in Time):**
> When given `--type=time --target="<timestamp>"`, pgBackRest always searches backwards in time through its backup manifest to find the closest backup taken **before or at** the target timestamp ($\text{backup start time} \le \text{target timestamp}$). It restores the physical data files from that preceding backup, and then PostgreSQL replays WAL files forward until it reaches the exact target timestamp.
>
> Because PGO v5 automatically promotes the database upon reaching the target timestamp, PostgreSQL exits recovery mode. If you need to inspect a different point in time (earlier or later), you must delete the inspection cluster and redeploy it with the updated `--target`.
>
> **Optional:** Apply this network policy if the namespace denies ingress by default. It permits PostgreSQL, pgBackRest, and Patroni traffic among `crunchy-inspect` pods.
>
> ```bash
> cat <<EOF | oc -n $NAMESPACE apply -f -
> apiVersion: networking.k8s.io/v1
> kind: NetworkPolicy
> metadata:
>   name: allow-crunchy-inspect-internal
>   labels:
>     postgres-operator.crunchydata.com/cluster: crunchy-inspect
> spec:
>   podSelector:
>     matchLabels:
>       postgres-operator.crunchydata.com/cluster: crunchy-inspect
>   ingress:
>     - from:
>         - podSelector:
>             matchLabels:
>               postgres-operator.crunchydata.com/cluster: crunchy-inspect
>       ports:
>         - protocol: TCP
>           port: 5432 # PostgreSQL
>         - protocol: TCP
>           port: 8432 # pgBackRest TLS server
>         - protocol: TCP
>           port: 8008 # Patroni REST API
> EOF
> ```

```bash
cat <<EOF | oc -n $NAMESPACE apply -f -
apiVersion: postgres-operator.crunchydata.com/v1beta1
kind: PostgresCluster
metadata:
  name: crunchy-inspect
spec:
  openshift: true
  image: artifacts.developer.gov.bc.ca/bcgov-docker-local/crunchy-postgres:ubi9-18.1-20260910
  postgresVersion: 18
  instances:
    - name: inspect
      replicas: 1
      resources:
        requests:
          cpu: 100m
          memory: 256Mi
        limits:
          cpu: 500m
          memory: 512Mi
      dataVolumeClaimSpec:
        accessModes: ["ReadWriteOnce"]
        resources:
          requests:
            storage: 3Gi
        storageClassName: netapp-block-standard
  dataSource:
    postgresCluster:
      clusterName: crunchy
      repoName: repo2
      options:
        - --type=time
        - --target="2026-09-17 14:00:00+00" # UTC target for point-in-time recovery
  backups:
    pgbackrest:
      configuration:
        - secret:
            name: s3-pgbackrest
      global:
        repo2-path: /padprd
        repo2-s3-uri-style: path
      repos:
        - name: repo2
          s3:
            bucket: pcnspr
            endpoint: https://nrs.objectstore.gov.bc.ca
            region: ca-central-1
EOF
```

> [!NOTE]
> Wait for the inspection database to initialize before connecting:
>
> ```bash
> oc wait -n $NAMESPACE postgrescluster/crunchy-inspect \
>   --for=condition=PGBackRestReplicaCreate --timeout=45m
> oc get pods -n $NAMESPACE \
>   -l postgres-operator.crunchydata.com/cluster=crunchy-inspect
> ```

---

#### Connecting and Inspecting Data

Once the restore Job completes and the pod `crunchy-inspect-inspect-...` transitions to `Running`:

##### 1. Forward Port Directly to Inspection Pod

```bash
export LOCAL_PORT_INSPECT=15434
export INSPECT_PRIMARY_POD=$(oc get pod -n $NAMESPACE \
  -l postgres-operator.crunchydata.com/cluster=crunchy-inspect,postgres-operator.crunchydata.com/role=master \
  -o jsonpath='{.items[0].metadata.name}')
oc -n $NAMESPACE port-forward pod/$INSPECT_PRIMARY_POD $LOCAL_PORT_INSPECT:5432
```

##### 2. Retrieve Authentication Password

Because the database volume was cloned from `crunchy`, the internal database user credentials match the **source** cluster's password, **not** the newly generated `crunchy-inspect-*` secret. Retrieve the source credentials as described in [Retrieving Credentials](Database#retrieving-credentials).

##### 3a. Connect via DBeaver (GUI)

- **Host:** `localhost`
- **Port:** `$LOCAL_PORT_INSPECT` (default in these examples: `15434`)
- **Database:** `$DB_NAME` (or `$ADMIN_DB_NAME`)
- **Username:** `$DB_USER` (or `$ADMIN_USER`)
- **Password:** `$DB_PASS` (or `$ADMIN_PASS`)
- **SSL Mode (Mandatory):**
  - PGO sets `hostssl all all all scram-sha-256` in `pg_hba.conf`. Plaintext connections are immediately dropped with `connection reset by peer`.
  - Under **SSL**, set **SSL mode** to `require`.

##### 3b. Query Directly via CLI

```bash
PGPASSWORD=$ADMIN_PASS psql "host=localhost port=$LOCAL_PORT_INSPECT dbname=crunchy user=postgres sslmode=require" \
  -c "SELECT count(*), max(updated_at) FROM <some_table>;"
```

##### 4. Inspecting and Adjusting the Target Time

Once connected to the inspection pod, you can verify the current state of the database and determine if the current target time is an appropriate state for recovery.

To check if you need to step backward/forward to a newer target time, query the latest audit entry, to ensure you're not too far away from your intended target time:

```bash
PGPASSWORD=$ADMIN_PASS psql "host=localhost port=$LOCAL_PORT_INSPECT dbname=crunchy user=postgres sslmode=require" \
  -c "SELECT max(action_tstamp_tx) AS latest_audit_event FROM audit.logged_actions;"
```

If the restored state is not the intended recovery point, delete the inspection cluster and recreate it with a different target time:

```bash
# This command will stall until everything associated with it is deleted.
oc -n $NAMESPACE delete postgrescluster crunchy-inspect
```

When deletion completes, apply the [manifest](#deploying-the-ephemeral-sandbox-cluster) with the new target time.

---

### Surgical Table Recovery Runbook (Scenario A)

Once the clean historical state is identified in `crunchy-inspect`, surgically extract only the affected table(s) and insert them into the live database:

#### Step 1: Forward Port to Live Primary Database

```bash
export LOCAL_PORT_PRIMARY=15432
export PRIMARY_POD=$(oc get pod -n $NAMESPACE \
  -l postgres-operator.crunchydata.com/cluster=crunchy,postgres-operator.crunchydata.com/role=master \
  -o jsonpath='{.items[0].metadata.name}')
oc -n $NAMESPACE port-forward pod/$PRIMARY_POD $LOCAL_PORT_PRIMARY:5432
```

#### Step 2: Export Clean Table from the Inspection Clone

> [!NOTE]
> Steps 2 and 3 can also be performed in DBeaver.

Export the table data using individual `INSERT` statements:

```bash
PGPASSWORD=$DB_PASS pg_dump "host=localhost port=$LOCAL_PORT_INSPECT dbname=crunchy user=crunchy sslmode=require" \
  -t <TABLE_NAME> \
  --data-only \
  --inserts \
  > /tmp/clean_table_data.sql
```

> [!TIP]
> **Why `--inserts` matters:**
> Using `--inserts` outputs individual, human-readable SQL `INSERT INTO ...` statements instead of bulk COPY blocks. This allows you to inspect the dump and edit it before running the import.

---

#### Step 3: Review and Import into the Live Primary Database

##### Review and Trim the Export File

Open `/tmp/clean_table_data.sql` in an editor of your choice and review the generated statements:

- **If rows were deleted:** Keep only the missing rows in the file. Delete any unneeded `INSERT` statements for rows that already exist in production to prevent primary key conflicts (`duplicate key value violates unique constraint`).
- **If rows were corrupted in place:** Either manually delete the corrupted rows from the live database first, or convert the relevant statements in `/tmp/clean_table_data.sql` into `UPDATE` statements or `INSERT ... ON CONFLICT (...) DO UPDATE` blocks.

##### Apply Data to Live Primary

Before changing production, save the affected table's current data and verify that the dump is readable:

```bash
export TABLE_NAME="<SCHEMA.TABLE>"
export LIVE_TABLE_BACKUP="/tmp/${TABLE_NAME//./_}-before-recovery-$(date +%Y%m%d%H%M%S).dump"

PGPASSWORD=$ADMIN_PASS pg_dump "host=localhost port=$LOCAL_PORT_PRIMARY dbname=crunchy user=postgres sslmode=require" \
  --table="$TABLE_NAME" \
  --data-only \
  --format=custom \
  --file="$LIVE_TABLE_BACKUP"

# Verify the backup readability
pg_restore --list "$LIVE_TABLE_BACKUP" >/dev/null
```

Do not proceed if either command fails. Retain this dump until the recovered data has been verified.

Apply the sanitized SQL as a single transaction that rolls back if any statement fails:

```bash
PGPASSWORD=$ADMIN_PASS psql "host=localhost port=$LOCAL_PORT_PRIMARY dbname=crunchy user=postgres sslmode=require" \
  --single-transaction \
  --set=ON_ERROR_STOP=on \
  --file=/tmp/clean_table_data.sql
```

> [!IMPORTANT]
> **Audit Triggers & Direct Primary Routing:**
>
> - Importing through PostgreSQL still executes standard application triggers such as `audit.if_modified_func()`. Verify how the administrative user is recorded in `audit.logged_actions` before relying on audit attribution.
> - Always execute imports through a port-forward to the **current primary pod**, not through pgBouncer or the selectorless `crunchy-primary` service.
> - pgBouncer limits transaction pooling parameters and rejects superuser logins, which can interfere with direct primary operations.

---

### Complete Teardown and Decommissioning

After the data is restored and verified in production, disconnect the port forwards and decommission the inspection cluster to reclaim namespace storage and compute quota:

```bash
# 1. Delete the inspection PostgresCluster
oc -n $NAMESPACE delete postgrescluster crunchy-inspect

# 2. If created, remove internal inspect network policy
oc -n $NAMESPACE delete networkpolicy allow-crunchy-inspect-internal

# 3. Remove temporary SQL dump from local workstation
rm -f /tmp/clean_table_data.sql
```

---

### Catastrophic In-Place Cluster Restore (Scenario B)

> [!WARNING]
> **An in-place restore is destructive to all data generated after the restore target.**
> The database pods will be temporarily scaled down by PGO, the existing data directory will be reset, and data will be replayed from the chosen snapshot and WAL archive into a new PostgreSQL timeline. Ensure you communicate a maintenance window before initiating.
>
> The application will experience downtime during this process. The app's deployment pods must be scaled down before initiating the restore and scaled back up only after data verification is complete.

---

#### Step 1: Record and Scale Down Application Pods

Record the current replica count, then scale down the application so that no active queries, locks, or writes interfere with the database. The local state file allows the original value to be restored from a later terminal session.

```bash
export NAMESPACE=<YOURNAMESPACE>
export APP_DEPLOYMENT=nr-permitconnect-navigator-service-master
export REPLICA_STATE_FILE=/tmp/$APP_DEPLOYMENT-replicas

export ORIGINAL_REPLICAS=$(oc get deployment $APP_DEPLOYMENT -n $NAMESPACE -o jsonpath='{.spec.replicas}')
if printf '%s' "$ORIGINAL_REPLICAS" | grep -Eq '^[0-9]+$'; then
  printf '%s\n' "$ORIGINAL_REPLICAS" > "$REPLICA_STATE_FILE"
  oc scale deployment $APP_DEPLOYMENT -n $NAMESPACE --replicas=0
else
  echo "Unable to determine the current replica count" >&2
fi
```

---

#### Step 2: Identify Your Restore Point & Repository

- **`repo2` (S3 Object Storage):** Long-term retention (up to 365 days). Recommended for catastrophic rollbacks and historical Point-In-Time Recovery.
- **`repo1` (Local PVC):** Short-term retention (up to 7 days). Can only restore to a timestamp after the oldest retained backup on the volume.

Run `info` inside the repo host to verify available backups and valid timestamp windows:

```bash
export REPO_POD=$(oc get pods -n "$NAMESPACE" \
  -l postgres-operator.crunchydata.com/cluster=crunchy,postgres-operator.crunchydata.com/data=pgbackrest \
  -o jsonpath='{.items[0].metadata.name}')
oc exec -n $NAMESPACE -c pgbackrest $REPO_POD -- pgbackrest --stanza=db info
```

---

#### Step 3: Apply the Restore Specification

Apply the restore configuration to the `PostgresCluster` resource:

> [!IMPORTANT]
> When specifying `--target`, the timestamp must be in format `"YYYY-MM-DD HH:MM:SS+00"`. It **must** include the timezone offset (`+00` for UTC) and **must** be enclosed in escaped double quotes (`\"...\"`) to prevent shell parameter splitting (`ERROR: [096]`). Do NOT use ISO `T` separator (`ERROR: [029]`).

```bash
export NAMESPACE=<YOURNAMESPACE>

# Option A: Point-In-Time Recovery (PITR) from S3 (repo2)
oc patch postgrescluster crunchy -n $NAMESPACE --type=merge -p '{
  "spec": {
    "backups": {
      "pgbackrest": {
        "restore": {
          "enabled": true,
          "repoName": "repo2",
          "options": [
            "--type=time",
            "--target=\"2026-09-18 14:32:14+00\""
          ]
        }
      }
    }
  }
}'

# Option B: Restore the latest valid state from S3 (repo2)
oc patch postgrescluster crunchy -n $NAMESPACE --type=merge -p '{
  "spec": {
    "backups": {
      "pgbackrest": {
        "restore": {
          "enabled": true,
          "repoName": "repo2"
        }
      }
    }
  }
}'

# Option C: Point-In-Time Recovery (PITR) from Local PVC (repo1)
oc patch postgrescluster crunchy -n $NAMESPACE --type=merge -p '{
  "spec": {
    "backups": {
      "pgbackrest": {
        "restore": {
          "enabled": true,
          "repoName": "repo1",
          "options": [
            "--type=time",
            "--target=\"2026-09-21 23:10:00+00\""
          ]
        }
      }
    }
  }
}'
```

*(Optional)* If the cluster operator does not pick up the change within 30 seconds (`status.observedGeneration` lagging behind `metadata.generation`), kick the reconcile queue:

```bash
oc annotate postgrescluster crunchy -n $NAMESPACE --overwrite postgres-operator.crunchydata.com/reconcile="$(date +%s)"
```

---

#### Step 4: Monitor the Restore Operation

PGO will scale the database instances (`crunchy-ha-*`) to 0 and spawn a dedicated restore Job:

```bash
# Watch for the restore job to spawn
oc get jobs -n $NAMESPACE -l postgres-operator.crunchydata.com/pgbackrest-restore -w

# Follow the pgBackRest engine recovery logs
oc logs -n $NAMESPACE -l postgres-operator.crunchydata.com/pgbackrest-restore -c pgbackrest-restore -f
```

*Expected output in logs:*

```text
LOG:  starting point-in-time recovery to ...
LOG:  archive recovery complete
LOG:  selected new timeline ID: ...
LOG:  database system is shut down
```

The restore pod will transition to `Completed` (`0/1 Completed`).

---

#### Step 5: Disable Restore Directive to Bring Cluster Online

> [!NOTE]
> PGO deliberately holds database instances scaled to 0 while `restore.enabled: true` to prevent unintended writes before the operator releases the volume. Disabling the restore directive instructs PGO that physical disk restoration is complete and instances may safely boot.

Patch `restore.enabled: false`:

```bash
oc patch postgrescluster crunchy -n $NAMESPACE --type=merge -p '{
  "spec": {
    "backups": {
      "pgbackrest": {
        "restore": {
          "enabled": false
        }
      }
    }
  }
}'
```

Watch the instances boot up and Patroni initialize to `Ready`:

```bash
oc get pods -n $NAMESPACE -l postgres-operator.crunchydata.com/cluster=crunchy -w
```

Wait until the primary and standby pods show `4/4 Running`.

---

#### Step 6: Verify Data and Replay State

Before scaling the application back up, connect to the primary database to verify recovery:

```bash
# 1. Port-forward to the running primary pod
export PRIMARY_POD=$(oc get pod -n $NAMESPACE \
  -l postgres-operator.crunchydata.com/cluster=crunchy,postgres-operator.crunchydata.com/role=master \
  -o jsonpath='{.items[0].metadata.name}')
oc -n $NAMESPACE port-forward pod/$PRIMARY_POD 15432:5432
```

In another terminal (or using DBeaver with SSL and user `postgres`), connect to `localhost:15432`:

```bash
# Retrieve the postgres superuser password:
export ADMIN_PASS=$(oc -n $NAMESPACE get secret crunchy-pguser-postgres -o jsonpath='{.data.password}' | base64 -d)

PGPASSWORD=$ADMIN_PASS psql "host=localhost port=15432 dbname=crunchy user=postgres sslmode=require"
```

Check the active timeline ID and inspect table state:

```sql
-- Confirm recovery branched to a new timeline:
SELECT timeline_id, redo_lsn FROM pg_control_checkpoint();

-- Verify latest records match your intended restore window:
SELECT max(created_at), max(updated_at) FROM enquiry;
```

Physical pgBackRest recovery preserves the database and object owners recorded in the backup. If instead you imported a **logical SQL dump** as `postgres`, check ownership separately before restarting the app; see [Logical Dump Ownership](Database-Operations#logical-dump-ownership).

---

#### Step 7: Restore Application Replicas

Once verified, restore the application to its recorded replica count:

```bash
export APP_DEPLOYMENT=nr-permitconnect-navigator-service-master
export REPLICA_STATE_FILE=/tmp/$APP_DEPLOYMENT-replicas
export ORIGINAL_REPLICAS=$(cat "$REPLICA_STATE_FILE")

if printf '%s' "$ORIGINAL_REPLICAS" | grep -Eq '^[0-9]+$'; then
  oc scale deployment $APP_DEPLOYMENT -n $NAMESPACE --replicas="$ORIGINAL_REPLICAS"
  rm -f "$REPLICA_STATE_FILE"
else
  echo "Invalid saved replica count" >&2
fi
```

---

## Backup Pod Taxonomy

When reviewing pods in the namespace (`oc get pods`), several types of backup-related pods appear:

| Pod Name Pattern | Type | Frequency | Lifecycle & Clean Up | Consumes Quota? |
| --- | --- | --- | --- | --- |
| `crunchy-backup-<hash>-*` | Bootstrap backup | Runs once during initial cluster initialization | Stays in `Completed` status; never auto-deleted by PGO. Safe to delete manually. | 0 CPU / 0 Memory when Completed. |
| `crunchy-repo1-full-*` | Scheduled full backup | Triggered daily via OpenShift CronJob | Pruned automatically by Kubernetes based on `successfulJobsHistoryLimit` / `failedJobsHistoryLimit`. | 0 CPU / 0 Memory when Completed. |
| `crunchy-repo1-incr-*` | Scheduled incremental backup | Triggered multiple times per day via CronJob | Pruned automatically by Kubernetes job history limit. | 0 CPU / 0 Memory when Completed. |
| `crunchy-repo-host-<hash>-*` | Dedicated pgBackRest host pod | Running continuously | Managed by PGO; handles repository access and WAL archiving. | Consumes assigned CPU & memory requests. |

> [!NOTE]
> Completed and Error pods from past backup jobs do **not** consume namespace CPU or memory quota. Backup archive data resides entirely on the `netapp-file-backup` PVC or S3 bucket, not in the pod containers.

---

## Backup Troubleshooting

### Benign CNI "No Route to Host" Race on Batch Pods

**Symptom:**
Scheduled backup jobs (`crunchy-repo1-full-*` or `crunchy-repo1-incr-*`) occasionally fail their initial attempt with:

```log
time="2026-09-10T12:00:22Z" level=fatal msg="Get \"https://10.98.0.1:443/api/v1/namespaces/d9d78e-dev/pods?labelSelector=...\": dial tcp 10.98.0.1:443: connect: no route to host"
```

**Cause:**
This is an OpenShift [OVN-Kubernetes CNI](https://docs.redhat.com/en/documentation/openshift_container_platform/4.16/html/networking/ovn-kubernetes-network-plugin#about-ovn-kubernetes) startup race condition on short-lived batch pods:

1. **Target:** `10.98.0.1:443` is the internal Kubernetes API service ClusterIP (`kubernetes.default.svc`).
2. **Action:** The backup Job container starts up and queries the Kubernetes API via Go client to locate the dedicated `crunchy-repo-host` pod (`labelSelector=...pgbackrest-dedicated`).
3. **The Race:** When a batch pod is scheduled on a worker node, CRI-O creates the container and immediately launches the entrypoint binary. At that exact millisecond, the node's `ovn-controller` is still programming the Open vSwitch (OVS) OpenFlow routing flows for the pod's newly assigned IP and veth interface.
4. If the process issues its first TCP SYN packet before the OVS port-binding flows are active in the kernel, the Linux network stack returns `connect: no route to host`.

**Action Required:**
**None.**

- Kubernetes Jobs are designed to handle transient infrastructure blips via their [Pod backoff failure policy](https://kubernetes.io/docs/concepts/workloads/controllers/job/#pod-backoff-failure-policy) (`backoffLimit`).
- The failed pod enters `Error` status and Kubernetes spawns a replacement pod seconds later. By then, the CNI flows are active, the API query succeeds, and the backup runs to completion.
- To verify that the backup completed successfully despite the initial failed attempt, run:

  ```bash
  export NAMESPACE=<YOURNAMESPACE>
  export PRIMARY_POD=$(oc get pod -n $NAMESPACE \
  -l postgres-operator.crunchydata.com/cluster=crunchy,postgres-operator.crunchydata.com/role=master \
  -o jsonpath='{.items[0].metadata.name}')

  oc exec -n $NAMESPACE -c database $PRIMARY_POD -- pgbackrest info --repo=1
  ```

  The output will show the scheduled full or incremental backup registered with `status: ok`.

### Benign Configuration Hash Mismatch During Convergence

**Symptom:**
During initial cluster startup or values update, logs may show:

```log
hash ... does not match local hash ...
```

**Cause:**
A minor synchronization race while pgBackRest is calculating configuration hashes across multiple HA instances.

**Action Required:**
**None.** PGO reconciles the configuration on the subsequent pass and converges automatically.

### Repo-Host Pod Fails When S3 Secret Is Missing

**Symptom:**
The `crunchy-repo-host-*` pod enters `CreateContainerConfigError` or `CrashLoopBackOff`, and the cluster does not reach `PGBackRestReplicaCreate`.

**Resolution:**
Confirm that the secret `s3-pgbackrest` exists in the namespace and contains valid `s3.conf` keys. See [One-Time Namespace Setup](Database-Deployment#s3-backup-secret-configuration-s3-pgbackrest). Once created, delete the stuck repo-host pod so Kubernetes can immediately recreate it.

### Repo1 PVC Storage Pressure (WAL Archiving)

**Symptom:**
The `repo1` PVC (`netapp-file-backup`) approaches 100% capacity.

**Cause:**
PGO sets a short `archive_timeout` to ensure minimal data loss. Even during idle periods, PostgreSQL regularly switches WAL segments (16 MiB each) and archives them to `repo1`.

**Resolution:**

1. Check stanza retention settings with `pgbackrest info`.
2. Ensure failed backups are not pinning old WAL files.
3. If necessary, increase the `repo1.volume` size in `values.db.<env>.yaml` (e.g. from 2Gi to 4Gi) and run the `Database` workflow.

---

## Related Documentation

- [Database](Database) — Overview, connection endpoints, and general troubleshooting.
- [Database Deployment](Database-Deployment) — Helm chart details, one-time namespace setup, and sizing.
- [Legacy Patroni Database (Deprecated)](Legacy-Patroni-Database) — Documentation for the legacy Patroni and BCDevOps `backup-container` setup.
