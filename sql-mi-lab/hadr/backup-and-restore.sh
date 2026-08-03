#!/usr/bin/env bash
#
# backup-and-restore.sh — backup policy, point-in-time restore, geo-restore,
# and failover-group drills for Azure SQL Managed Instance.
#
# Usage:  ./hadr/backup-and-restore.sh <command> [args]

set -euo pipefail

RG="${RG:-rg-sqlmi-lab}"
MI="${MI:-mi-sqlmi-lab-01}"
DR_RG="${DR_RG:-rg-sqlmi-lab}"
DR_MI="${DR_MI:-mi-sqlmi-lab-dr}"
FOG="${FOG:-fog-sqlmi}"

usage() {
cat <<'EOF'
Environment: RG, MI, DR_RG, DR_MI, FOG

BACKUP POLICY
  show-policies                 PITR + LTR policy for every database
  set-pitr <db> <days>          Point-in-time retention, 1-35 days
  set-ltr <db> <W> <M> <Y>      Long-term retention, e.g. P4W P12M P7Y
  list-ltr-backups              LTR backups held for this instance
  restore-points <db>           Earliest restorable time for a database

RESTORE
  pitr <src-db> <target-db> <utc-time>
        Point-in-time restore onto the SAME instance.
        Time format: 2026-08-01T14:30:00

  restore-to-instance <src-db> <target-mi> <target-rg> <utc-time>
        Cross-instance PITR (same region, same subscription).

  geo-restore <src-db> <target-mi> <target-rg> <target-db>
        Restore from geo-replicated backups into another region.
        ⚠ Requires backupStorageRedundancy = Geo or GeoZone. Local and Zone block this.

  restore-ltr <backup-resource-id> <target-mi> <target-rg> <target-db>

FAILOVER GROUP
  fog-status                    Replication state, role, and listeners
  fog-failover                  PLANNED failover — no data loss
  fog-failover-force            FORCED failover — ⚠ POSSIBLE DATA LOSS
  fog-drill                     Guided quarterly DR drill with a checklist
  fog-drift-check               Compare primary and secondary configuration
EOF
}

cmd="${1:-help}"; shift || true

case "$cmd" in

# ── POLICY ────────────────────────────────────────────────────────────────────
show-policies)
  for DB in $(az sql midb list -g "$RG" --mi "$MI" --query '[].name' -o tsv); do
    echo "════ $DB ════"
    echo "-- PITR --"
    az sql midb short-term-retention-policy show -g "$RG" --mi "$MI" -n "$DB" \
      --query '{retentionDays:retentionDays}' -o yamlc
    echo "-- LTR --"
    az sql midb ltr-policy show -g "$RG" --mi "$MI" -n "$DB" \
      --query '{weekly:weeklyRetention, monthly:monthlyRetention, yearly:yearlyRetention, weekOfYear:weekOfYear}' -o yamlc 2>/dev/null || echo "  (none)"
    echo
  done
  cat <<'EOF'
Reference:
  • Full backups ~weekly, differentials ~every 12-24h, log backups every 5-10 min.
  • PITR retention is 1-35 days and is set PER DATABASE.
  • Backup storage equal to your configured max data size is free; beyond that it's billed.
  • LTR keeps full backups for up to 10 years in RA-GRS storage.
  • Neither PITR nor LTR policies replicate to a failover-group secondary. Set both sides.
EOF
  ;;

set-pitr)
  DB="${1:?database}"; DAYS="${2:?1-35}"
  az sql midb short-term-retention-policy set -g "$RG" --mi "$MI" -n "$DB" --retention-days "$DAYS" -o yamlc
  ;;

set-ltr)
  DB="${1:?database}"; W="${2:?e.g. P4W}"; M="${3:?e.g. P12M}"; Y="${4:?e.g. P7Y}"
  az sql midb ltr-policy set -g "$RG" --mi "$MI" -n "$DB" \
    --weekly-retention "$W" --monthly-retention "$M" --yearly-retention "$Y" --week-of-year 1 -o yamlc
  echo "⚠ Repeat this on the failover-group secondary — LTR policy does not replicate."
  ;;

list-ltr-backups)
  LOC=$(az sql mi show -g "$RG" -n "$MI" --query location -o tsv)
  az sql midb ltr-backup list -l "$LOC" --mi "$MI" -o table
  ;;

restore-points)
  DB="${1:?database}"
  az sql midb show -g "$RG" --mi "$MI" -n "$DB" \
    --query '{database:name, earliestRestorePoint:earliestRestorePoint, status:status, created:creationDate}' -o yamlc
  ;;

# ── RESTORE ───────────────────────────────────────────────────────────────────
pitr)
  SRC="${1:?source database}"; TGT="${2:?target database name}"; WHEN="${3:?UTC time e.g. 2026-08-01T14:30:00}"
  echo "Restoring $SRC → $TGT at $WHEN (UTC)."
  echo "The restore creates a NEW database; it does not overwrite the source."
  az sql midb restore -g "$RG" --mi "$MI" -n "$SRC" --dest-name "$TGT" --time "$WHEN" --no-wait
  echo "Submitted. Watch:  az sql midb show -g $RG --mi $MI -n $TGT --query status -o tsv"
  ;;

restore-to-instance)
  SRC="${1:?source database}"; TMI="${2:?target instance}"; TRG="${3:?target rg}"; WHEN="${4:?UTC time}"
  az sql midb restore -g "$RG" --mi "$MI" -n "$SRC" \
    --dest-name "$SRC" --dest-mi "$TMI" --dest-resource-group "$TRG" \
    --time "$WHEN" --no-wait
  ;;

geo-restore)
  SRC="${1:?source database}"; TMI="${2:?target instance}"; TRG="${3:?target rg}"; TDB="${4:?target db name}"

  REDUNDANCY=$(az sql mi show -g "$RG" -n "$MI" --query currentBackupStorageRedundancy -o tsv)
  if [[ "$REDUNDANCY" == "Local" || "$REDUNDANCY" == "Zone" ]]; then
    echo "ERROR: backup storage redundancy is '$REDUNDANCY'. Geo-restore requires Geo or GeoZone."
    exit 1
  fi

  SRC_ID=$(az sql midb show -g "$RG" --mi "$MI" -n "$SRC" --query id -o tsv)
  echo "Geo-restoring $SRC into $TMI/$TDB. Expect this to take a while — geo-restore RTO is hours, not minutes."
  az sql midb create -g "$TRG" --mi "$TMI" -n "$TDB" \
    --restore-point-in-time "$(date -u '+%Y-%m-%dT%H:%M:%S')" \
    --source-database "$SRC_ID" --no-wait 2>/dev/null \
  || az sql midb restore -g "$RG" --mi "$MI" -n "$SRC" \
       --dest-name "$TDB" --dest-mi "$TMI" --dest-resource-group "$TRG" \
       --time "$(date -u -d '-10 minutes' '+%Y-%m-%dT%H:%M:%S')" --no-wait
  echo
  echo "Geo-restore characteristics: RPO up to ~1 hour, RTO measured in hours."
  echo "If that is not good enough, you need a failover group, not geo-restore."
  ;;

restore-ltr)
  BACKUP_ID="${1:?LTR backup resource ID}"; TMI="${2:?target instance}"; TRG="${3:?target rg}"; TDB="${4:?target db}"
  az sql midb ltr-backup restore --backup-id "$BACKUP_ID" \
    --dest-database "$TDB" --dest-mi "$TMI" --dest-resource-group "$TRG" --no-wait
  ;;

# ── FAILOVER GROUP ────────────────────────────────────────────────────────────
fog-status)
  az sql instance-failover-group show -g "$RG" -n "$FOG" \
    --mi "$MI" --query '{
        name:name,
        replicationRole:replicationRole,
        replicationState:replicationState,
        failoverPolicy:readWriteEndpoint.failoverPolicy,
        graceMinutes:readWriteEndpoint.failoverWithDataLossGracePeriodMinutes,
        partners:partnerRegion
      }' -o yamlc 2>/dev/null \
  || az sql instance-failover-group list -g "$RG" --location "$(az sql mi show -g "$RG" -n "$MI" --query location -o tsv)" -o yamlc

  DNS_ZONE=$(az sql mi show -g "$RG" -n "$MI" --query dnsZone -o tsv)
  echo
  echo "Point your application at these — they survive a failover:"
  echo "  read-write : ${FOG}.${DNS_ZONE}.database.windows.net"
  echo "  read-only  : ${FOG}.secondary.${DNS_ZONE}.database.windows.net"
  echo
  echo "replicationState must be 'CATCH_UP' → healthy. 'SEEDING' → still syncing."
  ;;

fog-failover)
  LOC=$(az sql mi show -g "$DR_RG" -n "$DR_MI" --query location -o tsv)
  echo "PLANNED failover of $FOG. No data loss — the primary is quiesced first."
  read -rp "Continue? [y/N] " c; [[ "$c" =~ ^[Yy]$ ]] || exit 0
  START=$(date +%s)
  az sql instance-failover-group set-primary -g "$DR_RG" -n "$FOG" --mi "$DR_MI"
  echo "Failover completed in $(( ($(date +%s) - START) )) seconds."
  echo "Now verify: logins, SQL Agent jobs, linked servers, DB Mail on the new primary."
  ;;

fog-failover-force)
  echo "⚠⚠ FORCED failover. This can LOSE DATA. Only for a genuine regional outage"
  echo "   where the primary is unreachable."
  read -rp "Type FORCE to continue: " c; [[ "$c" == "FORCE" ]] || exit 0
  az sql instance-failover-group set-primary -g "$DR_RG" -n "$FOG" --mi "$DR_MI" --allow-data-loss
  ;;

fog-drift-check)
  # The single most common reason a DR drill fails: configuration drift.
  # Only USER DATABASES replicate. Nothing else does.
  echo "════ Instance configuration comparison ════"
  Q='{tier:sku.tier, family:sku.family, vCores:vCores, storageGB:storageSizeInGB, nextGenGP:isGeneralPurposeV2, license:licenseType, collation:collation, timezone:timezoneId, backupRedundancy:currentBackupStorageRedundancy, tls:minimalTlsVersion, publicEndpoint:publicDataEndpointEnabled, entraOnly:administrators.azureADOnlyAuthentication, tdeKey:keyId}'
  echo "-- PRIMARY: $MI --"
  az sql mi show -g "$RG" -n "$MI" --query "$Q" -o yamlc
  echo "-- SECONDARY: $DR_MI --"
  az sql mi show -g "$DR_RG" -n "$DR_MI" --query "$Q" -o yamlc

  echo
  echo "════ Databases ════"
  echo "-- PRIMARY --";   az sql midb list -g "$RG" --mi "$MI" --query '[].name' -o tsv | sort
  echo "-- SECONDARY --"; az sql midb list -g "$DR_RG" --mi "$DR_MI" --query '[].name' -o tsv | sort

  cat <<'EOF'

════ What the CLI cannot check for you ════
These live inside the engine and do NOT replicate. Compare them manually
(or better: script them into source control and deploy to both instances):

  [ ] Logins and server role membership
  [ ] SQL Agent jobs, schedules, alerts, operators
  [ ] Linked servers and their credentials
  [ ] Database Mail profiles and accounts
  [ ] Server-level triggers
  [ ] Credentials and database-scoped credentials
  [ ] TDE customer-managed key access from the secondary's region
  [ ] Long-term retention policies (per database, per instance)
  [ ] Short-term PITR retention (per database, per instance)
  [ ] Diagnostic settings and audit configuration
  [ ] Defender for SQL enablement
  [ ] NSG rules on the secondary subnet
EOF
  ;;

fog-drill)
  cat <<'EOF'
═══════════════════════════════════════════════════════════════════════════════
  QUARTERLY DR DRILL
  An untested failover group is a guess, not a plan.
═══════════════════════════════════════════════════════════════════════════════

STEP 1 — Pre-flight
  ./hadr/backup-and-restore.sh fog-status
  Confirm replicationState is CATCH_UP, not SEEDING.

STEP 2 — Drift check
  ./hadr/backup-and-restore.sh fog-drift-check
  Fix anything that differs BEFORE you fail over, so the drill tests failover
  rather than testing your ability to firefight.

STEP 3 — Record the baseline
  • Note the current primary region and the listener FQDNs.
  • Take a row count from a known table.
  • Start a stopwatch.

STEP 4 — Planned failover
  ./hadr/backup-and-restore.sh fog-failover
  Record actual RTO. Compare against what you promised the business.

STEP 5 — Verify the application, not just the database
  [ ] The app reconnected using ONLY the listener FQDN (no config change)
  [ ] Reads and writes both work
  [ ] Row count matches the baseline (RPO check)
  [ ] SQL Agent jobs exist and are enabled on the new primary
  [ ] Logins work — this is where drift usually shows up
  [ ] Linked servers resolve
  [ ] Scheduled maintenance jobs run

STEP 6 — Fail back
  Reverse the arguments to fog-failover. Measure again.

STEP 7 — Separately, test geo-restore
  ./hadr/backup-and-restore.sh geo-restore <db> <throwaway-mi> <rg> <db>
  This is your fallback if the failover group itself is unavailable.
  Time it. Geo-restore RTO is hours.

STEP 8 — Write it down
  Update the runbook with the measured RTO/RPO and every gap you found.
  A drill that finds nothing usually means the drill was too gentle.
═══════════════════════════════════════════════════════════════════════════════
EOF
  ;;

help|*)
  usage
  ;;
esac
