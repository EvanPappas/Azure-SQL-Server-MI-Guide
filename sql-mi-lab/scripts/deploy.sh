#!/usr/bin/env bash
#
# deploy.sh — validate, preview, deploy, and poll an Azure SQL Managed Instance.
#
# Usage:
#   export MI_ADMIN_PASSWORD='<strong password>'
#   ./scripts/deploy.sh [--what-if-only]
#
# The first instance in an empty subnet takes 1.5-6 hours. This script deploys
# with --no-wait and then polls, so you can Ctrl-C the poll loop without
# cancelling the deployment.

set -euo pipefail

DEPLOYMENT_NAME="sqlmi-lab-$(date +%Y%m%d-%H%M%S)"
LOCATION="${LOCATION:-eastus}"
TEMPLATE="infra/main.bicep"
PARAMS="infra/main.bicepparam"
WHAT_IF_ONLY=false

[[ "${1:-}" == "--what-if-only" ]] && WHAT_IF_ONLY=true

# ── Preflight ─────────────────────────────────────────────────────────────────
command -v az >/dev/null || { echo "ERROR: Azure CLI not found."; exit 1; }
az bicep version >/dev/null 2>&1 || az bicep install

if [[ -z "${MI_ADMIN_PASSWORD:-}" ]]; then
  echo "ERROR: MI_ADMIN_PASSWORD is not set."
  echo "       export MI_ADMIN_PASSWORD='<strong password>'"
  exit 1
fi

# MI password policy: 16-128 chars, 3 of {upper, lower, digit, non-alphanumeric},
# and it cannot contain the login name.
if [[ ${#MI_ADMIN_PASSWORD} -lt 16 ]]; then
  echo "ERROR: MI requires an admin password of at least 16 characters."
  exit 1
fi

SUB_ID=$(az account show --query id -o tsv)
SUB_NAME=$(az account show --query name -o tsv)
echo "Subscription : $SUB_NAME ($SUB_ID)"
echo "Location     : $LOCATION"
echo "Deployment   : $DEPLOYMENT_NAME"
echo

# Register the resource providers MI depends on. Silently no-ops if already done.
echo "▸ Ensuring resource providers are registered..."
for rp in Microsoft.Sql Microsoft.Network Microsoft.OperationalInsights Microsoft.Insights; do
  state=$(az provider show -n "$rp" --query registrationState -o tsv 2>/dev/null || echo "NotRegistered")
  if [[ "$state" != "Registered" ]]; then
    echo "  registering $rp (this can take a few minutes)..."
    az provider register -n "$rp" --wait
  fi
done

# ── Lint & validate ───────────────────────────────────────────────────────────
echo "▸ Building Bicep (lint)..."
az bicep build --file "$TEMPLATE" --stdout > /dev/null

echo "▸ Validating deployment..."
az deployment sub validate \
  --location "$LOCATION" \
  --template-file "$TEMPLATE" \
  --parameters "$PARAMS" \
  --parameters administratorLoginPassword="$MI_ADMIN_PASSWORD" \
  --output none

# ── What-if ───────────────────────────────────────────────────────────────────
# ALWAYS look at this before re-deploying an environment that already has an
# instance in it. If what-if proposes deleting NSG rules or routes named
# `Microsoft.Sql-managedInstances_UseOnly_mi-*`, STOP — set deployNetwork=false.
echo "▸ What-if preview..."
az deployment sub what-if \
  --location "$LOCATION" \
  --name "$DEPLOYMENT_NAME" \
  --template-file "$TEMPLATE" \
  --parameters "$PARAMS" \
  --parameters administratorLoginPassword="$MI_ADMIN_PASSWORD"

if $WHAT_IF_ONLY; then
  echo "▸ --what-if-only set. Stopping here."
  exit 0
fi

read -rp $'\nProceed with deployment? This can take several hours. [y/N] ' confirm
[[ "$confirm" =~ ^[Yy]$ ]] || { echo "Aborted."; exit 0; }

# ── Deploy ────────────────────────────────────────────────────────────────────
echo "▸ Starting deployment (async)..."
az deployment sub create \
  --location "$LOCATION" \
  --name "$DEPLOYMENT_NAME" \
  --template-file "$TEMPLATE" \
  --parameters "$PARAMS" \
  --parameters administratorLoginPassword="$MI_ADMIN_PASSWORD" \
  --no-wait

echo
echo "Deployment submitted. Polling every 2 minutes."
echo "Safe to Ctrl-C — the deployment continues server-side."
echo "Resume watching with:  az deployment sub show -n $DEPLOYMENT_NAME --query properties.provisioningState -o tsv"
echo

START=$(date +%s)
while true; do
  STATE=$(az deployment sub show -n "$DEPLOYMENT_NAME" --query properties.provisioningState -o tsv 2>/dev/null || echo "Unknown")
  ELAPSED=$(( ($(date +%s) - START) / 60 ))
  printf '[%3dm] %s\n' "$ELAPSED" "$STATE"

  case "$STATE" in
    Succeeded)
      echo
      echo "✓ Deployment succeeded."
      az deployment sub show -n "$DEPLOYMENT_NAME" --query properties.outputs -o jsonc
      echo
      echo "Next steps:"
      echo "  1. scripts/day2-operations.sh enable-db-diagnostics   # per-database logs"
      echo "  2. security/security-config.sh                        # Entra-only auth, audit, Defender"
      echo "  3. Connect from a VM in snet-management and run monitoring/tsql-health-checks.sql"
      break
      ;;
    Failed|Canceled)
      echo
      echo "✗ Deployment $STATE. Error detail:"
      az deployment sub show -n "$DEPLOYMENT_NAME" --query properties.error -o jsonc
      echo
      echo "Most common causes, in order:"
      echo "  • Subnet not delegated to Microsoft.Sql/managedInstances"
      echo "  • Subnet too small (need >= 32 addresses; see the sizing formula)"
      echo "  • No NSG or no route table attached to the subnet"
      echo "  • A private DNS zone in the VNet overriding blob.core.windows.net or similar"
      echo "  • Azure Policy denying networkIntentPolicies / serviceEndpointPolicies"
      echo "  • Managed instance name not globally unique"
      exit 1
      ;;
  esac
  sleep 120
done
