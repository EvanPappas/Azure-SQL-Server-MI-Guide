# Azure SQL Database Hyperscale — Complete Lab Guide

**Author's note for Evan:** this is a self-paced lab handbook. Every section has a *concept* part and a *do this* part. Work top to bottom the first time; afterwards use it as a runbook.

Verified against Microsoft Learn docs as of **August 2026**. Sources are listed at the end.

---

## Table of contents

1. [What Hyperscale actually is](#1-what-hyperscale-actually-is)
2. [Architecture deep dive](#2-architecture-deep-dive)
3. [Sizing, hardware and service objectives](#3-sizing-hardware-and-service-objectives)
4. [Cost model — how you actually get billed](#4-cost-model--how-you-actually-get-billed)
5. [LAB 1 — Create a Hyperscale database from scratch](#5-lab-1--create-a-hyperscale-database-from-scratch)
6. [LAB 2 — Connect, load and verify](#6-lab-2--connect-load-and-verify)
7. [LAB 3 — Replicas: HA, named, geo](#7-lab-3--replicas-ha-named-geo)
8. [LAB 4 — Scaling compute and storage](#8-lab-4--scaling-compute-and-storage)
9. [Monitoring with Azure tools](#9-monitoring-with-azure-tools)
10. [Alerting — what to alert on and why](#10-alerting--what-to-alert-on-and-why)
11. [Performance tuning for Hyperscale](#11-performance-tuning-for-hyperscale)
12. [Backup, restore, HA and DR](#12-backup-restore-ha-and-dr)
13. [Migration in and out](#13-migration-in-and-out)
14. [Limitations and gotchas](#14-limitations-and-gotchas)
15. [Ops runbook — quick reference](#15-ops-runbook--quick-reference)
16. [Study plan](#16-study-plan)
17. [Sources](#17-sources)

---

## 1. What Hyperscale actually is

Hyperscale is a **service tier of Azure SQL Database** (not a separate product) in the vCore purchasing model. It is *not* available for Azure SQL Managed Instance.

The headline differences vs General Purpose and Business Critical:

| | General Purpose | Business Critical | **Hyperscale** |
|---|---|---|---|
| Compute size | 2–128 vCores | 2–128 vCores | **2–192 vCores** (160/192 are preview) |
| Storage size | 1 GB – 4 TB | 1 GB – 4 TB | **10 GB – 128 TB**, autogrows |
| Storage type | Premium remote | Local SSD | **Decoupled storage + local SSD cache per replica** |
| Max IOPS | 320/vCore, 16k cap | 4,000/vCore, 327k cap | 5,500/vCore, 544k cap local SSD |
| Memory/vCore | 5.1 GB | 5.1 GB | 5.1 GB or **10.2 GB** (memory-optimized) |
| Read replicas | none | 1 | **up to 4 HA + 30 named + geo** |
| Backup | file-based | file-based | **storage snapshots, near-instant** |
| SQL license fee | yes | yes | **none** (built into simplified pricing) |
| In-memory OLTP tables | no | yes | **no** |

**Mental model:** in GP/BC, one machine owns the database. In Hyperscale, the database engine is split into microservices — compute, log service, page servers, Azure Storage — so compute and storage scale independently and backups become metadata operations.

**When to choose it**

- Database will exceed 4 TB, or you can't predict growth.
- You need fast scale up/down without a size-of-data move.
- You need many read-only replicas (reporting, Power BI, RAG/vector search, analytics) isolated from OLTP.
- You want minute-scale restores of multi-TB databases.
- Cost: for larger compute sizes Hyperscale is often cheaper than BC because there's no license component.

**When *not* to choose it**

- You need In-Memory OLTP (durable/non-durable memory-optimized tables). Use Business Critical.
- You need `DBCC CHECKDB`. Not supported (see §14).
- Sustained ingest above ~150 MiB/s or true MPP analytics — look at Microsoft Fabric instead.
- You need the ability to move back to another tier freely. Databases *created* as Hyperscale can never leave Hyperscale.

> **The single most important decision:** backup/data **storage redundancy** and **zone redundancy** can only be set at creation time. Getting these wrong means a database copy or restore to fix. Read §4 and §12 before you run `az sql db create`.

---

## 2. Architecture deep dive

```
        ┌──────────────────────────────────────────────────────────┐
        │                    COMPUTE TIER                          │
        │  Primary replica   HA replica ×0-4   Named replica ×0-30 │
        │  [buffer pool]     [buffer pool]     [buffer pool]       │
        │  [RBPEX SSD cache] [RBPEX cache]     [RBPEX cache]       │
        └────────┬─────────────────▲───────────────────▲───────────┘
                 │ log records     │ log records       │
                 ▼                 │                   │
        ┌────────────────────────────────────────────────────────┐
        │              LOG SERVICE (landing zone + cache)         │
        └────────┬───────────────────────────────────┬────────────┘
                 │ replay                            │ destage
                 ▼                                   ▼
        ┌────────────────────────┐      ┌──────────────────────────┐
        │  PAGE SERVERS (128 GB  │      │  Long-term log storage   │
        │  each, paired, RBPEX)  │      │  (Azure Storage)         │
        └────────┬───────────────┘      └──────────────────────────┘
                 │ persist
                 ▼
        ┌────────────────────────────────────────────────────────┐
        │  AZURE STORAGE — data files (.mdf/.ndf) + snapshots      │
        │  LRS / ZRS / RA-GRS / RA-GZRS                            │
        └────────────────────────────────────────────────────────┘
```

### The four components

**Compute nodes.** Where the relational engine runs — parsing, optimization, query execution, transactions. Stateless: they hold only transient/cached data. All user connections land here. Each has:
- **Buffer pool** (in memory) — hottest pages.
- **RBPEX Data Cache** (Resilient Buffer Pool Extension) on local SSD — a *non-covering* cache holding a subset of frequently accessed pages. Sized proportionally to compute size.

**Log service.** Accepts log records from the primary, hardens them in a landing zone, then fans them out to page servers (which replay them into their pages) and to secondary compute replicas (which replay only changes to pages already in their caches). Then destages log to long-term Azure Storage. Because of this design the log is effectively infinite — no log truncation problems, no "log full because a secondary is behind" the way an availability group behaves. **Constraint:** the *active* portion of the log cannot exceed **1 TB**. Long-running transactions or CDC lag can push you into that.

**Page servers.** The scaled-out storage engine. Each page server owns up to **128 GB** of data and has a *covering* SSD cache for its slice — i.e. its entire slice is cached locally. Each has a paired page server in active-active for redundancy. Page servers grow in number automatically as the database grows.

**Azure Storage.** Durable home of data files and snapshots. Redundancy option (LRS/ZRS/RA-GRS/RA-GZRS) is chosen at creation and applies to **both data and backups** — they share a storage account because backups are snapshots of the data files.

### Why this matters for how you operate it

- **Backups are instant** because they're snapshots at the storage layer. Zero compute impact. There is no full/diff/log backup chain.
- **Scaling compute is not a size-of-data operation.** Provisioned scale up/down completes in ~2 minutes regardless of database size; serverless scales sub-second.
- **Adding a replica requires no data copy** (HA and named replicas share page servers). Named replicas typically create in about a minute.
- **A read that misses both buffer pool and RBPEX becomes a remote page server read** — slower. This is the single most Hyperscale-specific perf characteristic. See §11.
- **Geo-replicas do NOT share page servers.** Creating one is a full data copy.

### Continuous priming

A newer feature: the system aggregates which pages are hottest across all replicas and pre-fills the buffer pool and RBPEX of HA secondary replicas with them. Without it, a freshly promoted replica starts with cold caches and performance dips after failover.

- Available on **provisioned** compute tier (premium-series and memory-optimized premium-series hardware).
- **Not** available on serverless.
- **Does not** benefit named replicas.

---

## 3. Sizing, hardware and service objectives

### Hardware configurations

| Configuration | vCore range | Memory/vCore | Serverless? | Notes |
|---|---|---|---|---|
| **Standard-series (Gen5)** | 2–128 provisioned, up to 80 serverless | 5.1 GB (provisioned) / up to 24 GB adaptive (serverless) | ✅ Yes | The default; available everywhere |
| **Premium-series** | up to 192 | 5.2 GB | ❌ No | Limited regions |
| **Premium-series memory optimized** | up to 80 | 10.2 GB | ❌ No | Limited regions; best for memory-hungry workloads |

Serverless provisioned max memory: up to 240 GB, autoscaling up to 24 GB/vCore. Note serverless tops out at ~3 GB/vCore *guaranteed* vs 5+ GB/vCore in provisioned, so a memory-sensitive workload may behave differently.

### Service level objective (SLO) naming

You'll use these strings in T-SQL and CLI:

| Pattern | Meaning | Example |
|---|---|---|
| `HS_Gen5_<n>` | Provisioned, standard-series, n vCores | `HS_Gen5_8` |
| `HS_S_Gen5_<n>` | **S**erverless, standard-series, max n vCores | `HS_S_Gen5_16` |
| `HS_PRMS_<n>` | Premium-series | `HS_PRMS_24` |
| `HS_MOPRMS_<n>` | Memory-**O**ptimized **PR**e**M**ium **S**eries | `HS_MOPRMS_40` |

Check what's actually offered in your region before you script anything:

```bash
# every Hyperscale SLO available in that region
az sql db list-editions -l eastus2 -e Hyperscale -a -o table
```

### Sizing heuristics

- **Start at 2–4 vCores for learning.** Scaling later is cheap and fast — that's the whole point of Hyperscale.
- **Right-size to CPU, not storage.** Storage autogrows; you never pick a max size.
- `tempdb` lives on local SSD and is sized proportionally to vCores. Not configurable. If you're hitting `tempdb` pressure, the fix is more vCores.
- **Match named replica size to the primary** if the primary is write-heavy. A too-small named replica can't keep up applying log, and the platform will *throttle the primary's log rate* to let it catch up. This is a classic Hyperscale foot-gun.

---

## 4. Cost model — how you actually get billed

Three separate meters:

**1. Compute — billed per replica.**
- Provisioned: vCore price × hours × (1 primary + N HA replicas + M named replicas). An HA replica costs the same as the primary. Two HA replicas ≈ 3× compute cost.
- Serverless: billed on usage in vCore-seconds (`app_cpu_billed` metric). Scales to your workload; primary and each named replica autoscale independently.
- **No SQL license component** since the Dec 2023 simplified pricing. Azure Hybrid Benefit is *not* available for new Hyperscale databases (legacy provisioned single databases created before 15 Dec 2023 keep AHB only until December 2026).

**2. Data storage — billed on actual allocated GB.** You don't reserve a max size. Files grow in 10 GB increments. Secondary replicas add **no** storage cost — they share page servers.

**3. Backup storage.**
```
billable backup storage = data backup storage size + log backup storage size
```
Data storage size itself is excluded (already billed as allocated storage). An amount equal to one full database size is free — the `Data backup storage` metric only starts emitting once you exceed that allowance.

For a **deleted** database you keep paying, prorated:
```
billable = (data storage + data backup + log backup) × (remaining retention / configured retention)
```
So if you're permanently deleting a database, **reduce retention to 1 day first**, then delete.

### Levers to reduce cost

| Lever | Effect |
|---|---|
| Reduce short-term retention (default 7 days, range 1–35) | Directly cuts backup storage |
| Use LRS/ZRS instead of GRS for dev/test | Cheaper storage, but **disables geo-restore** |
| Batch index maintenance less often | Fewer changed pages → smaller snapshots |
| Use `tempdb`, not permanent tables, for scratch data | Scratch data isn't backed up |
| Compress data (row/page/columnstore) | Fewer pages changed and stored |
| Scale HA replicas to 0 in dev | Removes a full compute unit |
| Serverless for bursty/dev workloads | Pay only for used vCore-seconds |
| Azure Reservations on vCores | Standard discount applies |

### Track backup cost in the portal

Cost Management + Billing → Cost analysis → Scope: your subscription → filter **Service name = sql-database** → filter **Meter = Data Stored - Backup - RA**.

---

## 5. LAB 1 — Create a Hyperscale database from scratch

### Prerequisites

- Active Azure subscription.
- Azure CLI (`az version`, `az upgrade`) or Azure PowerShell, or just use the portal / Cloud Shell.
- **RBAC**: Contributor, SQL DB Contributor, or SQL Server Contributor to create via portal/CLI/PowerShell/REST.
- **T-SQL route** additionally needs an existing logical server, and a login that's the server admin, the Entra admin, or a member of `dbmanager` in `master`.

### Decisions to make BEFORE you create

| Decision | Changeable later? | Notes |
|---|---|---|
| Backup/data storage redundancy (Local/Zone/Geo) | ❌ **No** — creation only | Default is Geo. Fix requires database copy or PITR |
| Zone redundancy | ❌ **No** — creation only | Requires ≥1 HA replica + ZRS or GZRS storage |
| Region | ❌ No | Named replicas must be in the same region as the primary |
| Hardware family (Gen5/premium/MO-premium) | ✅ Yes | |
| vCores | ✅ Yes | ~2 min to change |
| HA replica count (0–4) | ✅ Yes | |
| Compute tier (provisioned ↔ serverless) | ✅ Yes | |
| Backup retention (1–35 days) | ✅ Yes | |
| Max data size | n/a | Hyperscale has none — it autogrows |

### 5a. Portal walkthrough

1. Go to the Azure SQL hub: **https://aka.ms/azuresqlhub**. In the **Azure SQL Database Hyperscale** pane, select **Create**.
2. **Basics** → Subscription, **Resource group** → *Create new* → `rg-hslab`.
3. **Database name**: `hslab-db`.
4. **Server** → *Create new*:
   - Server name: `hslab-srv-<something-unique>` (globally unique across all of Azure).
   - Authentication: prefer **Microsoft Entra-only** for real work; SQL auth (`azureuser` + strong password) is fine for a lab.
   - Location: pick a region with availability zones if you want to practice zone redundancy.
   - ⚠️ Never put personal/sensitive info in the admin login name — that field isn't treated as customer data.
5. **Compute + storage** → **Configure database**:
   - **Service tier**: `Hyperscale`.
   - **Compute Hardware** → *Change configuration* → **Standard-series (Gen5)** → OK.
   - **vCores**: 2 for the lab.
   - **High-Availability Secondary Replicas**: set to **1**.
   - Optional: *Would you like to make this database zone redundant?* → **Yes** (needs ≥1 HA replica and ZRS/GZRS backup storage).
   - **Apply**.
6. **Backup storage redundancy** — stop and think. Geo (default) enables geo-restore. Locally-redundant/zone-redundant is cheaper but **kills geo-restore**. This is permanent.
7. **Networking** → Connectivity method **Public endpoint**; Firewall rules → *Add current client IP address* = **Yes**; leave *Allow Azure services* = **No**.
8. **Security** → optionally enable **Microsoft Defender for SQL**.
9. **Additional settings** → **Use existing data** = **Sample** (creates AdventureWorksLT so you have something to query).
10. **Review + create** → **Create**.

### 5b. Azure CLI (the version to actually keep)

```bash
# ---- variables -----------------------------------------------------------
location="eastus2"
rg="rg-hslab"
srv="hslab-srv-$RANDOM"
db="hslab-db"
login="azureuser"
password="$(openssl rand -base64 24)"   # capture this; don't hardcode secrets
myip="$(curl -s https://api.ipify.org)"

echo "server=$srv  password=$password"

# ---- resource group ------------------------------------------------------
az group create -n $rg -l $location --tags purpose=hyperscale-lab

# ---- logical server ------------------------------------------------------
az sql server create -n $srv -g $rg -l $location \
  --admin-user $login --admin-password "$password" \
  --minimal-tls-version 1.2

# ---- firewall: just my IP ------------------------------------------------
az sql server firewall-rule create -g $rg -s $srv \
  -n AllowMyIp --start-ip-address $myip --end-ip-address $myip

# ---- the Hyperscale database --------------------------------------------
az sql db create \
  -g $rg -s $srv -n $db \
  --edition Hyperscale \
  --compute-model Provisioned \
  --family Gen5 \
  --capacity 2 \
  --ha-replicas 1 \
  --backup-storage-redundancy Geo \
  --sample-name AdventureWorksLT
```

Key parameters:

| Parameter | Values | Notes |
|---|---|---|
| `--edition` | `Hyperscale` | |
| `--compute-model` | `Provisioned` \| `Serverless` | Serverless is Gen5-only |
| `--family` | `Gen5` \| `PRMS` \| `MOPRMS` | |
| `--capacity` | vCores | |
| `--ha-replicas` | `0`–`4` | |
| `--backup-storage-redundancy` (`--bsr`) | `Local` \| `Zone` \| `Geo` \| `GeoZone` | **Creation only.** Default `Geo` |
| `--zone-redundant` | flag | **Creation only.** Requires `--ha-replicas ≥1` and Zone/GeoZone storage |
| `--sample-name` | `AdventureWorksLT` | |

Zone-redundant variant:

```bash
az sql db create -g $rg -s $srv -n $db \
  --edition Hyperscale --compute-model Provisioned --family Gen5 --capacity 2 \
  --ha-replicas 1 \
  --backup-storage-redundancy Zone \
  --zone-redundant true
```

Serverless variant:

```bash
az sql db create -g $rg -s $srv -n ${db}-sless \
  --edition Hyperscale --compute-model Serverless --family Gen5 \
  --capacity 8 --min-capacity 1 \
  --backup-storage-redundancy Geo
```

### 5c. PowerShell

```powershell
$rg       = "rg-hslab"
$location = "eastus2"
$srv      = "hslab-srv-$(Get-Random)"
$db       = "hslab-db"
$login    = "azureuser"
$password = "<strong-password>"

New-AzResourceGroup -Name $rg -Location $location

New-AzSqlServer -ResourceGroupName $rg -ServerName $srv -Location $location `
  -SqlAdministratorCredentials (New-Object System.Management.Automation.PSCredential(
      $login, (ConvertTo-SecureString $password -AsPlainText -Force)))

New-AzSqlServerFirewallRule -ResourceGroupName $rg -ServerName $srv `
  -FirewallRuleName "AllowedIPs" -StartIpAddress "<myip>" -EndIpAddress "<myip>"

New-AzSqlDatabase -ResourceGroupName $rg -ServerName $srv -DatabaseName $db `
  -Edition Hyperscale `
  -ComputeModel Provisioned `
  -ComputeGeneration Gen5 `
  -VCore 2 `
  -MinimumCapacity 2 `
  -HighAvailabilityReplicaCount 1 `
  -BackupStorageRedundancy Geo `
  -SampleName "AdventureWorksLT"
```

### 5d. T-SQL (requires an existing logical server)

Connect to `master` on the logical server, then:

```sql
CREATE DATABASE [hslab-db]
    (EDITION = 'Hyperscale', SERVICE_OBJECTIVE = 'HS_Gen5_2')
    WITH BACKUP_STORAGE_REDUNDANCY = 'GEO';
GO
```

T-SQL creates an *empty* database — no sample data option. HA replica count can't be set in `CREATE DATABASE`; use the portal, `Set-AzSqlDatabase`, or `az sql db update` afterwards.

### 5e. Verify what you built

```bash
az sql db show -g $rg -s $srv -n $db \
  --query "{name:name, tier:sku.tier, slo:currentServiceObjectiveName, vcores:sku.capacity, \
            haReplicas:highAvailabilityReplicaCount, zoneRedundant:zoneRedundant, \
            backupRedundancy:currentBackupStorageRedundancy, status:status}" -o yaml
```

Or in T-SQL against your database:

```sql
SELECT DATABASEPROPERTYEX(DB_NAME(),'Edition')          AS edition,
       DATABASEPROPERTYEX(DB_NAME(),'ServiceObjective') AS slo;

-- all replicas and their roles (run on the primary)
SELECT replica_role_desc, replica_server_name, replica_id
FROM   sys.dm_hs_database_replicas(DB_ID());
```

---

## 6. LAB 2 — Connect, load and verify

### Connect

Portal → your database → **Query editor (preview)** is the zero-install path. For real work use SSMS, Azure Data Studio / the VS Code **mssql** extension, or `sqlcmd`.

Connection string shape:
```
Server=tcp:<srv>.database.windows.net,1433;Database=<db>;
User ID=<login>;Password=<pw>;Encrypt=True;TrustServerCertificate=False;
Connection Timeout=30;
```

Smoke test against the sample data:

```sql
SELECT TOP 20 pc.Name AS CategoryName, p.Name AS ProductName
FROM SalesLT.ProductCategory pc
JOIN SalesLT.Product p ON pc.ProductCategoryID = p.ProductCategoryID;
```

### Generate enough data to see Hyperscale behave

RBPEX and page server effects only show up when the working set exceeds the local cache. Build a fat table:

```sql
CREATE TABLE dbo.BigFact (
    Id        bigint IDENTITY(1,1) PRIMARY KEY CLUSTERED,
    EventTime datetime2(3) NOT NULL DEFAULT SYSUTCDATETIME(),
    CustomerId int NOT NULL,
    Amount    decimal(18,2) NOT NULL,
    Payload   char(2000) NOT NULL DEFAULT REPLICATE('x',2000)
);
GO

-- ~1M rows per run, roughly 2 GB. Run a few times.
INSERT dbo.BigFact (CustomerId, Amount)
SELECT ABS(CHECKSUM(NEWID())) % 100000,
       (ABS(CHECKSUM(NEWID())) % 100000) / 100.0
FROM sys.all_objects a
CROSS JOIN sys.all_objects b
CROSS JOIN sys.all_objects c;
GO 3
```

Watch the database grow (files grow in 10 GB increments, one at a time):

```sql
SELECT file_id, name, type_desc,
       size/128.0            AS size_mb,
       CAST(FILEPROPERTY(name,'SpaceUsed')/128.0 AS decimal(18,2)) AS used_mb
FROM sys.database_files;
```

**Retry logic is mandatory.** Hyperscale reconfigures compute nodes occasionally (usually <10 s). Long queries and transactions can be aborted. Use `Microsoft.Data.SqlClient` with configurable retry logic, and set a **maintenance window** that matches your workload schedule.

---

## 7. LAB 3 — Replicas: HA, named, geo

### The three types side by side

| | **HA replica** | **Named replica** | **Geo-replica** |
|---|---|---|---|
| Count | 0–4 per primary | up to 30 | 1 (multiple = preview) |
| Shares page servers | ✅ yes | ✅ yes | ❌ no — full data copy |
| Visible as a resource | ❌ no | ✅ yes, like a normal DB | ✅ yes |
| Own name / server | no — same as primary | ✅ yes (same region) | different server, name matches primary |
| Own SLO | no — follows primary | ✅ yes, independent | yes |
| Own logins/auth | no | ✅ yes | yes |
| Purpose | failover target + read scale | read scale-out, HTAP, isolation | DR + geo read scale |
| Routed by | `ApplicationIntent=ReadOnly` | its own connection string | its own connection string |
| Cost | compute only (no storage) | compute only | compute **and** storage |
| Can have its own HA replicas | n/a | ✅ up to 4 each | yes |

### 7a. HA replicas

Zero HA replicas still gives you **zero data loss** — durability lives in the storage layer. What HA replicas buy you is *failover speed*: seconds with a hot standby vs a minute or two to build a new primary, and warm caches instead of cold.

```bash
# change HA replica count (0-4)
az sql db update -g $rg -s $srv -n $db --ha-replicas 2
```

Route read-only traffic to them by adding to the connection string:
```
ApplicationIntent=ReadOnly
```
If there are no secondaries, the connection silently falls back to the primary as read-write. With multiple HA replicas, read-intent traffic is distributed arbitrarily and **each replica can have different data latency** relative to the primary — don't assume read-your-writes.

Confirm which replica you landed on:

```sql
SELECT DATABASEPROPERTYEX(DB_NAME(),'Updateability') AS updateability;  -- READ_ONLY on a secondary
SELECT replica_role_desc, replica_server_name FROM sys.dm_hs_database_replicas(DB_ID());
```

Default isolation: primary is `READ COMMITTED` with RCSI; **secondaries run at `SNAPSHOT`**.

### 7b. Named replicas — the workhorse for read scale-out

Create one:

```bash
az sql db replica create \
  -g $rg -s $srv -n $db \
  --secondary-type named \
  --partner-database ${db}-reporting \
  --partner-server $srv \
  --service-objective HS_Gen5_4
```

T-SQL equivalent (run on `master` of the primary's server):

```sql
ALTER DATABASE [hslab-db]
ADD SECONDARY ON SERVER [hslab-srv-xxxx]
WITH (SERVICE_OBJECTIVE = 'HS_Gen5_4',
      SECONDARY_TYPE = Named,
      DATABASE_NAME  = [hslab-db-reporting]);
```

PowerShell:

```powershell
New-AzSqlDatabaseSecondary -ResourceGroupName $rg -ServerName $srv `
  -DatabaseName $db -PartnerResourceGroupName $rg -PartnerServerName $srv `
  -PartnerDatabaseName "$db-reporting" `
  -SecondaryType Named -SecondaryServiceObjectiveName HS_Gen5_4
```

Zone-redundant named replica — you must pass **both** flags or it fails:

```bash
az sql db replica create -g $rg -s $srv -n $db \
  --secondary-type named --partner-database ${db}-reporting --partner-server $srv \
  --service-objective HS_Gen5_4 --ha-replicas 1 --zone-redundant
```

Errors you'll hit if you get this wrong:
- `(ProvisioningDisabled) There is an insufficient number of high availability replicas to enable zone redundancy for a Hyperscale database.` → add `--ha-replicas 1`.
- `(DatabaseNamedReplicaSourceDatabaseNotZoneRedundant)` → the *primary* must already be zone redundant.

Resize a named replica independently:

```sql
ALTER DATABASE [hslab-db-reporting] MODIFY (SERVICE_OBJECTIVE = 'HS_Gen5_8');
```
```bash
az sql db update -g $rg -s $srv -n ${db}-reporting --service-objective HS_Gen5_8
```

Drop it:
```bash
az sql db delete -g $rg -s $srv -n ${db}-reporting
```

Notes:
- Connect with the **named replica's own connection string**. No `ApplicationIntent` needed — it's always read-only.
- Named replicas are **automatically deleted when the primary is deleted**.
- Scaling a named replica does not disconnect users of the primary, and vice versa. This is a real advantage over HA replicas.
- `sys.databases` returns **unreliable values** for named replicas in columns other than `name` and `database_id`. Use `DATABASEPROPERTYEX()` instead.
- **Sizing rule:** keep the named replica at or near the primary's vCores if the primary writes heavily, or the platform will throttle the primary's log rate to let the replica catch up.

**Patterns worth practising**

- One named replica for Power BI, another for ad-hoc analysts, another for a vector/RAG retrieval workload — each independently sized.
- Access isolation: create logins only on the logical server hosting a specific named replica, so a team can read that replica and nothing else.
- Group replicas by consumer (4 for mobile API, 2 for web) to tune cost and performance per group.

### 7c. Geo-replicas

```bash
# secondary server in another region first
az sql server create -n ${srv}-dr -g $rg -l westus3 \
  --admin-user $login --admin-password "$password"

az sql db replica create -g $rg -s $srv -n $db \
  --partner-server ${srv}-dr --partner-resource-group $rg \
  --service-objective HS_Gen5_2
```

Limitations to memorise:
- Only **one** geo-replica (multiple is preview).
- Must be on a **different logical server**; database name always matches the primary.
- **No PITR on the geo-replica.**
- **No geo-replica chaining.**
- It's a full data copy — a size-of-data operation, unlike HA/named replicas.

Failover groups work with Hyperscale and give you a stable listener endpoint — prefer them over raw geo-replication for application DR.

> **Important:** the manual failover command is **not available** for readable secondary replicas of Hyperscale databases.

---

## 8. LAB 4 — Scaling compute and storage

### Storage

There is nothing to do. Storage autogrows from 10 GB up to 128 TB in 10 GB increments per file. You can't set a max size and you can't cap growth. You can't create or manage filegroups — everything goes into `PRIMARY`, distributed across files by proportional fill.

Shrink *is* supported — **but is blocked when TDE is disabled**.

### Compute

```bash
# scale up
az sql db update -g $rg -s $srv -n $db --capacity 8 --family Gen5 --edition Hyperscale

# switch to serverless
az sql db update -g $rg -s $srv -n $db \
  --compute-model Serverless --family Gen5 --capacity 16 --min-capacity 2

# switch hardware family
az sql db update -g $rg -s $srv -n $db --family MOPRMS --capacity 24 --edition Hyperscale
```

```sql
ALTER DATABASE [hslab-db] MODIFY (SERVICE_OBJECTIVE = 'HS_Gen5_8');
```

Expectations:
- Provisioned scale up/down: **~2 minutes**, independent of data size.
- Serverless autoscale: typically **sub-second**, occasionally as slow as a provisioned scale.
- The database **stays online** throughout. Expect a brief connection drop at cutover — retry logic handles it.
- HA replicas follow the primary's SLO automatically. Named replicas do not.

### Watch an in-flight operation

Portal: database → **Overview** → **Notifications** box at the bottom → **Ongoing operations**.

CLI:
```bash
az sql db op list -g $rg -s $srv -d $db -o table
az sql db op cancel -g $rg -s $srv -d $db --name <operationId>
```

---

## 9. Monitoring with Azure tools

Five layers. Use all of them for different questions.

| Layer | Answers | Latency | Retention |
|---|---|---|---|
| **Azure Monitor metrics** | "Is the database healthy right now / this week?" | ~1 min | 93 days |
| **Alerts** | "Tell me when it isn't" | 1–15 min | n/a |
| **Diagnostic settings → Log Analytics** | "Correlate across resources, custom KQL, long retention" | 2–5 min | your choice |
| **DMVs** | "What exactly is happening inside the engine, right now" | instant | in-memory |
| **Query Store / Query Performance Insight** | "Which queries regressed and when" | minutes | configurable |
| **Database watcher (preview)** | "Single pane of glass across the whole estate, deep + low latency" | seconds | your data store |

### 9a. Azure Monitor metrics

Portal → database → **Monitoring → Metrics**. Metrics that matter for Hyperscale:

| Metric ID | Display name | What to watch for |
|---|---|---|
| `cpu_percent` | CPU percentage | Sustained >80–90% → scale up or tune |
| `sql_instance_cpu_percent` | SQL instance CPU percent | Total incl. system work; not directly comparable to `cpu_percent` |
| `log_write_percent` | Log IO percentage | Pinned at 100% → you're log-rate governed (see §11) |
| `physical_data_read_percent` | Data IO percentage | **In Hyperscale this is local SSD cache + tempdb only**, not page server IO |
| `workers_percent` | Workers percentage | >60–70% → connection/parallelism pressure |
| `sessions_count` | Sessions count | Connection leaks |
| `storage` | Data space used | Growth trend |
| `allocated_data_storage` | Data space allocated | What you're actually billed for |
| `tempdb_log_used_percent` | Tempdb Percent Log Used | Runaway temp objects |
| `deadlock` | Deadlocks | |
| `connection_failed` / `connection_failed_user_error` | Failed connections (system / user) | System errors = platform; user errors = firewall/credentials |
| `availability` | Availability | 100% or 0% per minute; **not supported on serverless** (always shows 100%) |
| `replication_lag_seconds` | Replication lag (preview) | Primary only |
| `app_cpu_billed`, `app_cpu_percent`, `app_memory_percent` | Serverless billing/usage | Serverless only |
| Data backup storage / Log backup storage | Backup consumption | `Data backup storage` only emits **after** you exceed the free allowance of one DB size |

> Storage metrics are reported in power-of-two values using power-of-ten unit labels — "1 MB" means 1,048,576 bytes.
>
> Very low usage values can round to 0 in telemetry, so idle databases may look flatlined at zero.

### 9b. Diagnostic settings → Log Analytics

Portal → database → **Monitoring → Diagnostic settings → + Add diagnostic setting**. Or:

```bash
# create the workspace
az monitor log-analytics workspace create -g $rg -n law-hslab -l $location

wsid=$(az monitor log-analytics workspace show -g $rg -n law-hslab --query id -o tsv)
dbid=$(az sql db show -g $rg -s $srv -n $db --query id -o tsv)

az monitor diagnostic-settings create \
  --name hs-diag \
  --resource "$dbid" \
  --workspace "$wsid" \
  --logs '[
    {"category":"SQLInsights","enabled":true},
    {"category":"AutomaticTuning","enabled":true},
    {"category":"QueryStoreRuntimeStatistics","enabled":true},
    {"category":"QueryStoreWaitStatistics","enabled":true},
    {"category":"Errors","enabled":true},
    {"category":"DatabaseWaitStatistics","enabled":true},
    {"category":"Timeouts","enabled":true},
    {"category":"Blocks","enabled":true},
    {"category":"Deadlocks","enabled":true}
  ]' \
  --metrics '[{"category":"Basic","enabled":true}]'
```

> Naming trap: the resource log category **`SQLInsights`** is *Intelligent Insights*. It is unrelated to the retired "SQL Insights" monitoring solution. Also note Azure SQL Analytics (preview) is no longer under active development — build your own KQL rather than depending on it.

Destinations: **Log Analytics** (query with KQL), **Event Hubs** (stream to a SIEM or Power BI), **Storage** (cheap archive).

### 9c. KQL queries to keep

```kusto
// CPU and log IO trend, 5-minute bins, last 24h
AzureMetrics
| where ResourceProvider == "MICROSOFT.SQL"
| where MetricName in ("cpu_percent","log_write_percent","workers_percent")
| where TimeGenerated > ago(24h)
| summarize avg_val = avg(Average), max_val = max(Maximum)
          by bin(TimeGenerated, 5m), MetricName, Resource
| render timechart
```

```kusto
// Storage growth over 30 days
AzureMetrics
| where MetricName in ("storage","allocated_data_storage")
| where TimeGenerated > ago(30d)
| summarize gb = max(Maximum)/1024/1024/1024 by bin(TimeGenerated, 1d), MetricName
| render timechart
```

```kusto
// Top queries by CPU from Query Store telemetry
AzureDiagnostics
| where Category == "QueryStoreRuntimeStatistics"
| where TimeGenerated > ago(24h)
| extend cpu_ms = todouble(cpu_time_d)/1000
| summarize total_cpu_ms = sum(cpu_ms),
            execs        = sum(toint(count_executions_d)),
            avg_dur_ms   = avg(todouble(duration_d)/1000)
        by query_hash_s, Resource
| top 25 by total_cpu_ms desc
```

```kusto
// Wait statistics — surface the Hyperscale-specific RBIO_* waits
AzureDiagnostics
| where Category == "DatabaseWaitStatistics"
| where TimeGenerated > ago(6h)
| summarize wait_ms = sum(todouble(delta_wait_time_ms_d)) by wait_type_s, bin(TimeGenerated, 15m)
| where wait_type_s startswith "RBIO" or wait_type_s startswith "PAGEIOLATCH"
| render timechart
```

```kusto
// Errors, timeouts, blocking and deadlocks in one view
AzureDiagnostics
| where Category in ("Errors","Timeouts","Blocks","Deadlocks")
| where TimeGenerated > ago(24h)
| project TimeGenerated, Category, Resource, message_s, error_number_d, severity_d
| order by TimeGenerated desc
```

```kusto
// Failed connections split by cause
AzureMetrics
| where MetricName in ("connection_failed","connection_failed_user_error","connection_successful")
| where TimeGenerated > ago(24h)
| summarize total = sum(Total) by bin(TimeGenerated, 15m), MetricName
| render columnchart
```

### 9d. DMVs — the low-latency, high-detail layer

Hyperscale-specific:

```sql
-- Which replicas exist and what role each plays
SELECT replica_role_desc, replica_server_name, replica_id
FROM   sys.dm_hs_database_replicas(DB_ID());

-- Why is my log rate being throttled, and who is behind?
SELECT * FROM sys.dm_hs_database_log_rate(DB_ID());

-- The log rate ceiling for this SLO
SELECT primary_max_log_rate, primary_group_max_io, replica_type
FROM   sys.dm_user_db_resource_governance;

-- Local SSD (RBPEX) cache IO — database_id = 0 is the special Hyperscale row
SELECT * FROM sys.dm_io_virtual_file_stats(0, NULL);

-- Page server IO: rows for this DB where file_id <> 2
SELECT vfs.file_id, vfs.num_of_reads, vfs.num_of_bytes_read,
       vfs.io_stall_read_ms / NULLIF(vfs.num_of_reads,0) AS avg_read_ms
FROM   sys.dm_io_virtual_file_stats(DB_ID(), NULL) vfs
WHERE  vfs.file_id <> 2;      -- file_id 2 is the transaction log

-- RBPEX cache hit ratio
SELECT
    (SELECT cntr_value FROM sys.dm_os_performance_counters
      WHERE counter_name LIKE 'RBPEX cache hit ratio%'
        AND counter_name NOT LIKE '%base%') * 1.0
  / NULLIF((SELECT cntr_value FROM sys.dm_os_performance_counters
      WHERE counter_name LIKE 'RBPEX cache hit ratio base%'),0) AS rbpex_hit_ratio;
```

Standard but essential:

```sql
-- Resource usage, 15-second granularity, ~1 hour of history
SELECT end_time, avg_cpu_percent, avg_data_io_percent, avg_log_write_percent,
       max_worker_percent, avg_memory_usage_percent
FROM   sys.dm_db_resource_stats
ORDER  BY end_time DESC;

-- Historical, 5-minute granularity, 14 days (query from master)
SELECT * FROM sys.resource_stats
WHERE  database_name = 'hslab-db' AND start_time > DATEADD(day,-7,GETUTCDATE())
ORDER  BY start_time DESC;

-- What's running right now, including page server reads
SELECT r.session_id, r.status, r.command, r.wait_type, r.wait_time,
       r.cpu_time, r.logical_reads, r.page_server_reads,
       t.text
FROM   sys.dm_exec_requests r
CROSS APPLY sys.dm_exec_sql_text(r.sql_handle) t
WHERE  r.session_id <> @@SPID;

-- Top waits (excluding benign ones)
SELECT TOP 20 wait_type, wait_time_ms/1000.0 AS wait_s, waiting_tasks_count
FROM   sys.dm_os_wait_stats
WHERE  wait_type NOT IN ('SLEEP_TASK','BROKER_TASK_STOP','XE_TIMER_EVENT',
        'CLR_AUTO_EVENT','DIRTY_PAGE_POLL','HADR_FILESTREAM_IOMGR_IOCOMPLETION',
        'SQLTRACE_INCREMENTAL_FLUSH_SLEEP','LAZYWRITER_SLEEP','WAITFOR')
ORDER  BY wait_time_ms DESC;

-- Cached plans doing the most page server reads
SELECT TOP 20
       qs.total_page_server_reads, qs.execution_count,
       qs.total_page_server_reads / NULLIF(qs.execution_count,0) AS avg_ps_reads,
       qs.total_logical_reads,
       SUBSTRING(st.text, (qs.statement_start_offset/2)+1,
           ((CASE qs.statement_end_offset WHEN -1
                 THEN DATALENGTH(st.text) ELSE qs.statement_end_offset END
             - qs.statement_start_offset)/2)+1) AS stmt
FROM   sys.dm_exec_query_stats qs
CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) st
ORDER  BY qs.total_page_server_reads DESC;
```

### 9e. Query Store & Query Performance Insight

Query Store records **page server reads** in `sys.query_store_runtime_stats` — this is the cleanest way to find Hyperscale-specific IO problems historically.

```sql
SELECT TOP 25
       qt.query_sql_text,
       rs.avg_page_server_io_reads,
       rs.avg_logical_io_reads,
       rs.avg_duration/1000.0 AS avg_duration_ms,
       rs.count_executions
FROM   sys.query_store_runtime_stats rs
JOIN   sys.query_store_plan p  ON p.plan_id  = rs.plan_id
JOIN   sys.query_store_query q ON q.query_id = p.query_id
JOIN   sys.query_store_query_text qt ON qt.query_text_id = q.query_text_id
WHERE  rs.last_execution_time > DATEADD(hour,-24,GETUTCDATE())
ORDER  BY rs.avg_page_server_io_reads DESC;
```

Portal: database → **Intelligent Performance → Query Performance Insight** for top CPU/IO/duration queries, and **Performance recommendations** / **Automatic tuning** for index and plan-forcing advice.

### 9f. Database watcher (preview)

The most capable option if you're running an estate. It collects deep workload, configuration and health data into a central store in your own subscription, with portal dashboards and low latency. Worth standing up once you're past the basics.

### 9g. Extended events

For targeted troubleshooting. In Azure SQL Database use an **Event File target hosted in Azure Blob Storage**. The Hyperscale-relevant events carry page-server-read fields: `sql_statement_completed`, `sp_statement_completed`, `sql_batch_completed`, `rpc_completed`, `scan_stopped`, `query_store_execution_runtime_info`.

Query plan XML with runtime stats exposes `ActualPageServerReads` and `ActualPageServerReadAheads` (SSMS 18.3+ to see them in the properties pane).

---

## 10. Alerting — what to alert on and why

Create from portal → database → **Alerts → New alert rule**, or CLI. Attach an **action group** for email/SMS/webhook/Logic App/runbook.

Starting set (tune to your workload):

| Alert | Metric | Logic | Evaluate | Severity |
|---|---|---|---|---|
| High user CPU | `cpu_percent` | Avg > 90 | every 1 min / 10 min lookback | 2 Warning |
| High total CPU | `sql_instance_cpu_percent` | Avg > 90 | 1 min / 10 min | 2 Warning |
| High worker usage | `workers_percent` | Min > 60 | 1 min / 5 min | 1 Error |
| High data IO | `physical_data_read_percent` | Avg > 90 | 1 min / 15 min | 3 Info |
| Low data space | `storage_percent` | Min > 95 | 15 min / 15 min | 1 Error |
| Low tempdb log space | `tempdb_log_used_percent` | Min > 60 | 1 min / 5 min | 1 Error |
| Deadlocks | `deadlock` | Dynamic, Total, Medium sensitivity | 15 min / 1 h | 3 Info |
| Failed connections (user) | `connection_failed_user_error` | Dynamic, Total, Medium | 5 min / 15 min | 2 Warning |
| Failed connections (system) | `connection_failed` | Total > 10 | 1 min / 5 min | 2 Warning |
| Anomalous connection rate | `connection_successful` | Dynamic, Low sensitivity, > or < | 5 min / 15 min | 2 Warning |

**Hyperscale-specific additions I'd make:**

| Alert | Metric/source | Why |
|---|---|---|
| Log IO pinned | `log_write_percent` avg > 90 over 15 min | Your writes are governed; a replica or page server may be lagging |
| Replication lag | `replication_lag_seconds` | Geo-secondary falling behind → RPO risk |
| Storage growth rate | `allocated_data_storage` week-over-week delta | Cost surprise early warning |
| Availability drop | `availability` < 100 | Not emitted on serverless |

CLI example:

```bash
ag=$(az monitor action-group create -g $rg -n ag-hslab \
      --short-name hslab \
      --action email evanmail evan.pappas@outlook.com \
      --query id -o tsv)

az monitor metrics alert create \
  -g $rg -n "hs-cpu-high" \
  --scopes "$dbid" \
  --condition "avg cpu_percent > 90" \
  --window-size 10m --evaluation-frequency 1m \
  --severity 2 --action "$ag" \
  --description "Hyperscale CPU above 90% for 10 minutes"

az monitor metrics alert create \
  -g $rg -n "hs-log-governed" \
  --scopes "$dbid" \
  --condition "avg log_write_percent > 90" \
  --window-size 15m --evaluation-frequency 5m \
  --severity 2 --action "$ag"
```

Notes on behaviour:
- Metric alerts are **stateful** by default — they fire once and stay fired until resolved.
- **Dynamic thresholds** need historical data to learn a baseline; they won't fire for a while after creation.
- Scope can be a single database, an elastic pool, a resource group, or all databases in a subscription/region — use the broad scopes to avoid maintaining per-database rules.

---

## 11. Performance tuning for Hyperscale

Start with normal SQL Server tuning: indexes, statistics, plan quality, parameter sniffing, blocking. Then add these Hyperscale-specific angles.

### 11a. Reduced log rate waits — the #1 Hyperscale-specific issue

The platform governs your log generation rate to keep page servers and replicas recoverable. Ceilings:

| Configuration | Max log rate |
|---|---|
| Single DB, premium-series / MO premium-series | **150 MiB/s** |
| Single DB, standard-series (Gen5) | **100 MiB/s** |
| Elastic pool, premium-series / MO premium-series | **150 MiB/s per pool** |
| Elastic pool, other hardware | **125 MiB/s per pool** |

When something downstream is behind, the primary gets throttled and you see these waits in `sys.dm_os_wait_stats`:

| Wait type | Meaning |
|---|---|
| `RBIO_RG_STORAGE` | A **page server** is behind consuming log |
| `RBIO_RG_STORAGE_CHECKPOINT` | Page server behind due to slow checkpoint |
| `RBIO_RG_DESTAGE` / `RBIO_RG_LOCALDESTAGE` | **Log service / long-term log storage** is behind |
| `RBIO_RG_REPLICA` | An **HA or named replica** is behind |
| `RBIO_RG_GEOREPLICA` | The **geo-secondary** is behind |
| `RBIO_RG_MIGRATION_TARGET` | Reverse-migration target is behind |

Diagnose with:
```sql
SELECT * FROM sys.dm_hs_database_log_rate(DB_ID());
```
It tells you *which* replica is lagging and how much unapplied log exists.

**Fixes**
- `RBIO_RG_REPLICA` → the lagging replica is undersized. Raise the named replica's vCores toward the primary's.
- `RBIO_RG_GEOREPLICA` → raise the geo-secondary's SLO.
- `RBIO_RG_STORAGE` → usually a pure write-throughput ceiling. Batch writes, compress data, spread bulk loads out, reduce index maintenance frequency.
- Check the ceiling for your SLO: `SELECT primary_max_log_rate FROM sys.dm_user_db_resource_governance;`

### 11b. Page server reads vs local cache

Reads are served in this order: **buffer pool (memory) → RBPEX (local SSD) → page server (remote)**. Only the third is slow.

`PAGEIOLATCH_*` waits on a Hyperscale primary include *both* the network fetch time from the page server **and** any time the page server needs to catch up to the requested LSN. So high `PAGEIOLATCH_SH` can mean "cold cache" or "log apply lag" — check `sys.dm_hs_database_log_rate()` to tell them apart.

**Reduce page server reads by:**
- Adding indexes so scans become seeks (fewer pages touched).
- Data compression (row/page/columnstore) — more rows per page means a bigger effective cache.
- Increasing vCores — RBPEX size scales with compute size.
- Choosing memory-optimized premium-series (10.2 GB/vCore) for large working sets.
- Reducing over-fetching: `SELECT` only needed columns, avoid `SELECT *` on wide tables.

Find the offenders using `total_page_server_reads` in `sys.dm_exec_query_stats` or `avg_page_server_io_reads` in Query Store (§9d/§9e), and `ActualPageServerReads` in actual execution plans.

### 11c. Reading `sys.dm_io_virtual_file_stats` correctly in Hyperscale

This trips people up. Rules:

| Rows | Meaning |
|---|---|
| `database_id = 0` | **Local SSD (RBPEX) cache** on this compute replica |
| `database_id = DB_ID()`, `file_id = 2` | **Transaction log** |
| `database_id = DB_ID()`, `file_id ≠ 2` | **Page servers** (usually one row per page server; large files may span several) |

Caveats:
- **Local SSD reads/writes are counted in 8 KB units**, so IO *counts* against `database_id = 0` look inflated vs what the engine actually issued (a 4 MB read-ahead shows as ~512 IOs).
- **Writes against page server rows are simulated.** Compute replicas never write to page servers — the log service does. Ignore write IOPS/latency on those rows.
- **On secondary replicas, log IO accounting is meaningless** — log isn't hardened there; it's hardened in the log service.

RBPEX hit ratio = aggregated reads from local SSD ÷ aggregated reads from all other data files. Available directly as the `RBPEX cache hit ratio` / `RBPEX cache hit ratio base` performance counters.

### 11d. What `Data IO percentage` actually means here

In a non-Hyperscale database, `avg_data_io_percent` / **Data IO Percentage** reflects data file IO against the governance limit. **In Hyperscale it only covers local SSD cache IO and `tempdb`.** Page server IO is *not* in this metric or in `sys.dm_db_resource_stats`.

So: 100% Data IO in Hyperscale means local SSD IOPS governance is throttling you → tune the workload to do less IO, or scale up for a higher Max Data IOPS limit. To see page server IO you must use `sys.dm_io_virtual_file_stats()`.

### 11e. Other tuning levers

- **Automatic tuning** — enable `CREATE INDEX`, `DROP INDEX`, `FORCE LAST GOOD PLAN` at the server or database level. Portal → **Intelligent Performance → Automatic tuning**.
- **Maintenance window** — pick one matching your workload so planned maintenance reconfigurations don't hit peak.
- **Offload reads to named replicas** — the biggest single lever for HTAP. Move Power BI, reporting and analytics off the primary entirely.
- **Retry logic** — treat transient errors as normal. Most reconfiguration events finish in <10 seconds.
- **Avoid huge transactions** — the active log portion is capped at 1 TB, and long transactions block it from being truncated. Watch CDC lag for the same reason.

---

## 12. Backup, restore, HA and DR

### How backups work

- No full/differential/log backup chain. Instead: **storage snapshots of data files** on a per-file cadence, plus the raw transaction log retained for the retention period.
- Backup is effectively **continuous**; restore = revert to snapshots + replay log to your point in time.
- **Zero compute impact.** Backups never touch your replicas.
- Retention: default **7 days**, configurable **1–35 days**, plus **long-term retention (LTR)** up to 10 years (GA since Sept 2023).

```bash
# short-term retention
az sql db str-policy set -g $rg -s $srv -n $db --retention-days 14

# long-term retention: weekly for 12 weeks, monthly 12 months, yearly 5 years (week 1)
az sql db ltr-policy set -g $rg -s $srv -n $db \
  --weekly-retention P12W --monthly-retention P12M --yearly-retention P5Y --week-of-year 1
```

### RPO / RTO

| Scenario | RPO | RTO |
|---|---|---|
| Point-in-time restore, same region | **0** | usually **< 60 min**, regardless of size |
| PITR after a recent storage-redundancy change | 0 | size-of-data — much slower |
| Geo-restore | depends on geo-replication lag | **size-of-data** — parallel per file, so driven by the *largest file*, not total size. Much faster to the paired region |
| HA failover with ≥1 HA replica | 0 | seconds |
| HA failover with 0 HA replicas | 0 | a minute or two + cold cache |

### Point-in-time restore

```bash
# --time format is "YYYY-MM-DDTHH:MM:SS" (UTC, no trailing Z)
az sql db restore -g $rg -s $srv -n $db \
  --dest-name ${db}-restored \
  --time "2026-08-01T14:30:00"

# restore a deleted database instead
az sql db restore -g $rg -s $srv -n $db \
  --dest-name ${db}-undeleted --deleted-time "2026-08-01T09:12:44"
```

`--time` must be ≥ the database's `earliestRestoreDate`:

```bash
az sql db show -g $rg -s $srv -n $db --query earliestRestoreDate -o tsv
```

Portal: database → **Restore** → pick a point in time → new database name.

### Geo-restore (different region)

1. Create a logical server in the target region, **owned by the same subscription** as the source server.
2. Find the geo-backup ID, then restore. `geo-backup restore` **creates** the destination database — don't pre-create it.

```bash
# 1. secondary server in the target region
az sql server create -n ${srv}-dr -g $rg -l westus3 \
  --admin-user $login --admin-password "$password"

# 2. find the geo-backup (query the SOURCE server)
gbid=$(az sql db geo-backup show -g $rg -s $srv -d $db --query id -o tsv)
# or list them all:  az sql db geo-backup list -g $rg -s $srv -o table

# 3. restore into the target server
az sql db geo-backup restore \
  --resource-group $rg \
  --dest-server ${srv}-dr \
  --dest-database ${db}-georestored \
  --geo-backup-id "$gbid" \
  --edition Hyperscale --family Gen5 --capacity 2 --ha-replicas 1
```

Requires geo-redundant (RA-GRS) or geo-zone-redundant (RA-GZRS) storage. **Geo-restore is disabled the moment a database uses locally-redundant or zone-redundant storage.**

### Changing storage redundancy or zone redundancy after the fact

You can't modify these in place. Options:
1. **Active geo-replication** — create a geo-replica with the desired settings, then fail over. Least downtime.
2. **Database copy** — `az sql db copy` with new settings.
3. **Point-in-time restore** into a new database with new settings.

Any of these becomes a **size-of-data operation** if the target region or storage redundancy differs from the source.

```bash
az sql db copy -g $rg -s $srv -n $db \
  --dest-name ${db}-zr --dest-server $srv --dest-resource-group $rg \
  --zone-redundant true --backup-storage-redundancy Zone --ha-replicas 1
```

### Zone redundancy

- Spans 2 or 3 availability zones (Azure picks; both give the same SLA).
- **Requires ≥1 HA replica AND zone-redundant or geo-zone-redundant backup storage.**
- Creation-time only for the database. Supported for standalone databases *and* Hyperscale elastic pools.
- When any database on a logical server is zone-redundant, the server's `master` is asynchronously made zone-redundant too — so logins and firewall rules survive a zone outage.
- Enabling it during a **migration** to Hyperscale is only possible via CLI/PowerShell/REST, not the portal:

```bash
az sql db update -g $rg -s $srv -n $db --edition Hyperscale --zone-redundant true
```

### Geo-replication and failover groups

Both supported. Use **failover groups** for applications — you get a stable read-write and read-only listener that survives failover without connection string changes.

```bash
az sql failover-group create -g $rg -s $srv -n fog-hslab \
  --partner-server ${srv}-dr --add-db $db \
  --failover-policy Automatic --grace-period 1
```

### Testing failover

```powershell
Invoke-AzSqlDatabaseFailover -ResourceGroupName $rg -ServerName $srv -DatabaseName $db
```
Portal: **Settings → Maintenance → Restart**.

Limits: **one failover call per 15 minutes** per database/pool. And the failover command is **not available for readable secondary replicas** of Hyperscale databases.

### Backup facts worth memorising

- You cannot download a Hyperscale backup or restore it to SQL Server / a VM. The storage format is different and you have no access to the files. To extract data, use ADF/Databricks/SSIS/BCP.
- You cannot restore across the Hyperscale boundary: non-Hyperscale backup → Hyperscale, or Hyperscale → non-Hyperscale, are both unsupported. (Exception: pre-migration backups of a database that was *converted* to Hyperscale can be restored to a non-Hyperscale tier, via command line, within the source retention period.)
- Databases created before 4 May 2022 were only charged for backups if retention > 7 days. Everything newer is charged on consumption.

---

## 13. Migration in and out

### Into Hyperscale from Azure SQL Database

Portal, CLI, PowerShell, or T-SQL. Duration = time to copy data (proportional to size) + time to replay changes made during the copy (shorter if you migrate during low write activity).

```bash
az sql db update -g $rg -s $srv -n $db \
  --edition Hyperscale --family Gen5 --capacity 4
```

You can control the **cutover**: automatic (as soon as ready) or manual (you trigger it). Actual downtime at cutover is generally **under a minute**. Billing switches to Hyperscale rates only after cutover completes.

> Blocked if the database contains In-Memory OLTP objects. Drop memory-optimized tables and dependencies first (durable and non-durable memory-optimized tables must become disk tables).

### From SQL Server / other platforms

- Azure Database Migration Service covers most scenarios (SQL Server, Oracle, MySQL, PostgreSQL, DB2, Aurora).
- Transactional replication for minimal-downtime migration up to a few TB.
- For 10+ TB, use ADF / Spark / bulk movement.
- `BULK INSERT` / `OPENROWSET` can read directly from Azure Blob Storage. PolyBase is not available in Azure SQL Database.
- Ingest ceiling is ~150 MiB/s, but real throughput also depends on network, source read speed, and load type.
- Simple and bulk-logged recovery models don't exist here — full recovery is required.

### Out of Hyperscale (reverse migration)

- Only possible if you **migrated in** from another Azure SQL Database tier, and only **within 45 days** of that migration.
- Target must be **General Purpose**. To reach Business Critical, reverse-migrate to GP first, then change tier.
- It's a size-of-data operation.
- **Databases originally created as Hyperscale can never be moved to another service tier.** Plan accordingly.

---

## 14. Limitations and gotchas

| Limitation | Detail / workaround |
|---|---|
| **No `DBCC CHECKDB` / `CHECKFILEGROUP`** | Use `DBCC CHECKTABLE ('TableName') WITH TABLOCK`. Platform handles data integrity at the storage layer |
| **No In-Memory OLTP tables** | Memory-optimized table *types*, table variables and natively compiled modules are supported; durable/non-durable memory-optimized **tables** are not |
| **Shrink blocked when TDE is disabled** | Enable TDE (it's on by default) |
| **Storage redundancy is creation-only** | Fix via geo-replication, database copy, or PITR |
| **Zone redundancy is creation-only** | Same workarounds; needs ≥1 HA replica + ZRS/GZRS |
| **Can't leave Hyperscale** unless you migrated in within 45 days | Target is General Purpose only |
| **No restore across the Hyperscale boundary** | Neither direction |
| **Active log capped at 1 TB** | Avoid long/large transactions; watch CDC lag |
| **No compute pause** | Provisioned can't pause. Scale down or use serverless |
| **Max DB 128 TB** (100 TB in elastic pools) | |
| **No filegroups / file management** | Everything in `PRIMARY`, autogrown in 10 GB increments |
| **No hard cap on data growth** | Alert on `allocated_data_storage` instead |
| **Azure Hybrid Benefit not available** for new HS databases | Legacy provisioned single DBs created before 15 Dec 2023 keep it until Dec 2026 |
| **Elastic Jobs**: HS can't be the *Job* database | HS databases can be job *targets* |
| **Data Sync**: HS can't be Hub or Sync Metadata DB | HS can be a member database |
| **Serverless is Gen5-only** | Premium-series and MO premium-series are provisioned-only |
| **Premium-series hardware in limited regions** | Check region availability before designing |
| **Geo-replica**: one only, no PITR on it, no chaining | Multiple geo-replicas is preview |
| **`sys.databases` unreliable for named replicas** | Use `DATABASEPROPERTYEX()` |
| **Failover command unavailable on HS readable secondaries** | |
| **`availability` metric not supported on serverless** | Always reports 100% |
| **160/192 vCore options are preview** | |
| **MPP/parallel ingest nodes** | Hyperscale is SMP, not MPP. Scale out reads only |
| **No PolyBase** | Use ADF or `BULK INSERT` from blob |

---

## 15. Ops runbook — quick reference

**Daily**
- Glance at portal Overview metrics: CPU, Log IO, Data IO, Sessions.
- Check fired alerts.

**Weekly**
- Storage growth trend (`allocated_data_storage`) — is the cost curve what you expected?
- Query Performance Insight top-25 by CPU and by Data IO; compare with last week.
- Any `RBIO_RG_*` waits accumulating? → `sys.dm_hs_database_log_rate()`.
- Review automatic tuning recommendations.

**Monthly**
- Cost analysis: compute per replica vs data storage vs backup storage.
- Are all HA/named replicas still earning their cost?
- Is retention still right? (Every day of retention costs money.)
- Right-size: `sys.resource_stats` p95 CPU over 30 days.

**Quarterly**
- DR drill: geo-restore or failover group failover to the secondary region. Time it.
- Review maintenance window against workload schedule.
- Re-check region availability if you want premium-series hardware.

**Command cheat sheet**

```bash
# state
az sql db show -g $rg -s $srv -n $db -o yaml
az sql db op list -g $rg -s $srv -d $db -o table
az sql db replica list-links -g $rg -s $srv -n $db -o table

# scale
az sql db update -g $rg -s $srv -n $db --capacity 8
az sql db update -g $rg -s $srv -n $db --ha-replicas 2

# replicas
az sql db replica create -g $rg -s $srv -n $db --secondary-type named \
   --partner-database ${db}-rpt --partner-server $srv --service-objective HS_Gen5_4
az sql db delete -g $rg -s $srv -n ${db}-rpt

# backup
az sql db str-policy show -g $rg -s $srv -n $db
az sql db restore -g $rg -s $srv -n $db --dest-name ${db}-pitr --time "YYYY-MM-DDTHH:MM:SS"

# teardown the whole lab
az group delete -n $rg --yes --no-wait
```

**T-SQL cheat sheet**

```sql
sys.dm_hs_database_replicas(DB_ID())      -- replica inventory
sys.dm_hs_database_log_rate(DB_ID())      -- why am I throttled
sys.dm_user_db_resource_governance        -- primary_max_log_rate, limits
sys.dm_io_virtual_file_stats(0, NULL)     -- local SSD/RBPEX IO
sys.dm_db_resource_stats                  -- 15-sec resource usage, ~1h
sys.resource_stats                        -- 5-min, 14 days (from master)
sys.dm_exec_requests                      -- .page_server_reads
sys.dm_exec_query_stats                   -- .total_page_server_reads
sys.query_store_runtime_stats             -- .avg_page_server_io_reads
sys.dm_os_wait_stats                      -- RBIO_RG_*, PAGEIOLATCH_*
sys.dm_os_performance_counters            -- 'RBPEX cache hit ratio'
```

---

## 16. Study plan

**Week 1 — build it**
- §1–§3 reading. Then LAB 1 twice: once in the portal, once with CLI. Deliberately create one with `--backup-storage-redundancy Local` and observe that geo-restore disappears.
- LAB 2: load ~10 GB into `dbo.BigFact`. Watch files grow in 10 GB steps.

**Week 2 — scale it**
- LAB 3: add 2 HA replicas, connect with `ApplicationIntent=ReadOnly`, verify with `sys.dm_hs_database_replicas`.
- Create a named replica at half the primary's vCores. Run a heavy write on the primary and watch `RBIO_RG_REPLICA` appear in `sys.dm_os_wait_stats`. Then resize the replica up and watch it go away. **This one exercise teaches the most.**
- LAB 4: scale 2 → 8 vCores while a query workload runs. Time it. Confirm the DB stays online.

**Week 3 — see it**
- Wire diagnostic settings to Log Analytics. Run every KQL query in §9c against real data.
- Build the alert set from §10.
- Run the page-server-read DMV queries. Drop an index, re-run, compare `total_page_server_reads`.

**Week 4 — break it and fix it**
- PITR to 10 minutes ago. Time it.
- Geo-restore to a second region. Time it. Note it's size-of-data.
- Set up a failover group and fail over.
- `Invoke-AzSqlDatabaseFailover` and observe reconnection behaviour with and without an HA replica.

**Then:** delete the resource group. `az group delete -n rg-hslab --yes`. Remember to drop retention to 1 day first if you had long retention configured.

---

## 17. Sources

All Microsoft Learn, retrieved August 2026:

- [What is the Hyperscale service tier?](https://learn.microsoft.com/en-us/azure/azure-sql/database/service-tier-hyperscale?view=azuresql)
- [Hyperscale distributed functions architecture](https://learn.microsoft.com/en-us/azure/azure-sql/database/hyperscale-architecture?view=azuresql)
- [Quickstart: Create a Hyperscale database](https://learn.microsoft.com/en-us/azure/azure-sql/database/hyperscale-database-create-quickstart?view=azuresql)
- [How to manage a Hyperscale database](https://learn.microsoft.com/en-us/azure/azure-sql/database/manage-hyperscale-database?view=azuresql)
- [Hyperscale secondary replicas](https://learn.microsoft.com/en-us/azure/azure-sql/database/service-tier-hyperscale-replicas?view=azuresql)
- [Configure and manage Hyperscale named replicas](https://learn.microsoft.com/en-us/azure/azure-sql/database/hyperscale-named-replica-configure?view=azuresql)
- [Performance diagnostics in Hyperscale](https://learn.microsoft.com/en-us/azure/azure-sql/database/hyperscale-performance-diagnostics?view=azuresql)
- [Automated backups for Hyperscale databases](https://learn.microsoft.com/en-us/azure/azure-sql/database/hyperscale-automated-backups-overview?view=azuresql)
- [Availability through local and zone redundancy](https://learn.microsoft.com/en-us/azure/azure-sql/database/high-availability-sla-local-zone-redundancy?view=azuresql)
- [Monitoring Azure SQL Database with metrics and alerts](https://learn.microsoft.com/en-us/azure/azure-sql/database/monitoring-metrics-alerts?view=azuresql)
- [Monitoring and performance tuning](https://learn.microsoft.com/en-us/azure/azure-sql/database/monitor-tune-overview?view=azuresql)
- [Azure SQL Database Hyperscale FAQ](https://learn.microsoft.com/en-us/azure/azure-sql/database/service-tier-hyperscale-frequently-asked-questions-faq?view=azuresql)
- [Single database vCore resource limits](https://learn.microsoft.com/en-us/azure/azure-sql/database/resource-limits-vcore-single-databases?view=azuresql)
- [Hyperscale elastic pools overview](https://learn.microsoft.com/en-us/azure/azure-sql/database/hyperscale-elastic-pool-overview?view=azuresql)
- [sys.dm_hs_database_log_rate](https://learn.microsoft.com/en-us/sql/relational-databases/system-functions/sys-dm-hs-database-log-rate)
- [Monitor Azure SQL workloads with database watcher](https://learn.microsoft.com/en-us/azure/azure-sql/database-watcher-overview)
