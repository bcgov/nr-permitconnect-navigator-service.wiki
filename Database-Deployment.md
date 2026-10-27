# Database Deployment

## Table of Contents

- [Overview](#overview)
- [One-Time Namespace Setup](#one-time-namespace-setup)
  - [S3 Backup Secret Configuration (`s3-pgbackrest`)](#s3-backup-secret-configuration-s3-pgbackrest)
  - [PR Shared Database Role: `pruser` (Dev Only)](#pr-shared-database-role-pruser-dev-only)
- [Two-Stage Deployment Model](#two-stage-deployment-model)
  - [Stage 1: Database Infrastructure (`database.yaml`)](#stage-1-database-infrastructure-databaseyaml)
  - [Stage 2: Application Release (`deployer.yaml`)](#stage-2-application-release-deployeryaml)
- [CrunchyDB Image Upgrade Procedure](#crunchydb-image-upgrade-procedure)
- [Ephemeral PR Database Isolation](#ephemeral-pr-database-isolation)
  - [Shared Cluster, Isolated Databases](#shared-cluster-isolated-databases)
  - [Wildcard Routing via pgBouncer](#wildcard-routing-via-pgbouncer)
  - [PR Deployment and Teardown Lifecycle](#pr-deployment-and-teardown-lifecycle)
  - [Recreating or Recovering a Destroyed PR Database](#recreating-or-recovering-a-destroyed-pr-database)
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
EOF
```

### PR Shared Database Role: `pruser` (Dev Only)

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
   - Sets the target database owner to `<appuser>`; this does not change ownership of existing tables or other objects imported from a logical dump. See [Logical Dump Ownership](Database-Operations#logical-dump-ownership).
4. **Migration initContainer:** The `migrate` container invokes the Knex CLI with the production `sbin/knexfile.js`. The main container remains blocked until this step finishes.
5. **Application start:** The API container starts and serves traffic through `crunchy-pgbouncer:5432`.
6. **PR seed (PRs only):** Runs `npx knex seed:run --specific=dev_groups.js` to populate mock permission groups.

## CrunchyDB Image Upgrade Procedure

> [!WARNING]
> This procedure is **only** for a new CrunchyDB image that remains on the same PostgreSQL major version. A PostgreSQL major-version upgrade, such as PostgreSQL 18 to 19, is a separate migration project and must not be treated as a routine image update.

### 1. Confirm the Upgrade Type

For a rebuild or minor/patch update within current PostgreSQL major version, update the image tag and leave `postgresVersion` unchanged:

```yaml
crunchyImage: artifacts.developer.gov.bc.ca/bcgov-docker-local/crunchy-postgres:<new-tag>
postgresVersion: 18 # Keep this unchanged for an image update that has a postgres minor/patch update
```

Before making the change, confirm that:

- The new image exists in the [BC Government registry](https://artifacts.developer.gov.bc.ca/ui/packages/docker:%2F%2Fcrunchy-postgres).
- The image contains the expected PostgreSQL major version.
- The image is compatible with the deployed [`crunchy-postgres`](https://github.com/bcgov/crunchy-postgres) chart version.
- The bundled pgBackRest version supports the configured repositories.
- Required PostgreSQL extensions are available in the image.
- A recent backup exists and can be inspected.

### 2. Update Every Image Reference

Update both chart values that use the database image:

1. The database chart's `crunchyImage` value in `infra/crunchydb/values.yaml`.
2. The application chart's `database.bootstrapImage` value in `charts/pcns/values.yaml`, used by the database-permissions Job.

Also update documentation that use the deployed image. Search the application repository and wiki for stale references to: `crunchy-postgres`, `crunchyImage`, `bootstrapImage`.

For example, the inspection-cluster example in [Database Backup and Restore](Database-Backup-and-Restore) should remain synchronized with the deployed image tag.

The two image values have different deployment roles: `crunchyImage` controls the PostgreSQL server deployed by the database chart, while `database.bootstrapImage` is used only by the application chart's database-permissions Job for `pg_isready` and `psql`. The application chart does not deploy a second database cluster. Keep both values synchronized so the permissions job and the database server use the same image tag.

### 3. Update Helm Chart Versions and Generated Documentation

When the database chart changes:

1. Bump `version` in `infra/crunchydb/Chart.yaml`.
2. Keep the current `appVersion` for an image update that remains on PostgreSQL major version.
3. Bump the application chart `version` in `charts/pcns/Chart.yaml` as its `database.bootstrapImage` value changes.
4. Regenerate both chart READMEs by running the `helm-docs` command in the application root. Do not edit the generated READMEs manually.

### 4. Validate the Rendered Charts

Update dependencies and lint the database chart:

```bash
helm dependency update ./infra/crunchydb
helm lint ./infra/crunchydb
```

Render the chart with each environment's values file:

```bash
helm template crunchydb ./infra/crunchydb \
  --namespace d9d78e-<ENV> \
  --values .github/environments/values.db.<ENV>.yaml |
  oc diff -n d9d78e-<ENV> -f -
```

Confirm that the rendered `PostgresCluster` contains the new image, the expected PostgreSQL major version, and unchanged backup and S3 configuration. Confirm that the application chart renders the same image in its database-permissions Job.

> [!IMPORTANT]
> All environment diffs will also show a change to the `generation` field and should be incremented by 1.
>
> Prod environment diff will show a change to the `repo2-retention-full` setting from `"365"` to `"7"`. This will be corrected back to `"365"` during the GitHub Action workflow for prod infra deployment.

### 5. Deploy in Environment Order

> [!WARNING]
> **Do NOT run standalone DB deployments.** Always follow the environment and chart order and use the GitHub action workflows to ensure proper workflow sequencing and avoid potential failures.

For each environment, deploy the database before the application chart. The application deployment runs after changes are merged to `master`, while the database deployment is a separate manual `database.yaml` workflow. For a database-first rollout, push the completed change to a working branch and run the database workflow for `dev` from that branch before merging working branch to `master`.

After the branch-first `dev` database deployment is healthy, merge the change and allow the application deployment workflow to deploy the published chart. Then run the manual `database.yaml` workflow for each remaining environment.

**Do not** continue to the next environment until the current environment is healthy. The workflow waits for the documented database readiness gates.

### 6. Verify Each Environment

Check cluster, pod, and recent event status:

```bash
oc get postgrescluster crunchy -n <namespace>
oc get pods -n <namespace>
oc get events -n <namespace> --sort-by=.lastTimestamp
```

Confirm that the running database pods use the expected image:

```bash
oc get pods -n <namespace> \
  -l postgres-operator.crunchydata.com/cluster=crunchy \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.containers[*].image}{"\n"}{end}'
```

Also verify that:

- The cluster reaches `PGBackRestReplicaCreate` and `ProxyAvailable`.
- A new backup completes successfully.
- Production can still access the S3 repository.
- The inspection or PITR restore procedure can create a temporary cluster using the synchronized image tag.

After the database workflow succeeds in an environment, deploy the application workflow and verify that the application connects through `crunchy-pgbouncer`, existing migrations and normal queries succeed, and the database-permissions Job uses the synchronized `database.bootstrapImage`. Complete these checks in `dev` after the merge-triggered application deployment, then in `test` and `prod` after their database and application deployment workflows.

> [!NOTE]
> If the new image fails before the PostgreSQL data files have been upgraded, revert both image references and redeploy the previous chart versions.
>
> If the failure is caused by the application deploying before the database change, restore the previous application chart/image references and correct the workflow ordering or automation gate before retrying. **Do not** merge the working branch first.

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

Review PVC storage capacity, memory limits, and CPU limits against the table in [Per-Environment Allocations](Database-Architecture#per-environment-allocations). If necessary, clean up orphaned PVCs from uninstalled releases or request a quota adjustment.

---

## Related Documentation

- [Database](Database) — Overview, cluster topology, connecting, and schema migrations.
- [Database Backup and Restore](Database-Backup-and-Restore) — pgBackRest management, restore procedures, and backup pod troubleshooting.
- [Legacy Patroni Database (Deprecated)](Legacy-Patroni-Database) — Previous database deployment retained for rollback reference.
- [Release Checklist](Release-Checklist) — General application and chart release workflows.
