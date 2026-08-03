using 'main.bicep'

// ── Core ──────────────────────────────────────────────────────────────────────
param resourceGroupName = 'rg-sqlmi-lab'
param location = 'eastus'
param namePrefix = 'sqlmi'
param environment = 'dev'

// ── Network ───────────────────────────────────────────────────────────────────
// FIRST RUN: true. EVERY RUN AFTER THAT: false.
param deployNetwork = true

param vnetAddressPrefix = '10.10.0.0/16'

// /26 = 64 addresses.
//   5 (Azure) + 8 (VM group) + 4 (one GP instance incl. headroom for a scale op) = 17
//   Room for ~3 GP instances in one VM group. Use /24 for anything production-shaped.
//   You CANNOT resize this once the instance exists.
param miSubnetPrefix = '10.10.0.0/26'
param mgmtSubnetPrefix = '10.10.1.0/24'
param allowedClientCidr = '10.10.1.0/24'

// ── Instance ──────────────────────────────────────────────────────────────────
// Must be globally unique across all of Azure.
param managedInstanceName = 'mi-sqlmi-lab-01'

param tier = 'GeneralPurpose'
param family = 'Gen5'
param vCores = 8
param storageSizeInGB = 256          // multiple of 32

param isGeneralPurposeV2 = true      // Next-gen General Purpose
param storageIOps = 0                // 0 = free 3 IOPS/GB (256 GB → 768 IOPS)
param memorySizeInGB = 0             // 0 = default; flexible memory needs premium-series

// Switch to 'BasePrice' if you have SQL Server licences with Software Assurance.
// That is roughly a 40% saving for one word.
param licenseType = 'LicenseIncluded'

param zoneRedundant = false          // BC only; incompatible with Next-gen GP
param backupStorageRedundancy = 'Geo' // Local/Zone would block geo-restore

// ── Connectivity ──────────────────────────────────────────────────────────────
param publicDataEndpointEnabled = false
param proxyOverride = 'Redirect'

// ── IMMUTABLE — get these right the first time ────────────────────────────────
param collation = 'SQL_Latin1_General_CP1_CI_AS'
param timezoneId = 'UTC'
param databaseFormat = 'AlwaysUpToDate'

// ── Auth ──────────────────────────────────────────────────────────────────────
param administratorLogin = 'sqladmin'

// NEVER hard-code this. Supply at deploy time:
//   az deployment sub create ... --parameters administratorLoginPassword="$MI_ADMIN_PASSWORD"
// or use a Key Vault reference: getSecret() from an existing vault.
param administratorLoginPassword = readEnvironmentVariable('MI_ADMIN_PASSWORD', '')

// Prefer a GROUP over a user.
param entraAdminName = ''            // e.g. 'SQL MI Admins'
param entraAdminObjectId = ''        // the group's object ID
param entraAdminPrincipalType = 'Group'
param entraOnlyAuthentication = false // flip to true after verifying Entra sign-in

// ── Monitoring ────────────────────────────────────────────────────────────────
param logAnalyticsRetentionDays = 90
param alertEmails = []               // e.g. ['dba-oncall@contoso.com']

// Next-gen GP @ 8 vCores. See the table in the guide, §3.
param maxIops = 12800
