/* ═══════════════════════════════════════════════════════════════════════════════
   T-SQL health checks for Azure SQL Managed Instance

   Run against the instance (SSMS, Azure Data Studio, sqlcmd) from a VM inside the
   VNet, or over ExpressRoute/VPN.

   Connection string reminder:
     Server=<mi>.<dnszone>.database.windows.net;
     Encrypt=True; TrustServerCertificate=False;
     (add MultiSubnetFailover=True if you use a failover group listener)

   Layer 4 of the monitoring stack. Azure Monitor tells you the instance is
   unhappy; this tells you WHY.

   Each section is independent — run what you need.
   ═══════════════════════════════════════════════════════════════════════════════ */


/* ══════════════════════════════════════════════════════════════════════════════
   1. INSTANCE IDENTITY & CONFIGURATION
   ══════════════════════════════════════════════════════════════════════════════ */

-- 1.1 What am I connected to?
SELECT
    @@SERVERNAME                                            AS instance_name,
    SERVERPROPERTY('Edition')                               AS edition,
    SERVERPROPERTY('EngineEdition')                         AS engine_edition,   -- 8 = Managed Instance
    SERVERPROPERTY('ProductVersion')                        AS product_version,
    SERVERPROPERTY('ProductLevel')                          AS product_level,
    SERVERPROPERTY('Collation')                             AS instance_collation,
    SERVERPROPERTY('IsAdvancedAnalyticsInstalled')          AS advanced_analytics,
    CURRENT_TIMEZONE()                                      AS instance_timezone,
    SYSDATETIMEOFFSET()                                     AS current_time_local;

-- 1.2 Resource governance — the actual limits your instance is running under.
-- This is the authoritative view of what you bought.
SELECT
    instance_cap_cpu,
    instance_max_log_rate      / 1024.0 / 1024.0 AS max_log_rate_mbps,
    instance_max_worker_threads,
    volume_local_iops,
    volume_managed_xstore_iops,
    volume_external_xstore_iops,
    volume_type_local_iops,
    tempdb_log_file_number
FROM sys.dm_instance_resource_governance;

-- 1.3 Recent instance-level resource usage (MI-specific DMV, ~5 min grain).
SELECT TOP (100)
    start_time,
    end_time,
    avg_cpu_percent,
    avg_instance_cpu_percent,
    avg_instance_memory_percent,
    reserved_storage_mb,
    storage_space_used_mb,
    CAST(100.0 * storage_space_used_mb / NULLIF(reserved_storage_mb, 0) AS DECIMAL(5,1)) AS storage_pct_used,
    io_requests,
    io_bytes_read,
    io_bytes_written
FROM sys.server_resource_stats
ORDER BY start_time DESC;

-- 1.4 Uptime / last failover.
-- MI fails over during patching. A short uptime is normal, not alarming — but it
-- does explain an empty plan cache and a cold buffer pool.
SELECT
    sqlserver_start_time,
    DATEDIFF(HOUR, sqlserver_start_time, GETDATE()) AS hours_up
FROM sys.dm_os_sys_info;


/* ══════════════════════════════════════════════════════════════════════════════
   2. STORAGE — the #1 source of MI performance problems
   ══════════════════════════════════════════════════════════════════════════════ */

-- 2.1 Instance storage consumption against the reserved limit.
SELECT
    SUM(CAST(size AS BIGINT)) * 8 / 1024              AS total_allocated_mb,
    SUM(CAST(size AS BIGINT)) * 8 / 1024 / 1024       AS total_allocated_gb
FROM sys.master_files;
-- Compare with reserved_storage_mb from sys.server_resource_stats above.
-- Remember: you are billed for RESERVED storage, not this number.

-- 2.2 Per-file latency and size. ★ THE MOST IMPORTANT QUERY IN THIS FILE ON
--     CLASSIC GENERAL PURPOSE ★
--
-- On classic GP, IOPS and throughput are capped PER FILE by file size:
--     <=129 GiB  →   500 IOPS / 100 MiB/s
--     <=513 GiB  → 2,300 IOPS / 150 MiB/s
--     <=1025 GiB → 5,000 IOPS / 200 MiB/s
--     >1025 GiB  → 7,500 IOPS / 250 MiB/s
--
-- So a small, hot data file is throttled no matter how many vCores you bought.
-- The counter-intuitive fix is to GROW the file into the next bucket.
--
-- On Next-gen GP the per-file cap does not exist — quota is pooled instance-wide.
-- On Business Critical this is local SSD; high latency here means a query problem.
--
-- Read the numbers as: >20 ms sustained on data files is bad; >5 ms on log is bad.
SELECT
    DB_NAME(vfs.database_id)                        AS database_name,
    mf.name                                         AS logical_name,
    mf.type_desc                                    AS file_type,
    CAST(mf.size * 8.0 / 1024 / 1024 AS DECIMAL(10,2))  AS file_size_gb,
    CASE
        WHEN mf.size * 8.0 / 1024 / 1024 <= 129  THEN '500 IOPS / 100 MiB/s'
        WHEN mf.size * 8.0 / 1024 / 1024 <= 513  THEN '2300 IOPS / 150 MiB/s'
        WHEN mf.size * 8.0 / 1024 / 1024 <= 1025 THEN '5000 IOPS / 200 MiB/s'
        ELSE '7500 IOPS / 250 MiB/s'
    END                                             AS classic_gp_file_quota,
    vfs.num_of_reads,
    CAST(vfs.io_stall_read_ms  * 1.0 / NULLIF(vfs.num_of_reads, 0)  AS DECIMAL(10,2)) AS avg_read_latency_ms,
    vfs.num_of_writes,
    CAST(vfs.io_stall_write_ms * 1.0 / NULLIF(vfs.num_of_writes, 0) AS DECIMAL(10,2)) AS avg_write_latency_ms,
    CAST(vfs.num_of_bytes_read    / 1024.0 / 1024 / 1024 AS DECIMAL(12,2)) AS total_gb_read,
    CAST(vfs.num_of_bytes_written / 1024.0 / 1024 / 1024 AS DECIMAL(12,2)) AS total_gb_written
FROM sys.dm_io_virtual_file_stats(NULL, NULL) AS vfs
JOIN sys.master_files AS mf
  ON vfs.database_id = mf.database_id AND vfs.file_id = mf.file_id
ORDER BY avg_read_latency_ms DESC;

-- 2.3 Free space inside each file — where can you reclaim, where must you grow?
-- Run in the context of a specific database.
SELECT
    name                                                            AS logical_name,
    type_desc,
    CAST(size * 8.0 / 1024 AS DECIMAL(10,1))                        AS size_mb,
    CAST(FILEPROPERTY(name, 'SpaceUsed') * 8.0 / 1024 AS DECIMAL(10,1)) AS used_mb,
    CAST((size - FILEPROPERTY(name, 'SpaceUsed')) * 8.0 / 1024 AS DECIMAL(10,1)) AS free_mb,
    CAST(100.0 * FILEPROPERTY(name, 'SpaceUsed') / NULLIF(size, 0) AS DECIMAL(5,1)) AS pct_used,
    growth,
    is_percent_growth,
    max_size
FROM sys.database_files;

-- 2.4 Database sizes across the instance.
SELECT
    DB_NAME(database_id)                                                   AS database_name,
    CAST(SUM(CASE WHEN type = 0 THEN size END) * 8.0 / 1024 / 1024 AS DECIMAL(10,2)) AS data_gb,
    CAST(SUM(CASE WHEN type = 1 THEN size END) * 8.0 / 1024 / 1024 AS DECIMAL(10,2)) AS log_gb,
    COUNT(*)                                                               AS file_count
FROM sys.master_files
WHERE database_id > 4
GROUP BY database_id
ORDER BY data_gb DESC;


/* ══════════════════════════════════════════════════════════════════════════════
   3. WAIT STATISTICS — what is the instance waiting on?
   ══════════════════════════════════════════════════════════════════════════════ */

-- 3.1 Top waits, with the benign ones filtered out.
-- Read this as a ranking of where your time goes, not as a list of problems.
WITH waits AS (
    SELECT
        wait_type,
        wait_time_ms / 1000.0                              AS wait_sec,
        (wait_time_ms - signal_wait_time_ms) / 1000.0      AS resource_sec,
        signal_wait_time_ms / 1000.0                       AS signal_sec,
        waiting_tasks_count                                AS wait_count,
        100.0 * wait_time_ms / SUM(wait_time_ms) OVER ()   AS pct
    FROM sys.dm_os_wait_stats
    WHERE waiting_tasks_count > 0
      AND wait_type NOT IN (
          'CLR_SEMAPHORE','LAZYWRITER_SLEEP','RESOURCE_QUEUE','SLEEP_TASK',
          'SLEEP_SYSTEMTASK','SQLTRACE_BUFFER_FLUSH','WAITFOR','LOGMGR_QUEUE',
          'CHECKPOINT_QUEUE','REQUEST_FOR_DEADLOCK_SEARCH','XE_TIMER_EVENT',
          'BROKER_TO_FLUSH','BROKER_TASK_STOP','CLR_MANUAL_EVENT','CLR_AUTO_EVENT',
          'DISPATCHER_QUEUE_SEMAPHORE','FT_IFTS_SCHEDULER_IDLE_WAIT','XE_DISPATCHER_WAIT',
          'XE_DISPATCHER_JOIN','SQLTRACE_INCREMENTAL_FLUSH_SLEEP','BROKER_EVENTHANDLER',
          'TRACEWRITE','FT_IFTSHC_MUTEX','SQLTRACE_WAIT_ENTRIES','BROKER_RECEIVE_WAITFOR',
          'ONDEMAND_TASK_QUEUE','DBMIRROR_EVENTS_QUEUE','DBMIRRORING_CMD',
          'DIRTY_PAGE_POLL','HADR_FILESTREAM_IOMGR_IOCOMPLETION','SP_SERVER_DIAGNOSTICS_SLEEP',
          'QDS_PERSIST_TASK_MAIN_LOOP_SLEEP','QDS_ASYNC_QUEUE','QDS_CLEANUP_STALE_QUERIES_TASK_MAIN_LOOP_SLEEP',
          'HADR_CLUSAPI_CALL','HADR_LOGCAPTURE_WAIT','HADR_NOTIFICATION_DEQUEUE',
          'HADR_TIMER_TASK','HADR_WORK_QUEUE','PARALLEL_REDO_DRAIN_WORKER',
          'PARALLEL_REDO_LOG_CACHE','PARALLEL_REDO_TRAN_LIST','PARALLEL_REDO_WORKER_SYNC',
          'PARALLEL_REDO_WORKER_WAIT_WORK','PREEMPTIVE_XE_GETTARGETSTATE',
          'PVS_PREALLOCATE','SLEEP_DBSTARTUP','SLEEP_DCOMSTARTUP','SLEEP_MASTERDBREADY',
          'SLEEP_MASTERMDREADY','SLEEP_MASTERUPGRADED','SLEEP_MSDBSTARTUP',
          'SLEEP_RETRY_VIRTUALALLOC','SLEEP_TEMPDBSTARTUP','SLEEP_WORKSPACE_ALLOCATEPAGE',
          'STARTUP_DEPENDENCY_MANAGER','QDS_SHUTDOWN_QUEUE','WAIT_XTP_OFFLINE_CKPT_NEW_LOG'
      )
)
SELECT TOP (20)
    wait_type,
    CAST(wait_sec AS DECIMAL(14,2))                    AS wait_sec,
    CAST(resource_sec AS DECIMAL(14,2))                AS resource_sec,
    CAST(signal_sec AS DECIMAL(14,2))                  AS signal_sec,   -- high = CPU pressure
    wait_count,
    CAST(wait_sec * 1000.0 / NULLIF(wait_count,0) AS DECIMAL(14,2)) AS avg_wait_ms,
    CAST(pct AS DECIMAL(5,2))                          AS pct_of_total
FROM waits
ORDER BY wait_sec DESC;
/*
   Quick interpretation guide:
     PAGEIOLATCH_*      Reading data pages from storage. On classic GP → check §2.2 file sizes.
     WRITELOG           Transaction log writes. GP has an instance-level log throughput cap.
     LCK_M_*            Blocking. Find the head blocker in §4.2.
     SOS_SCHEDULER_YIELD CPU pressure — or a plan scanning far too much.
     RESOURCE_SEMAPHORE Memory grants queueing. Candidate for flexible memory.
     CXPACKET/CXCONSUMER Parallelism. Tune MAXDOP and cost threshold, don't just set MAXDOP 1.
     THREADPOOL         Worker thread exhaustion — usually caused by severe blocking.
     ASYNC_NETWORK_IO   The CLIENT is slow to consume results. Not a server problem.
     High signal_sec relative to resource_sec across the board = CPU starvation.
*/

-- 3.2 Reset wait stats to get a clean measurement window.
-- Uncomment deliberately; it clears history for everyone.
-- DBCC SQLPERF('sys.dm_os_wait_stats', CLEAR);


/* ══════════════════════════════════════════════════════════════════════════════
   4. WHAT IS HAPPENING RIGHT NOW
   ══════════════════════════════════════════════════════════════════════════════ */

-- 4.1 Active requests with their text and plan.
SELECT
    r.session_id,
    r.status,
    r.command,
    DB_NAME(r.database_id)                          AS database_name,
    r.blocking_session_id,
    r.wait_type,
    r.wait_time                                     AS wait_time_ms,
    r.last_wait_type,
    r.cpu_time,
    r.total_elapsed_time                            AS elapsed_ms,
    r.reads, r.writes, r.logical_reads,
    r.row_count,
    r.open_transaction_count,
    s.login_name,
    s.host_name,
    s.program_name,
    SUBSTRING(t.text,
        (r.statement_start_offset / 2) + 1,
        ((CASE r.statement_end_offset WHEN -1 THEN DATALENGTH(t.text) ELSE r.statement_end_offset END
          - r.statement_start_offset) / 2) + 1)      AS running_statement,
    qp.query_plan
FROM sys.dm_exec_requests AS r
JOIN sys.dm_exec_sessions AS s ON r.session_id = s.session_id
CROSS APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
OUTER APPLY sys.dm_exec_query_plan(r.plan_handle) AS qp
WHERE r.session_id <> @@SPID
  AND s.is_user_process = 1
ORDER BY r.total_elapsed_time DESC;

-- 4.2 Blocking chains — find the head blocker.
WITH blocking AS (
    SELECT
        r.session_id,
        r.blocking_session_id,
        r.wait_type,
        r.wait_time,
        r.wait_resource,
        DB_NAME(r.database_id) AS database_name,
        t.text                 AS sql_text
    FROM sys.dm_exec_requests AS r
    CROSS APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
    WHERE r.blocking_session_id <> 0
)
SELECT
    b.session_id                AS blocked_session,
    b.blocking_session_id       AS blocker_session,
    b.wait_type,
    b.wait_time                 AS blocked_ms,
    b.wait_resource,
    b.database_name,
    b.sql_text                  AS blocked_sql,
    bt.text                     AS blocker_sql,
    bs.login_name               AS blocker_login,
    bs.host_name                AS blocker_host,
    bs.program_name             AS blocker_program
FROM blocking AS b
LEFT JOIN sys.dm_exec_connections AS c ON b.blocking_session_id = c.session_id
OUTER APPLY sys.dm_exec_sql_text(c.most_recent_sql_handle) AS bt
LEFT JOIN sys.dm_exec_sessions AS bs ON b.blocking_session_id = bs.session_id
ORDER BY b.wait_time DESC;

-- 4.3 Open transactions — the usual reason the log won't truncate.
SELECT
    st.session_id,
    DB_NAME(dt.database_id)          AS database_name,
    at.name                          AS transaction_name,
    at.transaction_begin_time,
    DATEDIFF(SECOND, at.transaction_begin_time, GETDATE()) AS open_seconds,
    dt.database_transaction_log_bytes_used / 1024.0 / 1024 AS log_mb_used,
    s.login_name, s.host_name, s.program_name,
    t.text                           AS last_statement
FROM sys.dm_tran_active_transactions AS at
JOIN sys.dm_tran_session_transactions AS st ON at.transaction_id = st.transaction_id
JOIN sys.dm_tran_database_transactions AS dt ON at.transaction_id = dt.transaction_id
JOIN sys.dm_exec_sessions AS s ON st.session_id = s.session_id
LEFT JOIN sys.dm_exec_connections AS c ON s.session_id = c.session_id
OUTER APPLY sys.dm_exec_sql_text(c.most_recent_sql_handle) AS t
ORDER BY at.transaction_begin_time;

-- 4.4 Connection inventory — who's connected, over which endpoint.
-- net_transport 'TCP' + a client IP inside the subnet = VNet-local, Redirect working.
SELECT
    s.login_name,
    s.program_name,
    s.host_name,
    c.client_net_address,
    c.local_tcp_port,
    c.net_transport,
    c.encrypt_option,
    c.protocol_type,
    COUNT(*) AS connections
FROM sys.dm_exec_sessions AS s
JOIN sys.dm_exec_connections AS c ON s.session_id = c.session_id
WHERE s.is_user_process = 1
GROUP BY s.login_name, s.program_name, s.host_name,
         c.client_net_address, c.local_tcp_port, c.net_transport,
         c.encrypt_option, c.protocol_type
ORDER BY connections DESC;


/* ══════════════════════════════════════════════════════════════════════════════
   5. QUERY STORE
   ══════════════════════════════════════════════════════════════════════════════ */

-- 5.1 Is Query Store configured sensibly? Run per database.
SELECT
    actual_state_desc,
    desired_state_desc,
    readonly_reason,                     -- non-zero = it stopped collecting. Usually "storage full".
    current_storage_size_mb,
    max_storage_size_mb,
    CAST(100.0 * current_storage_size_mb / NULLIF(max_storage_size_mb,0) AS DECIMAL(5,1)) AS pct_full,
    query_capture_mode_desc,
    stale_query_threshold_days,
    interval_length_minutes,
    size_based_cleanup_mode_desc
FROM sys.database_query_store_options;
-- If readonly_reason <> 0, Query Store has silently stopped recording. Fix it:
--   ALTER DATABASE CURRENT SET QUERY_STORE (MAX_STORAGE_SIZE_MB = 2048, QUERY_CAPTURE_MODE = AUTO);
--   ALTER DATABASE CURRENT SET QUERY_STORE CLEAR;

-- 5.2 Top resource-consuming queries, last 24 hours.
SELECT TOP (25)
    q.query_id,
    qt.query_sql_text,
    SUM(rs.count_executions)                                        AS executions,
    CAST(AVG(rs.avg_duration) / 1000.0 AS DECIMAL(12,2))            AS avg_duration_ms,
    CAST(MAX(rs.max_duration) / 1000.0 AS DECIMAL(12,2))            AS max_duration_ms,
    CAST(AVG(rs.avg_cpu_time) / 1000.0 AS DECIMAL(12,2))            AS avg_cpu_ms,
    CAST(AVG(rs.avg_logical_io_reads) AS DECIMAL(18,0))             AS avg_logical_reads,
    CAST(AVG(rs.avg_physical_io_reads) AS DECIMAL(18,0))            AS avg_physical_reads,
    CAST(SUM(rs.count_executions * rs.avg_cpu_time) / 1000000.0 AS DECIMAL(14,2)) AS total_cpu_sec,
    COUNT(DISTINCT p.plan_id)                                       AS distinct_plans
FROM sys.query_store_query AS q
JOIN sys.query_store_query_text AS qt ON q.query_text_id = qt.query_text_id
JOIN sys.query_store_plan AS p        ON q.query_id = p.query_id
JOIN sys.query_store_runtime_stats AS rs ON p.plan_id = rs.plan_id
JOIN sys.query_store_runtime_stats_interval AS rsi ON rs.runtime_stats_interval_id = rsi.runtime_stats_interval_id
WHERE rsi.start_time > DATEADD(HOUR, -24, GETUTCDATE())
GROUP BY q.query_id, qt.query_sql_text
ORDER BY total_cpu_sec DESC;

-- 5.3 Queries with multiple plans — the classic plan-regression signature.
-- More than one plan for the same query with wildly different durations means the
-- optimizer changed its mind. This is what FORCE_LAST_GOOD_PLAN fixes automatically.
SELECT
    q.query_id,
    qt.query_sql_text,
    COUNT(DISTINCT p.plan_id)                                AS plan_count,
    CAST(MIN(rs.avg_duration) / 1000.0 AS DECIMAL(12,2))     AS best_avg_ms,
    CAST(MAX(rs.avg_duration) / 1000.0 AS DECIMAL(12,2))     AS worst_avg_ms,
    CAST(MAX(rs.avg_duration) / NULLIF(MIN(rs.avg_duration),0) AS DECIMAL(8,1)) AS regression_factor
FROM sys.query_store_query AS q
JOIN sys.query_store_query_text AS qt ON q.query_text_id = qt.query_text_id
JOIN sys.query_store_plan AS p        ON q.query_id = p.query_id
JOIN sys.query_store_runtime_stats AS rs ON p.plan_id = rs.plan_id
GROUP BY q.query_id, qt.query_sql_text
HAVING COUNT(DISTINCT p.plan_id) > 1
   AND MAX(rs.avg_duration) / NULLIF(MIN(rs.avg_duration),0) > 2
ORDER BY regression_factor DESC;

-- 5.4 Enable automatic plan correction. Do this on every database.
-- ALTER DATABASE CURRENT SET AUTOMATIC_TUNING (FORCE_LAST_GOOD_PLAN = ON);

-- 5.5 Verify automatic tuning state.
SELECT name, desired_state_desc, actual_state_desc, reason_desc
FROM sys.database_automatic_tuning_options;


/* ══════════════════════════════════════════════════════════════════════════════
   6. INDEXES
   ══════════════════════════════════════════════════════════════════════════════ */

-- 6.1 Missing index suggestions, ranked by estimated benefit.
-- Treat these as HINTS, not instructions. Consolidate overlapping suggestions and
-- never blindly create every one — write cost is real.
SELECT TOP (25)
    CAST(migs.avg_total_user_cost * migs.avg_user_impact * (migs.user_seeks + migs.user_scans) AS DECIMAL(18,2)) AS improvement_measure,
    DB_NAME(mid.database_id)  AS database_name,
    OBJECT_NAME(mid.object_id, mid.database_id) AS table_name,
    migs.user_seeks, migs.user_scans, migs.last_user_seek,
    CAST(migs.avg_user_impact AS DECIMAL(5,1)) AS avg_impact_pct,
    'CREATE INDEX IX_' + OBJECT_NAME(mid.object_id, mid.database_id) + '_'
        + REPLACE(REPLACE(REPLACE(ISNULL(mid.equality_columns, mid.inequality_columns), '[',''),']',''), ', ','_')
        + ' ON ' + mid.statement
        + ' (' + ISNULL(mid.equality_columns, '')
        + CASE WHEN mid.equality_columns IS NOT NULL AND mid.inequality_columns IS NOT NULL THEN ',' ELSE '' END
        + ISNULL(mid.inequality_columns, '') + ')'
        + ISNULL(' INCLUDE (' + mid.included_columns + ')', '') AS create_statement
FROM sys.dm_db_missing_index_groups AS mig
JOIN sys.dm_db_missing_index_group_stats AS migs ON mig.index_group_handle = migs.group_handle
JOIN sys.dm_db_missing_index_details AS mid ON mig.index_handle = mid.index_handle
ORDER BY improvement_measure DESC;

-- 6.2 Unused and write-heavy indexes — candidates to drop.
-- Sanity check first: these counters reset on failover, so a short uptime
-- (see §1.4) makes everything look unused.
SELECT
    OBJECT_NAME(i.object_id)                AS table_name,
    i.name                                  AS index_name,
    i.type_desc,
    ISNULL(s.user_seeks, 0)                 AS seeks,
    ISNULL(s.user_scans, 0)                 AS scans,
    ISNULL(s.user_lookups, 0)               AS lookups,
    ISNULL(s.user_updates, 0)               AS updates,
    ISNULL(s.user_seeks,0) + ISNULL(s.user_scans,0) + ISNULL(s.user_lookups,0) AS total_reads,
    s.last_user_seek, s.last_user_scan, s.last_user_update
FROM sys.indexes AS i
LEFT JOIN sys.dm_db_index_usage_stats AS s
       ON i.object_id = s.object_id AND i.index_id = s.index_id AND s.database_id = DB_ID()
JOIN sys.objects AS o ON i.object_id = o.object_id
WHERE o.is_ms_shipped = 0
  AND i.type_desc <> 'HEAP'
  AND i.is_primary_key = 0
  AND i.is_unique_constraint = 0
  AND ISNULL(s.user_seeks,0) + ISNULL(s.user_scans,0) + ISNULL(s.user_lookups,0) < ISNULL(s.user_updates,0)
ORDER BY updates DESC;

-- 6.3 Fragmentation. LIMITED mode is cheap; DETAILED will hurt on a large DB.
SELECT
    OBJECT_NAME(ips.object_id)                       AS table_name,
    i.name                                           AS index_name,
    ips.index_type_desc,
    CAST(ips.avg_fragmentation_in_percent AS DECIMAL(5,1)) AS fragmentation_pct,
    ips.page_count,
    CASE
        WHEN ips.avg_fragmentation_in_percent > 30 THEN 'REBUILD'
        WHEN ips.avg_fragmentation_in_percent > 10 THEN 'REORGANIZE'
        ELSE 'OK'
    END                                              AS recommendation
FROM sys.dm_db_index_physical_stats(DB_ID(), NULL, NULL, NULL, 'LIMITED') AS ips
JOIN sys.indexes AS i ON ips.object_id = i.object_id AND ips.index_id = i.index_id
WHERE ips.page_count > 1000          -- ignore small indexes; fragmentation is irrelevant there
  AND ips.avg_fragmentation_in_percent > 10
ORDER BY ips.avg_fragmentation_in_percent DESC;

-- 6.4 Stale statistics.
SELECT
    OBJECT_NAME(s.object_id)  AS table_name,
    s.name                    AS stat_name,
    sp.last_updated,
    sp.rows,
    sp.rows_sampled,
    CAST(100.0 * sp.rows_sampled / NULLIF(sp.rows,0) AS DECIMAL(5,1)) AS sample_pct,
    sp.modification_counter,
    CAST(100.0 * sp.modification_counter / NULLIF(sp.rows,0) AS DECIMAL(8,1)) AS pct_modified
FROM sys.stats AS s
CROSS APPLY sys.dm_db_stats_properties(s.object_id, s.stats_id) AS sp
JOIN sys.objects AS o ON s.object_id = o.object_id
WHERE o.is_ms_shipped = 0
  AND sp.rows > 10000
  AND (sp.last_updated < DATEADD(DAY, -7, GETDATE()) OR sp.modification_counter > sp.rows * 0.2)
ORDER BY pct_modified DESC;


/* ══════════════════════════════════════════════════════════════════════════════
   7. BACKUPS
   ══════════════════════════════════════════════════════════════════════════════ */

-- 7.1 Most recent automated backup per database.
-- MI takes fulls ~weekly, diffs ~every 12-24h, logs every 5-10 min. You cannot
-- disable this and you should not try to run your own non-COPY_ONLY fulls.
SELECT
    d.name                            AS database_name,
    MAX(CASE WHEN b.type = 'D' THEN b.backup_finish_date END) AS last_full,
    MAX(CASE WHEN b.type = 'I' THEN b.backup_finish_date END) AS last_differential,
    MAX(CASE WHEN b.type = 'L' THEN b.backup_finish_date END) AS last_log,
    DATEDIFF(MINUTE, MAX(CASE WHEN b.type = 'L' THEN b.backup_finish_date END), GETDATE()) AS minutes_since_log_backup
FROM sys.databases AS d
LEFT JOIN msdb.dbo.backupset AS b ON d.name = b.database_name
WHERE d.database_id > 4
GROUP BY d.name
ORDER BY d.name;
-- minutes_since_log_backup consistently > 30 is worth investigating.

-- 7.2 Recovery model and log reuse blockers.
-- log_reuse_wait_desc is the answer to "why is my log growing?"
SELECT
    name,
    recovery_model_desc,
    state_desc,
    log_reuse_wait_desc,     -- ACTIVE_TRANSACTION, LOG_BACKUP, REPLICATION, AVAILABILITY_REPLICA...
    is_read_committed_snapshot_on,
    is_auto_create_stats_on,
    is_auto_update_stats_on,
    compatibility_level,     -- check this after a migration!
    collation_name
FROM sys.databases
WHERE database_id > 4;


/* ══════════════════════════════════════════════════════════════════════════════
   8. SECURITY POSTURE
   ══════════════════════════════════════════════════════════════════════════════ */

-- 8.1 Server principals, with Entra logins highlighted.
SELECT
    name,
    type_desc,          -- EXTERNAL_LOGIN / EXTERNAL_GROUP = Microsoft Entra
    is_disabled,
    create_date,
    modify_date,
    default_database_name
FROM sys.server_principals
WHERE type NOT IN ('R')
  AND name NOT LIKE '##%'
ORDER BY type_desc, name;

-- 8.2 Members of high-privilege server roles. Review this monthly.
SELECT
    r.name  AS server_role,
    m.name  AS member_name,
    m.type_desc,
    m.is_disabled
FROM sys.server_role_members AS rm
JOIN sys.server_principals AS r ON rm.role_principal_id = r.principal_id
JOIN sys.server_principals AS m ON rm.member_principal_id = m.principal_id
WHERE r.name IN ('sysadmin', 'securityadmin', 'serveradmin', 'dbcreator')
ORDER BY r.name, m.name;

-- 8.3 TDE status — should be ON for every user database.
SELECT
    DB_NAME(database_id)          AS database_name,
    encryption_state,             -- 3 = encrypted
    encryption_state_desc,
    key_algorithm,
    key_length,
    percent_complete,
    encryptor_type                -- 'ASYMMETRIC KEY' when using a customer-managed key
FROM sys.dm_database_encryption_keys;

-- 8.4 SQL Server Audit configuration.
SELECT a.name AS audit_name, a.type_desc, a.on_failure_desc, s.status_desc, s.audit_file_path
FROM sys.server_audits AS a
LEFT JOIN sys.dm_server_audit_status AS s ON a.audit_id = s.audit_id;


/* ══════════════════════════════════════════════════════════════════════════════
   9. SQL AGENT (the reason many people chose MI over SQL Database)
   ══════════════════════════════════════════════════════════════════════════════ */

-- 9.1 Job inventory and last outcome.
SELECT
    j.name                        AS job_name,
    j.enabled,
    j.description,
    ja.last_executed_step_date,
    CASE h.run_status
        WHEN 0 THEN 'Failed' WHEN 1 THEN 'Succeeded' WHEN 2 THEN 'Retry'
        WHEN 3 THEN 'Canceled' ELSE 'Unknown'
    END                           AS last_outcome,
    h.run_date, h.run_time, h.run_duration
FROM msdb.dbo.sysjobs AS j
LEFT JOIN msdb.dbo.sysjobactivity AS ja ON j.job_id = ja.job_id
OUTER APPLY (
    SELECT TOP (1) run_status, run_date, run_time, run_duration
    FROM msdb.dbo.sysjobhistory
    WHERE job_id = j.job_id AND step_id = 0
    ORDER BY run_date DESC, run_time DESC
) AS h
ORDER BY j.name;

-- 9.2 Recent job failures.
SELECT TOP (50)
    j.name AS job_name,
    h.step_name,
    msdb.dbo.agent_datetime(h.run_date, h.run_time) AS run_datetime,
    h.run_duration,
    h.message
FROM msdb.dbo.sysjobhistory AS h
JOIN msdb.dbo.sysjobs AS j ON h.job_id = j.job_id
WHERE h.run_status = 0
ORDER BY h.run_date DESC, h.run_time DESC;
-- ⚠ SQL Agent jobs do NOT replicate to a failover-group secondary. Script them.


/* ══════════════════════════════════════════════════════════════════════════════
   10. MEMORY
   ══════════════════════════════════════════════════════════════════════════════ */

-- 10.1 Buffer pool distribution by database.
SELECT
    CASE WHEN database_id = 32767 THEN 'ResourceDB' ELSE DB_NAME(database_id) END AS database_name,
    COUNT(*) * 8 / 1024      AS cached_mb,
    COUNT(*)                 AS cached_pages
FROM sys.dm_os_buffer_descriptors
GROUP BY database_id
ORDER BY cached_mb DESC;

-- 10.2 Page life expectancy and memory grants pending.
-- PLE is a trend, not a threshold. A sudden collapse means something started
-- scanning far more data than usual.
SELECT object_name, counter_name, instance_name, cntr_value
FROM sys.dm_os_performance_counters
WHERE counter_name IN (
    'Page life expectancy',
    'Memory Grants Pending',      -- > 0 sustained = memory pressure
    'Memory Grants Outstanding',
    'Target Server Memory (KB)',
    'Total Server Memory (KB)',
    'Buffer cache hit ratio'
);

-- 10.3 Top memory clerks.
SELECT TOP (15)
    type,
    SUM(pages_kb) / 1024 AS memory_mb
FROM sys.dm_os_memory_clerks
GROUP BY type
ORDER BY memory_mb DESC;
