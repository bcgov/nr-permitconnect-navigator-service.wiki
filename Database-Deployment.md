# Database Deployment

## Table of Contents

- [Overview](#overview)
- [Repository Layout](#repository-layout)
- [One-Time Namespace Setup](#one-time-namespace-setup)
  - [S3 Backup Secret Configuration (`s3-pgbackrest`)](#s3-backup-secret-configuration-s3-pgbackrest)
  - [PR Shared Database Role (`pruser` - Dev Only)](#pr-shared-database-role-pruser---dev-only)
- [Two-Stage Deployment Model](#two-stage-deployment-model)
  - [Stage 1: Database Infrastructure (`database.yaml`)](#stage-1-database-infrastructure-databaseyaml)
  - [Stage 2: Application Release (`deployer.yaml`)](#stage-2-application-release-deployeryaml)
- [Ephemeral PR Database Isolation](#ephemeral-pr-database-isolation)
  - [Shared Cluster, Isolated Databases](#shared-cluster-isolated-databases)
  - [Wildcard Routing via pgBouncer](#wildcard-routing-via-pgbouncer)
  - [PR Deployment and Teardown Lifecycle](#pr-deployment-and-teardown-lifecycle)
  - [Recreating or Recovering a Destroyed PR Database](#recreating-or-recovering-a-destroyed-pr-database)
- [Cluster Sizing and Quotas](#cluster-sizing-and-quotas)
  - [Per-Environment Allocations](#per-environment-allocations)
  - [Storage Sizing Gotcha (PGDATA and WAL)](#storage-sizing-gotcha-pgdata-and-wal)
  - [Quota and Sidecar Overhead of a 3rd Replica](#quota-and-sidecar-overhead-of-a-3rd-replica)
- [Architectural Workarounds and Design Decisions](#architectural-workarounds-and-design-decisions)
  - [The Five Essential Workarounds](#the-five-essential-workarounds)
  - [Explicitly Rejected Patterns and Non-Workarounds](#explicitly-rejected-patterns-and-non-workarounds)
- [Deployment Troubleshooting](#deployment-troubleshooting)
  - [Pre-Flight DB Check Failures](#pre-flight-db-check-failures)
  - [Missing `s3-pgbackrest` Secret Wedges Cluster](#missing-s3-pgbackrest-secret-wedges-cluster)
  - [Namespace Quota Exhaustion](#namespace-quota-exhaustion)
- [Related Documentation](#related-documentation)

---

## Overview

The Permit Connect Navigator Service (PCNS) decouples database infrastructure from the application release lifecycle.

Deployments follow a strict **Two-Stage Model**: Database infrastructure must be provisioned and verified healthy before any application chart deployment begins.

---

## Repository Layout

The relevant database and deployment files in the repository are organized as follows:

```plaintext
infra/crunchydb/
  Chart.yaml                  # Chart; dependencies: crunchy-postgres, crunchy-postgres-tools
  values.yaml                 # Base cluster defaults
  README.md                   # Auto-generated documentation
  templates/
    networkpolicy.yaml        # Database ingress network traffic policy

charts/pcns/
  Chart.yaml                  # Chart version
  values.yaml                 # Base app values, includes default `database:` connection settings
  README.md                   # Auto-generated documentation
  templates/
    dbpermissions.yaml        # Pre-install / pre-upgrade hook Job 
    deployment.yaml           # App Deployment with `migrate` initContainer 
    peachsynccronjob.yaml     # Background sync job, shares the same database wiring
    networkpolicy.yaml        # App ingress network traffic policy

.github/environments/
  values.dev.yaml             # App chart values for Dev
  values.test.yaml            # App chart values for Test
  values.prod.yaml            # App chart values for Prod
  values.pr.yaml              # App chart values for PR deployments
  values.db.dev.yaml          # Database chart values for Dev
  values.db.test.yaml         # Database chart values for Test
  values.db.prod.yaml         # Database chart values for Prod

.github/workflows/
  database.yaml               # Manual workflow_dispatch: Deploys CrunchyDB per environment
  deployer.yaml               # Reusable deployment workflow (pre-flight check + helm upgrade)
  push.yaml                   # Release pipeline on master: Dev -> Test -> Prod
  pull-request.yaml           # PR ephemeral lifecycle: deploy, seed, teardown
  charts-lint.yaml            # PR linter, template renderer, version bump validation
  charts-release.yaml         # Publishes charts/** to gh-pages via chart-releaser
```

---

## One-Time Namespace Setup

Before the first database deployment, configure S3 credentials in production and the shared PR role in development.

### S3 Backup Secret Configuration (`s3-pgbackrest`)

> [!WARNING]
> **The `s3-pgbackrest` secret MUST exist before deploying CrunchyDB with S3 backups enabled.**
> If the secret is missing, the pgBackRest repo-host pod fails immediately (`CreateContainerConfigError` or `CrashLoopBackOff`), and the `PostgresCluster` cannot complete its bootstrap routine.

Create the `s3-pgbackrest` secret in the production namespace.

**Retrieve S3 credentials from existing object storage.** Bucket credentials are account-scoped (not folder-scoped), so you can copy the existing credentials from the object storage secret in the target namespace.

```bash
export NAMESPACE=<YOURPRODNAMESPACE>
export OBJECTSTORAGE_SECRET=<APP_OBJECTSTORAGE_SECRET_NAME>

# access-key-id
oc get secret $OBJECTSTORAGE_SECRET -n $NAMESPACE -o jsonpath='{.data.username}' | base64 -d

# secret-access-key
oc get secret $OBJECTSTORAGE_SECRET -n $NAMESPACE -o jsonpath='{.data.password}' | base64 -d
```

**Create the `s3-pgbackrest` secret.** The secret must contain a single key named `s3.conf` formatted as an INI file:

```bash
export NAMESPACE=<YOURPRODNAMESPACE>
export S3_KEY="<access-key-id>"
export S3_KEY_SECRET="<secret-access-key>"

cat <<EOF | oc -n $NAMESPACE apply -f -
apiVersion: v1
kind: Secret
metadata:
  name: s3-pgbackrest
  labels:
    app.kubernetes.io/part-of: crunchydb
type: Opaque
stringData:
  s3.conf: |
    [global]
    repo2-s3-key=${S3_KEY}
    repo2-s3-key-secret=${S3_KEY_SECRET}
    repo2-s3-uri-style=path
EOF
```

### PR Shared Database Role (`pruser` - Dev Only)

In `d9d78e-dev`, pull requests share the central CrunchyDB instance using an isolated database pattern. This requires a dedicated PostgreSQL role `pruser` and matching Kubernetes secret `crunchy-pr-user`.

The `database.yaml` workflow automatically creates and reconciles this secret during the `Ensure PR database role` step in `dev`.

If you _**need**_ to manually bootstrap or recover this role:

```bash
export NAMESPACE=<YOURNAMESPACE>
export PR_PASSWORD=$(openssl rand -base64 24 | tr -dc 'a-zA-Z0-9' | head -c 20)

# 1. Create the Kubernetes secret (if not already present)
oc -n $NAMESPACE create secret generic crunchy-pr-user \
  --from-literal=user=pruser \
  --from-literal=password=$PR_PASSWORD \
  --dry-run=client -o yaml | oc -n $NAMESPACE apply -f -

# 2. Get the primary pod
export PRIMARY_POD=$(oc get pod -n "$NAMESPACE" -l postgres-operator.crunchydata.com/cluster=crunchy,postgres-operator.crunchydata.com/role=master -o jsonpath='{.items[0].metadata.name}')

# 3. Create or update the role inside the 'database' container
oc -n $NAMESPACE exec -i "$PRIMARY_POD" -c database -- psql -U postgres <<EOF
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = 'pruser') THEN
    CREATE ROLE pruser WITH LOGIN PASSWORD '$PR_PASSWORD';
  ELSE
    ALTER ROLE pruser WITH PASSWORD '$PR_PASSWORD';
  END IF;
END
\$\$;
EOF
```

---

## Two-Stage Deployment Model

Application releases and database infrastructure operate on two distinct stages:

```mermaid
flowchart TD
    subgraph stage1["Stage 1: Database Infrastructure (database.yaml - manual workflow_dispatch)"]
        A1[1. helm dependency update ./infra/crunchydb] --> A2[2. helm upgrade --install crunchydb ./infra/crunchydb]
        A2 --> A3[3. oc wait PGBackRestReplicaCreate 45m]
        A3 --> A4[4. oc wait ProxyAvailable 10m]
        A4 --> A5{Environment?}
        A5 -- Dev --> A6[5. Ensure crunchy-pr-user secret & role]
        A5 -- Prod --> A7[6. Apply repo2 retention patch]
        A5 -- Test --> A8[Cluster Ready]
        A6 --> A8
        A7 --> A8
    end

      A8 -. Cluster Ready .-> B1

    subgraph stage2["Stage 2: Application Release (deployer.yaml - push.yaml / pull-request.yaml)"]
        B1[1. Pre-flight Check: oc get postgrescluster crunchy & wait ProxyAvailable 5m] --> B2[2. helm upgrade --install pcns from gh-pages]
        B2 --> B3[3. Helm Hook Job: dbpermissions.yaml]
        B3 --> B4[4. Deployment initContainer: knex migrate:latest]
        B4 --> B5[5. App Container Starts]
        B5 --> B6{PR environment?}
        B6 -- Yes --> B7[6. Seed DB: knex seed:run dev_groups.js]
        B6 -- No --> B8[Ready for Traffic]
    end
```

### Stage 1: Database Infrastructure (`database.yaml`)

Triggered manually via `workflow_dispatch` when provisioning or modifying database configuration:

1. **Dependency update:** Resolves the `crunchy-postgres` and `crunchy-postgres-tools` subcharts.
2. **Cluster deployment:** Executes `helm upgrade --install crunchydb ./infra/crunchydb --values values.db.<env>.yaml --wait`.
3. **Backup replica gate:** Waits up to 45 minutes for the condition `PGBackRestReplicaCreate`.
4. **Proxy availability gate:** Waits up to 10 minutes for `ProxyAvailable` on the pgBouncer pooler.
5. **PR role verification (dev only):** Ensures the `crunchy-pr-user` Kubernetes secret exists and reconciles the `pruser` role credentials in the database.
6. **Retention patch (prod only):** Patches pgBackRest with `repo2-retention-full=365` and retention type `count`.

### Stage 2: Application Release (`deployer.yaml`)

Invoked automatically by `push.yaml` (master commits) or `pull-request.yaml` (PR labeled `deploy`):

1. **Pre-flight verification:** Queries `oc get postgrescluster crunchy` and waits up to 5 minutes for `ProxyAvailable`. If the cluster is absent or unready, the application deployment aborts immediately before executing any Helm operations.
2. **Helm installation:** Upgrades the application chart from the published chart repository (`https://bcgov.github.io/nr-permitconnect-navigator-service/`).
3. **Pre-install/upgrade Hook (`dbpermissions.yaml`):**
   - Runs as a Kubernetes Job with Helm hook weight `10`.
   - Waits for `pg_isready` on `crunchy-primary:5432`.
   - Connects as `postgres` to ensure the target database exists: `CREATE DATABASE "<dbname>" OWNER "<appuser>"`.
   - Executes `GRANT ALL ON SCHEMA public TO "<appuser>"` to resolve the PostgreSQL 15+ public schema permission constraint.
4. **Migration initContainer:** The `migrate` container invokes the Knex CLI with the production `sbin/knexfile.js`. The main container remains blocked until this step finishes.
5. **Application start:** The API container starts and serves traffic through `crunchy-pgbouncer:5432`.
6. **PR seed (PRs only):** Runs `npx knex seed:run --specific=dev_groups.js` to populate mock permission groups.

---

## Ephemeral PR Database Isolation

### Shared Cluster, Isolated Databases

To maximize resource efficiency and stay within namespace quotas, PR environments in `d9d78e-dev` do **not** spin up separate database clusters or storage volumes:

- All PRs share the existing `crunchy` database cluster in `d9d78e-dev`.
- **Zero additional pods and zero additional PVCs** are created for PR database storage.
- Each PR uses a dedicated logical database named `pr-<PR_NUMBER>` (e.g., `pr-123`).
- All PR applications authenticate using the shared `pruser` role stored in `crunchy-pr-user`.

### Wildcard Routing via pgBouncer

In standard setups, pgBouncer requires explicit database definitions. In our CrunchyDB configuration, pgBouncer is configured with a wildcard fallback in its ConfigMap:

```ini
[databases]
* = host=crunchy-primary port=5432
```

In addition, PostgreSQL's `template1` database contains the `pgbouncer` schema and `get_auth()` lookup function. When any new `pr-<PR_NUMBER>` database is created, it inherits this function from `template1`, allowing pgBouncer to authenticate the `pruser` connection dynamically without restarting pgBouncer pods.

### PR Deployment and Teardown Lifecycle

1. **PR Creation / Labeling:**
   - Add the `deploy` label to your pull request.
   - `pull-request.yaml` invokes `deployer.yaml` with `--set database.name=pr-<PR_NUMBER>`.
   - `values.pr.yaml` instructs the app to mount credentials from `crunchy-pr-user`.
   - The `dbpermissions` hook Job connects to `crunchy-primary` and runs:

     ```sql
     CREATE DATABASE "pr-<PR_NUMBER>" OWNER pruser;
     GRANT ALL ON SCHEMA public TO pruser;
     ```

   - Knex runs migrations and the `dev_groups.js` seed.

2. **PR Teardown:**
   - Removing the `deploy` label or closing the PR triggers cleanup in `pull-request.yaml`:
     - Runs `helm uninstall <release-name>`.
     - Deletes ephemeral ConfigMaps and Secrets labeled with the instance ID.
     - Drops the logical database on `crunchy-primary` forcibly to terminate lingering connections.

### Recreating or Recovering a Destroyed PR Database

If an ephemeral PR database has been dropped, corrupted, or deleted during PR testing, choose one of the following methods to fix/recover it:

#### Re-triggering the CI/CD Pipeline (Recommended)

The PR deployment pipeline is fully idempotent:

1. Remove the `deploy` label from the pull request (allow ~30 seconds for the teardown workflow to finish cleaning up lingering release resources).
2. Re-add the `deploy` label (or push a new commit while the label is present).
3. The `pull-request.yaml` pipeline runs `deployer.yaml`. Its `dbpermissions.yaml` hook Job detects that `pr-<PR_NUMBER>` is absent, executes `CREATE DATABASE` and `GRANT ALL ON SCHEMA public TO pruser`, and starts the application deployment whose `migrate` `initContainer` rebuilds the schema and runs initial seeds.

#### Restoring Realistic Data from a Logical Dump

If you need the PR database populated with realistic test records instead of an empty schema, restore a logical backup dump directly into the database as documented in [Exporting and Importing Logical Dumps](Database#exporting-and-importing-logical-dumps).

---

## Cluster Sizing and Quotas

### Per-Environment Allocations

| Environment | Namespace Quota (CPU / Mem / Storage) | CrunchyDB Configuration |
| --- | --- | --- |
| **Dev (`d9d78e-dev`)** | 4 CPU / 8 GiB / 32 GiB | `values.db.dev.yaml`: Data PVC `4Gi`, Memory requests `512Mi` / limits `1Gi`, 2 HA replicas |
| **Test (`d9d78e-test`)** | 2 CPU / 2 GiB / 32 GiB | `values.db.test.yaml`: Chart defaults (`{}`): Data PVC `2Gi`, Memory requests `256Mi` / limits `512Mi`, 2 HA replicas |
| **Prod (`d9d78e-prod`)** | 2 CPU / 4 GiB / 32 GiB | `values.db.prod.yaml`: Data PVC `3Gi`, Memory requests `1Gi` / limits `1536Mi`, Repo1 backup PVC `3Gi`, pgBouncer limits `200m` / `256Mi` |

**Production Tuning Parameters:**
`values.db.prod.yaml` tunes internal Patroni parameters for the production workload:

- `shared_buffers: 192MB`
- `wal_buffers: 8MB`
- `min_wal_size: 128MB`
- `max_wal_size: 256MB`
- `max_slot_wal_keep_size: 512MB`

> [!NOTE]
> The `patroni:` configuration blocks in `values.db.*.yaml` configure Crunchy's **internal Patroni consensus manager**. These are active configuration directives for PGO, not remnants of the old subchart.

### Storage Sizing Gotcha (PGDATA and WAL)

The Crunchy PostgreSQL subchart (0.6.6) does not expose an independent `walVolume` configuration. Consequently:

- Both **`PGDATA`** and **Write-Ahead Logs (`pg_wal`)** reside on the **same data PVC**.
- An empty PostgreSQL 18 installation requires approximately 40–60 MiB for base catalog files.
- However, based on `max_wal_size` (256 MiB) and `max_slot_wal_keep_size` (512 MiB), an active or newly initialized cluster can immediately consume **250 MiB to 800 MiB** before storing any user tables.
- **Rule:** Never allocate a data PVC smaller than `1Gi` (minimum recommended: `2Gi`–`4Gi`).
- **Backup storage (repo1):** Volume consumption on `netapp-file-backup` is dominated by **archived WAL files**, not baseline database dumps. PGO enforces a short archive timeout, causing continuous WAL archiving even during low application activity.

### Quota and Sidecar Overhead of a 3rd Replica

Each Crunchy PostgreSQL replica runs **three sidecars** (`replicaCertCopy`, `pgbackrest`, and `pgbackrestConfig`), adding **~160 MiB memory** and dedicated CPU requests per pod.

Moving from 2 to 3 replicas increases database resource usage by 50%:

- **Storage:** During the migration cutover when Patroni and Crunchy coexist, 3 replicas pushes namespace storage to **~27 GiB / 32 GiB**, leaving almost no headroom for WAL spikes. 2 replicas uses **~24 GiB**.
- **Memory:** In `test` (`d9d78e-test`), the total namespace memory quota is capped at **2 GiB**. 3 replicas cannot physically schedule alongside pgBouncer (2 replicas) and the application.

---

## Architectural Workarounds and Design Decisions

### The Five Essential Workarounds

To support BC Gov OpenShift constraints, the upstream `crunchy-postgres` 0.6.6 chart required five specific patterns:

1. **PostgreSQL 15+ Public Schema Permissions:**
   - _Problem:_ Starting in PostgreSQL 15, the `CREATE` permission on the `public` schema was revoked from all users except the database owner. Chart 0.6.6 does not expose `spec.databaseInitSQL` or annotations like `autoCreateUserSchema`.
   - _Workaround:_ Solved via the Helm pre-install/pre-upgrade hook Job `dbpermissions.yaml`, which connects to `crunchy-primary` as `postgres` to run `GRANT ALL ON SCHEMA public TO "<appuser>"`.
2. **Dynamic Ephemeral PR Databases:**
   - _Problem:_ Chart 0.6.6 hardcodes `spec.users` to `[<cluster_name>, postgres]`.
   - _Workaround:_ Static shared role `pruser` + dynamic `CREATE DATABASE "pr-N" OWNER pruser` handled in the `dbpermissions` hook.
3. **Dual Retention Split (repo1 vs repo2):**
   - _Problem:_ The subchart writes a single `retention` parameter across both local PVC (repo1) and remote S3 (repo2). We need 7-day retention locally on PVC, but 365-day retention on remote S3.
   - _Workaround:_ `database.yaml` applies a post-deployment patch to set retention count to 365.
4. **Chart Publication Isolation:**
   - _Problem:_ `chart-releaser` automatically packages and publishes all charts in the `charts/` root directory to GitHub Pages.
   - _Workaround:_ The CrunchyDB chart was placed in `infra/crunchydb/` so it remains internal to the repo.
5. **Decoupled S3 Secrets:**
   - _Problem:_ Upstream chart attempts to generate and own the S3 credential secret.
   - _Workaround:_ Configured `createS3Secret: false` and referenced the pre-existing secret via `s3Secret: s3-pgbackrest`.

### Explicitly Rejected Patterns and Non-Workarounds

- **`bcgov/action-crunchy` (Rejected):** Enforces a rigid `<release>-crunchy` naming convention, packages its own chart version, and limits custom retention policies.
- **Forking `crunchy-postgres` (Rejected):** High maintenance burden to track upstream changes.
- **Patching `spec.users` dynamically (Rejected):** Every subsequent Helm upgrade resets the specification. When PGO detects a removed user from `spec.users`, it deletes the Kubernetes secret but **orphans the database and role** in PostgreSQL.
- **Three-instance HA topology (Rejected):** Crunchy PGO coordinates primary election through Kubernetes leader leases, so two database instances can provide automatic failover. A third instance would preserve standby redundancy during a failure, but the additional storage and memory would exceed or severely constrain current quotas (~27 GiB / 32 GiB storage during cutover; 2 GiB memory cap in `test`). See [High Availability Architecture](Database#high-availability-architecture-2-vs-3-replicas).
- **Disabled `podNetworkPolicy` (Design Choice, Not a Workaround):** `crunchy-postgres-tools.networking.podNetworkPolicy` is deliberately set to `false`. The subchart's rendered policy is unconstrained and permits all traffic. All pod ingress network policies are explicitly authored and managed within the application chart (`charts/pcns/templates/networkpolicy.yaml`).

---

## Deployment Troubleshooting

### Pre-Flight DB Check Failures

In `deployer.yaml`, application releases fail fast if the database is not ready:

```bash
Error: postgrescluster crunchy not found in namespace d9d78e-test
# Or:
Error: timed out waiting for condition=ProxyAvailable on postgrescluster/crunchy
```

**Resolution:**

- Confirm whether `database.yaml` has been executed for that environment.
- In test and prod, during the phased migration, this check prevents application deployments from targeting a non-existent CrunchyDB instance.
- Check proxy status directly:

  ```bash
  oc get postgrescluster crunchy -n $NAMESPACE -o jsonpath='{.status.conditions[?(@.type=="ProxyAvailable")]}'
  ```

### Missing `s3-pgbackrest` Secret Wedges Cluster

If the database deployment fails during initial startup and `crunchy-repo-host` pods report errors:

```bash
oc get pods -l postgres-operator.crunchydata.com/role=pgbackrest -n $NAMESPACE
```

If pods report `CreateContainerConfigError`, verify that the secret exists:

```bash
oc get secret s3-pgbackrest -n $NAMESPACE
```

Confirm that it contains the exact key `s3.conf` with valid INI content:

```bash
oc get secret s3-pgbackrest -n $NAMESPACE -o jsonpath='{.data.s3\.conf}' | base64 -d
```

The response should resemble:

```ini
[global]
repo2-s3-key=YOUR_S3_ACCESS_KEY
repo2-s3-key-secret=YOUR_S3_SECRET_KEY
```

If it does not, create the secret as described in [S3 Backup Secret Configuration (`s3-pgbackrest`)](#s3-backup-secret-configuration-s3-pgbackrest). Then delete the failed repo-host pod to trigger an immediate restart:

```bash
oc delete pod -l postgres-operator.crunchydata.com/role=pgbackrest -n $NAMESPACE
```

### Namespace Quota Exhaustion

If database pods stay in `Pending` with scheduling failure events:

```bash
oc describe resourcequota -n $NAMESPACE
```

Review PVC storage capacity, memory limits, and CPU limits against the table in [Per-Environment Allocations](#per-environment-allocations). If necessary, clean up orphaned PVCs from uninstalled releases or request a quota adjustment.

---

## Related Documentation

- [Database](Database) — Overview, cluster topology, connecting, and schema migrations.
- [Database Backup and Restore](Database-Backup-and-Restore) — pgBackRest management, restore procedures, and backup pod troubleshooting.
- [Legacy Patroni Database (Deprecated)](Legacy-Patroni-Database) — Previous database deployment retained for rollback reference.
- [Release Checklist](Release-Checklist) — General application and chart release workflows.
