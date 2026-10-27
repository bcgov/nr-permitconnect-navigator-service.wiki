# Database Operations

## Table of Contents

- [Overview](#overview)
- [Connecting to the Database](#connecting-to-the-database)
  - [Service Endpoints](#service-endpoints)
  - [Credential Secrets](#credential-secrets)
  - [Superuser vs Pooler Connection Rule](#superuser-vs-pooler-connection-rule)
  - [Retrieving Credentials](#retrieving-credentials)
  - [Local Access via Port-Forward](#local-access-via-port-forward)
    - [Connecting to a PR Database](#connecting-to-a-pr-database)
  - [Exporting and Importing Logical Dumps](#exporting-and-importing-logical-dumps)
    - [Logical Dump Ownership](#logical-dump-ownership)
- [Database Schema Migrations](#database-schema-migrations)
  - [In-Cluster Execution](#in-cluster-execution)
  - [Authoring New Migrations](#authoring-new-migrations)
  - [Running Migrations Locally](#running-migrations-locally)
- [General Database Troubleshooting](#general-database-troubleshooting)
  - [Never Force-Remove the PostgresCluster Finalizer](#never-force-remove-the-postgrescluster-finalizer)
  - [PostgresCluster Exists but No Pods (Slow Reconcile)](#postgrescluster-exists-but-no-pods-slow-reconcile)
  - [Platform Services Escalation Path](#platform-services-escalation-path)
  - [Manual Storage and PVC Cleanup on Uninstall](#manual-storage-and-pvc-cleanup-on-uninstall)
  - [Standby Repo Configuration Is Inert](#standby-repo-configuration-is-inert)
- [Related Documentation](#related-documentation)

---

## Overview

This page is the operational runbook for the PCNS database. It covers how to connect to the cluster, retrieve credentials, run schema migrations, and diagnose common CrunchyDB and OpenShift problems.

---

## Connecting to the Database

### Service Endpoints

Two Kubernetes services expose database connectivity inside each namespace:

- **`crunchy-pgbouncer:5432` — Application connection pooler.** All standard application workloads (API, worker containers, CronJobs, and PR apps) use this endpoint. It pools and reuses connections to the current primary.
- **`crunchy-primary:5432` — Direct primary instance.** Administrative operations, DDL migrations, hook jobs, and superuser access (`postgres`) use this endpoint.

### Credential Secrets

The Crunchy operator provisions secrets containing database credentials:

| Secret Name | Intended User | Available Keys | Used By |
| --- | --- | --- | --- |
| `crunchy-pguser-crunchy` | Application (`crunchy`) | `dbname`, `user`, `password` | PCNS API deployment (`dev`, `test`, `prod`) |
| `crunchy-pguser-postgres` | Superuser (`postgres`) | `dbname`, `user`, `password`, `verifier` | Helm `dbpermissions` hook Job, DB administration |
| `crunchy-pr-user` | PR Shared Role (`pruser`) | `user`, `password` | Ephemeral pull request deployments in `dev` |

### Superuser vs Pooler Connection Rule

> [!WARNING]
> **pgBouncer rejects superuser logins.**
> The `postgres` administrative user is explicitly blocked from connecting through `crunchy-pgbouncer`.
> Any connection authenticated as `postgres` (such as migration hooks, schema creation, role management, or administrative troubleshooting) **must** connect directly to `crunchy-primary:5432`.

### Retrieving Credentials

To retrieve credentials for local debugging or administration, set your target namespace and extract keys with `oc`:

```bash
export NAMESPACE=<YOURNAMESPACE>

# Retrieve application credentials
export DB_USER=$(oc -n $NAMESPACE get secret crunchy-pguser-crunchy -o jsonpath='{.data.user}' | base64 -d)
export DB_PASS=$(oc -n $NAMESPACE get secret crunchy-pguser-crunchy -o jsonpath='{.data.password}' | base64 -d)
export DB_NAME=$(oc -n $NAMESPACE get secret crunchy-pguser-crunchy -o jsonpath='{.data.dbname}' | base64 -d)

# Retrieve superuser credentials
export ADMIN_USER=$(oc -n $NAMESPACE get secret crunchy-pguser-postgres -o jsonpath='{.data.user}' | base64 -d)
export ADMIN_PASS=$(oc -n $NAMESPACE get secret crunchy-pguser-postgres -o jsonpath='{.data.password}' | base64 -d)
export ADMIN_DB_NAME=$(oc -n $NAMESPACE get secret crunchy-pguser-postgres -o jsonpath='{.data.dbname}' | base64 -d)

# Retrieve PR user credentials (dev only)
export PR_USER=$(oc -n $NAMESPACE get secret crunchy-pr-user -o jsonpath='{.data.user}' | base64 -d)
export PR_PASS=$(oc -n $NAMESPACE get secret crunchy-pr-user -o jsonpath='{.data.password}' | base64 -d)
```

### Local Access via Port-Forward

To connect from your local development machine, first set the namespace:

```bash
export NAMESPACE=<YOURNAMESPACE>
```

**Application queries through pgBouncer:**

```bash
oc -n $NAMESPACE port-forward svc/crunchy-pgbouncer 15432:5432
PGPASSWORD=$DB_PASS psql -h localhost -p 15432 -U $DB_USER -d $DB_NAME
```

This connection uses the `crunchy` application credentials. Do not use the `postgres` superuser credentials through pgBouncer.

**Administrative queries through the HA primary pod:**

```bash
export PRIMARY_DB=$(oc get pod -n $NAMESPACE \
  -l postgres-operator.crunchydata.com/cluster=crunchy,postgres-operator.crunchydata.com/role=master \
  -o jsonpath='{.items[0].metadata.name}')
oc -n $NAMESPACE port-forward pod/$PRIMARY_DB 15432:5432
PGPASSWORD=$ADMIN_PASS psql "host=localhost port=15432 dbname=$ADMIN_DB_NAME user=$ADMIN_USER sslmode=require"
```

> [!IMPORTANT]
> Direct connections to the HA primary use the `postgres` superuser credentials and require SSL mode `require` in both CLI and GUI clients.

#### Connecting to a PR Database

PR databases share the CrunchyDB cluster in `d9d78e-dev`. Each PR database is named `pr-<PR_NUMBER>` and uses the shared `pruser` credentials from the `crunchy-pr-user` secret.

In one terminal, start the pgBouncer port-forward:

```bash
export NAMESPACE=d9d78e-dev

oc -n $NAMESPACE port-forward svc/crunchy-pgbouncer 15432:5432
```

In a second terminal, retrieve the PR credentials and connect:

```bash
export NAMESPACE=d9d78e-dev
export PR_USER=$(oc -n $NAMESPACE get secret crunchy-pr-user -o jsonpath='{.data.user}' | base64 -d)
export PR_PASS=$(oc -n $NAMESPACE get secret crunchy-pr-user -o jsonpath='{.data.password}' | base64 -d)

PGPASSWORD=$PR_PASS psql -h localhost -p 15432 -U $PR_USER -d $PR_DB
```

> [!NOTE]
> For a GUI like DBeaver, create a PostgreSQL connection using **Host** connection type with this configuration:
>
> - Host: `localhost`
> - Port: `15432` *(or the local port used in the `port-forward` command)*
> - Database: `crunchy`
> - Username: `pruser`
> - Password: value from `$PR_PASS`
> - Show all databases: enabled *(if this isn't enabled you will only see the `dev` crunchy database)*
>
> **Only** use the pgBouncer connection for PR application queries.

### Exporting and Importing Logical Dumps

For local developer testing, seeding a local PostgreSQL instance, or creating ad-hoc SQL dumps, connect directly to `crunchy-primary`:

> [!WARNING]
> **Always dump and restore against `crunchy-primary:5432`, never pgBouncer.**
> pgBouncer rejects superuser logins and restricts the session and transaction pooling parameters required by `pg_dump` and schema-level restores.

#### 1. Export a Logical Dump from the Cluster

With a primary port-forward active on `15432:5432`:

```bash
export BACKUP_FILE=$DB_NAME-$(date +%Y%m%d).sql
PGPASSWORD=$ADMIN_PASS pg_dump "host=localhost port=15432 dbname=$DB_NAME user=$ADMIN_USER sslmode=require" \
  --no-owner \
  --no-privileges \
  > /tmp/$BACKUP_FILE
```

*(The `--no-owner --no-privileges` flags prevent permission errors when restoring into environments with different user roles).*

#### 2. Import into a Local Development Database

```bash
psql -h localhost -p 5432 -U postgres -d crunchy < /tmp/$BACKUP_FILE
```

#### Logical Dump Ownership

For a logical dump imported into **PCNS's CrunchyDB cluster** via the direct primary as `postgres`, check ownership before bringing application writers back. A dump made with `--no-owner` does not restore object owners: tables, sequences, functions, and other objects *created* by the import may be owned by `postgres`. This is different from a physical pgBackRest restore, which preserves ownership from the backup.

Connect as `postgres` directly to the primary, not pgBouncer. First check the **target database** (**do not** run this against a `pr-*` database, which uses `pruser`):

```bash
oc -n "$NAMESPACE" exec "$PRIMARY_POD" -c database -- \
  psql -U postgres -d postgres -v ON_ERROR_STOP=1 -c "
    SELECT datname, pg_get_userbyid(datdba) AS owner
    FROM pg_database WHERE datname = 'crunchy';
  "
```

For a full ownership inventory, use the read-only [ownership inspection query](assets/sql-scripts/database-ownership-inspection.sql) while connected to `crunchy`. Confirm which objects belong to the application before changing any owners. PostgreSQL's database owner, schema owner, and object owners are independent; `ALTER DATABASE crunchy OWNER TO crunchy` alone does not transfer tables.

If a **completed import** into `crunchy` has left application objects owned by `postgres`, use the [scoped ownership transfer script](assets/sql-scripts/database-ownership-transfer.sql). Keep application writers stopped and retain a verified backup before applying ownership changes. The script prints its proposed changes by default and changes nothing until explicitly invoked with `apply=on`. Review the plan before applying: it handles the `crunchy` database and `postgres`-owned objects in `public`, `audit`, and `yars`, excluding extension members, indexes, and sequences owned by tables. It does not sweep unrelated schemas or `pr-*` databases.

From the wiki repository root, with the primary port-forward running on `15432` and `$ADMIN_PASS` set as in [Retrieving Credentials](#retrieving-credentials):

```bash
PGPASSWORD=$ADMIN_PASS psql "host=localhost port=15432 dbname=crunchy user=postgres sslmode=require" \
  -v ON_ERROR_STOP=1 -f assets/sql-scripts/database-ownership-inspection.sql

PGPASSWORD=$ADMIN_PASS psql "host=localhost port=15432 dbname=crunchy user=postgres sslmode=require" \
  -v ON_ERROR_STOP=1 -f assets/sql-scripts/database-ownership-transfer.sql

# Only after inspecting and approving the printed plan:
PGPASSWORD=$ADMIN_PASS psql "host=localhost port=15432 dbname=crunchy user=postgres sslmode=require" \
  -v ON_ERROR_STOP=1 -v apply=on --single-transaction -f assets/sql-scripts/database-ownership-transfer.sql
```

Run the [ownership inspection query](assets/sql-scripts/database-ownership-inspection.sql) again afterward and verify the app role owns the expected objects. A later Helm install/upgrade runs the [database-permissions hook](https://github.com/bcgov/nr-permitconnect-navigator-service/blob/master/charts/pcns/templates/dbpermissions.yaml), which can correct **database** ownership and grant access to the `public` schema; it does not fix ownership of existing imported objects. For a local-only import into your workstation's PostgreSQL instance, choose the appropriate local role instead of using this cluster-specific transfer script.

---

## Database Schema Migrations

### In-Cluster Execution

PCNS uses **Knex.js** code-first schema migrations. Migrations do **not** run via a separate GitHub Actions workflow or standalone Job.

Instead, migrations run as an **`initContainer`** on the application Deployment (`charts/pcns/templates/deployment.yaml`):

1. Before the PCNS application container boots, the `migrate` initContainer runs:

   ```bash
   /usr/local/bin/node --conditions=sbin ./node_modules/knex/bin/cli.js \
     migrate:latest --knexfile ./sbin/knexfile.js
   ```

2. The main application container is blocked from starting until this initContainer completes successfully.
3. If a migration fails, the pod remains in `Init:Error` or `CrashLoopBackOff`, preventing traffic from reaching an incompatible application version.
4. Schema permissions are guaranteed beforehand by Helm pre-install / pre-upgrade hook jobs (`dbpermissions.yaml`).

### Authoring New Migrations

When developing a feature that requires schema changes:

1. In the application repository, generate a new migration file:

   ```bash
   npx knex migrate:make <descriptive_migration_name>
   ```

2. Implement both `up` and `down` methods in the generated migration file under `app/src/db/migrations/`.
3. Ensure all foreign key constraints adhere to [Foreign Key Relation Actions](Foreign-Key-Relation-Actions).
4. Any audit triggers must write to the internal audit schema as described in [Software Architecture](Software-Architecture).

### Running Migrations Locally

When developing locally against a local database instance, use the application package scripts:

```bash
# Run latest migrations and synchronize Prisma schema
npm run prisma:migrate

# Or run migrations directly with Knex
npm run migrate:latest

# Roll back the most recent migration batch
npm run migrate:rollback

# View migration status and list applied migrations
npm run migrate:list

# Seed local development data
npm run seed:dev
```

> [!NOTE]
>`npm run prisma:migrate` invokes Knex under `NODE_ENV=dev`, runs `migrate:latest`, formats the Prisma schema, pulls down DB changes via `prisma db pull`, generates client typings, and establishes model relations.

---

## General Database Troubleshooting

### Never Force-Remove the PostgresCluster Finalizer

> [!WARNING]
> **NEVER force-remove the `PostgresCluster` finalizer via `metadata.finalizers: []`.**
> Patching out the finalizer bypasses the Crunchy operator's cleanup routines and leaves orphaned Kubernetes resources across the namespace:
>
> - TLS certificates and issuer secrets (`*-cluster-cert`)
> - User secrets (`*-pguser-*`)
> - pgBackRest configuration secrets and PVCs
> - Patroni Distributed Configuration Store (DCS) ConfigMaps (`*-ha-config`, `*-ha-leader`)
>
> If you subsequently attempt to reinstall the cluster with the same name (`crunchy`), the operator enters a wedged state: the `PostgresCluster` custom resource exists, but its status remains completely empty and **no pods are ever scheduled**.

**Proper Teardown:**
Always uninstall via Helm or delete the custom resource cleanly and allow the operator to remove its finalizer:

```bash
oc delete postgrescluster crunchy -n $NAMESPACE
# Or:
helm uninstall crunchydb -n $NAMESPACE
```

**Recovery Procedure if Cluster Is Wedged:**
If a finalizer was forcibly removed and the cluster is wedged, manually delete all orphaned resources by label and prefix before reinstalling:

```bash
export NAMESPACE=<YOURNAMESPACE>

# 1. Delete all resources labeled with the cluster name
oc delete all,configmap,secret,pvc -l postgres-operator.crunchydata.com/cluster=crunchy -n $NAMESPACE

# 2. Delete any remaining name-prefixed ConfigMaps and Secrets
oc delete configmap -l postgres-operator.crunchydata.com/cluster=crunchy -n $NAMESPACE
oc delete secret -l postgres-operator.crunchydata.com/cluster=crunchy -n $NAMESPACE

# 3. Clean up the Helm release metadata if necessary
helm uninstall crunchydb -n $NAMESPACE --wait

# 4. Re-run the Database workflow or Helm upgrade
```

### PostgresCluster Exists but No Pods (Slow Reconcile)

During a fresh installation into a namespace, the Crunchy operator may take significant time to register the custom resource and begin reconcile.

To determine if the operator is actively engaged or truly stuck, run:

```bash
oc get postgrescluster -n $NAMESPACE -o custom-columns=NAME:.metadata.name,FINALIZERS:.metadata.finalizers,GEN:.status.observedGeneration
```

**Interpretation:**

- If `FINALIZERS` contains `postgres-operator.crunchydata.com/finalizer` and `GEN` has an integer value: **The operator is healthy and actively reconciling.**
- If both `FINALIZERS` and `GEN` show `<none>`: The operator has not picked up the custom resource yet.

> [!NOTE]
> In fresh namespaces on the BC Gov Silver cluster, the operator has taken up to **30 minutes** to begin initial reconciliation. Do **not** cancel the deployment, patch finalizers, or reapply manifests immediately. Wait at least 45 minutes before escalating. The `postgres-operator.crunchydata.com/kick` annotation does not resolve this initial registration delay.

### Platform Services Escalation Path

The Crunchy PostgreSQL Operator (PGO) runs as a **cluster-scoped operator** managed exclusively by BC Gov Platform Services. Individual tenant project teams do not have cluster-admin privileges to restart operator controllers or inspect cluster-wide operator pods.

If the operator remains unresponsive after 60 minutes:

1. Gather the following diagnostic output:

   ```bash
   oc get postgrescluster crunchy -n $NAMESPACE -o yaml > postgrescluster-status.yaml
   oc get events -n $NAMESPACE --sort-by='.metadata.creationTimestamp' | tail -n 50 > ns-events.log
   ```

2. Post an escalation request in the BC Gov Rocket.Chat channel: **`#crunchydb`**.
3. Include your namespace (`d9d78e-dev`, `d9d78e-test`, or `d9d78e-prod`), cluster name (`crunchy`), and describe the observed status.

### Manual Storage and PVC Cleanup on Uninstall

When a `PostgresCluster` is uninstalled or deleted, PGO intentionally **retains PersistentVolumeClaims (PVCs)** to prevent accidental data loss.

If you intentionally tore down a cluster and need to reclaim namespace storage quota:

```bash
export NAMESPACE=<YOURNAMESPACE>

# Verify the PVCs to be removed
oc get pvc -l postgres-operator.crunchydata.com/cluster=crunchy -n $NAMESPACE

# Delete the data and backup PVCs
oc delete pvc -l postgres-operator.crunchydata.com/cluster=crunchy -n $NAMESPACE
```

### Standby Repo Configuration Is Inert

When inspecting the cluster with `oc describe postgrescluster crunchy`, you may see a block resembling:

```yaml
standby:
  enabled: false
  repoName: repo2
```

This is an upstream subchart default value. As long as `standby.enabled` is `false`, this configuration is entirely inert and does not indicate an active replica standby or secondary replication stream.

---

## Related Documentation

- [Database Deployment](Database-Deployment) — Helm chart structure, CI/CD pipelines, one-time namespace setup, PR isolation, and sizing.
- [Database Backup and Restore](Database-Backup-and-Restore) — pgBackRest architecture, backup schedules, logical dumps, and restore runbooks.
- [Legacy Patroni Database (Deprecated)](Legacy-Patroni-Database) — Previous Patroni and `backup-container` configuration retained for rollback reference.
- [Software Architecture](Software-Architecture) — Application services and database entity relationships.
- [Foreign Key Relation Actions](Foreign-Key-Relation-Actions) — Referential integrity actions across schemas.
