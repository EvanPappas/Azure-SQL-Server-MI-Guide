#!/usr/bin/env bash
#
# security-config.sh — harden an Azure SQL Managed Instance from the control plane.
# The in-engine half lives in security/security-hardening.sql.
#
# Usage:  ./security/security-config.sh <command> [args]
#         ./security/security-config.sh all      # runs the recommended baseline

set -euo pipefail

RG="${RG:-rg-sqlmi-lab}"
MI="${MI:-mi-sqlmi-lab-01}"
LAW_NAME="${LAW_NAME:-law-sqlmi-dev}"

usage() {
cat <<'EOF'
Environment: RG, MI, LAW_NAME

  entra-admin <display-name> <object-id> [Group|User]
        Set the Microsoft Entra administrator. Use a GROUP.

  entra-only-on / entra-only-off
        Disable/enable SQL authentication entirely.
        ⚠ Verify Entra sign-in works BEFORE turning this on.

  audit-on
        SQL Audit → Log Analytics (queryable) and the instance's own storage.

  defender-on
        Microsoft Defender for SQL: vulnerability assessment + threat protection.

  tde-cmk <keyvault-name> <key-name> <user-assigned-identity-resource-id>
        Customer-managed TDE. The vault MUST have soft-delete AND purge
        protection enabled, or Azure will refuse the configuration.

  tls-min <1.0|1.1|1.2>
  public-endpoint-off
  private-endpoint <vnet-rg> <vnet-name> <subnet-name>

  review
        Print the current security posture.

  all   entra-only excluded — runs audit-on, defender-on, tls-min 1.2,
        public-endpoint-off.
EOF
}

cmd="${1:-help}"; shift || true

case "$cmd" in

entra-admin)
  NAME="${1:?display name required}"; OID="${2:?object id required}"; PTYPE="${3:-Group}"
  az sql mi ad-admin create -g "$RG" --mi "$MI" \
    --display-name "$NAME" --object-id "$OID" -o yamlc
  echo
  echo "Next: create Entra LOGINS inside the engine (MI-specific, SQL DB can't do this):"
  echo "  CREATE LOGIN [$NAME] FROM EXTERNAL PROVIDER;"
  echo "  ALTER SERVER ROLE sysadmin ADD MEMBER [$NAME];"
  ;;

entra-only-on)
  echo "⚠ This disables SQL authentication entirely."
  echo "  Confirm an Entra principal can sign in FIRST. Locking yourself out of a"
  echo "  4-hour deployment is a bad afternoon."
  read -rp "Continue? [y/N] " c; [[ "$c" =~ ^[Yy]$ ]] || exit 0
  az sql mi ad-only-auth enable -g "$RG" -n "$MI" -o yamlc
  ;;

entra-only-off)
  az sql mi ad-only-auth disable -g "$RG" -n "$MI" -o yamlc
  ;;

audit-on)
  LAW_ID=$(az monitor log-analytics workspace show -g "$RG" -n "$LAW_NAME" --query id -o tsv)
  az sql mi audit-policy update -g "$RG" -n "$MI" \
    --state Enabled \
    --log-analytics-target-state Enabled \
    --log-analytics-workspace-resource-id "$LAW_ID" \
    -o yamlc
  cat <<'EOF'

Audit records land in AzureDiagnostics with Category == "SQLSecurityAuditEvents".

⚠ Filter out `AzureSQLConnectivityChecker` from failed-login dashboards. MI runs
  an internal connectivity probe every 10 seconds that deliberately fails a login.
  Those entries are the platform's own health check, not an attack.
EOF
  ;;

defender-on)
  MI_ID=$(az sql mi show -g "$RG" -n "$MI" --query id -o tsv)
  az rest --method put \
    --url "https://management.azure.com${MI_ID}/providers/Microsoft.Security/advancedThreatProtectionSettings/Default?api-version=2020-02-01-preview" \
    --body '{"properties":{"state":"Enabled"}}' -o none
  echo "✓ Advanced Threat Protection enabled."
  echo
  echo "What you now get:"
  echo "  • Vulnerability assessment — scheduled scans vs a baseline. The findings"
  echo "    list is a genuinely good hardening to-do list."
  echo "  • Threat detection — SQL injection patterns, brute force, anomalous"
  echo "    access location/principal, exfiltration-shaped queries."
  ;;

tde-cmk)
  KV="${1:?key vault name}"; KEY="${2:?key name}"; UAI="${3:?user-assigned identity resource id}"

  echo "▸ Verifying the vault meets the requirements..."
  SD=$(az keyvault show -n "$KV" --query properties.enableSoftDelete -o tsv)
  PP=$(az keyvault show -n "$KV" --query properties.enablePurgeProtection -o tsv)
  if [[ "$SD" != "true" || "$PP" != "true" ]]; then
    echo "ERROR: the key vault needs BOTH soft-delete and purge protection enabled."
    echo "  az keyvault update -n $KV --enable-purge-protection true"
    exit 1
  fi

  PRINCIPAL_ID=$(az identity show --ids "$UAI" --query principalId -o tsv)
  echo "▸ Granting the managed identity wrap/unwrap on the key..."
  az keyvault set-policy -n "$KV" --object-id "$PRINCIPAL_ID" \
    --key-permissions get wrapKey unwrapKey -o none

  KEY_ID=$(az keyvault key show --vault-name "$KV" -n "$KEY" --query key.kid -o tsv)

  echo "▸ Assigning the identity to the instance and setting the TDE protector..."
  az sql mi update -g "$RG" -n "$MI" \
    --assign-identity --identity-type SystemAssigned,UserAssigned \
    --user-assigned-identity-id "$UAI" \
    --primary-user-assigned-identity-id "$UAI" \
    --key-id "$KEY_ID" -o none

  cat <<EOF

✓ Customer-managed TDE configured with $KEY_ID

You now own key lifecycle. Which means you also own the outage:
  • Deleting or disabling the key makes every database INACCESSIBLE.
  • Rotate on a schedule and keep the old key version until rotation completes.
  • The vault and the instance should be in the same region.
  • For a failover group, the SECONDARY needs access to the same key
    (or its own key in a vault in its region) — this does not replicate.
EOF
  ;;

tls-min)
  V="${1:?1.0, 1.1 or 1.2}"
  az sql mi update -g "$RG" -n "$MI" --minimal-tls-version "$V" -o yamlc
  echo "Clients below TLS $V will now fail to connect. Hope you checked first."
  ;;

public-endpoint-off)
  az sql mi update -g "$RG" -n "$MI" --public-data-endpoint-enabled false -o yamlc
  echo "✓ Public endpoint (port 3342) disabled."
  ;;

private-endpoint)
  VNET_RG="${1:?vnet resource group}"; VNET="${2:?vnet name}"; SUBNET="${3:?subnet name}"
  MI_ID=$(az sql mi show -g "$RG" -n "$MI" --query id -o tsv)

  # Private endpoint subnets must have network policies disabled.
  az network vnet subnet update -g "$VNET_RG" --vnet-name "$VNET" -n "$SUBNET" \
    --private-endpoint-network-policies Disabled -o none

  az network private-endpoint create \
    -g "$VNET_RG" -n "pe-${MI}" \
    --vnet-name "$VNET" --subnet "$SUBNET" \
    --private-connection-resource-id "$MI_ID" \
    --group-id managedInstance \
    --connection-name "pe-conn-${MI}" -o yamlc

  cat <<'EOF'

⚠ A private endpoint carries CLIENT traffic only. It cannot carry failover-group
  replication or Managed Instance link traffic — those need the VNet-local endpoint.
⚠ Always connect by FQDN. Connecting to MI by IP address is not supported.
EOF
  ;;

review)
  echo "════ Instance security posture ════"
  az sql mi show -g "$RG" -n "$MI" --query '{
      name: name,
      minimalTlsVersion: minimalTlsVersion,
      publicDataEndpointEnabled: publicDataEndpointEnabled,
      proxyOverride: proxyOverride,
      entraOnlyAuth: administrators.azureADOnlyAuthentication,
      entraAdmin: administrators.login,
      tdeKeyId: keyId,
      identityType: identity.type,
      backupRedundancy: currentBackupStorageRedundancy
    }' -o yamlc

  echo
  echo "════ Audit policy ════"
  az sql mi audit-policy show -g "$RG" -n "$MI" \
    --query '{state:state, logAnalytics:isAzureMonitorTargetEnabled, storage:storageEndpoint, retentionDays:retentionDays}' -o yamlc

  echo
  echo "════ Entra administrator ════"
  az sql mi ad-admin list -g "$RG" --mi "$MI" -o table 2>/dev/null || echo "(none set)"

  echo
  echo "════ Checklist ════"
  cat <<'EOF'
  [ ] Microsoft Entra admin set to a GROUP, not an individual
  [ ] Entra-only authentication enabled
  [ ] minimalTlsVersion = 1.2
  [ ] Public endpoint disabled
  [ ] SQL Audit → Log Analytics enabled
  [ ] Defender for SQL enabled, VA findings triaged
  [ ] TDE protector = customer-managed key (if required by policy)
  [ ] backupStorageRedundancy = Geo or GeoZone (Local/Zone block geo-restore)
  [ ] NSG allows 1433 only from known client ranges
  [ ] Azure RBAC reviewed — SQL MI Contributor does NOT grant data access
  [ ] Run security/security-hardening.sql for the in-engine half
EOF
  ;;

all)
  "$0" audit-on
  "$0" defender-on
  "$0" tls-min 1.2
  "$0" public-endpoint-off
  echo
  echo "Baseline applied. Not included (deliberately):"
  echo "  • entra-only-on  — verify Entra sign-in first, then run it"
  echo "  • tde-cmk        — needs a Key Vault and a user-assigned identity"
  "$0" review
  ;;

help|*)
  usage
  ;;
esac
