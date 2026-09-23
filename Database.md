# Database

## Table of Contents

- [Overview](#overview)
- [Documentation Map](#documentation-map)
  - [Architecture](#architecture)
  - [Operations](#operations)
  - [Deployment](#deployment)
  - [Backup and Restore](#backup-and-restore)
  - [Legacy Patroni Database](#legacy-patroni-database)
- [Recommended Reading Order](#recommended-reading-order)
- [Related Documentation](#related-documentation)

---

## Overview

This page is the entry point for the Permit Connect Navigator Service (PCNS) database documentation. It provides the map for the separate pages that describe the current Crunchy Database PostgreSQL Operator (PGO) deployment, its operation, and its supporting workflows.

PCNS uses PostgreSQL 18 managed by PGO in the BC Gov Silver cluster. Database infrastructure is deployed independently from the application Helm chart, and the documentation follows that same separation of concerns.

## Documentation Map

### Architecture

[Database Architecture](Database-Architecture) describes the current database design and the decisions behind it, including cluster topology, high availability, resource constraints, and workarounds for the CrunchyDB chart.

### Deployment

[Database Deployment](Database-Deployment) covers one-time namespace setup, the two-stage deployment model pull-request database isolation, and deployment troubleshooting.

### Operations

[Database Operations](Database-Operations) contains day-to-day access and administration guidance, schema migration procedures, and troubleshooting runbooks.

### Backup and Restore

[Database Backup and Restore](Database-Backup-and-Restore) documents pgBackRest repositories and retention, backup runbooks, restore scenarios, and backup-pod troubleshooting.

### Legacy Patroni Database

[Legacy Patroni Database](Legacy-Patroni-Database) is retained only as deprecated rollback and historical reference material for the former Patroni and `backup-container` implementation.

## Related Documentation

- [Software Architecture](Software-Architecture) — Application services and database entity relationships.
- [Release Checklist](Release-Checklist) — General application and chart release workflows.
