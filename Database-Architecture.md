# Database Architecture

## Table of Contents

- [Overview](#overview)
- [Repository Layout](#repository-layout)
- [Cluster Topology and Naming](#cluster-topology-and-naming)
- [Cluster Sizing and Quotas](#cluster-sizing-and-quotas)
  - [Per-Environment Allocations](#per-environment-allocations)
  - [Storage Sizing Gotcha (PGDATA and WAL)](#storage-sizing-gotcha-pgdata-and-wal)
  - [Quota and Sidecar Overhead of a 3rd Replica](#quota-and-sidecar-overhead-of-a-3rd-replica)
- [High Availability Architecture (2 vs. 3 Replicas)](#high-availability-architecture-2-vs-3-replicas)
  - [Why Two Instances Work in Crunchy](#why-two-instances-work-in-crunchy)
  - [99.9% Availability Math](#999-availability-math)
  - [The Rebuild Window](#the-rebuild-window)
  - [Actual Availability Risks in OpenShift](#actual-availability-risks-in-openshift)
- [Architectural Workarounds and Design Decisions](#architectural-workarounds-and-design-decisions)
  - [The Five Essential Workarounds](#the-five-essential-workarounds)
  - [Explicitly Rejected Patterns and Non-Workarounds](#explicitly-rejected-patterns-and-non-workarounds)
- [Related Documentation](#related-documentation)

---

## Overview

This page describes the database infrastructure as a system: its topology, high-availability trade-offs, resource constraints, and design workarounds.

## Repository Layout

The relevant database infrastructure files in the application repository are organized as follows:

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

## Cluster Topology and Naming

| Resource / Parameter | Value | Description |
| --- | --- | --- |
| **PostgresCluster Name** | `crunchy` | Defined by `fullnameOverride: crunchy` |
| **PostgreSQL Version** | 18 | `artifacts.developer.gov.bc.ca/bcgov-docker-local/crunchy-postgres:ubi9-18.1-20260910` |
| **High Availability (HA)** | 2 replicas | `instances.name: ha`, pods named `crunchy-ha-<hash>-<index>` |
| **Connection Pooler** | pgBouncer (2 replicas) | Service `crunchy-pgbouncer:5432` |
| **Primary / Direct Endpoint** | Direct PostgreSQL primary | Service `crunchy-primary:5432` |
| **Primary Application Database** | `crunchy` | Configured in cluster values |
| **Application Secret** | `crunchy-pguser-crunchy` | Keys: `dbname`, `user`, `password` |
| **Superuser Secret** | `crunchy-pguser-postgres` | Keys: `dbname`, `user`, `password` |
| **PR Shared Role Secret** | `crunchy-pr-user` | Keys: `user`, `password` (dev namespace only) |
| **Data StorageClass** | `netapp-block-standard` | Mounted for `PGDATA` and WAL |
| **Backup StorageClass (repo1)** | `netapp-file-backup` | Dedicated backup PVC for pgBackRest |
| **Monitoring (pgmonitor)** | Disabled | No metrics consumer or alerting workflow is configured |

---

## Cluster Sizing and Quotas

### Per-Environment Allocations

| Environment | Namespace Quota (CPU / Mem / Storage) | CrunchyDB Configuration |
| --- | --- | --- |
| **Dev (`d9d78e-dev`)** | 4 CPU / 8 GiB / 32 GiB | `values.db.dev.yaml`: Data PVC `4Gi`, Memory requests `512Mi` / limits `1Gi`, 2 HA replicas |
| **Test (`d9d78e-test`)** | 2 CPU / 2 GiB / 32 GiB | `values.db.test.yaml`: Chart defaults (`{}`): Data PVC `2Gi`, Memory requests `256Mi` / limits `512Mi`, 2 HA replicas |
| **Prod (`d9d78e-prod`)** | 2 CPU / 6 GiB / 32 GiB | `values.db.prod.yaml`: Data PVC `3Gi`, Memory requests `1Gi` / limits `1536Mi`, Repo1 backup PVC `3Gi`, pgBouncer limits `200m` / `256Mi` |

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

## High Availability Architecture (2 vs. 3 Replicas)

CrunchyDB runs **2 HA replicas** (1 Primary + 1 Hot Standby) paired with **2 pgBouncer replicas** across all environments.

### Why Two Instances Work in Crunchy

- **Legacy Patroni deployment:** Used three PostgreSQL instances to maintain database redundancy during a failure.
- **Crunchy PGO:** Uses Kubernetes leader leases to ensure only one primary is active. Two PostgreSQL instances provide automatic failover without requiring a third database instance for leader election.

### 99.9% Availability Math

A 99.9% SLA allows **~43.8 minutes of downtime per month** (~8.76 hours/year).

During an OpenShift node failure or drain, PGO detects the unavailable primary, promotes the standby, and routes the primary service to it. The exact recovery time depends on failure detection, pod scheduling, storage attachment, and client retry behavior.

The two-instance topology supports the 99.9% target, but replica count alone does not guarantee it. Monitor actual recovery times and monthly availability against the SLA budget.

### The Rebuild Window

- **2 instances (1 primary + 1 standby):** Survives a single instance failure. After the standby is promoted, the cluster temporarily has no redundant standby while Kubernetes creates and synchronizes a replacement.
- **3 instances (1 primary + 2 standbys):** Retains a standby after one instance fails, reducing exposure during the replacement window at the cost of additional quota.

### Actual Availability Risks in OpenShift

Adding a 3rd replica rarely prevents SLA breaches in practice. The actual operational risks are:

1. **Failure Domain Spread:** Pod anti-affinity (`topology.kubernetes.io/zone`) is configured in Helm so replicas land on separate nodes and zones.
2. **Memory Starvation / OOMKills:** Under-sized limits cause the Linux OOMKiller to kill the primary or break standby WAL replay. Production limits (`1536Mi`) protect availability far more than an extra pod.
3. **Storage Quota Depletion:** Disk exhaustion causes writes to fail and can lead to crash loops. Two instances preserve more namespace storage headroom.
4. **Pooler Redundancy:** Running **2 pgBouncer replicas** ensures connection ingress survives individual node reboots.

**Decision:** Standardize on **2 replicas** across `dev`, `test`, and `prod` to provide automatic failover while keeping quota consumption low.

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

## Related Documentation

- [Database](Database) — Overview, cluster topology, connecting, and schema migrations.
- [Database Backup and Restore](Database-Backup-and-Restore) — pgBackRest management, restore procedures, and backup pod troubleshooting.
- [Legacy Patroni Database (Deprecated)](Legacy-Patroni-Database) — Previous database deployment retained for rollback reference.
- [Release Checklist](Release-Checklist) — General application and chart release workflows.
