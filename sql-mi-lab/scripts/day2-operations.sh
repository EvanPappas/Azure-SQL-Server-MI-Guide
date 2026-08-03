#!/usr/bin/env bash
#
# day2-operations.sh — the Azure CLI commands you actually run against a live
# SQL Managed Instance. Each subcommand is small enough to read and copy.
#
# Usage:  ./scripts/day2-operations.sh <command> [args]
#         ./scripts/day2-operations.sh help

set -euo pipefail

RG="${RG:-rg-sqlmi-lab}"
MI="${MI:-mi-sqlmi-lab-01}"
LAW_NAME="${LAW_NAME:-law-sqlmi-dev}"

usage() {
cat <<'EOF'
Environment: RG, MI, LAW_NAME (override with e.g. RG=my-rg ./day2-operations.sh show)

INSPECT
  show                     Full instance configuration
  fqdn                     VNet-local endpoint FQDN (what goes in the connection string)
  state                    Provisioning + resource health state
  list-databases           Databases on the instance
  subnet-usage             IP address consumption in the delegated subnet
  ops                      In-flight and recent management operations

SCALE  (needs spare subnet IPs; ~15 min + a brief failover)
  scale-vcores <n>         Change vCore count
  scale-storage <gb>       Change reserved storage (multiple of 32)
  scale-iops <n>           Change provisioned IOPS (Next-gen GP only)
  scale-memory <gb>        Change memory (flexible memory; premium-series only)
  enable-nextgen-gp        Upgrade a classic GP instance to Next-gen GP
  change-tier <GeneralPurpose|BusinessCritical>

MONITORING
  enable-db-diagnostics    Diagnostic settings on EVERY database (run after creating one)
  metrics [hours]          Recent CPU / storage / IOPS from platform metrics
  list-alerts              Configured metric alerts

MAINTENANCE
  list-maintenance-windows Available maintenance configurations in the region
  set-maintenance-window <id>   ⚠ Creates a NEW VM GROUP (+8 IPs, takes hours)

BACKUP
  show-retention <db>      PITR retention for a database
  set-retention <db> <days>     1-35
  list-ltr-backups         Long-term retention backups on the instance
  set-ltr <db> <W> <M> <Y>      e.g. set-ltr salesdb P4W P12M P5Y

COST
  enable-hybrid-benefit    Switch licenseType to BasePrice (~40% saving with SA)
  disable-hybrid-benefit   Switch back to LicenseIncluded
  cost-estimate            Current SKU and what drives the bill
EOF
}

cmd="${1:-help}"; shift || true

case "$cmd" in

# ── INSPECT ───────────────────────────────────────────────────────────────────
show)
  az sql mi show -g "$RG" -n "$MI" -o jsonc
  ;;

fqdn)
  az sql mi show -g "$RG" -n "$MI" --query fullyQualifiedDomainName -o tsv
  ;;

state)
  az sql mi show -g "$RG" -n "$MI" \
    --query '{name:name, state:state, provisioning:provisioningState, tier:sku.tier, family:sku.family, vCores:vCores, storageGB:storageSizeInGB, iops:storageIOps, memoryGB:memorySizeInGB, nextGenGP:isGeneralPurposeV2, license:licenseType, backupRedundancy:currentBackupStorageRedundancy, zoneRedundant:zoneRedundant}' -o yamlc
  echo "--- Resource health ---"
  MI_ID=$(az sql mi show -g "$RG" -n "$MI" --query id -o tsv)
  az rest --method get \
    --url "https://management.azure.com${MI_ID}/providers/Microsoft.ResourceHealth/availabilityStatuses/current?api-version=2020-05-01" \
    --query 'properties.{availability:availabilityState, summary:summary, reason:reasonType}' -o yamlc 2>/dev/null || echo "(resource health unavailable)"
  ;;

list-databases)
  az sql midb list -g "$RG" --mi "$MI" -o table
  ;;

subnet-usage)
  # The number one cause of a failed scale operation is "no spare IPs".
  SUBNET_ID=$(az sql mi show -g "$RG" -n "$MI" --query subnetId -o tsv)
  VNET_NAME=$(echo "$SUBNET_ID" | sed -E 's|.*/virtualNetworks/([^/]+)/subnets/.*|\1|')
  VNET_RG=$(echo "$SUBNET_ID"   | sed -E 's|.*/resourceGroups/([^/]+)/providers/.*|\1|')
  SUBNET_NAME=$(echo "$SUBNET_ID" | sed -E 's|.*/subnets/([^/]+)$|\1|')

  PREFIX=$(az network vnet subnet show --ids "$SUBNET_ID" --query addressPrefix -o tsv)
  MASK=${PREFIX#*/}
  TOTAL=$(( 2 ** (32 - MASK) ))

  echo "Subnet   : $SUBNET_NAME ($PREFIX)"
  echo "Capacity : $TOTAL addresses"
  echo "Reserved : 5 by Azure, 8 per VM group"
  echo
  echo "Instances in this subnet:"
  az sql mi list --query "[?subnetId=='$SUBNET_ID'].{name:name, tier:sku.tier, vCores:vCores}" -o table
  echo
  echo "Sizing formula: 5 + (gp*4) + (bc*10) + (bc_zr*2) + (vmg*8)"
  echo "A scale operation temporarily needs +2 IPs (GP) or +5 (BC)."
  ;;

ops)
  az sql mi op list -g "$RG" --managed-instance "$MI" \
    --query '[].{operation:operation, state:state, percent:percentComplete, started:startTime, error:errorDescription}' -o table
  ;;

# ── SCALE ─────────────────────────────────────────────────────────────────────
scale-vcores)
  N="${1:?vCore count required}"
  echo "Scaling $MI to $N vCores. Needs 2 spare subnet IPs (GP) or 5 (BC)."
  az sql mi update -g "$RG" -n "$MI" --capacity "$N" --no-wait
  echo "Submitted. Watch with: $0 ops"
  ;;

scale-storage)
  GB="${1:?storage GB required}"
  (( GB % 32 == 0 )) || { echo "ERROR: storage must be a multiple of 32 GB."; exit 1; }
  az sql mi update -g "$RG" -n "$MI" --storage "${GB}GB" --no-wait
  echo "Submitted. Note: you are billed for RESERVED storage, not used."
  ;;

scale-iops)
  N="${1:?IOPS required}"
  echo "Next-gen GP only. Free allocation is 3 IOPS per GB reserved; extra is billed."
  echo "Throughput = IOPS/30 MB/s, capped by vCore count."
  az sql mi update -g "$RG" -n "$MI" --iops "$N" --no-wait
  ;;

scale-memory)
  GB="${1:?memory GB required}"
  echo "Flexible memory. Premium-series hardware, locally redundant instances only."
  az sql mi update -g "$RG" -n "$MI" --memory "$GB" --no-wait
  ;;

enable-nextgen-gp)
  echo "Upgrading to Next-gen General Purpose (Elastic SAN backed)."
  echo "  + up to 32 TB and 500 databases"
  echo "  + pooled instance-wide IOPS instead of the per-file cap"
  echo "  - zone redundancy is NOT available on Next-gen GP"
  az sql mi update -g "$RG" -n "$MI" --gpv2 true --no-wait
  ;;

change-tier)
  TIER="${1:?GeneralPurpose or BusinessCritical}"
  echo "Tier change takes hours and needs spare subnet IPs (GP→BC needs 5)."
  case "$TIER" in
    GeneralPurpose)   az sql mi update -g "$RG" -n "$MI" --tier GeneralPurpose --no-wait ;;
    BusinessCritical) az sql mi update -g "$RG" -n "$MI" --tier BusinessCritical --no-wait ;;
    *) echo "ERROR: unknown tier $TIER"; exit 1 ;;
  esac
  ;;

# ── MONITORING ────────────────────────────────────────────────────────────────
enable-db-diagnostics)
  # Database-level diagnostic settings are NOT inherited by new databases.
  # Re-run this whenever you create one, or wire it to a DeployIfNotExists policy.
  LAW_ID=$(az monitor log-analytics workspace show -g "$RG" -n "$LAW_NAME" --query id -o tsv)
  for DB in $(az sql midb list -g "$RG" --mi "$MI" --query '[].name' -o tsv); do
    DB_ID=$(az sql midb show -g "$RG" --mi "$MI" -n "$DB" --query id -o tsv)
    echo "▸ $DB"
    az monitor diagnostic-settings create \
      --name "diag-to-law" \
      --resource "$DB_ID" \
      --workspace "$LAW_ID" \
      --logs '[
        {"category":"Errors","enabled":true},
        {"category":"QueryStoreRuntimeStatistics","enabled":true},
        {"category":"QueryStoreWaitStatistics","enabled":true},
        {"category":"SQLInsights","enabled":true}
      ]' \
      --output none
  done
  echo "Done. Query with monitoring/kql-queries.kql — everything lands in AzureDiagnostics."
  ;;

metrics)
  HOURS="${1:-6}"
  MI_ID=$(az sql mi show -g "$RG" -n "$MI" --query id -o tsv)
  START=$(date -u -d "-${HOURS} hours" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -v-"${HOURS}"H '+%Y-%m-%dT%H:%M:%SZ')
  echo "=== avg_cpu_percent (last ${HOURS}h, 15m grain) ==="
  az monitor metrics list --resource "$MI_ID" --metric avg_cpu_percent \
    --start-time "$START" --interval PT15M --aggregation Average Maximum -o table
  echo
  echo "=== storage_space_used_mb vs reserved_storage_mb ==="
  az monitor metrics list --resource "$MI_ID" --metric storage_space_used_mb reserved_storage_mb \
    --start-time "$START" --interval PT1H --aggregation Average -o table
  echo
  echo "=== io_requests (IOPS) ==="
  az monitor metrics list --resource "$MI_ID" --metric io_requests \
    --start-time "$START" --interval PT15M --aggregation Average Maximum -o table
  ;;

list-alerts)
  az monitor metrics alert list -g "$RG" \
    --query '[].{name:name, severity:severity, enabled:enabled, window:windowSize}' -o table
  ;;

# ── MAINTENANCE ───────────────────────────────────────────────────────────────
list-maintenance-windows)
  LOC=$(az sql mi show -g "$RG" -n "$MI" --query location -o tsv)
  az maintenance public-configuration list \
    --query "[?location=='$LOC' && contains(id,'SQL_')].{name:name, id:id, recur:maintenanceScope}" -o table
  ;;

set-maintenance-window)
  ID="${1:?maintenance configuration resource ID required}"
  echo "⚠ This creates a NEW VM GROUP: 8 additional permanent subnet IPs, and it takes hours."
  read -rp "Continue? [y/N] " c; [[ "$c" =~ ^[Yy]$ ]] || exit 0
  az sql mi update -g "$RG" -n "$MI" --maint-config-id "$ID" --no-wait
  ;;

# ── BACKUP ────────────────────────────────────────────────────────────────────
show-retention)
  DB="${1:?database name required}"
  az sql midb short-term-retention-policy show -g "$RG" --mi "$MI" -n "$DB" -o yamlc
  ;;

set-retention)
  DB="${1:?database name required}"; DAYS="${2:?days 1-35 required}"
  az sql midb short-term-retention-policy set -g "$RG" --mi "$MI" -n "$DB" --retention-days "$DAYS" -o yamlc
  ;;

list-ltr-backups)
  LOC=$(az sql mi show -g "$RG" -n "$MI" --query location -o tsv)
  az sql midb ltr-backup list -l "$LOC" --mi "$MI" -o table
  ;;

set-ltr)
  DB="${1:?database}"; W="${2:?weekly e.g. P4W}"; M="${3:?monthly e.g. P12M}"; Y="${4:?yearly e.g. P5Y}"
  az sql midb ltr-policy set -g "$RG" --mi "$MI" -n "$DB" \
    --weekly-retention "$W" --monthly-retention "$M" --yearly-retention "$Y" --week-of-year 1 -o yamlc
  echo "Reminder: LTR policies do NOT replicate to a failover-group secondary. Set them there too."
  ;;

# ── COST ──────────────────────────────────────────────────────────────────────
enable-hybrid-benefit)
  echo "Only do this if you own SQL Server licences with active Software Assurance."
  az sql mi update -g "$RG" -n "$MI" --license-type BasePrice --no-wait
  ;;

disable-hybrid-benefit)
  az sql mi update -g "$RG" -n "$MI" --license-type LicenseIncluded --no-wait
  ;;

cost-estimate)
  az sql mi show -g "$RG" -n "$MI" \
    --query '{tier:sku.tier, family:sku.family, vCores:vCores, reservedStorageGB:storageSizeInGB, provisionedIops:storageIOps, memoryGB:memorySizeInGB, license:licenseType, backupRedundancy:currentBackupStorageRedundancy}' -o yamlc
  cat <<'EOF'

What drives the bill:
  1. vCores × hardware family × licence type   ← biggest lever
  2. Reserved storage (you pay for reserved, not used)
  3. Provisioned IOPS above the free 3/GB (Next-gen GP)
  4. Backup storage above the free allowance (= your max data size)
  5. Long-term retention backups

Savings, in order of impact:
  • licenseType = BasePrice (Azure Hybrid Benefit): ~40%
  • Reserved capacity 1yr/3yr: ~30-55%, stacks with AHB
  • Right-size reserved storage
  • Next-gen GP + purchased IOPS is often cheaper than moving to Business Critical
  • Trim PITR retention on non-critical databases
EOF
  ;;

help|*)
  usage
  ;;
esac
