/* ═══════════════════════════════════════════════════════════════════════════════
   In-engine security hardening for Azure SQL Managed Instance

   The control-plane half is security/security-config.sh (Entra admin, audit,
   Defender, TDE CMK, TLS, endpoints). This file is the part you run as T-SQL.

   Run sections deliberately — most statements are commented out on purpose.
   ═══════════════════════════════════════════════════════════════════════════════ */


/* ══════════════════════════════════════════════════════════════════════════════
   1. MICROSOFT ENTRA LOGINS
   Server-scoped Entra logins are an MI-specific capability — Azure SQL Database
   cannot do this. They're the reason you can run a proper least-privilege model
   without a single stored password.
   ══════════════════════════════════════════════════════════════════════════════ */

-- 1.1 Create logins from Entra. Prefer GROUPS over individuals, always.
/*
CREATE LOGIN [SQL-MI-Admins]     FROM EXTERNAL PROVIDER;   -- Entra group
CREATE LOGIN [SQL-MI-Readers]    FROM EXTERNAL PROVIDER;
CREATE LOGIN [app-payments]      FROM EXTERNAL PROVIDER;   -- managed identity of an app

ALTER SERVER ROLE sysadmin ADD MEMBER [SQL-MI-Admins];
*/

-- 1.2 A managed identity as a login. This is how an App Service or Function
-- connects with zero credentials in config.
/*
CREATE LOGIN [my-app-service] FROM EXTERNAL PROVIDER;
USE [salesdb];
CREATE USER [my-app-service] FOR LOGIN [my-app-service];
ALTER ROLE db_datareader ADD MEMBER [my-app-service];
ALTER ROLE db_datawriter ADD MEMBER [my-app-service];
*/

-- 1.3 Verify who exists and how they authenticate.
SELECT
    name,
    type_desc,          -- EXTERNAL_LOGIN = Entra user/app, EXTERNAL_GROUP = Entra group,
                        -- SQL_LOGIN = password. Aim for zero SQL_LOGINs.
    is_disabled,
    create_date,
    modify_date
FROM sys.server_principals
WHERE type IN ('S', 'U', 'G', 'E', 'X')
  AND name NOT LIKE '##%'
  AND name NOT IN ('public')
ORDER BY type_desc, name;


/* ══════════════════════════════════════════════════════════════════════════════
   2. LEAST PRIVILEGE
   ══════════════════════════════════════════════════════════════════════════════ */

-- 2.1 Who has sysadmin and friends? Review this monthly and be ruthless.
SELECT
    r.name AS server_role,
    m.name AS member,
    m.type_desc,
    m.is_disabled
FROM sys.server_role_members AS rm
JOIN sys.server_principals AS r ON rm.role_principal_id = r.principal_id
JOIN sys.server_principals AS m ON rm.member_principal_id = m.principal_id
WHERE r.name IN ('sysadmin','securityadmin','serveradmin','setupadmin','processadmin','dbcreator','bulkadmin')
ORDER BY r.name;

-- 2.2 Database-level role membership.
SELECT
    DB_NAME()             AS database_name,
    r.name                AS database_role,
    m.name                AS member,
    m.type_desc,
    m.authentication_type_desc
FROM sys.database_role_members AS rm
JOIN sys.database_principals AS r ON rm.role_principal_id = r.principal_id
JOIN sys.database_principals AS m ON rm.member_principal_id = m.principal_id
ORDER BY r.name, m.name;

-- 2.3 Explicit permission grants outside of roles — the ones people forget about.
SELECT
    pr.name                AS principal_name,
    pr.type_desc           AS principal_type,
    pe.permission_name,
    pe.state_desc,
    pe.class_desc,
    OBJECT_NAME(pe.major_id) AS object_name
FROM sys.database_permissions AS pe
JOIN sys.database_principals AS pr ON pe.grantee_principal_id = pr.principal_id
WHERE pr.name NOT IN ('public','dbo','guest','INFORMATION_SCHEMA','sys')
ORDER BY pr.name, pe.permission_name;

-- 2.4 Custom application roles instead of db_owner. This is the pattern you want.
/*
CREATE ROLE app_readwrite;
GRANT SELECT, INSERT, UPDATE, DELETE ON SCHEMA::dbo TO app_readwrite;
GRANT EXECUTE ON SCHEMA::dbo TO app_readwrite;
ALTER ROLE app_readwrite ADD MEMBER [my-app-service];
*/

-- 2.5 Disable the guest user everywhere.
/*
REVOKE CONNECT FROM guest;
*/


/* ══════════════════════════════════════════════════════════════════════════════
   3. ENCRYPTION
   ══════════════════════════════════════════════════════════════════════════════ */

-- 3.1 TDE is on by default with a Microsoft-managed key. Verify.
SELECT
    DB_NAME(database_id)  AS database_name,
    encryption_state,     -- 3 = ENCRYPTED
    encryption_state_desc,
    key_algorithm,
    key_length,
    encryptor_type,       -- ASYMMETRIC KEY = customer-managed key in Key Vault
    percent_complete
FROM sys.dm_database_encryption_keys;

-- 3.2 Enable TDE on a database that somehow doesn't have it.
/*
ALTER DATABASE [salesdb] SET ENCRYPTION ON;
*/

-- 3.3 Always Encrypted — column-level encryption where keys NEVER enter the engine.
-- This protects data from the DBA and from Microsoft. It is the strongest option
-- and also the most invasive: many operations move client-side, and some T-SQL
-- stops working on encrypted columns.
-- Setup is done from SSMS / Azure Data Studio / PowerShell, not plain T-SQL.
-- With secure enclaves you additionally get range comparisons and in-place encryption.
SELECT
    cek.name                       AS column_encryption_key,
    cmk.name                       AS column_master_key,
    cmk.key_store_provider_name,
    cmk.key_path
FROM sys.column_encryption_keys AS cek
JOIN sys.column_encryption_key_values AS cekv ON cek.column_encryption_key_id = cekv.column_encryption_key_id
JOIN sys.column_master_keys AS cmk ON cekv.column_master_key_id = cmk.column_master_key_id;

-- 3.4 Which columns are encrypted?
SELECT
    OBJECT_NAME(c.object_id)  AS table_name,
    c.name                    AS column_name,
    cek.name                  AS encryption_key,
    c.encryption_type_desc     -- DETERMINISTIC allows equality; RANDOMIZED is stronger
FROM sys.columns AS c
JOIN sys.column_encryption_keys AS cek ON c.column_encryption_key_id = cek.column_encryption_key_id;


/* ══════════════════════════════════════════════════════════════════════════════
   4. DATA PROTECTION FEATURES
   ══════════════════════════════════════════════════════════════════════════════ */

-- 4.1 Dynamic Data Masking.
-- ⚠ This is a PRESENTATION-layer feature, not a security boundary. Anyone who can
--    run arbitrary queries can infer masked values. Use it to keep PII off a
--    support screen, never as your only control.
/*
ALTER TABLE dbo.Customers
  ALTER COLUMN Email    ADD MASKED WITH (FUNCTION = 'email()');
ALTER TABLE dbo.Customers
  ALTER COLUMN Phone    ADD MASKED WITH (FUNCTION = 'partial(0,"XXX-XXX-",4)');
ALTER TABLE dbo.Customers
  ALTER COLUMN Salary   ADD MASKED WITH (FUNCTION = 'random(1,100000)');

GRANT UNMASK TO [SQL-MI-Admins];
*/

SELECT
    OBJECT_NAME(object_id) AS table_name,
    name                   AS column_name,
    masking_function
FROM sys.masked_columns;

-- 4.2 Row-Level Security. This IS a real boundary — it's enforced by the engine
-- on every query path.
/*
CREATE SCHEMA sec;
GO
CREATE FUNCTION sec.fn_tenant_predicate(@TenantId INT)
RETURNS TABLE
WITH SCHEMABINDING
AS
    RETURN SELECT 1 AS ok
    WHERE @TenantId = CAST(SESSION_CONTEXT(N'TenantId') AS INT)
       OR IS_ROLEMEMBER('db_owner') = 1;
GO
CREATE SECURITY POLICY sec.TenantFilter
    ADD FILTER PREDICATE sec.fn_tenant_predicate(TenantId) ON dbo.Orders,
    ADD BLOCK  PREDICATE sec.fn_tenant_predicate(TenantId) ON dbo.Orders AFTER INSERT
    WITH (STATE = ON);
*/

SELECT
    p.name          AS policy_name,
    p.is_enabled,
    OBJECT_NAME(pr.target_object_id) AS target_table,
    pr.predicate_type_desc,
    pr.predicate_definition
FROM sys.security_policies AS p
JOIN sys.security_predicates AS pr ON p.object_id = pr.object_id;

-- 4.3 Data classification — labels feed Purview and Defender's exfiltration alerts.
/*
ADD SENSITIVITY CLASSIFICATION TO dbo.Customers.Email
    WITH (LABEL = 'Confidential - GDPR', INFORMATION_TYPE = 'Contact Info', RANK = HIGH);
*/

SELECT
    schema_name(o.schema_id) AS schema_name,
    o.name                   AS table_name,
    c.name                   AS column_name,
    sc.label,
    sc.information_type,
    sc.rank_desc
FROM sys.sensitivity_classifications AS sc
JOIN sys.objects AS o ON sc.major_id = o.object_id
JOIN sys.columns AS c ON sc.major_id = c.object_id AND sc.minor_id = c.column_id;


/* ══════════════════════════════════════════════════════════════════════════════
   5. SURFACE AREA
   ══════════════════════════════════════════════════════════════════════════════ */

-- 5.1 Review risky server configuration options.
SELECT name, value_in_use, description
FROM sys.configurations
WHERE name IN (
    'clr enabled',
    'clr strict security',
    'cross db ownership chaining',
    'Ole Automation Procedures',
    'remote access',
    'remote admin connections',
    'contained database authentication',
    'default trace enabled'
)
ORDER BY name;
-- xp_cmdshell is not available on MI at all — one thing you don't have to worry about.

-- 5.2 Linked servers — a classic lateral-movement path. Audit the credentials.
SELECT
    s.name          AS linked_server,
    s.product,
    s.provider,
    s.data_source,
    s.is_linked,
    s.is_rpc_out_enabled,
    l.remote_name,
    l.uses_self_credential
FROM sys.servers AS s
LEFT JOIN sys.linked_logins AS l ON s.server_id = l.server_id
WHERE s.server_id <> 0;
-- ⚠ Linked servers do NOT replicate to a failover-group secondary.

-- 5.3 Database-scoped credentials — check what they point at.
SELECT name, credential_identity, create_date, modify_date
FROM sys.database_scoped_credentials;

SELECT name, credential_identity, create_date, modify_date
FROM sys.credentials;


/* ══════════════════════════════════════════════════════════════════════════════
   6. AUDIT
   ══════════════════════════════════════════════════════════════════════════════ */

-- 6.1 Verify SQL Audit is running (enable it via security-config.sh audit-on).
SELECT
    a.name              AS audit_name,
    a.type_desc,
    a.on_failure_desc,
    s.status_desc,
    s.audit_file_path,
    s.status_date
FROM sys.server_audits AS a
LEFT JOIN sys.dm_server_audit_status AS s ON a.audit_id = s.audit_id;

-- 6.2 What action groups are being captured?
SELECT
    a.name AS audit_name,
    spec.name AS specification_name,
    spec.is_state_enabled,
    det.audit_action_name,
    det.audited_result
FROM sys.server_audit_specifications AS spec
JOIN sys.server_audits AS a ON spec.audit_guid = a.audit_guid
JOIN sys.server_audit_specification_details AS det ON spec.server_specification_id = det.server_specification_id;

-- 6.3 A reasonable server audit specification if you want engine-side control
-- in addition to the portal-configured policy.
/*
CREATE SERVER AUDIT SPECIFICATION [audit-spec-baseline]
FOR SERVER AUDIT [<your audit name>]
    ADD (FAILED_LOGIN_GROUP),
    ADD (SUCCESSFUL_LOGIN_GROUP),
    ADD (SERVER_ROLE_MEMBER_CHANGE_GROUP),
    ADD (DATABASE_ROLE_MEMBER_CHANGE_GROUP),
    ADD (SERVER_PERMISSION_CHANGE_GROUP),
    ADD (DATABASE_PERMISSION_CHANGE_GROUP),
    ADD (SCHEMA_OBJECT_CHANGE_GROUP),
    ADD (DATABASE_PRINCIPAL_CHANGE_GROUP),
    ADD (SERVER_PRINCIPAL_CHANGE_GROUP)
WITH (STATE = ON);
*/

-- 6.4 Reminder about the noise floor.
-- Azure SQL MI runs an internal connectivity test every 10 seconds that
-- deliberately attempts a login with a known-bad credential named
-- `AzureSQLConnectivityChecker`. Those failed logins appear in audit logs,
-- Extended Events, and the SQL error log. They are expected. Exclude them from
-- alerting or your failed-login signal is worthless.


/* ══════════════════════════════════════════════════════════════════════════════
   7. QUICK POSTURE SUMMARY
   ══════════════════════════════════════════════════════════════════════════════ */

SELECT 'Databases without TDE' AS finding,
       COUNT(*) AS count_
FROM sys.databases d
LEFT JOIN sys.dm_database_encryption_keys k ON d.database_id = k.database_id
WHERE d.database_id > 4 AND ISNULL(k.encryption_state, 0) <> 3
UNION ALL
SELECT 'SQL logins (should be 0 under Entra-only auth)',
       COUNT(*) FROM sys.server_principals WHERE type = 'S' AND name NOT LIKE '##%' AND name <> 'sa'
UNION ALL
SELECT 'Members of sysadmin',
       COUNT(*) FROM sys.server_role_members rm
       JOIN sys.server_principals r ON rm.role_principal_id = r.principal_id
       WHERE r.name = 'sysadmin'
UNION ALL
SELECT 'Linked servers',
       COUNT(*) FROM sys.servers WHERE server_id <> 0
UNION ALL
SELECT 'Server audits enabled',
       COUNT(*) FROM sys.dm_server_audit_status WHERE status_desc = 'STARTED';
