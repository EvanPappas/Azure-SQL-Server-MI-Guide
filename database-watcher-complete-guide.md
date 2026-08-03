# Database Watcher for Azure SQL — Complete Learning Guide

**Scope:** Azure SQL Managed Instance and Azure SQL Database (including Hyperscale and elastic pools)
**Status of the feature:** Preview (still preview as of the latest Microsoft Learn revisions in mid-2026)
**Last verified against Microsoft Learn:** August 2026

---

## Table of contents

1. [What database watcher is (and isn't)](#1-what-database-watcher-is-and-isnt)
2. [Architecture and key vocabulary](#2-architecture-and-key-vocabulary)
3. [Cost model](#3-cost-model)
4. [Limits, regions, and supported targets](#4-limits-regions-and-supported-targets)
5. [Choosing a data store: ADX vs. Fabric RTA vs. free cluster](#5-choosing-a-data-store)
6. [Prerequisites checklist](#6-prerequisites-checklist)
7. [Setup walkthrough: create your first watcher](#7-setup-walkthrough-create-your-first-watcher)
8. [Granting access to SQL targets (the part people get wrong)](#8-granting-access-to-sql-targets)
9. [Granting access to the data store](#9-granting-access-to-the-data-store)
10. [Network connectivity: private vs. public](#10-network-connectivity-private-vs-public)
11. [Starting, stopping, and modifying a watcher](#11-starting-stopping-and-modifying-a-watcher)
12. [The datasets: what actually gets collected](#12-the-datasets-what-actually-gets-collected)
13. [Dashboards: how to read them](#13-dashboards-how-to-read-them)
14. [Analyzing data with KQL](#14-analyzing-data-with-kql)
15. [Analyzing data with T-SQL](#15-analyzing-data-with-t-sql)
16. [Alerts](#16-alerts)
17. [SQL Managed Instance deep dive](#17-sql-managed-instance-deep-dive)
18. [Hyperscale deep dive](#18-hyperscale-deep-dive)
19. [Elastic pools (including dense pools)](#19-elastic-pools-including-dense-pools)
20. [Operating the data store: scaling, retention, cost control](#20-operating-the-data-store)
21. [Monitoring large estates](#21-monitoring-large-estates)
22. [Troubleshooting playbook](#22-troubleshooting-playbook)
23. [Limitations and known issues](#23-limitations-and-known-issues)
24. [Infrastructure as code and automation](#24-infrastructure-as-code-and-automation)
25. [A 5-day hands-on learning path](#25-a-5-day-hands-on-learning-path)
26. [Quick reference card](#26-quick-reference-card)
27. [Sources](#27-sources)

---

## 1. What database watcher is (and isn't)

Database watcher is a **managed, agentless monitoring solution** for Azure SQL Database and Azure SQL Managed Instance. You create a `watcher` resource in your subscription; it connects to the SQL resources you nominate, runs read-only monitoring queries against system views on a schedule, and streams the results into a time-series data store that you own.

### What it gives you that other tools don't

| Capability | Database watcher | Azure Monitor platform metrics | Query Store alone |
|---|---|---|---|
| Sub-minute performance counters | Yes (10s for common counters) | No (1 min minimum, coarse metrics) | No |
| Active sessions, blocking, waits | Yes, historical | Limited | No |
| Cross-estate single-pane view | Yes (estate dashboards) | Partial | No |
| Data stays in your subscription | Yes | Partly | Yes (in-database) |
| HA secondary and geo-replica monitoring | Yes, as separate targets | Very limited | Awkward |
| Retention you control | Yes (default 365 days, no upper limit) | Fixed tiers | Limited by Query Store size |
| Query text, plans, index metadata | Yes | No | Per-database only |
| Price for the collector itself | Free (you pay for storage/compute) | Per-metric/per-GB | Free |

### What it is *not*

- **Not** a replacement for Azure Monitor alerts on ARM-level availability events. It complements them.
- **Not** an agent you install. There is nothing to deploy on a VM or in the database.
- **Not** a data-plane reader. It cannot read your user tables. Its permissions are deliberately constrained so that if you grant it *too much*, it disconnects itself.
- **Not** free end-to-end. The watcher and the dashboards are free; the Azure Data Explorer (ADX) cluster or Fabric capacity that stores the data is not.
- **Not** GA. It's in preview, so no SLA, and datasets/dashboards/limits can change.
- **Not** extensible (yet). You cannot choose which datasets are collected, change collection frequencies, add custom datasets, or collect Extended Events.
- **Not** for SQL Server on VMs, Arc-enabled SQL Server, or other database engines. Azure SQL Database and Azure SQL Managed Instance only. (For Arc-enabled SQL Server, see *Monitor SQL Server enabled by Azure Arc*.)

### The mental model

Think of it as **PerfMon + DMV scraping + Query Store harvesting, as a service**, with Kusto as the backing store and Azure Workbooks as the UI. If you've ever built a "DMV logger" that writes `sys.dm_os_performance_counters` into a table every 10 seconds, database watcher is the industrialized, supported version of that idea.

---

## 2. Architecture and key vocabulary

```
┌──────────────────────┐
│  SQL targets         │   Azure SQL DB / elastic pool / SQL MI
│  (primary + replicas)│   in any subscription in the same Entra tenant
└──────────┬───────────┘
           │  T-SQL monitoring queries over TDS
           │  (Entra ID auth via managed identity, or SQL auth via Key Vault)
           │  public connectivity OR managed private endpoints
           ▼
┌──────────────────────┐
│  watcher resource    │   Microsoft.DatabaseWatcher/watchers
│  (managed collector) │   has a system- or user-assigned managed identity
└──────────┬───────────┘
           │  streaming ingestion
           ▼
┌──────────────────────┐
│  data store          │   ADX database, free ADX cluster, or Fabric
│  (Kusto)             │   Real-Time Analytics (Eventhouse KQL database)
└──────────┬───────────┘
           │  KQL / T-SQL
           ▼
┌──────────────────────┐
│  Consumers           │   Portal dashboards (Azure Workbooks), ADX web UI,
│                      │   Power BI, Grafana, Excel, Azure Monitor alerts
└──────────────────────┘
```

### Vocabulary you must internalize

| Term | Meaning |
|---|---|
| **Watcher** | The Azure resource that does the collecting. Free. Max 20 per subscription. |
| **SQL target** | A database, elastic pool, or managed instance you've told the watcher to monitor. Max 100 per watcher. |
| **Read intent target** | A second target entry for the *same* resource with the **Read intent** box ticked — this monitors the HA secondary replica. It counts against your 100-target limit. |
| **Data store** | A Kusto database (ADX or Fabric RTA) that receives the collected data. One per watcher. |
| **Dataset** | A logical group of monitoring data derived from one or more DMVs/catalog views. Each dataset = one table in the data store. |
| **Sample** | One execution of one collection query. Each dataset has its own frequency. |
| **Anchor database** | For elastic pool targets, the one database in the pool the watcher connects to in order to see pool-wide state. |
| **Managed private endpoint** | A private endpoint owned by the watcher, used to reach a logical server, MI, ADX cluster, or key vault privately. Must be approved by the resource owner. |
| **Alert rule template** | A built-in blueprint (name, severity, frequency, KQL) you use to spawn an Azure Monitor log search alert rule. |

### How collection works

- Collection is by **periodic T-SQL query** against system views — more than 70 catalog views and DMVs in total.
- Frequency varies by dataset: 10 seconds for common performance counters, 15 seconds for resource utilization, 30 minutes for index metadata, and so on.
- Ingestion uses **streaming ingestion** in Kusto, so data is typically queryable **0.5–10 seconds** after collection. Large datasets such as **Query runtime statistics** can lag more.
- The collector itself is a **remote agent running on Microsoft-managed compute** — nothing runs in your subscription except the watcher ARM resource and the data store.
- The collection sessions identify themselves in `sys.dm_exec_sessions.program_name` as `SQLExternalMonitoring` or `x_ms_reserved_sql_external_monitoring`. **Remember this** — you'll need it for resource governor classification on MI and to exclude these sessions from any "kill long-running sessions" automation you have.

### Workload impact

- In **Azure SQL Database / elastic pools**, watcher queries run as an *internal workload* under resource governance. Under contention they get a small fraction of resources; your application wins.
- In **SQL Managed Instance**, there is no automatic governance — you can configure Resource Governor yourself (see [§17](#17-sql-managed-instance-deep-dive)).
- Everywhere, collection queries use **short lock timeouts** and **low deadlock priority**, so your workload wins concurrency conflicts.
- Consequence: at sustained ~100% CPU you will see **gaps in monitoring data**, precisely when you most want it. That's a design trade-off, not a bug. If gaps correlate with CPU saturation, add vCores or tune the workload.

---

## 3. Cost model

| Component | Price |
|---|---|
| Watcher resource | **Free** |
| Portal dashboards | **Free** |
| Azure Data Explorer cluster | Pay for the cluster (compute + storage). Default new cluster is **Extra small, Compute optimized**, 2 instances — the cheapest SKU that carries an SLA. |
| Free ADX cluster | **Free**, capacity-limited, no SLA, 1-year trial that can auto-extend |
| Fabric Real-Time Analytics | Consumed from your Fabric/Power BI Premium capacity, billed per use |
| Azure Key Vault | Only if you use SQL authentication instead of Entra ID |
| Network bandwidth | Zero if watcher, targets, and data store are in the same region — a real reason to colocate |
| Alerts | Azure Monitor log search alert pricing; scales with number of rules × targets that fired × evaluation frequency |

**There is no per-database or per-user charge.** This is the key economic property: monitoring 100 databases costs the same as monitoring 5, so the marginal cost of broad coverage is close to zero. Cost is dominated by the Kusto compute you choose and by alert rule volume.

**Cost-control levers, in order of impact:**

1. Right-size (or share) the ADX cluster — one cluster can host multiple watcher databases.
2. Enable optimized autoscale on the cluster.
3. Reduce retention from the 365-day default where you don't need history.
4. Create only the alert rules you'll actually act on — each rule adds query load *and* monthly cost.
5. Colocate watcher, targets, and data store in one region to avoid bandwidth charges.
6. Scale the cluster down to **Extra small, Dev/test** in a lab where you don't need an SLA.

---

## 4. Limits, regions, and supported targets

### Hard limits (subject to change during preview)

| Parameter | Limit |
|---|---|
| SQL targets per watcher | **100** |
| Watchers per subscription | **20** |

An HA replica counts as a **separate target**. So a logical server with 40 databases, each monitored on primary and HA secondary, consumes 80 of your 100 slots.

### Supported targets

Everything, essentially:

- vCore **and** DTU purchasing models
- Provisioned **and** serverless compute
- Single databases, elastic pools, **Hyperscale**
- Azure SQL Managed Instance (all tiers)
- Readable secondaries of every kind: HA replicas, geo-replicas, Hyperscale **named secondary** replicas

Targets can live in **any subscription within the same Microsoft Entra ID tenant** as the watcher.

### Regional availability (preview)

**Americas:** Canada Central, Canada East, Central US, East US, East US 2, North Central US, West US
**Asia Pacific:** Australia Central, Australia East, Australia Southeast, Japan West, Korea Central, Southeast Asia
**EMEA:** Germany West Central, North Europe, West Europe, Sweden Central, UK South

A watcher in one region can monitor targets in another, and the data store can be elsewhere again. But colocate when you can — it's cheaper and lower-latency. If your region isn't listed, pick one in the same Azure geography (this also matters for data residency).

---

## 5. Choosing a data store

You must pick exactly one per watcher. This is the single most consequential design decision.

| | **ADX cluster (paid)** | **Free ADX cluster** | **Fabric Real-Time Analytics** |
|---|---|---|---|
| Cost | Cluster compute + storage | Free | Fabric capacity consumption |
| SLA | Yes | No | Per Fabric |
| Scale | Vertical + horizontal, autoscale | Fixed, cannot scale | Managed automatically |
| **Alerts supported** | **Yes** | **No** | **No** (use Fabric Activator instead) |
| Private connectivity | Yes (private endpoints) | No | No |
| Data residency control | Full (choose region) | Geography only | None |
| Retention control | Yes (per DB/table) | Yes | Yes |
| Access granted automatically | Yes, if you're cluster Owner | No — grant via KQL | No — grant via KQL |
| Streaming ingestion | Must be enabled (auto for new clusters) | Already on | Already on |
| Good for | Production, anything needing alerts | Learning, small labs | Fabric-centric shops, real-time dashboards |

**Recommendations:**

- **Learning/lab:** free ADX cluster. Create it from <https://aka.ms/kustofree>, *not* from the database watcher blade in the portal — creating it from the portal blade causes a known "403-Forbidden" tenant-switching annoyance in the ADX web UI.
- **Production:** dedicated ADX cluster, Extra small Compute optimized to start, in the same region as your targets. You need this tier for alerting and private connectivity.
- **Fabric shop:** Eventhouse KQL database in RTA, and accept that Azure Monitor alerts are off the table (use Activator on a Real-Time Dashboard instead).

**Rules that apply to any data store:**

- The database must be **empty**, or a database previously used as a watcher data store. Never point a watcher at a database containing other objects.
- **Never create your own tables, functions, materialized views, or external tables** in the watcher data store. It's unsupported and can break schema management. Use cross-database/cross-cluster queries from elsewhere instead.
- The watcher's managed identity must remain in the **Admins** role on that database — Microsoft adds new tables/columns over time as datasets evolve, and it needs Admin to do that.
- If you enable **OneLake availability** on a Fabric RTA database used as a data store, **collection stops**. Known issue.

---

## 6. Prerequisites checklist

Work through this before touching the portal.

**Azure subscription and RBAC**

- [ ] Active subscription; you are **Contributor** or **Owner** at subscription or resource group scope.
- [ ] Resource providers registered: `Microsoft.DatabaseWatcher`, `Microsoft.Kusto`, `Microsoft.Network`.
- [ ] Plus `Microsoft.KeyVault` **if** you'll use SQL authentication.
- [ ] Plus `Microsoft.Insights` **if** you'll create alert rules.
- [ ] (Registration is automatic if you're Owner/Contributor at subscription scope; otherwise someone must pre-register them.)

**SQL side**

- [ ] At least one SQL target exists (database, elastic pool, or MI).
- [ ] You have **server admin** on the logical server, or `sysadmin` / `securityadmin` / `CONTROL SERVER` on the MI.
- [ ] **Microsoft Entra authentication is enabled** on the logical server / MI (strongly preferred over SQL auth).
- [ ] You have SSMS, Azure Data Studio, or VS Code + mssql extension to run the grant scripts.
- [ ] You can connect to `master` **using an Entra ID login** — required to create logins `FROM EXTERNAL PROVIDER`.

**Networking**

- [ ] Decide private vs. public connectivity *before* you build.
- [ ] For private: you (or the resource owner) must be **Owner** on the target resources to approve managed private endpoints.
- [ ] For public on SQL DB: public network access enabled + firewall rule "Allow Azure services".
- [ ] For public on MI: public endpoint enabled + NSG inbound rule on **TCP 3342** with source `AzureCloud`.

**Naming**

- [ ] Choose a watcher name that is **unique within your Entra tenant** if you'll use the system-assigned identity — the identity's display name equals the watcher name, and duplicate display names break the `CREATE LOGIN ... FROM EXTERNAL PROVIDER` script.

---

## 7. Setup walkthrough: create your first watcher

### Step 1 — Create the watcher

Portal → **All services** → **Monitor** → **Monitoring tools** → **Database watchers** → **Create**. (Or type "database watcher" in the portal search box.)

**Basics tab:** subscription, resource group, name, region.

**Identity tab:** system-assigned managed identity is on by default.
- Keep **system-assigned** for a single watcher / simple setups.
- Switch to **user-assigned** if you'll run several watchers (grant access once to one identity), want identity lifecycle separate from the watcher, or need separation of duties. To use a user-assigned identity you must **disable** the system-assigned toggle — only one identity is in effect, and multiple user-assigned identities are not supported.

**Data store tab:** either accept the default (a new ADX cluster + database is created for you, Extra small Compute optimized, with auto-stop disabled and streaming ingestion enabled), or select an existing ADX/free-ADX/Fabric RTA database. You can also skip and add it later — but the watcher won't start without one.

**SQL targets tab:** add one or more targets. Also skippable, but at least one is required to start.

**Review + create.**
- Deployment with a **new ADX cluster: 15–20 minutes.**
- Deployment against an **existing** data store: **up to 5 minutes.**

### Step 2 — Add SQL targets (if you skipped)

**SQL targets** page → **Add** → choose resource type and subscription → select the resource.

Key behaviors:

- Remove any **read-only lock** on the watcher/RG/subscription first, or the add fails.
- To monitor **both** the primary and the HA secondary, add the **same resource twice** and tick **Read intent** on exactly one of them. Ticking Read intent configures that target for the HA secondary *only*.
- Don't tick Read intent if there's no HA secondary, if read scale-out is disabled, or if you only care about the primary.
- Same pattern for a geo-replica and its own HA secondary: two entries.
- For **elastic pools**, add the pool itself (which uses an anchor database) — and see [§19](#19-elastic-pools-including-dense-pools) before adding individual databases.
- Leave **Use SQL authentication** unchecked to use Entra ID (recommended).

### Step 3 — Grant access to SQL targets

See [§8](#8-granting-access-to-sql-targets). This is mandatory and is where most first-time setups fail.

### Step 4 — Grant access to the data store

See [§9](#9-granting-access-to-the-data-store). Automatic if you're Owner on the ADX cluster; manual (KQL) for free clusters and Fabric.

### Step 5 — Networking

Either create and get approval for managed private endpoints ([§10](#10-network-connectivity-private-vs-public)), or confirm the public connectivity prerequisites are met.

### Step 6 — Start the watcher

**A new watcher does not start automatically.** On the **Overview** page, hit **Start**.

Before it can start, the watcher needs:
- a data store, **and**
- at least one SQL target, **and**
- access to both (plus Key Vault if using SQL auth), **and**
- network connectivity to targets, data store, and key vault.

New data should appear in the store and on dashboards within a few minutes. If nothing shows within five, go to [§22](#22-troubleshooting-playbook).

> **Rule of thumb:** almost every configuration change requires **stop → start** to take effect. When in doubt, restart the watcher.

---

## 8. Granting access to SQL targets

### The authorization philosophy — read this twice

The watcher validates its own permissions on connect. If it has **too few** permissions it disconnects. If it has **too many** permissions it *also* disconnects. This is deliberate: it proves to you that the watcher can read system monitoring data and nothing else.

Practical consequences:

- **Always** use the provided scripts verbatim (with placeholders substituted).
- **Never** add the watcher login/user to `db_datareader`, `##MS_ServerStateReader##`, `sysadmin`, or any other built-in role.
- **Never** grant extra permissions "just in case."
- `DENY` on required permissions — including denies inherited via the `public` role — will silently kill some or all datasets.

### Required permissions

| Azure SQL Database | Azure SQL Managed Instance |
|---|---|
| Membership in **all** of: `##MS_ServerPerformanceStateReader##`, `##MS_DefinitionReader##`, `##MS_DatabaseConnector##` | Server permissions: `CONNECT SQL`, `CONNECT ANY DATABASE`, `VIEW ANY DATABASE`, `VIEW ANY DEFINITION`, `VIEW SERVER PERFORMANCE STATE` — plus `SELECT` on 11 `msdb` tables |

### Where to run the script

| | Where | How often |
|---|---|---|
| **Azure SQL Database** | `master` on the **logical server** | **Once per logical server, per watcher.** Covers all existing *and future* databases and pools on that server. |
| **SQL Managed Instance** | `master` on the **instance** | **Once per instance, per watcher.** |

The portal generates a watcher-specific version of the script for you: **SQL targets** page → the **Grant access** link matching your target type and auth type.

### Script: Entra ID auth — Azure SQL Database

Run in `master` on the logical server, connected as an **Entra ID server administrator**.

```sql
CREATE LOGIN [identity-name-placeholder] FROM EXTERNAL PROVIDER;

ALTER SERVER ROLE ##MS_ServerPerformanceStateReader## ADD MEMBER [identity-name-placeholder];
ALTER SERVER ROLE ##MS_DefinitionReader## ADD MEMBER [identity-name-placeholder];
ALTER SERVER ROLE ##MS_DatabaseConnector## ADD MEMBER [identity-name-placeholder];
```

`identity-name-placeholder` = the **watcher name** if using the system-assigned identity, or the **display name of the user-assigned identity** if using one.

### Script: Entra ID auth — SQL Managed Instance

Run in `master` on the instance, connected via Entra ID as `sysadmin` / `securityadmin` / holder of `CONTROL SERVER`.

```sql
USE master;

CREATE LOGIN [identity-name-placeholder] FROM EXTERNAL PROVIDER;

GRANT CONNECT SQL, CONNECT ANY DATABASE, VIEW ANY DATABASE, VIEW ANY DEFINITION, VIEW SERVER PERFORMANCE STATE
    TO [identity-name-placeholder];

USE msdb;

CREATE USER [identity-name-placeholder] FOR LOGIN [identity-name-placeholder];

GRANT SELECT ON dbo.sysjobactivity     TO [identity-name-placeholder];
GRANT SELECT ON dbo.sysjobs            TO [identity-name-placeholder];
GRANT SELECT ON dbo.syssessions        TO [identity-name-placeholder];
GRANT SELECT ON dbo.sysjobhistory      TO [identity-name-placeholder];
GRANT SELECT ON dbo.sysjobsteps        TO [identity-name-placeholder];
GRANT SELECT ON dbo.syscategories      TO [identity-name-placeholder];
GRANT SELECT ON dbo.sysoperators       TO [identity-name-placeholder];
GRANT SELECT ON dbo.suspect_pages      TO [identity-name-placeholder];
GRANT SELECT ON dbo.backupset          TO [identity-name-placeholder];
GRANT SELECT ON dbo.backupmediaset     TO [identity-name-placeholder];
GRANT SELECT ON dbo.backupmediafamily  TO [identity-name-placeholder];
```

The `msdb` grants are what light up **SQL Agent job state/history** and **Backup history** on the MI dashboard. Skip them and those panels stay empty.

### Script: SQL authentication (fallback only)

Only if Entra ID auth isn't enabled on your servers. Same permission set, but with a password-based login:

```sql
-- Azure SQL Database, in master on the logical server
CREATE LOGIN [login-name-placeholder] WITH PASSWORD = 'password-placeholder';

ALTER SERVER ROLE ##MS_ServerPerformanceStateReader## ADD MEMBER [login-name-placeholder];
ALTER SERVER ROLE ##MS_DefinitionReader## ADD MEMBER [login-name-placeholder];
ALTER SERVER ROLE ##MS_DatabaseConnector## ADD MEMBER [login-name-placeholder];
```

For MI, use the same MI script above but replace the `CREATE LOGIN ... FROM EXTERNAL PROVIDER` line with `CREATE LOGIN [login-name-placeholder] WITH PASSWORD = 'password-placeholder';`.

**SQL auth also requires Key Vault plumbing:**

1. Create (or identify) a vault using the **RBAC permission model** — not the legacy access policy model.
2. Create **two separate secrets**: one holding the login name, one holding the password. E.g. `database-watcher-login-name` and `database-watcher-password`. You need **Key Vault Secrets Officer** to create them.
3. When adding the SQL target, tick **Use SQL authentication**, pick the vault, and enter the **secret names** — not the credential values themselves.
4. The watcher identity needs **Key Vault Secrets User** on each secret. The portal grants this automatically if you're vault Owner or User Access Administrator; otherwise assign it manually, per secret (least privilege).
5. For public connectivity the vault must allow access from **all networks** — restricting to selected networks is not supported. For private, create a managed private endpoint with resource type `Microsoft.KeyVault/vaults`, sub-resource `vault`.

Rotating a secret while the watcher runs: it picks up new credentials within **15 minutes**, or immediately on restart.

### The nonunique display name trap

If two identities in your tenant share a display name, `CREATE LOGIN ... FROM EXTERNAL PROVIDER` fails with a duplicate display name error. Prevention: give the watcher (or the user-assigned identity) a tenant-unique name from the start.

### Identity change = access loss

If you disable and re-enable the system-assigned identity, you get a **new principal with a new object ID**, and every grant you made is dead. Same if you delete and recreate a watcher — even with an identical name. You must re-run the target grants, the data store grant, and the Key Vault role assignments. This is one of the strongest arguments for a **user-assigned identity**: it survives watcher deletion.

---

## 9. Granting access to the data store

The watcher needs membership in the **Admins** role on the data store *database* (not the cluster). It needs no cluster-level access and no access to other databases on the cluster.

**Automatic:** if the data store is an ADX database and you are **Owner** on the cluster, the grant happens when the watcher is created (or when you add the data store to an existing watcher).

**Manual via portal (ADX only):** go to the **database** → **Security + networking** → **Permissions** → **Add** → **Admin** → **New Principals** → **Enterprise applications** → search for the watcher name (system-assigned) or the user-assigned identity display name.

> Use the **database's** Permissions page, not the cluster's.

**Manual via KQL (required for free ADX clusters and Fabric RTA):**

```kusto
.add database [adx-database-name-placeholder] admins
   ('aadapp=identity-principal-id-placeholder;tenant-primary-domain-placeholder');
```

- `identity-principal-id-placeholder` — the **Principal ID** GUID from the watcher's **Identity** page.
- `tenant-primary-domain-placeholder` — your Entra tenant primary domain (or tenant ID GUID). **Required** for Fabric RTA and free clusters; optional for a regular ADX cluster.

Example:

```kusto
.add database [watcher_data_store] admins
   ('aadapp=9da7bf9d-3098-46b4-bd9d-3b772c274931;contoso.com');
```

### Granting *humans* access (so dashboards aren't blank)

Viewing dashboards takes **two** grants, and people routinely forget the second:

1. **Reader** RBAC on the watcher resource (or a higher scope — RG, subscription, management group).
2. **Viewer** on the ADX/RTA **database**.

There are no database-watcher-specific built-in RBAC roles. Reader lets you see the watcher; Contributor or Owner is needed to create/start/stop it or manage targets and the data store.

Dashboards read from the data store using **your** credentials. If a colleague can't see anything, they almost certainly have Reader but not Viewer.

Portal: database → **Permissions** → **Add** → **Viewers**.

KQL:

```kusto
.add database [watcher_data_store] viewers ('aaduser=mary@contoso.com');

.add database [watcher_data_store] viewers
   ('aadgroup=SQLMonitoringUsers@contoso.com;8537e70e-7fb8-43d3-aac5-8b30fb3dcc4c');
```

Default to **Viewer** — nothing higher — and think carefully first:

> **Privacy warning.** The watcher can't read your user tables, but datasets like Active sessions, Index metadata, Missing indexes, Query runtime statistics, Query wait statistics, Session statistics, and Table metadata contain **query text, query parameter values, table/index/column names, login names, host names, and application names**. Granting Viewer on the data store can expose sensitive information to people who have no access to the databases themselves.

Cross-tenant access requires enabling cross-tenant queries on the ADX cluster. It's already enabled on free clusters and in Fabric RTA.

---

## 10. Network connectivity: private vs. public

The watcher is a remote collector, so it needs a network path to: **targets**, **data store**, and (if used) **key vault**. You control that path completely.

### Private connectivity (Azure Private Link)

Create **managed private endpoints** from the watcher's **Managed private endpoints** page → **Add**.

| Resource | Resource type | Target sub-resource |
|---|---|---|
| Logical server | `Microsoft.Sql/servers` | `sqlServer` |
| SQL managed instance | `Microsoft.Sql/managedInstances` | `managedInstance` |
| ADX cluster | `Microsoft.Kusto/clusters` | `cluster` |
| Key vault | `Microsoft.KeyVault/vaults` | `vault` |

Notes that matter:

- A watcher **cannot reuse** an existing private endpoint on a server/MI/cluster/vault. It needs its own managed one.
- Endpoints are created in **Pending** state and **must be approved by the resource owner** (Private Link Center → Pending connections → Approve; or via Azure CLI). Approver needs Owner or equivalent RBAC.
- One private endpoint on a **logical server** covers **all** databases and pools on that server.
- Once approved and in use, traffic goes private **even if public access remains enabled** on the resource.
- Remove read-only locks before creating, and delete locks before deleting.
- If the watcher was already running when the endpoint got approved, **restart it**.
- Deleting the ADX cluster's managed private endpoint stops collection for **all** targets.
- **Not available** for Fabric Real-Time Analytics or free ADX clusters.
- Creating an endpoint against a **stopped** MI results in a **Failed** provisioning state — delete it, start the instance, recreate.

### Private connectivity for *you*, not just the watcher

If you disable public access on the ADX cluster, the watcher's managed private endpoint keeps ingestion alive but **your browser** still can't read the data — dashboards go blank. You need a *separate* private endpoint for the cluster in a VNet you can reach:

- From an Azure VM: private endpoint in that VM's VNet.
- From on-premises: VPN Gateway or ExpressRoute into a VNet, private endpoint there (or in a reachable peered VNet), plus DNS configuration.

### Public connectivity requirements

| Resource | Requirement |
|---|---|
| Azure SQL logical server | Public network access **enabled** + firewall rule allowing **connections from all Azure services** |
| SQL Managed Instance | Public endpoint **enabled** + NSG inbound rule on **TCP 3342** to the MI subnet with source `AzureCloud` |
| ADX cluster / key vault | Network access enabled **from all networks** |

Public connectivity is the fast path for a lab. For production, private is generally the right answer — but note the alerting caveat: **Azure log search alerts don't work when public access to the ADX cluster is disabled.**

---

## 11. Starting, stopping, and modifying a watcher

### Start / stop

**Overview** page → **Start** / **Stop**. There's no "restart" — stop, then start.

Stop the watcher when you don't need monitoring for a while; it costs nothing to leave stopped (though the ADX cluster still bills unless you stop that too).

### The restart rule

Unless documentation says otherwise, **configuration changes take effect only after stop → start**. This includes: adding/removing targets, changing the data store, approving private endpoints, fixing permissions, and (for immediate effect) rotating SQL auth secrets.

### Changing the data store

A watcher has exactly one data store. To change it: **Data store** page → select → **Delete**, then **Add** the new one.

- Removing the data store from the watcher does **not** delete the underlying Kusto database or its data.
- Stop the watcher first if you don't want it writing to the old store.
- The new database must be empty or a former watcher store.
- Grant access to the new store.
- Restart.
- If you migrate off a paid ADX cluster, remember to **stop or delete the old cluster** so it stops billing.

### Removing targets

**SQL targets** page → select → **Delete**. (Remove delete/read-only locks first.) Collection stops on restart; the Azure resource itself is untouched. Housekeeping matters — obsolete targets eat into your 100-target budget.

### Deleting a watcher

- Remove any locks on the watcher and on resources with managed private endpoints.
- A **system-assigned** identity is deleted with the watcher, so all its grants die. Recreating a watcher with the same name does **not** restore access — you re-grant everything.
- Targets and the data store are **not** deleted. Collected data survives, and a new watcher can reuse the same Kusto database.

---

## 12. The datasets: what actually gets collected

Each dataset is one table in the data store. There are three groups — database, elastic pool, managed instance — with 10 to 30 datasets each.

### SQL Database datasets

| Dataset | Table | Frequency |
|---|---|---|
| Active sessions | `sqldb_database_active_sessions` | 30 s |
| Backup history | `sqldb_database_sql_backup_history` | 5 min |
| Change processing | `sqldb_database_change_processing` | 1 min |
| Change processing errors | `sqldb_database_change_processing_errors` | 1 min |
| Connectivity | `sqldb_database_connectivity` | 30 s |
| Geo-replicas | `sqldb_database_geo_replicas` | 30 s |
| Index metadata | `sqldb_database_index_metadata` | 30 min |
| Memory utilization | `sqldb_database_memory_utilization` | 30 s |
| Missing indexes | `sqldb_database_missing_indexes` | 15 min |
| Out-of-memory events | `sqldb_database_oom_events` | 1 min |
| Performance counters (common) | `sqldb_database_performance_counters_common` | **10 s** |
| Performance counters (detailed) | `sqldb_database_performance_counters_detailed` | 1 min |
| Properties | `sqldb_database_properties` | 5 min |
| Query runtime statistics | `sqldb_database_query_runtime_stats` | 15 min |
| Query wait statistics | `sqldb_database_query_wait_stats` | 15 min |
| Replicas | `sqldb_database_replicas` | 30 s |
| Resource utilization | `sqldb_database_resource_utilization` | **15 s** |
| Session statistics | `sqldb_database_session_stats` | 1 min |
| SOS schedulers | `sqldb_database_sos_schedulers` | 1 min |
| Storage IO | `sqldb_database_storage_io` | **10 s** |
| Storage utilization | `sqldb_database_storage_utilization` | 1 min |
| Table metadata | `sqldb_database_table_metadata` | 30 min |
| Wait statistics | `sqldb_database_wait_stats` | **10 s** |

> **Table metadata is only collected when the database has 100 or fewer tables + indexed views.** Large schemas simply don't get this dataset — by design, to avoid long-running collection queries.

### Elastic pool datasets

| Dataset | Table | Frequency |
|---|---|---|
| Memory utilization | `sqldb_elastic_pool_memory_utilization` | 30 s |
| Out-of-memory events | `sqldb_elastic_pool_oom_events` | 1 min |
| Performance counters (common) | `sqldb_elastic_pool_performance_counters_common` | 10 s |
| Performance counters (detailed) | `sqldb_elastic_pool_performance_counters_detailed` | 1 min |
| Properties | `sqldb_elastic_pool_properties` | 5 min |
| Resource utilization | `sqldb_elastic_pool_resource_utilization` | 20 s |
| SOS schedulers | `sqldb_elastic_pool_sos_schedulers` | 1 min |
| Storage IO | `sqldb_elastic_pool_storage_io` | 10 s |
| Storage utilization | `sqldb_elastic_pool_storage_utilization` | 1 min |
| Wait statistics | `sqldb_elastic_pool_wait_stats` | 10 s |

### SQL Managed Instance datasets

| Dataset | Table | Frequency |
|---|---|---|
| Active sessions | `sqlmi_active_sessions` | 30 s |
| Backup history | `sqlmi_sql_backup_history` | 5 min |
| Change processing | `sqlmi_change_processing` | 1 min |
| Change processing errors | `sqlmi_change_processing_errors` | 1 min |
| Connectivity | `sqlmi_connectivity` | 30 s |
| Database geo-replicas | `sqlmi_database_geo_replicas` | 5 min |
| Database properties | `sqlmi_database_properties` | 5 min |
| Database replicas | `sqlmi_database_replicas` | 5 min |
| Database storage utilization | `sqlmi_database_storage_utilization` | 5 min |
| Index metadata | `sqlmi_index_metadata` | 30 min |
| Instance properties | `sqlmi_instance_properties` | 5 min |
| Memory utilization | `sqlmi_memory_utilization` | 30 s |
| Missing indexes | `sqlmi_missing_indexes` | 15 min |
| Out-of-memory events | `sqlmi_oom_events` | 1 min |
| Performance counters (common) | `sqlmi_performance_counters_common` | **10 s** |
| Performance counters (detailed) | `sqlmi_performance_counters_detailed` | 1 min |
| Query runtime statistics | `sqlmi_query_runtime_stats` | 15 min |
| Query wait statistics | `sqlmi_query_wait_stats` | 15 min |
| Resource utilization | `sqlmi_resource_utilization` | 20 s |
| Session statistics | `sqlmi_session_stats` | 1 min |
| SOS schedulers | `sqlmi_sos_schedulers` | 1 min |
| **SQL Agent job history** | `sqlmi_sqlagent_job_history` | 1 min |
| **SQL Agent job state** | `sqlmi_sqlagent_job_state` | 20 s |
| Storage IO | `sqlmi_storage_io` | **10 s** |
| Table metadata | `sqlmi_table_metadata` | **1 hour** |
| Wait statistics | `sqlmi_wait_stats` | **10 s** |

MI-only datasets to note: **SQL Agent job state/history** (no equivalent in SQL DB), **Instance properties**, and the split of database-level vs. instance-level properties/replicas/storage. MI **Table metadata** is collected for at most **20 databases** on the instance, and only for databases with ≤100 tables + indexed views.

### Common columns

Every dataset carries identity and time columns. Learn these — they're the join keys and filters for every query you'll write.

**SQL Database**

`subscription_id`, `resource_group_name`, `resource_id`, `sample_time_utc`, `collection_time_utc`, `replica_type`, `logical_server_name`, `database_name`, `database_id`, `logical_database_id`, `physical_database_id`, `replica_id`

**Elastic pool**

`subscription_id`, `resource_group_name`, `resource_id`, `sample_time_utc`, `collection_time_utc`, `replica_type`, `logical_server_name`, `elastic_pool_name`, `anchor_database_name`, `anchor_database_id`, `anchor_logical_database_id`, `anchor_physical_database_id`, `anchor_replica_id`

**Managed instance**

`subscription_id`, `resource_group_name`, `resource_id`, `sample_time_utc`, `collection_time_utc`, `replica_type`, `managed_instance_name`

Semantics worth memorizing:

- `sample_time_utc` = when the value was **observed**. `collection_time_utc` = when the watcher **fetched** it. They differ only for datasets that return pre-aggregated history (e.g. `sys.dm_db_resource_stats` returns several 15-second buckets in one call — same `collection_time_utc`, different `sample_time_utc`). **Always filter and chart on `sample_time_utc`.**
- `replica_type` ∈ {`Primary`, `HA secondary`, `Geo-replication forwarder`, `Named secondary`}. Forget to filter it and you'll double-count.
- `logical_database_id` survives renames and service-objective changes. `physical_database_id` changes when the service objective changes. Use logical for long-term correlation.
- `replica_id` uniquely identifies a **Hyperscale compute replica** — essential when a Hyperscale database has multiple replicas of the same type.

---

## 13. Dashboards: how to read them

Dashboards are **Azure Workbooks**, free, and come in two levels.

### Estate dashboard

- **Heatmaps** — one hexagon per SQL target, colored by CPU (or other metrics). HA secondaries appear as their own hexagons. Click through to details and ingestion statistics.
- **Top queries across the estate** — rank by CPU, duration, execution count, and more, across every monitored database at once. This is the killer feature: "which query anywhere in my estate is burning the most CPU?" is one click.
- **Filters** by subscription, resource group, and resource name.
- Drill-through to resource dashboards.

### Resource dashboard

Per database / pool / instance, with tabs covering: active sessions, backup history, common performance counters, connectivity probes, properties and configuration, geo-replication, index metadata + usage + warnings + suggestions, resource usage, session and connection statistics, **SQL Agent job state and history** (MI), storage consumption and performance, table metadata, top queries, and wait statistics.

### Features to use deliberately

| Feature | Why it matters |
|---|---|
| **Time range + brushing** | Drag across a chart to zoom into a spike. Fastest way to scope an incident. |
| **Historical toggle** | Dashboards show either the latest sample or a summary. Toggle to *historical* to see, say, the active sessions **at the moment of the spike** rather than now. This is the single most under-used feature. |
| **Secondary replica toggle** | Flip between primary and HA secondary on a resource dashboard. |
| **Ingestion statistics** | Per-dataset ingestion latency. First place to check if data looks stale. |
| **Show descriptions** | Turns on inline explanations and doc links for every panel — excellent while learning. |
| **Download to Excel** | Any chart or grid to CSV. |
| **Ad hoc KQL link** | Opens the ADX web UI already connected to your data store. |
| **Auto-refresh** | Off by default; enable during an incident. |
| **Dark mode** | Follows the portal theme. |

---

## 14. Analyzing data with KQL

KQL is the recommended language. Tools: the **ADX web UI** (browser, any OS), **Kusto Explorer** (Windows desktop), or **KQL querysets** in Fabric (saveable, shareable, feed Power BI).

To connect the ADX web UI to a Fabric RTA database, add a connection using the RTA database's **Query URI**.

Learning resources: "Write your first query with Kusto Query Language" (MS Learn training), the ADX sample-data quickstart, and the "learn common operators" tutorial. If you know SQL, the [SQL→KQL cheat sheet](https://learn.microsoft.com/en-us/azure/data-explorer/kusto/query/sql-cheat-sheet) will get you productive in an afternoon.

### Recipe 1 — Resource consumption over time (SQL Database)

```kusto
let logicalServer = @"your-server-name";
let databaseName = @"your-database-name";
let replicaType = "Primary";
let duration = 1h;
sqldb_database_resource_utilization
| where sample_time_utc > ago(duration)
| where logical_server_name =~ logicalServer
| where database_name =~ databaseName
| where replica_type =~ replicaType
| project sample_time_utc,
          avg_cpu_percent,
          avg_instance_cpu_percent,
          avg_data_io_percent,
          avg_log_write_percent,
          max_worker_percent
| sort by sample_time_utc desc
| render timechart;
```

For a managed instance, swap the table for `sqlmi_resource_utilization` and filter on `managed_instance_name` instead of server/database.

> `avg_cpu_percent` is CPU against the database's own limit; `avg_instance_cpu_percent` is CPU of the whole SQL instance hosting it. On a busy shared instance these diverge — check both before concluding "we're not CPU bound."

### Recipe 2 — Current inventory / properties snapshot

`arg_max()` returns the latest row per target, which is the idiomatic way to get "current state" out of a time-series table.

```kusto
let duration = 1d;
sqldb_database_properties
| where sample_time_utc > ago(duration)
| summarize arg_max(sample_time_utc, *) by logical_server_name, database_name, replica_type
| project-rename last_sample_time_utc = sample_time_utc
| sort by tolower(logical_server_name) asc,
          tolower(database_name) asc,
          case(
              replica_type == "Primary", 0,
              replica_type == "Geo-replication forwarder", 1,
              replica_type == "Named secondary", 2,
              replica_type == "HA secondary", 3,
              4) asc;
```

MI equivalent: `sqlmi_instance_properties`, summarized by `managed_instance_name, replica_type`.

### Recipe 3 — Cumulative wait analysis (the technique to steal)

Wait stats are **cumulative counters**, so raw values are meaningless — you need deltas per sample. This pattern (`prev()` inside `partition ... by`) is the one you'll reuse constantly.

```kusto
let logicalServer = @"your-server-name";
let databaseName = @"your-database-name";
let replicaType = "Primary";
let endTime = datetime("2026-08-02 22:10:00");
let startTime = endTime - 30m;
let top_wait_types = 10;
let chart_step = 30s;
let wait_type_sample = materialize (
sqldb_database_wait_stats
| where sample_time_utc between (startTime .. endTime)
| where logical_server_name =~ logicalServer
| where database_name =~ databaseName
| where replica_type =~ replicaType
| project replica_id, sample_time_utc, wait_type, wait_time_ms
| partition hint.strategy=shuffle by wait_type
(
sort by replica_id asc, sample_time_utc asc
| extend delta_wait_time_ms = iif(wait_time_ms >= prev(wait_time_ms) and replica_id == prev(replica_id),
                                  wait_time_ms - prev(wait_time_ms), long(null)),
         delta_sample_time_utc = iif(sample_time_utc >= prev(sample_time_utc),
                                  datetime_diff("Millisecond", sample_time_utc, prev(sample_time_utc)), long(null))
| where isnotempty(delta_sample_time_utc)
| extend wait_ms_per_s = toreal(delta_wait_time_ms) / delta_sample_time_utc * 1000
| project sample_time_utc, wait_type, wait_ms_per_s
)
);
let top_wait = (
wait_type_sample
| summarize total_wait_ms_per_s = sum(wait_ms_per_s) by wait_type
| top top_wait_types by total_wait_ms_per_s desc
| project-away total_wait_ms_per_s
);
wait_type_sample
| join kind=inner top_wait on wait_type
| project-away wait_type1
| make-series wait_ms_per_s = avgif(wait_ms_per_s, isfinite(wait_ms_per_s)) default = long(null)
    on sample_time_utc from startTime to endTime step chart_step by wait_type
| project wait_type, sample_time_utc, wait_ms_per_s
| render timechart;
```

Two performance techniques worth learning from this query:
- `partition hint.strategy=shuffle` spreads work across cluster nodes.
- `materialize()` computes the intermediate set once and reuses it (here: for the top-N list *and* the series).

Units: `wait_ms_per_s` is cumulative wait milliseconds per elapsed second. Because many requests wait concurrently, values above 1000 are normal and meaningful — 8000 ms/s means roughly eight sessions waiting continuously.

### Recipe 4 — Performance counters: cumulative vs. point-in-time

Counters come in two flavors, distinguished by `cntr_type`. Get this wrong and your chart is nonsense.

- `cntr_type == 272696576` → **cumulative** (e.g. `Total request count`, `Query optimizations/sec`) — you must delta them.
- `cntr_type == 65792` → **point-in-time** (e.g. `Processes blocked`, `Active memory grants count`) — plot directly.
- `cntr_type == 537003264` → **ratio percentage** (e.g. `CPU usage %` in Resource Pool Stats) — plot directly.

Cumulative example:

```kusto
let logicalServer = @"your-server-name";
let databaseName = @"your-database-name";
let replicaType = "Primary";
let endTime = datetime("2026-08-02 22:10:00");
let startTime = endTime - 30m;
sqldb_database_performance_counters_common
| where sample_time_utc between (startTime .. endTime)
| where logical_server_name =~ logicalServer
| where database_name =~ databaseName
| where replica_type =~ replicaType
| where cntr_type == 272696576
| where object_name =~ "Workload Group Stats" and counter_name in ("Total request count","Query optimizations/sec")
| project replica_id, sample_time_utc, object_name, counter_name, cntr_value
| sort by replica_id asc, counter_name asc, sample_time_utc asc
| extend delta_cntr_value = iif(cntr_value >= prev(cntr_value) and counter_name == prev(counter_name) and replica_id == prev(replica_id),
                                cntr_value - prev(cntr_value), real(null)),
         delta_sample_time_utc = iif(sample_time_utc >= prev(sample_time_utc),
                                datetime_diff("Millisecond", sample_time_utc, prev(sample_time_utc)), long(null))
| where isnotempty(delta_sample_time_utc)
| extend value = delta_cntr_value / delta_sample_time_utc * 1000
| summarize requests_per_sec = take_anyif(value, counter_name =~ "Total request count"),
            query_optimizations_per_sec = take_anyif(value, counter_name =~ "Query optimizations/sec")
            by sample_time_utc
| sort by sample_time_utc desc
| render timechart;
```

Point-in-time example:

```kusto
let logicalServer = @"your-server-name";
let databaseName = @"your-database-name";
let replicaType = "Primary";
let duration = 30m;
sqldb_database_performance_counters_common
| where sample_time_utc > ago(duration)
| where logical_server_name =~ logicalServer
| where database_name =~ databaseName
| where replica_type =~ replicaType
| where cntr_type == 65792
| where (object_name =~ "General Statistics" and counter_name in ("Processes blocked"))
        or
        (object_name =~ "Resource Pool Stats" and counter_name in ("Active memory grants count","Pending memory grants count"))
| project sample_time_utc, counter_name, cntr_value
| render timechart;
```

### Recipe 5 — Separating user workload from system workload

In the **detailed** counters dataset you can see per-resource-pool and per-workload-group CPU. Critical naming:

- User workloads run in resource pools `SloSharedPool1` or `UserPool`; all other pools are system.
- User workload groups are named `UserPrimaryGroup.DBId*`; all others are system.
- **Database watcher's own queries run in the `SQLExternalMonitoringGroup` workload group** — so you can literally measure the monitoring overhead.

```kusto
let logicalServer = @"your-server-name";
let databaseName = @"your-database-name";
let replicaType = "Primary";
let endTime = datetime("2026-08-02 22:10:00");
let startTime = endTime - 30m;
sqldb_database_performance_counters_detailed
| where sample_time_utc between (startTime .. endTime)
| where logical_server_name =~ logicalServer
| where database_name =~ databaseName
| where replica_type =~ replicaType
| where cntr_type == 537003264
| where object_name =~ "Workload Group Stats" and counter_name in ("CPU usage %")
| project sample_time_utc, workload_group = instance_name, cpu_percentage = cntr_value
| render timechart;
```

### Recipe 6 — Top resource-consuming queries across the estate

The full documented query is long (it ranks queries by every metric simultaneously). The essential skeleton:

```kusto
let topQueriesBy = "cpu_time";   // count_executions, duration, cpu_time, logical_io_reads,
                                 // logical_io_writes, physical_io_reads, num_physical_io_reads,
                                 // clr_time, dop, query_max_used_memory, rowcount,
                                 // log_bytes_used, tempdb_space_used
let topQueries = 10;
let endTime = now();
let startTime = endTime - 1d;
sqldb_database_query_runtime_stats
| where interval_start_time >= startTime and interval_end_time <= endTime
| summarize query_sql_text      = take_any(query_sql_text),
            count_executions    = sum(toreal(count_executions)),
            cpu_time_us         = sum(avg_cpu_time_us  * count_executions),
            duration_us         = sum(avg_duration_us  * count_executions),
            logical_io_reads    = sum(avg_logical_io_reads * count_executions),
            log_bytes_used      = sum(avg_log_bytes_used   * count_executions),
            tempdb_space_used   = sum(avg_tempdb_space_used * count_executions),
            any_database_name   = take_any(database_name)
            by query_hash
| top topQueries by cpu_time_us desc;
```

Notes:
- Query Store metrics are stored as **averages per interval**; multiply by `count_executions` to get totals before aggregating. Getting this wrong is the classic Query Store analysis mistake.
- Filter on `interval_start_time` / `interval_end_time`, not `sample_time_utc`, for Query Store datasets.
- `execution_type_desc` ∈ {`Regular`, `Aborted`, `Exception`} — aborted/exception counts are a good timeout/error signal.
- `query_hash` groups the same query shape across databases; `query_id`/`plan_id` are per-database.
- MI equivalent: `sqlmi_query_runtime_stats`.

### Recipe 7 — Estimate data volume and plan retention

```kusto
.show database extents
| summarize OriginalSize = sum(OriginalSize),
            CompressedSize = sum(CompressedSize)
            by bin(MinCreatedOn, 1d)
| summarize DailyAverageOriginal = format_bytes(avg(OriginalSize)),
            DailyAverageCompressed = format_bytes(avg(CompressedSize));
```

Run this after a week of collection to project storage cost and set a sensible retention policy.

### Recipe 8 — Verify your own access to the data store

```kusto
.show database principals;
```

Look for a `Viewer` (or higher) row for your account or a group containing you. If it's missing, that's why the dashboards are blank.

---

## 15. Analyzing data with T-SQL

If KQL is a barrier, you can query the data store with T-SQL — Kusto emulates the SQL Server TDS protocol. Connect from **SSMS**, **Azure Data Studio**, or **VS Code + mssql extension**, using the cluster's query URI as the server name.

Caveats: not every T-SQL construct is supported, and KQL remains the recommended language for telemetry. Treat T-SQL as an on-ramp.

Resource utilization, T-SQL flavor:

```sql
DECLARE @LogicalServerName sysname = 'your-server-name',
        @DatabaseName sysname = 'your-database-name',
        @ReplicaType sysname = 'Primary',
        @DurationMinutes int = 60;

SELECT sample_time_utc,
       avg_cpu_percent,
       avg_instance_cpu_percent,
       avg_data_io_percent,
       avg_log_write_percent,
       max_worker_percent
FROM sqldb_database_resource_utilization
WHERE sample_time_utc > DATEADD(minute, -@DurationMinutes, SYSUTCDATETIME())
      AND logical_server_name = @LogicalServerName
      AND database_name = @DatabaseName
      AND replica_type = @ReplicaType
ORDER BY sample_time_utc DESC;
```

Cumulative waits, T-SQL flavor — same delta logic, expressed with `LAG()`:

```sql
DECLARE @LogicalServerName sysname = 'your-server-name',
        @DatabaseName sysname = 'your-database-name',
        @ReplicaType sysname = 'Primary',
        @DurationMinutes int = 30;

SELECT TOP (10) wait_type,
                SUM(CAST((wait_time_ms - prev_wait_time_ms) AS decimal)) * 1000
                / SUM(DATEDIFF(millisecond, prev_sample_time_utc, sample_time_utc)) AS wait_time_ms_per_sec
FROM (
     SELECT sample_time_utc,
            LAG(sample_time_utc) OVER (PARTITION BY replica_id, wait_type ORDER BY sample_time_utc ASC) AS prev_sample_time_utc,
            wait_type,
            wait_time_ms,
            LAG(wait_time_ms)    OVER (PARTITION BY replica_id, wait_type ORDER BY sample_time_utc ASC) AS prev_wait_time_ms
     FROM sqldb_database_wait_stats
     WHERE sample_time_utc > DATEADD(minute, -@DurationMinutes, SYSUTCDATETIME())
           AND logical_server_name = @LogicalServerName
           AND database_name = @DatabaseName
           AND replica_type = @ReplicaType
     ) AS w
WHERE sample_time_utc >= prev_sample_time_utc
      AND wait_time_ms >= prev_wait_time_ms
GROUP BY wait_type
ORDER BY wait_time_ms_per_sec DESC;
```

The same pattern works for performance counters (`LAG()` over `PARTITION BY replica_id, object_name, counter_name`) and for the current-properties snapshot (self-join on `MAX(sample_time_utc)` instead of `arg_max()`).

---

## 16. Alerts

Alerts are **Azure Monitor log search alert rules** that query your ADX data store on a schedule. Database watcher ships **templates** to generate them.

**Hard requirement: alerts need a paid ADX cluster with public access enabled.** Not free clusters, not Fabric RTA. On Fabric, use **Activator** on a Real-Time Dashboard instead.

### One-time setup: the alert rule identity

Each alert rule needs a managed identity to read the data store. **Use a separate user-assigned identity — do not reuse the watcher identity** (least privilege: the watcher writes, the alert rule only reads).

1. Create (or pick) a user-assigned managed identity.
2. Watcher → **Alert templates** → **Manage alert rule identity** → **Add** → select it → **Close**.
3. The portal grants it access automatically if you're **Owner** on the ADX cluster. Otherwise grant manually:
   - **Reader** role on the **ADX cluster** (Azure RBAC)
   - **Viewer** role on the **ADX database** (Kusto RBAC)

### Template catalog (SQL Database targets)

| Category | Name | Severity | Frequency |
|---|---|---|---|
| Availability | Failed connectivity probes | 2 – Warning | 5 min |
| Availability | Geo-replication not healthy | 1 – Error | 5 min |
| Resource usage | High CPU utilization | 3 – Informational | 5 min |
| Resource usage | High worker utilization | 2 – Warning | 5 min |
| Resource usage | Low data storage | 2 – Warning | 30 min |
| Resource usage | Low transaction log storage | 1 – Error | 5 min |
| Resource usage | Out-of-memory events | 3 – Informational | 5 min |
| Workload patterns | Blocked process spike | 2 – Warning | 5 min |
| Workload patterns | Blocked requests | 1 – Error | 5 min |
| Workload patterns | Deadlock spike | 3 – Informational | 5 min |
| Workload patterns | Lock wait spike | 2 – Warning | 5 min |
| Workload patterns | Long active transactions | 3 – Informational | 5 min |
| Workload patterns | Memory wait spike | 3 – Informational | 5 min |
| Workload patterns | Network IO wait spike | 3 – Informational | 5 min |
| Workload patterns | Request rate drop | 3 – Informational | 5 min |
| Workload patterns | Request timeout spike | 1 – Error | 5 min |
| Workload patterns | User error spike | 3 – Informational | 5 min |

Separate template sets exist for **elastic pool** and **managed instance** targets. **You must create rules from the template matching your target type** — an MI watcher needs the MI templates. If you monitor mixed target types, create separate rules for each.

### Creating a rule

**Alert templates** page → pick a template → **Create alert rule** → set subscription, RG, name, region, severity, frequency → attach **action groups** (email/SMS/webhook/ITSM/Event Hub) → **Review + create**.

- Put the alert rule in the **same region as the ADX cluster**.
- **Name collision warning:** an existing rule with the same name in the same subscription+RG+region is **silently replaced**, wiping your customizations. Same name in a *different* region fails validation. Use unique names.
- Templates are versioned `year-month-day.number`. If a newer template appears, delete and recreate the rule to pick up fixes.
- After creation, the rule is an ordinary Azure Monitor rule: edit the KQL to change thresholds, exclude targets, or scope to specific resources; disable temporarily; duplicate; delete.
- Alerts are **stateful** — they fire, then auto-resolve when the condition clears, with a notification for each transition. You get **one email per SQL target** per condition.

### Discipline

> Don't create all 17 templates on day one. Every rule adds query load to the ADX cluster and monthly cost, and alert fatigue is real. Start with **Availability** + **Low transaction log storage** + **Request timeout spike**, live with them for two weeks, then expand.

### Known alert issues

- Editing a template-derived rule can misattribute the fired alert's scope to the **ADX cluster** instead of the SQL target. Fix by setting `resourceIdColumn` to `resource_id` via Bicep/ARM.
- 1-minute evaluation frequency isn't supported on ADX log search alerts.
- You can't edit alert rule queries in the portal from an IP associated with a VNet that has private endpoints — use CLI/PowerShell/ARM instead.

---

## 17. SQL Managed Instance deep dive

Everything above applies to MI, plus the following MI-specific concerns.

### 17.1 Permissions are granted per instance

Unlike SQL Database (once per **logical server**, covering all current and future databases), on MI you run the grant script **on every instance**, in `master`, as `sysadmin`/`securityadmin`/`CONTROL SERVER`. There's no server-level fan-out to inherit.

### 17.2 The `msdb` grants unlock Agent and backup data

The eleven `SELECT` grants on `msdb` tables are not optional decoration:

- `sysjobs`, `sysjobsteps`, `sysjobactivity`, `sysjobhistory`, `syscategories`, `sysoperators`, `syssessions` → **SQL Agent job state** and **job history** datasets and dashboard tabs.
- `backupset`, `backupmediaset`, `backupmediafamily` → **Backup history**.
- `suspect_pages` → corruption signal.

This makes database watcher one of the few ways to get **fleet-wide SQL Agent job monitoring** on MI without writing your own collector. `sqlmi_sqlagent_job_state` samples every 20 seconds, so you see a job's running/failed state almost live.

### 17.3 Resource Governor: MI does *not* auto-govern the watcher

On SQL Database the monitoring queries are automatically resource-governed as an internal workload. **On Managed Instance they are not.** If you see contention, configure Resource Governor yourself. The documented example caps monitoring CPU at 30% uncontended, reserves 5% and caps at 10% under contention, and limits memory grants to 10%:

```sql
USE master;
GO

CREATE OR ALTER FUNCTION dbo.dbw_classifier()
RETURNS sysname
WITH SCHEMABINDING
AS
BEGIN

DECLARE @WorkloadGroupName sysname = 'default';

IF APP_NAME() IN (N'SQLExternalMonitoring', N'x_ms_reserved_sql_external_monitoring')
    SET @WorkloadGroupName = N'database_watcher_workload_group'

RETURN @WorkloadGroupName;

END;
GO

BEGIN TRY

IF EXISTS (
          SELECT 1
          FROM sys.resource_governor_configuration
          WHERE classifier_function_id <> 0 OR is_enabled <> 0
          )
    THROW 50001, 'A resource governor configuration is already present. No changes were made.', 1;

CREATE RESOURCE POOL database_watcher_resource_pool
WITH (MIN_CPU_PERCENT = 5, MAX_CPU_PERCENT = 10, CAP_CPU_PERCENT = 30);

CREATE WORKLOAD GROUP database_watcher_workload_group
WITH (REQUEST_MAX_MEMORY_GRANT_PERCENT = 10)
USING database_watcher_resource_pool;

ALTER RESOURCE GOVERNOR WITH (CLASSIFIER_FUNCTION = dbo.dbw_classifier);

ALTER RESOURCE GOVERNOR RECONFIGURE;

END TRY
BEGIN CATCH
    THROW;
END CATCH;
```

Two things to note:

- The script **refuses to run** if a Resource Governor configuration already exists — it won't clobber yours. If you already use RG, merge the classifier logic manually.
- To make the configuration effective on the **HA secondary replica immediately**, connect to `master` on the replica (`ApplicationIntent=ReadOnly`) and run `ALTER RESOURCE GOVERNOR RECONFIGURE;`.

> **Don't overtighten.** Very low `MAX_CPU_PERCENT` / `CAP_CPU_PERCENT` values will starve collection and you'll get gaps or no data at all. Start at the documented values and adjust with evidence.

### 17.4 MI networking specifics

- **Public connectivity:** MI public endpoint enabled **and** an NSG inbound rule on **TCP 3342** to the MI subnet with source `AzureCloud`. Port 3342 (not 1433) is the MI public endpoint port — a classic gotcha.
- **Private connectivity:** managed private endpoint with resource type `Microsoft.Sql/managedInstances`, sub-resource `managedInstance`.
- **Stopped instance + new private endpoint = Failed provisioning.** Delete the failed endpoint, start the instance, recreate the endpoint.

### 17.5 MI known issues to expect

| Issue | Fix |
|---|---|
| No data from the readable HA replica or geo-replica when using **SQL authentication** | Preferred: switch to Entra ID auth. Workaround: `ALTER LOGIN [watcher-login] WITH CHECK_POLICY = OFF;` on the primary **and** on the geo-replica. |
| No data at all if `EXECUTE` on `sys.xp_msver` is revoked/denied to `public` | `USE master; CREATE USER [watcher-login] FOR LOGIN [watcher-login]; GRANT EXECUTE ON sys.xp_msver TO [watcher-login];` on every instance target. |
| MI reported as *Geo-replication forwarder* incorrectly when using **Managed Instance link** | Fixed June 2024; ensure you're not reasoning from stale data. |
| Data missing from HA secondary after a role change / maintenance event | Usually self-resolves in 1–2 days; restart the watcher to fix sooner. |

### 17.6 MI monitoring priorities

Because MI is instance-scoped, the datasets that pay off fastest are:

1. `sqlmi_resource_utilization` — instance CPU, IO, log write. Your primary capacity signal.
2. `sqlmi_wait_stats` at 10-second resolution — far better than anything you'd get from Azure Monitor metrics.
3. `sqlmi_sqlagent_job_state` / `sqlmi_sqlagent_job_history` — job failures across the fleet.
4. `sqlmi_database_storage_utilization` — per-database storage inside the instance-level limit, including Query Store and PVS. This is where "the instance is full but which database did it?" gets answered.
5. `sqlmi_storage_io` — per-file IOPS/throughput/latency; essential for General Purpose instances, where file size determines IOPS.
6. `sqlmi_database_replicas` (5-min) — failover-related columns for BC-tier replicas.

---

## 18. Hyperscale deep dive

Hyperscale is fully supported, and several things exist specifically for it.

### 18.1 Replica model and `replica_id`

Hyperscale has multiple compute replicas: the primary, HA secondaries, geo-replicas, and **named secondaries**. `replica_type` distinguishes the kinds; **`replica_id` uniquely identifies each Hyperscale compute replica**. When a Hyperscale database has more than one replica of the same type, `replica_id` is the only way to keep their series separate — and it's why the delta-calculation queries above all partition by `replica_id`.

**Always** include `replica_id` in `PARTITION BY` / `partition by` when computing deltas on Hyperscale, or you'll mix counters from different replicas and produce garbage.

### 18.2 Monitoring named secondaries

Named secondaries appear as `replica_type == "Named secondary"`. To monitor a named secondary, add it as its own SQL target. To monitor the HA secondary of a replica, add a second target entry with **Read intent**. Budget your 100-target limit accordingly: a Hyperscale database with a primary, an HA secondary, and two named secondaries can consume four or more slots.

> **Important Hyperscale caveat:** if a Hyperscale database has **more than one HA replica**, only **one** of them is monitored at any given point in time. You cannot pin which one, and the monitored replica can change (for example after a maintenance event). Don't design analysis that assumes complete coverage of every HA replica — and expect `replica_id` to change under you.

### 18.3 Log rate — the Hyperscale bottleneck

The **Replicas** dataset (`sqldb_database_replicas`) includes **Hyperscale log rate limit information** (added January 2025). This is the dataset to watch, because in Hyperscale the transaction log generation rate is the classic ceiling — bulk loads, index rebuilds, and heavy write batches hit the log governor long before CPU saturates.

Pair it with:
- `avg_log_write_percent` from `sqldb_database_resource_utilization`
- wait types like `RBIO_RG_STORAGE` / log rate governor waits in `sqldb_database_wait_stats`
- `log_bytes_used` per query in `sqldb_database_query_runtime_stats` — to find *which query* is generating the log

That triple (limit → utilization → responsible query) is the Hyperscale log-rate investigation in three queries.

### 18.4 Storage and page servers

Hyperscale storage behaves differently from other tiers (page servers, RBPEX cache). `sqldb_database_storage_io` at 10-second granularity and `sqldb_database_storage_utilization` (including tempdb, Query Store, and **Persistent Version Store**) are the datasets to lean on. PVS growth is a common Hyperscale/accelerated-database-recovery surprise; it's visible here.

### 18.5 Hyperscale-specific history

- **Geo-replicas** and **Replicas** datasets weren't collected from Hyperscale databases until a July 2024 fix.
- Hyperscale **elastic pool** storage utilization was misreported until a September 2024 fix.
- Changing a database's service objective changes `physical_database_id` but not `logical_database_id` — relevant when you scale Hyperscale compute and want continuous history. **Correlate on `logical_database_id`.**

### 18.6 Serverless and auto-pause

If you use serverless (including Hyperscale serverless) with auto-pause enabled: the watcher's queries **do not** prevent the database from pausing (fixed July 2025), collection stops while paused, the dashboard status shows **Not collecting**, previously collected data remains queryable, and collection resumes within minutes of the database coming back online. With auto-pause disabled, it's monitored exactly like provisioned compute.

---

## 19. Elastic pools (including dense pools)

### The anchor database concept

To monitor a pool, the watcher connects to one database in the pool — the **anchor database**. Because the watcher holds `VIEW SERVER PERFORMANCE STATE`, system views in the anchor expose pool-wide state.

> **Best practice:** add a tiny empty database to each pool purely to serve as the anchor. Then you can move databases in and out of the pool freely without interrupting pool monitoring.

### Pool-level vs. database-level data

| Only available at **pool** level | Only available at **database** level |
|---|---|
| Pool CPU, memory, storage utilization | Query runtime/wait statistics |
| Pool wait statistics | Database properties |
| Pool SOS schedulers, OOM events | Table and index metadata |
| Per-database CPU/Data IO/Log write/Requests/Transactions counters | Per-database active sessions, connectivity |

For databases **inside** a pool, the SQL database datasets that would duplicate pool-level data are **not** collected: Memory utilization, OOM events, and both performance counter datasets. Wait statistics *are* collected but contain only database-scoped waits.

If you add individual databases from a pool as targets, **also add the pool itself** — otherwise you have no pool-level picture.

### Dense pools: the important warning

A dense pool holds many databases on small compute. Monitoring queries run **continuously in every monitored database**, so:

> **Do not monitor more than a few individual databases in a dense elastic pool.** The cumulative overhead can starve your application workload, and you'll see data gaps and stretched sample intervals anyway.

For dense pools: monitor **the pool only**. You still get pool-level metrics plus per-database CPU/IO/request counters from the pool's performance counter datasets — usually enough.

---

## 20. Operating the data store

### Scaling the ADX cluster

The default **Extra small, Compute optimized** 2-instance cluster is sufficient indefinitely for many deployments. Scale when you observe:

- dashboard or ad hoc queries getting slow,
- throttling errors under query concurrency ("aborted due to throttling" — common on Dev/test and Extra small SKUs),
- ingestion latency consistently above what you can tolerate.

**Scale horizontally first** (more instances): the cluster stays available for queries and ingestion throughout, and you can enable **optimized autoscale** to do it automatically.

**Scale vertically second** (bigger SKU): use when performance is bound by per-node resources. Takes several minutes and **includes downtime that can stop collection** — stop and restart the watcher afterwards.

You generally do **not** need to scale as data accumulates — dashboards and common queries touch recent data, which lives in the local SSD hot cache. The exception is long-range analytical queries over data that no longer fits the cache.

Cost-down option: **Extra small, Dev/test** if you don't need an SLA and performance is acceptable.

### Retention

Default: **365 days** retention, 31 days cache, on a database created by the watcher.

- Set retention at **database** or **table** level.
- No upper limit if you need multi-year history.
- **Caution:** mixed per-table retention breaks dashboards for older ranges — some tables still have data, others are purged, and the workbook queries assume alignment. Prefer uniform database-level retention unless you have a specific reason.
- Use the `.show database extents` query from [§14](#14-analyzing-data-with-kql) to project daily volume before deciding.

### Free cluster capacity

Free ADX clusters have a hard storage limit and **cannot be scaled**. When full, ingestion stops but existing data stays queryable, and a warning appears on the cluster page. Options: shorten retention (then stop/start the watcher to resume), or upgrade to a full cluster.

**Upgrade procedure — order matters:**

1. **Stop** the watcher.
2. Perform the free-to-full cluster upgrade; wait for completion. (All collected data is retained.)
3. **Change the data store** on the watcher to the upgraded cluster and database.
4. **Start** the watcher.

### Auto-stop behavior

ADX clusters created in the portal auto-stop after several days of inactivity. A cluster created **by the watcher creation flow** has auto-stop **disabled** so collection isn't interrupted. If you bring your own cluster, check this — a stopped cluster stops collection, and after starting the cluster you must restart the watcher.

### Streaming ingestion

Required. Automatic for watcher-created clusters, free clusters, and Fabric RTA. **If you bring an existing ADX cluster, enable streaming ingestion first** — it takes a few minutes and **restarts the cluster**.

### Schema stewardship

Microsoft adds datasets and columns over time, which means new tables/columns appear in your data store automatically. For this to work:

- The watcher identity must **stay** in the **Admins** role on the database. Downgrading it to any other role is unsupported.
- **Don't create your own objects** in the data store — no tables, external tables, materialized views, or functions. Query it from elsewhere with cross-database/cross-cluster queries instead.
- If you've already broken this, the documented recovery is to point the watcher at a **new empty database** and re-grant access.

### What happens to data when you remove a target

Removing a SQL target (or deleting the Azure resource) does **not** delete its collected data. It stays in the store until the retention policy expires it, and remains visible on dashboards and to queries for historical analysis. The watcher's summary page continues to show recently deleted targets for up to **72 hours**. To purge sooner, use Kusto's `delete data` capability.

### Getting data out

The data store is a normal Kusto database, so nothing traps your data there:

- **Export** to Azure Storage, a data lake, SQL Server, or Azure SQL via Kusto's `.export` commands.
- **Query from Log Analytics** using the ADX proxy — you can write a KQL query in a Log Analytics workspace that references your watcher tables, which is how you correlate SQL monitoring data with application logs.
- **Power BI / Grafana / Excel** connectors, plus ADX dashboards and Fabric KQL querysets.

---

## 21. Monitoring large estates

Past 100 targets you need multiple watchers. The design choice is whether they share a data store.

**Common data store (all watchers → one Kusto database)**

- True single-pane-of-glass; any watcher's dashboards show *all* data in the store.
- Simplest to operate.
- But: anyone with Viewer sees the **entire estate's** monitoring data, including query text and login names.

**Separate data stores**

- Granular access control (Kusto access is per database), so you can segment prod/dev or business units.
- Portal dashboards always show **one** data store — no unified view in the portal.
- Users with access to several stores can still write **cross-database / cross-cluster KQL** to query them together.
- Multiple databases can share one ADX cluster to save cost while staying isolated; use separate clusters when you need network-level isolation too.

**Patterns that work well:**

| Estate | Pattern |
|---|---|
| < 100 targets | One watcher, one ADX database |
| 100–500 targets, one team | Several watchers → one shared database on one cluster |
| Multi-tenant / regulated | One watcher + one database per environment or business unit, shared cluster |
| Multi-region with residency rules | One watcher + one cluster per geography, colocated with targets |

For multiple watchers, strongly prefer a **single user-assigned managed identity** shared by all of them — you grant SQL target access and data store access once, rather than N times.

### Cross-subscription and cross-tenant

- **Cross-subscription:** fully supported. Watcher, targets, and the ADX cluster can be in different subscriptions, provided they're all in the **same Entra ID tenant**.
- **Cross-tenant:** a watcher cannot reach targets in another tenant. The documented pattern is to **create a watcher in each tenant** and point all of them at **one shared data store** — which must be **Fabric Real-Time Analytics or a free ADX cluster**, since those support cross-tenant authentication out of the box. (A paid ADX cluster needs cross-tenant queries explicitly enabled.)
- Remember the trade-off: those two data store options rule out Azure Monitor alerting and private connectivity.

---

## 22. Troubleshooting playbook

### Symptom: no data at all / only stale data

Work down this list in order:

1. **Is the watcher started?** Overview → **Status**. New watchers do not auto-start. This is the #1 cause.
2. **Does the watcher have access to the data store?** (Admins role on the database.)
3. **Is the ADX cluster running?** Auto-stopped clusters silently kill collection.
4. **Does the watcher have exactly the right SQL permissions?** Too few *or* too many both cause disconnect. Re-run the provided script; check nobody added the login to a role.
5. **If using SQL auth:** are the Key Vault secrets present, correctly named in the target config, and is the watcher identity a **Key Vault Secrets User** on them?
6. **Is Entra ID authentication enabled** on the logical server / MI?
7. **Are all managed private endpoints approved?** Pending endpoints don't work.
8. **If public connectivity:** firewall "Allow Azure services" on SQL DB; public endpoint + NSG TCP 3342 `AzureCloud` on MI; "all networks" on ADX/Key Vault.
9. **Does the data store still exist?** Someone may have deleted the cluster or database.
10. **Free cluster at capacity?** Ingestion stops silently.
11. **After any fix: stop and start the watcher.**

> **Known issue to keep in mind:** when collection fails, **the error is not surfaced anywhere**. There's no error log to read — which is exactly why this checklist is ordered by likelihood.

### Symptom: dashboards blank, "Cannot connect…" in the Data store section

1. **Do you have Viewer on the data store database?** Verify with `.show database principals;` (see below).
2. **Can your browser reach the cluster?** If public access to ADX is disabled, you need a private endpoint reachable from your machine (VM in the VNet, or VPN/ExpressRoute + private endpoint + DNS). Test: can you connect from Kusto Explorer / ADX web UI at all?

Validation procedure:

1. Watcher → **Dashboards** → expand **Data store** → copy the **Kusto query URI** (the whole string) and note the **Kusto database** name.
2. Open <https://dataexplorer.azure.com/clusters> → **Add** → **Connection** → paste the URI → **Add**.
3. Expand the connection, select the database, open a query tab.
4. Run:

```kusto
.show database principals;
```

5. Confirm a **Viewer** or higher row exists for you or a group you belong to.

### Symptom: gaps in the data

| Cause | Response |
|---|---|
| Target CPU pinned near 100% | Expected behavior — monitoring is deprioritized. Tune workload or add vCores/DTUs. |
| Automation killing long-running sessions | Exclude `program_name` in (`SQLExternalMonitoring`, `x_ms_reserved_sql_external_monitoring`). |
| Too many databases monitored in a dense pool | Monitor the pool, not the individual databases. |
| MI Resource Governor too restrictive | Loosen `MAX_CPU_PERCENT` / `CAP_CPU_PERCENT`. |
| Serverless database auto-paused | Expected; status shows **Not collecting**. |
| HA secondary after role change | Usually self-heals in 1–2 days; restart the watcher to speed it up. |

### Symptom: specific dataset missing

| Dataset | Likely reason |
|---|---|
| Table metadata | Database has >100 tables + indexed views (or, on MI, more than 20 databases on the instance) |
| SQL Agent job state/history (MI) | `msdb` `SELECT` grants missing |
| Backup history (MI) | `backupset` / `backupmediaset` / `backupmediafamily` grants missing |
| Anything on MI | `EXECUTE` on `sys.xp_msver` denied to `public` |
| Query runtime/wait statistics | Query Store not enabled or not capturing on the target database |
| Everything on an HA secondary (MI, SQL auth) | Password policy issue — use Entra ID, or `CHECK_POLICY = OFF` |
| `resource_id` column empty | Target added before July 2024 — remove, re-add, restart |

### Diagnostics you should know by heart

- **Ingestion statistics link** on any dashboard → per-dataset ingestion latency. Tells you whether the problem is collection or ingestion.
- `.show database principals;` → who can read the store.
- `.show database extents` summary → how much data you're actually generating.
- ADX web UI ad hoc query → the ground truth behind every dashboard panel.

---

## 23. Limitations and known issues

### Limitations

| Limitation | Workaround |
|---|---|
| Alerts unavailable on Fabric RTA or free ADX cluster | Use a paid ADX cluster; or Fabric Activator on a Real-Time Dashboard |
| Log search alerts on ADX don't support 1-minute evaluation | None |
| Log search alerts unsupported when ADX public access is disabled | None |
| Can't edit alert rule queries in the portal from an IP in a VNet with private endpoints | Edit via CLI, PowerShell, REST, or ARM/Bicep |
| Small ADX SKUs can throttle dashboard queries | Reload, or scale up a SKU |
| Free cluster created from the watcher blade → 403 in ADX web UI | Create it at <https://aka.ms/kustofree>; or switch directory in the ADX web UI account manager |
| Sustained ~100% CPU on a target causes data gaps | Tune workload or scale up |
| Private connectivity unavailable for Fabric RTA and free clusters | Use a paid ADX cluster |
| Cannot choose datasets, change collection frequencies, or add custom datasets | None — submit feedback via the SQL feedback forum |
| Cannot collect Extended Events | None at this time |
| Cannot create or configure a watcher via Azure CLI or PowerShell | Use the portal, Bicep/ARM/Terraform, or REST API |
| Only Azure SQL Database and Azure SQL Managed Instance are supported | For Arc-enabled SQL Server, use *Monitor SQL Server enabled by Azure Arc* |
| Hyperscale with multiple HA replicas: only one HA replica is monitored at a time | None — account for it in your analysis |

### Known issues (preview)

| Issue | Mitigation |
|---|---|
| Collection errors are **not surfaced** anywhere | Follow the [§22](#22-troubleshooting-playbook) checklist |
| Data missing from HA secondary after replica role change | Self-resolves in 1–2 days, or restart the watcher |
| MI: no data from HA replica/geo-replica with SQL auth | Use Entra ID auth, or `CHECK_POLICY = OFF` on the login |
| MI: no data if `EXECUTE` on `sys.xp_msver` denied to `public` | Grant `EXECUTE` on `sys.xp_msver` to the watcher login on each instance |
| Private endpoint to a **stopped** MI → Failed state | Delete endpoint, start instance, recreate endpoint |
| Fabric RTA data store with **OneLake availability** enabled → no collection | Disable OneLake availability, restart the watcher |
| Edited alert rule attributes fired alerts to the ADX cluster, not the SQL target | Set `resourceIdColumn` = `resource_id` via ARM/Bicep |

---

## 24. Infrastructure as code and automation

You are not limited to the portal:

- **Bicep / ARM templates** — there's an official quickstart sample, *Create a watcher*, that provisions and configures a watcher end to end. Deployments were made idempotent in January 2025.
- **Terraform** via the `AzAPI` provider, against the `Microsoft.DatabaseWatcher` resource provider.
- **REST API** for programmatic management.
- **ARM template export** from the portal (added June 2024) — the fastest way to learn the resource shape: build one watcher by hand, export the template, read it.
- **Azure CLI / PowerShell** for approving private endpoints and managing alert rules.

> **Not supported at this time:** creating or configuring a **watcher** with Azure CLI or PowerShell. Watcher management is portal, Bicep/ARM/Terraform, or REST API only. CLI/PowerShell still work for the *surrounding* resources (private endpoint approval, ADX, Key Vault, alert rules).

**Casing gotcha (fixed April 2025, but worth knowing):** deployments used to fail if `subscription ID`, `resource group name`, or `watcher name` parameters used inconsistent casing. Keep casing consistent anyway.

**What IaC does *not* cover:** the T-SQL grant scripts on each target, and the KQL grants on the data store. Script those separately (SqlPackage/Invoke-Sqlcmd for the T-SQL, `.add database ... admins/viewers` for the KQL) so the whole setup is reproducible.

---

## 25. A 5-day hands-on learning path

Designed for a lab subscription. Keep costs near zero by using a **free ADX cluster** for days 1–3.

### Day 1 — Get data flowing

1. Register the four resource providers.
2. Create a free ADX cluster at <https://aka.ms/kustofree> (not from the watcher blade).
3. Create a watcher with a **tenant-unique name**; keep the system-assigned identity; select the free cluster's database as the data store.
4. Grant the watcher **Admins** on the database via the KQL `.add database ... admins` command (free clusters always require the manual grant, including the tenant domain).
5. Add one Azure SQL database as a target.
6. Run the Entra ID grant script in `master` on the logical server.
7. Confirm public connectivity prerequisites.
8. **Start** the watcher. Watch data appear within ~5 minutes.

**Checkpoint:** the estate dashboard shows one hexagon with a CPU value.

### Day 2 — Learn the dashboards and datasets

1. Turn on **Show descriptions** and read every panel description on the resource dashboard.
2. Generate load (e.g. a `WHILE` loop of expensive queries, or ostress) and watch CPU, waits, and active sessions respond.
3. Use **brushing** to zoom into the spike; toggle **historical** to see the sessions active *at that moment*.
4. Open **Ingestion statistics** and note per-dataset latency.
5. Add a **second target with Read intent** for the HA secondary; observe it appear as a separate hexagon.
6. List the tables in your data store in the ADX web UI and match each to the dataset table in [§12](#12-the-datasets-what-actually-gets-collected).

**Checkpoint:** you can explain what `sample_time_utc` vs `collection_time_utc` means and why `replica_type` matters.

### Day 3 — KQL

1. Run Recipe 1 (resource utilization) against your database.
2. Run Recipe 2 (`arg_max` properties snapshot).
3. Run Recipe 3 (cumulative waits) — then **modify it**: change the top-N, change the step, point it at a different time window.
4. Run Recipes 4 and 5 and identify the `SQLExternalMonitoringGroup` CPU line — that's the monitoring overhead, measured.
5. Run Recipe 6 and find your most expensive query.
6. Run Recipe 7 and project your daily data volume.
7. Optional: repeat one query in T-SQL from SSMS against the cluster URI.

**Checkpoint:** you can write a delta query over a cumulative counter without copying the template.

### Day 4 — Managed Instance and Hyperscale

1. Add a **SQL Managed Instance** target; run the MI grant script including all `msdb` grants.
2. Verify the **SQL Agent job state/history** tab populates; deliberately fail a job and find it in `sqlmi_sqlagent_job_history`.
3. Apply the **Resource Governor** configuration from [§17.3](#173-resource-governor-mi-does-not-auto-govern-the-watcher); confirm the classifier routes `SQLExternalMonitoring` correctly; reconfigure on the HA replica.
4. Add a **Hyperscale** database (plus a named secondary if you have one). Confirm `replica_type` and `replica_id` values in `sqldb_database_replicas`.
5. Run a heavy write workload against Hyperscale and correlate: log rate limit (`sqldb_database_replicas`) → `avg_log_write_percent` → `log_bytes_used` per query.

**Checkpoint:** you can explain why a Hyperscale delta query must partition by `replica_id`.

### Day 5 — Production hardening

1. Create a **user-assigned managed identity**; switch the watcher to it; re-grant everything. Feel the pain — this teaches why you'd pick it from the start.
2. Move to a **paid ADX cluster** (Extra small, Compute optimized) so alerting works; migrate the data store using the documented stop → change → grant → start sequence.
3. Create a **separate user-assigned identity for alert rules**; register it as the default alert rule identity; grant it Reader on the cluster and Viewer on the database.
4. Create three alert rules from templates; attach an action group with your email; trigger one deliberately; watch it fire and auto-resolve.
5. Create **managed private endpoints** for the logical server and the ADX cluster; approve them; restart the watcher; confirm collection continues.
6. Export the **ARM template** for the watcher and read it end to end.
7. Set a **retention policy** based on your measured daily volume.

**Checkpoint:** you can rebuild the entire setup from a template plus two scripts.

---

## 26. Quick reference card

**Non-negotiables**

- A new watcher **does not start automatically**.
- Grant **exactly** the documented permissions — too many is as bad as too few.
- **Stop → start** after nearly any configuration change.
- The data store database must be **empty** or a former watcher store; never add your own objects.
- The watcher identity must **stay** in the ADX **Admins** role.
- Disabling/recreating a system-assigned identity **destroys every grant**.
- Seeing dashboards needs **two** grants: **Reader** on the watcher **and** **Viewer** on the Kusto database.
- Watchers can't be created or configured with **Azure CLI or PowerShell** — portal, Bicep/ARM/Terraform, or REST only.

**Numbers to remember**

| | |
|---|---|
| Targets per watcher | 100 (HA replica = separate target) |
| Watchers per subscription | 20 |
| Fastest collection frequency | 10 s (common counters, storage IO, wait stats) |
| Ingestion latency | 0.5–10 s typically |
| Default retention / cache | 365 days / 31 days |
| Default ADX SKU | Extra small, Compute optimized, 2 instances |
| New-cluster deploy time | 15–20 min (5 min with existing store) |
| MI public endpoint port | **3342** (NSG source `AzureCloud`) |
| SQL auth secret refresh | ≤ 15 min, or immediate on restart |
| Table metadata cutoff | ≤ 100 tables + indexed views (MI: ≤ 20 databases) |

**Table name prefixes**

- `sqldb_database_*` — SQL Database targets
- `sqldb_elastic_pool_*` — elastic pool targets
- `sqlmi_*` — Managed Instance targets

**Counter types**

- `272696576` cumulative → delta it
- `65792` point-in-time → plot it
- `537003264` ratio percentage → plot it

**Monitoring session names** (exclude from session-killer automation, use in RG classifier)

- `SQLExternalMonitoring`
- `x_ms_reserved_sql_external_monitoring`
- Workload group on SQL DB: `SQLExternalMonitoringGroup`

**Required permissions at a glance**

- SQL DB: `##MS_ServerPerformanceStateReader##` + `##MS_DefinitionReader##` + `##MS_DatabaseConnector##`
- MI: `CONNECT SQL`, `CONNECT ANY DATABASE`, `VIEW ANY DATABASE`, `VIEW ANY DEFINITION`, `VIEW SERVER PERFORMANCE STATE` + `SELECT` on 11 `msdb` tables

---

## 27. Sources

All technical content verified against Microsoft Learn documentation, August 2026.

- [Monitor Azure SQL workloads with database watcher (preview)](https://learn.microsoft.com/en-us/azure/azure-sql/database-watcher-overview?view=azuresql)
- [Create and configure a watcher (preview)](https://learn.microsoft.com/en-us/azure/azure-sql/database-watcher-manage?view=azuresql)
- [Database watcher data collection and datasets (preview)](https://learn.microsoft.com/en-us/azure/azure-sql/database-watcher-data?view=azuresql)
- [Analyze database watcher monitoring data (preview)](https://learn.microsoft.com/en-us/azure/azure-sql/database-watcher-analyze?view=azuresql)
- [Database watcher alerts (preview)](https://learn.microsoft.com/en-us/azure/azure-sql/database-watcher-alerts?view=azuresql)
- [Database watcher FAQ](https://learn.microsoft.com/en-us/azure/azure-sql/database-watcher-faq?view=azuresql)
- [Quickstart: Create a watcher to monitor Azure SQL (preview)](https://learn.microsoft.com/en-us/azure/azure-sql/database-watcher-quickstart?view=azuresql)
- [Create a watcher — Bicep/ARM quickstart sample](https://learn.microsoft.com/en-us/samples/azure/azure-quickstart-templates/create-watcher/)
- [Fabric Real-Time Analytics integration with database watcher](https://blog.fabric.microsoft.com/en-us/blog/introducing-database-watcher-for-azure-sql-and-its-integration-with-fabric-real-time-analytics/)
- [SQL to Kusto Query Language cheat sheet](https://learn.microsoft.com/en-us/azure/data-explorer/kusto/query/sql-cheat-sheet)
- [Kusto Query Language learning resources](https://learn.microsoft.com/en-us/azure/data-explorer/kql-learning-resources)

> **Preview caveat:** datasets, dashboards, alert templates, limits, and regional availability are all subject to change while database watcher remains in preview. Re-check the Learn pages above before relying on specific numbers in production design.
