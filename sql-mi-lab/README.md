# Azure SQL Managed Instance — training lab

Everything needed to deploy, monitor, secure and operate an Azure SQL Managed Instance, infrastructure-as-code first.

**Start here → [SQL-MI-Complete-Guide.md](SQL-MI-Complete-Guide.md)**

---

## Files

```
SQL-MI-Complete-Guide.md      The guide. Architecture → networking → deployment →
                              monitoring → tuning → HA/DR → security → day-2 ops.

infra/
  main.bicep                  Orchestrator (subscription scope): RG, network,
                              Log Analytics, the instance, diagnostics, alerts
  main.bicepparam             Your values — edit this first
  modules/
    network.bicep             VNet, delegated subnet, NSG, route table (RUN ONCE)
    network-rules.bicep       Safely ADD NSG rules/routes after the instance exists
    monitoring.bicep          Log Analytics workspace, action group, alert thresholds
    managed-instance.bicep    The instance + diagnostic settings + metric alerts

scripts/
  deploy.sh                   Validate → what-if → deploy → poll (with failure triage)
  day2-operations.sh          Scale, monitor, maintain, backup policy, cost levers

monitoring/
  kql-queries.kql             ~25 Log Analytics queries: health, errors, query
                              performance, regressions, security, change tracking
  tsql-health-checks.sql      DMV / Query Store / index / backup / memory pack

security/
  security-config.sh          Entra-only auth, SQL Audit, Defender, TDE CMK, TLS,
                              private endpoint, posture review
  security-hardening.sql      In-engine: Entra logins, least privilege, RLS, DDM,
                              classification, surface area, audit specs

hadr/
  failover-group.bicep        DR region: VNet + secondary instance + failover group
  backup-and-restore.sh       PITR, geo-restore, LTR, failover drills, drift check
```

---

## Quick start

```bash
# 1. Edit infra/main.bicepparam — at minimum, managedInstanceName must be globally unique.

# 2. Deploy. Expect 1.5-6 hours for the first instance in an empty subnet.
export MI_ADMIN_PASSWORD='<16+ chars, 3 of upper/lower/digit/symbol>'
./scripts/deploy.sh --what-if-only     # look before you leap
./scripts/deploy.sh

# 3. Post-deployment
export RG=rg-sqlmi-lab MI=mi-sqlmi-lab-01 LAW_NAME=law-sqlmi-dev
./scripts/day2-operations.sh state
./security/security-config.sh all
./scripts/day2-operations.sh enable-db-diagnostics    # after you create a database
```

---

## The five things that catch people out

1. **Subnet sizing is permanent.** `5 + (gp×4) + (bc×10) + (bc_zr×2) + (vmg×8)`, rounded up to a power of two. You cannot resize a populated subnet. Use /26 minimum, /24 for production.

2. **Never share an NSG or route table between two MI subnets.** The service-injected rules reference specific subnet prefixes and will collide. This breaks both subnets.

3. **Re-deploying the network template can wipe the service's own rules.** ARM treats `securityRules` / `routes` as complete desired state. Set `deployNetwork = false` after the first run and use `network-rules.bicep` for additions.

4. **`collation` and `timezoneId` are immutable.** Getting these wrong means recreating a resource that takes hours to build.

5. **Failover groups replicate user databases and nothing else.** Logins, SQL Agent jobs, linked servers, LTR policies, audit config — all of it drifts. `./hadr/backup-and-restore.sh fog-drift-check` exists because of this.

---

## Sources

All figures verified against Microsoft Learn, August 2026. Full reference list in §12 of the guide. Primary sources:

- [Resource limits — Azure SQL Managed Instance](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/resource-limits?view=azuresql)
- [Connectivity architecture](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/connectivity-architecture-overview?view=azuresql)
- [Determine subnet size](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/vnet-subnet-determine-size?view=azuresql)
- [Service-aided subnet configuration](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/subnet-service-aided-configuration-enable?view=azuresql)
- [Next-gen General Purpose](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/service-tiers-next-gen-general-purpose-use?view=azuresql)
- [Monitoring data reference](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/monitoring-sql-managed-instance-azure-monitor-reference?view=azuresql)
- [Microsoft.Sql/managedInstances template reference](https://learn.microsoft.com/en-us/azure/templates/microsoft.sql/managedinstances)
- [Microsoft.Sql/locations/instanceFailoverGroups template reference](https://learn.microsoft.com/en-us/azure/templates/microsoft.sql/locations/instancefailovergroups)
