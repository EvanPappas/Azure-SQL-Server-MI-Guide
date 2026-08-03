# Azure SQL Managed Instance — Complete Guide

**Infrastructure-as-code first.** Everything here has a matching runnable file in this folder.
Written August 2026 against current Microsoft Learn documentation.

| Section | Runnable files |
|---|---|
| [1. What MI is](#1-what-sql-mi-actually-is) | — |
| [2. Architecture](#2-architecture-you-must-understand-this-before-deploying) | — |
| [3. Service tiers & sizing](#3-service-tiers-hardware-and-sizing) | — |
| [4. Networking](#4-networking--the-part-that-blocks-most-first-deployments) | `infra/modules/network.bicep` |
| [5. Deploying](#5-deploying-with-bicep) | `infra/main.bicep`, `scripts/deploy.sh` |
| [6. Monitoring](#6-monitoring) | `infra/modules/monitoring.bicep`, `monitoring/*.kql`, `monitoring/*.sql` |
| [7. Performance tuning](#7-performance-tuning-and-optimization) | `monitoring/tsql-health-checks.sql` |
| [8. HA / DR / backup](#8-ha-dr-and-backups) | `hadr/failover-group.bicep`, `hadr/backup-and-restore.sh` |
| [9. Security](#9-security-and-governance) | `security/security-hardening.sql`, `security/security-config.sh` |
| [10. Day-2 management](#10-day-2-management) | `scripts/day2-operations.sh` |
| [11. Learning path](#11-suggested-learning-path) | — |

---

## 1. What SQL MI actually is

SQL Managed Instance is a **single-tenant PaaS deployment of the SQL Server database engine**, placed inside *your* virtual network, with near-100% surface-area compatibility with SQL Server Enterprise Edition.

Think of it as: the engine and features of SQL Server, the operational model of PaaS.

### The three-way choice

| | **SQL Database** | **SQL Managed Instance** | **SQL Server on Azure VM** |
|---|---|---|---|
| Unit of deployment | A single database or elastic pool | A whole *instance* (many DBs) | A whole VM |
| Instance-scoped features | ✗ No SQL Agent, no cross-DB queries, no CLR, no Service Broker | ✓ SQL Agent, cross-DB queries, linked servers, CLR, Service Broker, DB Mail | ✓ Everything |
| Network placement | Public endpoint + private endpoint | **VNet-local by default** | Your VNet |
| OS / instance patching | Microsoft | Microsoft | You |
| `RESTORE FROM URL` of native `.bak` | ✗ | ✓ | ✓ |
| Max storage | 128 TB (Hyperscale) | 32 TB (Next-gen GP) | Disk-limited |
| Typical use | New cloud-native apps | **Lift-and-shift of on-prem SQL Server** | You need OS access or an unsupported feature |

**Rule of thumb:** if you're migrating an existing SQL Server instance and you use SQL Agent jobs, linked servers, cross-database queries, or CLR, MI is your target. If you need >32 TB or extreme read-scale, look at SQL Database Hyperscale instead.

### What MI still doesn't give you

- No OS / filesystem access, no RDP/SSH, no `xp_cmdshell` to the host
- No FILESTREAM / FileTable, no PolyBase
- Database Mail on port 25 to external relays is blocked for most subscription types (use 587)
- Not every T-SQL statement is identical — see the [T-SQL differences doc](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/transact-sql-tsql-differences-sql-server?view=azuresql)

---

## 2. Architecture (you must understand this before deploying)

### Control plane vs data plane

- **Data plane** — the SQL engine VMs, deployed *inside your subnet*. They consume your IP addresses. They talk out to Azure Storage, Microsoft Entra ID, and telemetry services.
- **Control plane** — Microsoft-operated automated agents that deploy, patch, and maintain the instance. All communication is certificate-signed and verified against CRLs. You cannot access these hosts.

This split is why the subnet has mandatory NSG rules and routes: if control-plane traffic can't reach the nodes, your instance goes into a failed/unavailable state — even though your queries might still work for a while.

### Virtual cluster

An instance doesn't live alone. It lives in a **virtual cluster** — a set of isolated VMs bound to *one subnet*. One virtual cluster can host several instances. A cluster contains one or more **VM groups**, grouped by identical hardware generation + maintenance window.

Consequences you will hit in practice:

1. Changing hardware generation or maintenance window **creates a new VM group** → consumes 8 more IPs permanently and takes hours.
2. The virtual cluster survives deleting the last instance for a while — you can't delete the subnet immediately.
3. `dns_zone` is generated per cluster. A DR secondary must share the primary's zone ID (handled by `dnsZonePartner`).

### The three endpoint types

| Endpoint | FQDN shape | Port | Connection type | Carries replication traffic? |
|---|---|---|---|---|
| **VNet-local** (default) | `<mi>.<dnszone>.database.windows.net` | 1433 | Proxy *or* Redirect | ✓ |
| **Public** | `<mi>.public.<dnszone>.database.windows.net` | **3342** | Always Proxy | ✗ |
| **Private endpoint** | same FQDN (configurable) | 1433 | Always Proxy | ✗ |

Notes that matter:

- **Always connect by FQDN, never by IP.** The VNet-local IP can change (it's an internal load balancer front-end); connecting by IP to a private endpoint isn't supported at all.
- **Redirect** connection type gives lower latency and higher throughput (client talks straight to the node after an initial handshake on 1433) but needs ports **11000–11999** open from client to subnet. **Proxy** only needs 1433 but every packet goes through the gateway. Use Redirect inside the VNet, Proxy from on-prem.
- Failover groups and the Managed Instance link **only work over the VNet-local endpoint**. Public and private endpoints are client-traffic only.

### Automatic connectivity tests (don't panic about these)

The service runs an internal probe every 10 seconds that deliberately attempts a login with a known-bad credential named `AzureSQLConnectivityChecker`. You will see failed-login entries in audit logs, XEvents and the SQL error log. This is expected — filter it out of your alerting.

---

## 3. Service tiers, hardware, and sizing

### Hardware generations

| | **Standard-series (Gen5)** | **Premium-series** | **Memory optimized premium-series** |
|---|---|---|---|
| CPU | Broadwell / Skylake / Cascade Lake | Ice Lake 2.8 GHz | Ice Lake 2.8 GHz |
| vCores | 4–80 | 4–128 | 4–128 |
| Memory ratio | 5.1 GB/vCore (max 408 GB) | 7 GB/vCore (max 560 GB) | 13.6 GB/vCore (max 870.4 GB) |
| SKU name (GP / BC) | `GP_Gen5` / `BC_Gen5` | `GP_G8IM` / `BC_G8IM` | `GP_G8IH` / `BC_G8IH` |

Premium-series memory-optimized isn't available in every region — check [region availability](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/region-availability?view=azuresql) before you plan on it.

### The three tiers

| | **General Purpose (classic)** | **Next-gen General Purpose** | **Business Critical** |
|---|---|---|---|
| Storage backing | Azure Premium page blobs (remote) | **Elastic SAN** (remote) | **Local SSD** + 4 replicas (Always On AG) |
| Max storage | 16 TB | **32 TB** | 4 TB (Gen5) / up to 16 TB (premium-series, major regions) |
| Max databases | 100 | **500** | 100 |
| IOPS | Per *file*, by file size (500 → 7,500) | Instance-wide pool: 3 IOPS per GB reserved, min 300, extra purchasable | 4,000 IOPS/vCore |
| Throughput | Per file, 100–250 MiB/s | `IOPS / 30` MB/s, min 75 MB/s, capped per vCore | Unlimited (local SSD) |
| `tempdb` | Local SSD | Local SSD | Shares local SSD with data/log |
| Read-only replica | ✗ | ✗ | ✓ (free — `ApplicationIntent=ReadOnly`) |
| In-Memory OLTP | ✗ | ✗ | ✓ |
| Zone redundancy | ✓ | **✗ not supported** | ✓ |
| Failover | Reattach storage to a new node (~seconds–minutes) | Same | AG failover (fastest) |

**Next-gen GP is the default answer for new instances.** Same baseline price as classic GP, better storage performance, and the per-file IOPS trap disappears — performance quota is pooled across the whole instance, so you no longer have to artificially grow small files to get IOPS.

The one reason to *not* pick Next-gen GP: you need **zone redundancy** on a GP-priced instance. That's currently unavailable.

### Next-gen GP IOPS / throughput caps

| vCores | Max IOPS | Max throughput (MB/s) |
|---|---|---|
| 4 | 6,400 | 145 |
| 8 | 12,800 | 290 |
| 16 | 25,600 | 600 |
| 24 | 38,400 | 730 |
| 32 | 51,200 | 865 |
| 40 | 64,000 | 1,152 |
| 56–128 | 80,000 | 1,200 |

Throughput = IOPS ÷ 30, capped by the row above. A 4-vCore instance hits its 145 MB/s cap at 4,350 IOPS — buying IOPS past that gets you more operations but no more bandwidth. **To raise throughput, add vCores.**

### Classic GP: the per-file IOPS table (memorize this if you run classic GP)

| File size | ≤129 GiB | ≤513 GiB | ≤1025 GiB | ≤2049 GiB | >2049 GiB |
|---|---|---|---|---|---|
| IOPS per file | 500 | 2,300 | 5,000 | 7,500 | 7,500 |
| Throughput per file | 100 MiB/s | 150 MiB/s | 200 MiB/s | 250 MiB/s | 250 MiB/s |

This is *the* classic-GP performance gotcha: a 100 GB data file is capped at 500 IOPS no matter how many vCores you bought. The standard fix is to pre-grow files past a threshold, or split a database across more files. Next-gen GP removes this entirely.

### Flexible memory

By default memory is a fixed function of vCores. **Flexible memory** lets you move memory independently (up to 49 configurations per instance via the portal slider, `--memory` in CLI, `memorySizeInGB` in Bicep). Currently available to **locally redundant instances on premium-series hardware**. Use it when your workload is memory-hungry but not CPU-hungry — cheaper than buying vCores you won't use.

### Storage sizing rules

- Must be a multiple of **32 GB**
- **You are billed for reserved storage, not used storage**
- Backups are billed separately (a free allowance equal to your max data size, then pay-as-you-go)
- `tempdb` is on local SSD and included in the vCore price on GP; on BC it shares the instance storage

---

## 4. Networking — the part that blocks most first deployments

If a deployment fails, it is almost always networking. Work through this list in order.

### 4.1 Subnet requirements (all mandatory)

1. **Dedicated subnet** — only MI resources. Cannot be a gateway subnet.
2. **Delegated** to `Microsoft.Sql/managedInstances`.
3. **NSG attached** — the service injects its own mandatory rules.
4. **Route table attached** — the service injects its own mandatory routes.
5. **At least 32 addresses (/27 minimum)** — but see the sizing formula below; /27 is almost always too small.
6. Not IPv6 dual-stack. No VNet encryption. No NAT Gateway. No Microsoft peering on a connected ExpressRoute circuit.

### 4.2 Subnet size — do this calculation properly, you cannot change it later

> **You cannot resize a subnet range once resources exist in it.** Over-provision.

```
IPs needed = 5 + (gp × 4) + (bc × 10) + (bc_zr × 2) + (vmg × 8)
```

- `5` — reserved by Azure
- `4` per General Purpose instance (2 running + 2 for a future scale operation)
- `10` per Business Critical instance (5 running + 5 for a future scale operation)
- `+2` per zone-redundant BC instance
- `8` per VM group (a VM group = one unique hardware-gen + maintenance-window combination)

**Example:** 3 GP + 2 BC, same hardware, same maintenance window, no ZR
→ `5 + 12 + 20 + 0 + 8 = 45` → next power of two is 64 → **/26**

**Example:** 4 GP + 3 BC across two VM groups (dev on Standard-series/default window, prod on Premium-series/weekend window), 2 of the BC zone-redundant
→ `5 + 16 + 30 + 2 + 16 = 69` → **/25**

My recommendation for a learning/lab subnet: **/26 minimum**, **/24 for anything production-shaped**.

### 4.3 Service-aided subnet configuration

When you delegate the subnet, Azure attaches a **network intent policy**. It injects rules/routes and then *validates every future change* to the NSG or route table — if your change would break management connectivity, the change is rejected with an error.

Mandatory (prefix `Microsoft.Sql-managedInstances_UseOnly_mi-`):

| Kind | Name | Purpose |
|---|---|---|
| NSG inbound | `..._mi-healthprobe-in` | Load balancer health probes → nodes |
| NSG inbound | `..._mi-internal-in` | Node-to-node management |
| NSG outbound | `..._mi-internal-out` | Node-to-node management |
| Route | `..._mi-subnet-<range>-to-vnetlocal` | Nodes can always reach each other |

Optional (prefix `..._mi-optional-`) — outbound HTTPS to Azure, routes to `AzureCloud.<region>` and the geo-paired region. **These are being retired in a future service update.** Plan to replace them with your own explicit rules.

Three rules of engagement:

1. **One NSG and one route table per delegated subnet.** Never share them across MI subnets — the auto-generated rules reference specific subnet prefixes and will collide. Sharing across peered VNets *will* break connectivity and management operations.
2. **Never depend on a service-managed rule.** Write your own explicit rules for your own purposes. Microsoft can change theirs.
3. **Never use the `Microsoft.Sql-managedInstances_UseOnly_mi-` prefix** for your own rules — service updates delete everything with that prefix and only recreate the mandatory ones.

### 4.4 The Bicep idempotency trap

If you deploy the NSG and route table with Bicep/ARM using a full-resource declaration, your second deployment will **wipe the service-injected rules** — because ARM treats the `securityRules` / `routes` array as the desired complete state. The deployment either fails or the instance breaks.

Two ways out (both used in `infra/modules/network.bicep`):

- **Preferred:** declare NSG rules and routes as *child resources* (`Microsoft.Network/networkSecurityGroups/securityRules` and `.../routeTables/routes`) rather than inline arrays. Child-resource declarations are additive and leave the service's own entries untouched.
- **Alternative:** declare the NSG/RT only on first deploy, then manage rules out-of-band.

### 4.5 DNS — the silent killer

If the VNet uses a **custom DNS server**, it must be able to resolve **public** DNS records. And these zones must **not** be overridden by a private DNS zone or custom server:

```
windows.net              database.windows.net      core.windows.net
blob.core.windows.net    table.core.windows.net    queue.core.windows.net
management.core.windows.net   monitoring.core.windows.net
graph.windows.net        login.microsoftonline.com login.windows.net
servicebus.windows.net   vault.azure.net
```

Override any of these and the instance fails to deploy or silently becomes unavailable. Private *endpoints* to resources in those domains are fine — private endpoint DNS doesn't make you authoritative for the whole zone.

Also: **don't block `AzurePlatformDNS`** with a service tag rule. MI supports custom DNS inside the engine but depends on Azure DNS for platform operations. (There's a built-in fallback: if custom DNS doesn't answer in 1–2 s, MI retries against Azure DNS.)

### 4.6 Azure Policy exclusions

If you use deny-effect policies over the subscription, exclude these or MI can't manage its internals:

- `Microsoft.Network/serviceEndpointPolicies` where the name starts with `_e41f87a2_`
- All `Microsoft.Network/networkIntentPolicies`
- All `Microsoft.Network/virtualNetworks/subnets/contextualServiceEndpointPolicies`

Also be careful with **resource locks** on the VNet, its resource group, or the subscription — they intermittently break MI maintenance operations.

### 4.7 Connecting from outside the VNet

| Scenario | Approach |
|---|---|
| App in the same VNet | VNet-local endpoint, Redirect connection type |
| App in a peered VNet (same region) | VNet peering + VNet-local endpoint |
| App in another region | Global peering (only if the subnet was created after 2020-09-09) or a private endpoint |
| On-premises | ExpressRoute private peering / S2S VPN → VNet-local endpoint, Proxy connection type |
| Ad-hoc admin from your laptop | Jumpbox VM in the VNet, or Azure Bastion, or Point-to-Site VPN |
| Genuinely public access | Public endpoint on **port 3342** + NSG allow-list — treat as a last resort |

---

## 5. Deploying with Bicep

### 5.1 File layout in this repo

```
infra/
  main.bicep                    ← orchestrator (subscription scope)
  main.bicepparam               ← your values
  modules/
    network.bicep               ← VNet, delegated subnet, NSG, route table
    monitoring.bicep            ← Log Analytics workspace, action group, metric alerts
    managed-instance.bicep      ← the instance itself + diagnostic settings
    diagnostics-database.bicep  ← per-database diagnostic settings
hadr/
  failover-group.bicep          ← secondary instance + failover group
```

### 5.2 Order of operations

Bicep handles the dependency graph, but conceptually:

1. Resource group
2. VNet → NSG → route table → **delegated subnet** (delegation must exist before the instance)
3. Log Analytics workspace
4. Managed instance ← **this takes 1.5 to 6 hours on first deployment in an empty subnet**
5. Diagnostic settings, alerts, failover group

> **Why so slow?** The first instance in a subnet builds a whole virtual cluster. Later instances in the same subnet take ~15–30 min. Scale operations are usually 15 min + a short failover. Set your CLI/pipeline timeouts accordingly and always use `--no-wait` plus a polling loop in CI.

### 5.3 Deploy

```bash
az deployment sub create \
  --name sqlmi-lab \
  --location eastus \
  --template-file infra/main.bicep \
  --parameters infra/main.bicepparam
```

Or use `scripts/deploy.sh`, which validates, runs a what-if, then deploys and polls for instance state.

### 5.4 Key Bicep properties, explained

```bicep
resource mi 'Microsoft.Sql/managedInstances@2025-02-01-preview' = {
  sku: {
    name: 'GP_Gen5'          // GP_Gen5 | GP_G8IM | GP_G8IH | BC_Gen5 | BC_G8IM | BC_G8IH
    tier: 'GeneralPurpose'   // GeneralPurpose | BusinessCritical
    family: 'Gen5'           // Gen5 | G8IM | G8IH
    capacity: 8              // = vCores
  }
  properties: {
    subnetId: '<delegated subnet resource id>'
    vCores: 8
    storageSizeInGB: 256          // multiple of 32
    isGeneralPurposeV2: true      // ← Next-gen General Purpose
    storageIOps: 6400             // Next-gen GP only; omit to take the free 3/GB
    memorySizeInGB: 56            // flexible memory; premium-series + locally redundant only
    licenseType: 'LicenseIncluded' // or BasePrice (= Azure Hybrid Benefit, ~40% cheaper)
    zoneRedundant: false          // BC only; not supported on Next-gen GP
    requestedBackupStorageRedundancy: 'Geo' // Geo | Zone | Local | GeoZone
    publicDataEndpointEnabled: false
    proxyOverride: 'Redirect'     // Proxy | Redirect | Default
    minimalTlsVersion: '1.2'
    timezoneId: 'UTC'
    collation: 'SQL_Latin1_General_CP1_CI_AS'
    databaseFormat: 'AlwaysUpToDate'  // AlwaysUpToDate | SQLServer2022
    administrators: { ... }       // Entra admin, set azureADOnlyAuthentication
    maintenanceConfigurationId: '<window>'
  }
}
```

Decisions worth pausing on:

- **`collation` and `timezoneId` cannot be changed after creation.** Get them right. Match your source SQL Server.
- **`licenseType: 'BasePrice'`** is Azure Hybrid Benefit — if you own SQL Server licences with Software Assurance, this is roughly a 40% saving and it's a one-line change. Do not leave `LicenseIncluded` on by accident.
- **`databaseFormat: 'AlwaysUpToDate'`** opts into the newest engine features; `SQLServer2022` pins compatibility so you can still restore/copy back to SQL Server 2022. Pin it if the instance is part of a hybrid topology.
- **`requestedBackupStorageRedundancy`** is set per-instance at creation and can be changed later, but **`Local` and `Zone` block geo-restore**. If you need cross-region recovery, stay on `Geo` or `GeoZone`.
- **`minimalTlsVersion: '1.2'`** — set it explicitly. Older clients will break; find them before you deploy, not after.

### 5.5 The CLI equivalent

```bash
az sql mi create \
  --resource-group rg-sqlmi-lab --name mi-lab-01 --location eastus \
  --subnet "/subscriptions/.../subnets/snet-sqlmi" \
  --admin-user sqladmin --admin-password "<secret>" \
  --tier GeneralPurpose --family Gen5 --capacity 8 \
  --storage 256GB --gpv2 true --iops 6400 \
  --license-type BasePrice \
  --backup-storage-redundancy Geo \
  --minimal-tls-version 1.2 \
  --proxy-override Redirect \
  --public-data-endpoint-enabled false \
  --no-wait
```

Notable flags: `--gpv2` (Next-gen GP), `--iops`, `--memory` (flexible memory), `--database-format`, `--pricing-model`, `--zone-redundant`, `--enable-ad-only-auth` with `--external-admin-*`.

---

## 6. Monitoring

Monitoring MI properly means running **four layers at once**. Each sees something the others can't.

```
┌─ Layer 1: Platform metrics (Azure Monitor)  → is the instance healthy?      free, 1-min
├─ Layer 2: Resource logs → Log Analytics     → what happened & when?         KQL, billed
├─ Layer 3: Database watcher                  → deep workload telemetry       ~10s latency
└─ Layer 4: In-engine (Query Store, DMVs, XE) → why is this query slow?       real-time
```

### 6.1 Layer 1 — platform metrics

Collected automatically, no configuration, 1-minute grain, free to view. For `Microsoft.Sql/managedInstances`:

| Metric (REST API name) | What it tells you | Alert on |
|---|---|---|
| `avg_cpu_percent` | Instance CPU | > 80% for 15 min |
| `storage_space_used_mb` | Consumed instance storage | > 85% of `reserved_storage_mb` |
| `reserved_storage_mb` | What you're paying for | — (denominator) |
| `io_bytes_read` / `io_bytes_written` | Throughput | Approaching your tier cap |
| `io_requests` | IOPS | Approaching your tier cap |
| `virtual_core_count` | vCores — catches unexpected scale changes | any change |

That's the complete list. It is deliberately thin — **platform metrics alone are not enough to run MI.** No memory metric, no wait stats, no per-database anything. That's what layers 2–4 are for.

`infra/modules/monitoring.bicep` creates alerts for CPU, storage, and IOPS with an action group.

### 6.2 Layer 2 — resource logs → Log Analytics

Enable via **diagnostic settings**. Two resource types, different categories:

**`Microsoft.Sql/managedInstances`:**

| Category | Contents |
|---|---|
| `DevOpsOperationsAudit` | DevOps-role operations audit |
| `ResourceUsageStats` | Instance resource consumption over time |
| `SQLSecurityAuditEvents` | SQL Audit output (requires auditing enabled) |

**`Microsoft.Sql/managedInstances/databases`:**

| Category | Contents |
|---|---|
| `Errors` | SQL errors — the single most useful category |
| `QueryStoreRuntimeStatistics` | Per-query CPU/duration/IO aggregates |
| `QueryStoreWaitStatistics` | Per-query wait categories |
| `SQLInsights` | Intelligent Insights performance diagnostics |

Everything lands in the **`AzureDiagnostics`** table (not dedicated tables), plus `AzureMetrics` and `AzureActivity`. That's why the KQL in `monitoring/kql-queries.kql` always filters on `ResourceProvider == "MICROSOFT.SQL"` and `Category ==`.

> **Gotcha:** database-level diagnostic settings are **per database** and are *not* inherited by new databases. Automate it — a policy with `DeployIfNotExists`, or re-run `scripts/day2-operations.sh enable-db-diagnostics` after creating a database.

### 6.3 Layer 3 — Database watcher

**SQL Insights (preview) was retired 31 December 2024. Azure SQL Analytics is also deprecated.** The current Microsoft-recommended deep-monitoring solution is **database watcher** (in preview).

What it gives you over diagnostic settings:

- **~10 second** data latency (vs several minutes for AzureDiagnostics)
- Estate-level view — one pane across many instances and databases
- Query-level detail, wait stats, blocking, index usage, configuration drift
- Data stored in **your** Azure Data Explorer cluster or Microsoft Fabric Real-Time Analytics, so you own retention and can join it to anything
- Supports every MI tier, plus SQL Database including Hyperscale

Setup shape: create a *watcher* resource → point it at an ADX/Fabric datastore → add *targets* (your instances) → grant the watcher's managed identity a login on each target. Because it's still preview, don't make it your only alerting path yet — keep the metric alerts in layer 1.

### 6.4 Layer 4 — in-engine

This is ordinary SQL Server monitoring and it's where root-cause analysis actually happens.

| Tool | Use it for |
|---|---|
| **Query Store** (on by default) | Regressed queries, plan changes, top resource consumers, forcing plans |
| `sys.dm_os_wait_stats` | What the instance is waiting on globally |
| `sys.dm_exec_requests` + `sys.dm_exec_sql_text` | What is running *right now*, and what's blocking |
| `sys.dm_db_resource_stats` | 15-second-granularity resource usage, last hour |
| `sys.server_resource_stats` | **MI-specific** — instance-level CPU/storage/IO history |
| `sys.dm_io_virtual_file_stats` | Per-file latency — critical on classic GP |
| `sys.dm_db_index_usage_stats` / `..._missing_index_details` | Index tuning |
| Extended Events | Deadlock graphs, long-running query capture |

`monitoring/tsql-health-checks.sql` is a ready-to-run pack of these.

### 6.5 What to alert on (a starting set)

| Alert | Source | Threshold |
|---|---|---|
| CPU sustained high | metric `avg_cpu_percent` | avg > 80% over 15 min |
| Storage nearly full | metric `storage_space_used_mb` | > 85% of reserved |
| IOPS at cap | metric `io_requests` | > 90% of tier max, 10 min |
| Severity ≥ 17 errors | log `Errors` | any, 5 min window |
| Deadlocks | log `Errors` / XEvent | > 5 in 15 min |
| Failed logins spike | log `SQLSecurityAuditEvents` | > 20 in 5 min, **excluding** `AzureSQLConnectivityChecker` |
| Instance unavailable | Resource Health | any degraded/unavailable |
| Failover group failed over | Activity log | any |
| Backup age | T-SQL / `msdb` | last full > 8 days |

---

## 7. Performance tuning and optimization

### 7.1 Pick the right storage shape first

Most MI "performance problems" are storage-configuration problems.

**On classic GP:** run `sys.dm_io_virtual_file_stats`. If any file shows read/write latency above ~15–20 ms, check its size against the IOPS table in §3. A 60 GB data file is capped at 500 IOPS. The fix is counter-intuitive: **grow the file** (or add files) to move into a higher bucket. Log write throughput also has a separate instance-level cap, so you can be throttled on the log even when the data files are fine.

**On Next-gen GP:** the per-file cap is gone. If you're IO-bound, buy IOPS (`storageIOps`) up to the vCore cap; if you're throughput-bound at the cap, add vCores.

**On Business Critical:** storage is local SSD with unlimited throughput and 4,000 IOPS/vCore. If you're still IO-bound here, the problem is the query plan, not the disk.

### 7.2 tempdb

- GP: `tempdb` is on local SSD, free, and separate from your data storage
- BC: `tempdb` shares the local SSD with data and log — it can grow to the whole instance storage size, and it competes with your data
- `tempdb` file names must be ≤ 16 characters
- `tempdb` is recreated on failover, so file-count/size changes need to be applied via a startup mechanism or re-applied

### 7.3 Automatic tuning

MI supports `FORCE_LAST_GOOD_PLAN` (automatic plan-regression correction). Turn it on:

```sql
ALTER DATABASE CURRENT SET AUTOMATIC_TUNING (FORCE_LAST_GOOD_PLAN = ON);
```

Automatic index creation/drop is *not* available on MI (that's SQL Database only) — you tune indexes yourself using `sys.dm_db_missing_index_details` and `sys.dm_db_index_usage_stats`.

### 7.4 Maintenance windows

Default is any day 5 PM–8 AM local. You can move it to a weekday or weekend window. Two things to know:

1. Changing the maintenance window **creates a new VM group** → new IPs, and the change takes hours.
2. Instances with different maintenance windows land in different VM groups, so plan them together when sizing the subnet.

### 7.5 The optimization checklist

- [ ] Right tier — is BC's local SSD actually needed, or is Next-gen GP + IOPS cheaper?
- [ ] Azure Hybrid Benefit applied (`licenseType: BasePrice`)
- [ ] Reserved capacity (1 or 3-year) if the instance is permanent — stacks with AHB
- [ ] Storage reserved close to actual need (you pay for reserved, not used)
- [ ] File sizes checked against the IOPS bucket (classic GP only)
- [ ] Query Store on, with a sensible `MAX_STORAGE_SIZE_MB` and `QUERY_CAPTURE_MODE = AUTO`
- [ ] `FORCE_LAST_GOOD_PLAN` on
- [ ] Statistics and index maintenance jobs scheduled in SQL Agent
- [ ] Read-only workloads routed to the BC secondary via `ApplicationIntent=ReadOnly`
- [ ] Connection type set to `Redirect` for in-VNet clients
- [ ] Compatibility level reviewed after migration (don't leave it at 100 by accident)

---

## 8. HA, DR, and backups

### 8.1 Layers of resilience

| Layer | Protects against | Mechanism | RPO / RTO |
|---|---|---|---|
| **Local redundancy** (default) | Node failure | GP: reattach remote storage to a new node. BC: Always On AG with 4 local replicas | RPO 0 / RTO seconds–minutes |
| **Zone redundancy** | Whole-AZ failure | Replicas across 3 AZs (**BC only**; not on Next-gen GP) | RPO 0 / RTO seconds |
| **Geo-restore** | Region loss | Restore from geo-replicated backups onto any instance in any region | RPO up to 1 h / RTO hours |
| **Failover group** | Region loss | Continuous replication to a secondary instance in a paired region | RPO seconds / RTO ~1 h documented |
| **LTR backups** | Ransomware, "delete last month" | Weekly/monthly/yearly full backups kept up to 10 years in RA-GRS | RPO = backup cadence |

### 8.2 Automated backups

- **Full** ~weekly, **differential** ~every 12–24 h, **transaction log** ~every 5–10 min
- Copied to **read-access geo-redundant (RA-GRS)** storage by default
- **PITR retention: 1–35 days**, configurable *per database*
- Free backup storage allowance equal to your configured max data size; beyond that it's billed
- **LTR: up to 10 years**, with independent weekly/monthly/yearly policies

You cannot disable automated backups, and you cannot take your own full `COPY_ONLY`-less backups (the chain belongs to the service). You *can* take `COPY_ONLY` backups to a URL.

### 8.3 Failover groups — what to actually watch out for

Failover groups give you a **read-write listener** and a **read-only listener** whose FQDNs don't change on failover, so application connection strings survive. But:

> **Nothing about the instance configuration replicates.** Only user databases do.

That means after any change on the primary, you must repeat it on the secondary:

- Logins and server roles (use `CREATE LOGIN ... FROM WINDOWS`/Entra, or scripted SIDs)
- SQL Agent jobs, alerts, operators
- Linked servers, credentials, DB Mail profiles
- Instance-level settings, TDE key configuration
- **Backup storage redundancy** and **LTR policies** — these are set per instance
- Diagnostic settings, auditing, Defender configuration

Other constraints:

- The secondary instance must be in a **different region**, same subscription, and its subnet must have a compatible `dnsZonePartner` (set it at creation).
- The secondary subnet needs its own NSG and route table — **never shared** with the primary's.
- Replication uses the **VNet-local endpoint only**. The two VNets must be able to reach each other (peering, or gateway). Public/private endpoints won't carry it.
- The secondary is a full instance and is **fully billed** (with a discounted DR licence option if you're using AHB).
- Failover is *manual or scripted* — there's no automatic geo-failover policy for MI the way there is for SQL DB. Practise it.

`hadr/failover-group.bicep` deploys the secondary + failover group; `hadr/backup-and-restore.sh` covers PITR, geo-restore, LTR and failover drills.

### 8.4 Managed Instance link

The **MI link** feature uses distributed availability groups to replicate from **SQL Server 2016+ on-prem** to MI in near real time. Two uses:

1. **Online migration** — replicate, then cut over with seconds of downtime
2. **Hybrid DR / read-scale** — keep MI as a readable DR target for an on-prem instance, and fail over to it

It requires the VNet-local endpoint, certificate trust between the two sides, and port 5022 connectivity. It's the modern replacement for "backup, copy, restore" migrations.

### 8.5 Test your DR, on a schedule

An untested failover group is a guess. Quarterly minimum:

1. Confirm the secondary is `Synchronized` (not `Catching up`)
2. Run a **planned** failover (no data loss) — measure actual RTO
3. Verify the application reconnects using only the listener FQDN
4. Verify logins/jobs/linked servers work on the new primary — this is where drift shows up
5. Fail back
6. Separately, test a **geo-restore** to a throwaway instance and time it

---

## 9. Security and governance

### 9.1 Layered model

```
Network        → VNet isolation, NSG, private endpoints, public endpoint off, TLS 1.2 min
Identity       → Microsoft Entra auth, Entra-only mode, MFA + Conditional Access, managed identity
Access control → Azure RBAC on the resource; SQL roles + row-level security inside
Data at rest   → TDE (on by default) → customer-managed key in Key Vault
Data in use    → Always Encrypted (+ secure enclaves), Dynamic Data Masking
Detection      → SQL Audit → Log Analytics/storage; Microsoft Defender for SQL
Governance     → Azure Policy, resource locks, Purview classification
```

### 9.2 Identity — do this first

**Turn on Microsoft Entra-only authentication.** It eliminates SQL logins entirely, which eliminates password sprawl, and unlocks MFA and Conditional Access.

```bash
az sql mi ad-admin create -g <rg> --mi <name> \
  --display-name "SQL MI Admins" --object-id <entra-group-object-id>

az sql mi ad-only-auth enable -g <rg> -n <name>
```

Then use **Entra logins** (server-scoped, MI-specific — SQL Database can't do this):

```sql
CREATE LOGIN [dba-team@contoso.com] FROM EXTERNAL PROVIDER;
ALTER SERVER ROLE sysadmin ADD MEMBER [dba-team@contoso.com];
```

Prefer **groups** over individual users, and use MI's **managed identity** for outbound access (Key Vault, Storage) rather than storing credentials.

### 9.3 Encryption

- **TDE is on by default** with a Microsoft-managed key. Nothing to do for baseline compliance.
- **Customer-managed key (BYOK):** assign a user-assigned managed identity to the instance, grant it `get`/`wrapKey`/`unwrapKey` on an Azure Key Vault with **soft-delete and purge protection enabled**, then set `keyId`. You then own rotation — and you own the outage if you delete the key.
- **Always Encrypted** protects data from the DBA and from Microsoft — keys never enter the engine. With **secure enclaves** you can still do equality *and* range comparisons and in-place encryption. Costs you: many operations become client-side, and some T-SQL stops working on encrypted columns.
- **Dynamic Data Masking** is presentation-layer only — it is not a security boundary against someone who can run arbitrary queries. Don't confuse it with encryption.
- In transit: set `minimalTlsVersion: '1.2'`, and in connection strings use `Encrypt=True; TrustServerCertificate=False`.

### 9.4 Auditing

Enable SQL Audit at the **instance** level and send it to Log Analytics (queryable) and/or a storage account (cheap long retention).

```bash
az sql mi audit-policy update -g <rg> -n <mi> \
  --state Enabled \
  --log-analytics-target-state Enabled \
  --log-analytics-workspace-resource-id <law-id>
```

Remember to filter `AzureSQLConnectivityChecker` failed logins out of your dashboards — those are the platform's own health probes.

### 9.5 Microsoft Defender for SQL

Enable it. It provides:

- **Vulnerability assessment** — scheduled scans against a baseline; the findings list is a genuinely good hardening to-do list
- **Advanced Threat Protection** — alerts on SQL injection patterns, brute force, anomalous access location/principal, exfiltration-shaped queries

It's per-instance billed and it's cheap relative to what one incident costs.

### 9.6 Governance

- **Azure RBAC:** `SQL Managed Instance Contributor` manages the resource; it does **not** grant data access. Data access is granted inside the engine. Keep those two mental models separate.
- **Azure Policy:** enforce Entra-only auth, TLS minimum, public endpoint disabled, auditing enabled, backup redundancy, tagging. Remember the MI policy *exclusions* from §4.6.
- **Purview:** scan MI for classification and lineage if you have data-governance requirements.
- **Private endpoints** rather than the public endpoint, always, if you need cross-VNet access.

---

## 10. Day-2 management

### 10.1 What you can and can't change after creation

| Change | Possible? | Cost |
|---|---|---|
| vCores | ✓ | ~15 min + brief failover; needs spare subnet IPs |
| Storage size | ✓ | Online (GP), ~15 min |
| IOPS (Next-gen GP) | ✓ | Online |
| Memory (flexible memory) | ✓ | Short operation |
| Service tier GP ↔ BC | ✓ | Hours; needs 5 spare IPs |
| Enable Next-gen GP on an existing GP instance | ✓ | Portal toggle / API |
| Hardware generation | ✓ | Hours; **creates a new VM group** (+8 IPs) |
| Maintenance window | ✓ | Hours; **creates a new VM group** |
| Subnet | ✓ | Supported instance move, but slow |
| Backup storage redundancy | ✓ | Set per instance |
| **Collation** | ✗ | Recreate the instance |
| **Time zone** | ✗ | Recreate the instance |
| **Subnet address range (once populated)** | ✗ | Recreate the subnet |

### 10.2 Patching

Microsoft patches the OS and engine inside your maintenance window. A patch = a failover. Two implications:

- Your application **must** have connection retry logic with exponential backoff. This is not optional on any PaaS database.
- Anything cached in `tempdb` or in-memory is lost on failover.

### 10.3 Cost control

The big levers, in order of impact:

1. **Azure Hybrid Benefit** (`licenseType: BasePrice`) — ~40% off if you have SA-covered licences
2. **Reserved capacity** — 1 or 3 years, ~30–55% off compute, stacks with AHB
3. **Right-size storage** — you pay for *reserved*, not used
4. **Right-size the tier** — Next-gen GP + purchased IOPS is often cheaper than jumping to BC
5. **Flexible memory** — buy memory without buying vCores
6. **Dev/test subscription pricing** for non-production instances
7. **Instance pools** for many small instances (and the only way to get a 2-vCore instance)
8. **Trim PITR retention** on non-critical databases (35 days costs real money on a large, churny DB)

### 10.4 Things that will bite you eventually

- Deleting the last instance doesn't immediately free the subnet — the virtual cluster lingers.
- Shared NSG/route table across two peered MI subnets → broken management operations. Always separate.
- A well-meaning Azure Policy denying network resource creation → MI can't manage its internals.
- A private DNS zone for `blob.core.windows.net` in the MI VNet → instance goes unavailable.
- Adding an IPv6 prefix to the MI subnet's NSG or UDR → instance goes unavailable.
- Enabling Microsoft peering on a connected ExpressRoute circuit → availability problems.
- Failover group secondary silently drifting because nobody replayed the logins/jobs.
- Compatibility level left at the source server's after migration, so the new cardinality estimator never kicks in.

---

## 11. Suggested learning path

Do these in order; each builds on the previous one.

**Lab 1 — Deploy (half a day, mostly waiting)**
Run `scripts/deploy.sh`. While the instance builds, read §2 and §4. Then explain out loud why the subnet needs a route table.

**Lab 2 — Connect three ways**
From a jumpbox in the VNet (Redirect), from a peered VNet, and via the public endpoint on 3342. Compare latency. Turn the public endpoint back off.

**Lab 3 — Restore a database**
`RESTORE DATABASE ... FROM URL` using a native `.bak` in blob storage with a SAS credential. This is the single most MI-specific capability and the reason most people choose MI.

**Lab 4 — Break something and watch it in Azure Monitor**
Run a CPU-burning query. Watch `avg_cpu_percent`. Confirm your alert fires. Then find the query in Query Store and via `monitoring/tsql-health-checks.sql`.

**Lab 5 — Storage performance**
On classic GP: create a small file, hammer it, observe the 500-IOPS ceiling in `sys.dm_io_virtual_file_stats`. Grow it past 129 GiB, re-measure. On Next-gen GP: raise `storageIOps` and re-measure. This makes §3 real.

**Lab 6 — Full monitoring stack**
Enable diagnostic settings at instance and database level, run the KQL library, build a workbook. Then set up database watcher.

**Lab 7 — Security hardening**
Entra-only auth → CMK TDE with a user-assigned identity → auditing to Log Analytics → Defender for SQL → run a vulnerability assessment and remediate the top findings.

**Lab 8 — DR drill**
Deploy the secondary and failover group. Fail over. Discover which logins and Agent jobs you forgot. Write the runbook that fixes that gap. Fail back.

**Lab 9 — Migration**
Set up a Managed Instance link from a SQL Server 2022 VM to your MI and do an online cutover.

### Certification mapping

This material covers most of **DP-300: Administering Microsoft Azure SQL Solutions**. The gaps you'd still need for the exam are SQL Database–specific topics (elastic pools, serverless, Hyperscale) and SQL Server on Azure VM.

---

## 12. Reference

**Core**
- [What is Azure SQL Managed Instance?](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/sql-managed-instance-paas-overview?view=azuresql)
- [Resource limits](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/resource-limits?view=azuresql)
- [Next-gen General Purpose](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/service-tiers-next-gen-general-purpose-use?view=azuresql)
- [T-SQL differences from SQL Server](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/transact-sql-tsql-differences-sql-server?view=azuresql)
- [Modifiable configuration reference](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/modifiable-configuration-reference?view=azuresql)

**Networking**
- [Connectivity architecture](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/connectivity-architecture-overview?view=azuresql)
- [Determine subnet size](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/vnet-subnet-determine-size?view=azuresql)
- [Service-aided subnet configuration](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/subnet-service-aided-configuration-enable?view=azuresql)
- [Virtual cluster architecture](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/virtual-cluster-architecture?view=azuresql)
- [Connection types (Proxy vs Redirect)](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/connection-types-overview?view=azuresql)

**Monitoring**
- [Monitor Azure SQL Managed Instance](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/monitoring-sql-managed-instance-azure-monitor?view=azuresql)
- [Monitoring data reference (metrics & log categories)](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/monitoring-sql-managed-instance-azure-monitor-reference?view=azuresql)
- [Database watcher overview](https://learn.microsoft.com/en-us/azure/azure-sql/database-watcher-overview?view=azuresql)
- [Configure streaming export of metrics and logs](https://learn.microsoft.com/en-us/azure/azure-sql/database/metrics-diagnostic-telemetry-logging-streaming-export-configure?view=azuresql)

**HA/DR**
- [Business continuity overview](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/business-continuity-high-availability-disaster-recover-hadr-overview?view=azuresql)
- [Failover groups overview & best practices](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/failover-group-sql-mi?view=azuresql)
- [Automated backups](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/automated-backups-overview?view=azuresql)
- [Local and zone redundancy](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/high-availability-sla-local-zone-redundancy?view=azuresql)
- [Managed Instance link](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/managed-instance-link-feature-overview?view=azuresql)
- [Reliability in Azure SQL Managed Instance](https://learn.microsoft.com/en-us/azure/reliability/reliability-sql-managed-instance)

**Security**
- [Security overview](https://learn.microsoft.com/en-us/azure/azure-sql/database/security-overview?view=azuresql)
- [Security best practice playbook](https://learn.microsoft.com/en-us/azure/azure-sql/database/security-best-practice?view=azuresql)
- [Customer-managed TDE](https://learn.microsoft.com/en-us/azure/azure-sql/database/transparent-data-encryption-byok-overview?view=azuresql)
- [Secure with Microsoft Entra logins](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/aad-security-configure-tutorial?view=azuresql)

**IaC & CLI**
- [Microsoft.Sql/managedInstances Bicep reference](https://learn.microsoft.com/en-us/azure/templates/microsoft.sql/managedinstances)
- [az sql mi CLI reference](https://learn.microsoft.com/en-us/cli/azure/sql/mi?view=azure-cli-latest)
- [Well-Architected Framework: Azure SQL Managed Instance](https://learn.microsoft.com/en-us/azure/well-architected/service-guides/azure-sql-managed-instance)
