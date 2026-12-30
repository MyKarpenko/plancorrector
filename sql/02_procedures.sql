/*
    PlanCorrector - procedures.
    SQLCMD variable: ToolDatabase.
    SPDX-License-Identifier: MIT
*/
USE [$(ToolDatabase)];
GO
SET ANSI_NULLS, QUOTED_IDENTIFIER ON;
GO
/* Adds a database, or changes its mode. */
CREATE OR ALTER PROCEDURE plancorrector.set_target
    @database_name sysname,
    @mode          varchar(10) = 'observe'
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE plancorrector.target SET mode = @mode, changed_at = SYSUTCDATETIME() WHERE database_name = @database_name;
    IF @@ROWCOUNT = 0
        INSERT plancorrector.target (database_name, mode) VALUES (@database_name, @mode);
END;
GO
/* Changes a setting for every database, or for one. A NULL value removes that database's override. */
CREATE OR ALTER PROCEDURE plancorrector.set_setting
    @name          varchar(40),
    @value         decimal(18,4),
    @database_name sysname = NULL
AS
BEGIN
    SET NOCOUNT ON;
    IF NOT EXISTS (SELECT 1 FROM plancorrector.setting WHERE name = @name)
    BEGIN
        DECLARE @message nvarchar(200) = CONCAT(N'Unknown setting ', @name, N'. See plancorrector.setting.');
        THROW 50001, @message, 1;
    END;

    IF @database_name IS NULL
        UPDATE plancorrector.setting SET value = @value WHERE name = @name;
    ELSE
    BEGIN
        DELETE plancorrector.setting_override WHERE database_name = @database_name AND name = @name;
        IF @value IS NOT NULL
            INSERT plancorrector.setting_override (database_name, name, value) VALUES (@database_name, @name, @value);
    END;
END;
GO
/*  Removes one query's plans from the plan cache. Under load, SQL Server sometimes keeps running the cached plan after another
    one was forced. If this fails, for example without permission (ALTER SERVER STATE), @error says why. */
CREATE OR ALTER PROCEDURE plancorrector.evict_plans
    @database_name sysname,
    @query_id      bigint,
    @error         nvarchar(2048) = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET @error = NULL;
    DECLARE @in_db nvarchar(300) = QUOTENAME(@database_name) + N'.sys.sp_executesql', @query_hash binary(8), @sql nvarchar(max) = N'';
    BEGIN TRY
        EXEC @in_db N'SELECT @query_hash = query_hash FROM sys.query_store_query WHERE query_id = @query_id;',
             N'@query_id bigint, @query_hash binary(8) OUTPUT', @query_id = @query_id, @query_hash = @query_hash OUTPUT;

        SELECT @sql += CONCAT(N'DBCC FREEPROCCACHE (', CONVERT(nvarchar(200), h.plan_handle, 1), N') WITH NO_INFOMSGS;')
        FROM (SELECT DISTINCT plan_handle FROM sys.dm_exec_query_stats WHERE query_hash = @query_hash) AS h
        CROSS APPLY sys.dm_exec_plan_attributes(h.plan_handle) AS a
        WHERE a.attribute = N'dbid' AND CONVERT(int, a.value) = DB_ID(@database_name);
        EXEC sys.sp_executesql @sql;
    END TRY
    BEGIN CATCH
        SET @error = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;    -- the check itself goes on
    END CATCH;
END;
GO
/* Judges the plans PlanCorrector has forced in one database, and undoes the ones that did not help. */
CREATE OR ALTER PROCEDURE plancorrector.review_forces
    @database_name sysname,
    @reverted      int OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET @reverted = 0;

    DECLARE @in_db nvarchar(300) = QUOTENAME(@database_name) + N'.sys.sp_executesql',
            @unforce nvarchar(300) = QUOTENAME(@database_name) + N'.sys.sp_query_store_unforce_plan',
            @now datetime2(3) = SYSUTCDATETIME(),
            @recent_minutes int, @verify_runs int, @max_cpu_pct float, @max_error_pct float,
            @max_evictions int = 3;    -- times the old plan is cleared again before the force is undone

    SELECT @recent_minutes = MAX(CASE name WHEN 'recent_minutes'     THEN value END),
           @verify_runs    = MAX(CASE name WHEN 'verify_runs'        THEN value END),
           @max_cpu_pct    = MAX(CASE name WHEN 'verify_max_cpu_pct' THEN value END),
           @max_error_pct  = MAX(CASE name WHEN 'max_error_pct'      THEN value END)
    FROM plancorrector.effective_setting WHERE database_name = @database_name;

    /* A new force is judged on everything since the force. A confirmed one is judged again on recent runs. */
    CREATE TABLE #force
    (
        finding_id bigint PRIMARY KEY, query_id bigint, plan_id bigint, regressed_plan bigint, since datetime2(3), regressed_cpu_ms float,
        evictions int, evicted_at datetime2(3) NULL,
        still_forced bit NULL, not_used bit NOT NULL DEFAULT 0, failure nvarchar(256) COLLATE DATABASE_DEFAULT NULL,
        runs bigint NULL, failed_runs bigint NULL, cpu_ms float NULL, verdict nvarchar(400) COLLATE DATABASE_DEFAULT NULL
    );
    INSERT #force (finding_id, query_id, plan_id, regressed_plan, since, regressed_cpu_ms, evictions, evicted_at)
    SELECT finding_id, query_id, better_plan, regressed_plan,
           CASE WHEN status = 'confirmed' AND DATEADD(MINUTE, -@recent_minutes, @now) > forced_at
                THEN DATEADD(MINUTE, -@recent_minutes, @now) ELSE forced_at END,
           regressed_cpu_ms, evictions, evicted_at
    FROM plancorrector.finding
    WHERE database_name = @database_name AND status IN ('verifying', 'confirmed');
    IF @@ROWCOUNT = 0 RETURN;

    /*  Runs are counted for the whole query: a forced plan can come back under an equivalent plan with a new id.
        Only the regressed plan is left out: its runs say nothing about the forced one. If it is still the plan in use,
        the force has not taken effect yet. Runs from before it was last cleared from the cache do not count. */
    EXEC @in_db N'
        UPDATE f SET still_forced = p.is_forced_plan,
                     failure = CASE WHEN p.force_failure_count > 0 THEN p.last_force_failure_reason_desc END
        FROM #force AS f JOIN sys.query_store_plan AS p ON p.plan_id = f.plan_id AND p.query_id = f.query_id;

        UPDATE f SET runs = a.runs, failed_runs = a.failed_runs, cpu_ms = a.cpu_ms
        FROM #force AS f
        CROSS APPLY (
            SELECT SUM(rs.count_executions) AS runs,
                   SUM(CASE WHEN rs.execution_type <> 0 THEN rs.count_executions ELSE 0 END) AS failed_runs,
                   SUM(rs.count_executions * rs.avg_cpu_time) / SUM(rs.count_executions) / 1000 AS cpu_ms
            FROM sys.query_store_plan AS p
            JOIN sys.query_store_runtime_stats AS rs ON rs.plan_id = p.plan_id
            WHERE p.query_id = f.query_id AND p.plan_id <> f.regressed_plan AND rs.first_execution_time >= f.since
        ) AS a;

        UPDATE f SET not_used = 1
        FROM #force AS f
        CROSS APPLY (
            SELECT TOP (1) p.plan_id, rs.last_execution_time
            FROM sys.query_store_plan AS p
            JOIN sys.query_store_runtime_stats AS rs ON rs.plan_id = p.plan_id
            WHERE p.query_id = f.query_id
            ORDER BY rs.last_execution_time DESC
        ) AS l
        WHERE l.plan_id = f.regressed_plan AND l.last_execution_time > f.since
          AND (f.evicted_at IS NULL OR l.last_execution_time > f.evicted_at);';

    /* Unforced by someone else, or the plan was removed from Query Store: no longer ours. */
    UPDATE r SET status = 'released', closed_at = @now, note = N'No longer forced in Query Store'
    FROM plancorrector.finding AS r JOIN #force AS f ON f.finding_id = r.finding_id
    WHERE ISNULL(f.still_forced, 0) = 0;
    DELETE #force WHERE ISNULL(still_forced, 0) = 0;

    DECLARE @finding_id bigint, @query_id bigint, @plan_id bigint, @verdict nvarchar(400), @error nvarchar(2048);
    WHILE 1 = 1
    BEGIN
        SELECT TOP (1) @finding_id = finding_id, @query_id = query_id FROM #force
        WHERE not_used = 1 AND failure IS NULL AND evictions < @max_evictions ORDER BY finding_id;
        IF @@ROWCOUNT = 0 BREAK;
        DELETE #force WHERE finding_id = @finding_id;
        EXEC plancorrector.evict_plans @database_name = @database_name, @query_id = @query_id, @error = @error OUTPUT;
        UPDATE plancorrector.finding
        SET evictions += 1, evicted_at = SYSUTCDATETIME(),
            note = LEFT(CONCAT(N'The old plan was still running after the force. ',
                               CASE WHEN @error IS NULL THEN N'It was removed from the plan cache'
                                    ELSE CONCAT(N'It could not be removed from the plan cache: ', @error) END), 2048)
        WHERE finding_id = @finding_id;
    END;

    UPDATE #force SET verdict = CASE
        WHEN failure IS NOT NULL THEN CONCAT(N'Forcing fails: ', failure)
        WHEN not_used = 1 THEN LEFT(CONCAT(N'Gave up after ', evictions, N' attempts. ',
            (SELECT r.note FROM plancorrector.finding AS r WHERE r.finding_id = #force.finding_id)), 400)
        WHEN runs >= @verify_runs AND failed_runs * 100.0 / runs > @max_error_pct
            THEN CONCAT(failed_runs, N' of ', runs, N' runs failed after the force')
        WHEN runs >= @verify_runs AND cpu_ms > regressed_cpu_ms * @max_cpu_pct / 100
            THEN CONCAT(N'CPU after the force is ', CONVERT(decimal(18,2), cpu_ms), N' ms per run, was ',
                        CONVERT(decimal(18,2), regressed_cpu_ms), N' ms') END;

    UPDATE r SET after_runs = f.runs, after_cpu_ms = f.cpu_ms,
                 status = CASE WHEN f.verdict IS NULL AND f.runs >= @verify_runs THEN 'confirmed' ELSE r.status END,
                 evictions = CASE WHEN f.verdict IS NULL AND f.runs >= @verify_runs THEN 0 ELSE r.evictions END
    FROM plancorrector.finding AS r JOIN #force AS f ON f.finding_id = r.finding_id
    WHERE f.runs IS NOT NULL;

    WHILE 1 = 1
    BEGIN
        SELECT TOP (1) @finding_id = finding_id, @query_id = query_id, @plan_id = plan_id, @verdict = verdict
        FROM #force WHERE verdict IS NOT NULL ORDER BY finding_id;
        IF @@ROWCOUNT = 0 BREAK;
        DELETE #force WHERE finding_id = @finding_id;

        EXEC @unforce @query_id = @query_id, @plan_id = @plan_id;
        UPDATE plancorrector.finding SET status = 'reverted', closed_at = SYSUTCDATETIME(), note = @verdict
        WHERE finding_id = @finding_id;
        SET @reverted += 1;
    END;
END;
GO
/* Finds queries whose current plan costs more CPU than another plan of theirs; in enforce mode, forces that plan. */
CREATE OR ALTER PROCEDURE plancorrector.find_regressions
    @database_name sysname,
    @mode          varchar(10),
    @regressions   int OUTPUT,
    @forced        int OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SELECT @regressions = 0, @forced = 0;

    DECLARE @in_db nvarchar(300) = QUOTENAME(@database_name) + N'.sys.sp_executesql',
            @force nvarchar(300) = QUOTENAME(@database_name) + N'.sys.sp_query_store_force_plan',
            @now datetime2(3) = SYSUTCDATETIME(),
            @recent_minutes int, @lookback_hours int, @min_runs int, @cpu_ratio float, @min_t float, @min_saving_ms float,
            @max_error_pct float, @max_new int, @max_active int, @cooldown_hours int;

    SELECT @recent_minutes = MAX(CASE name WHEN 'recent_minutes'    THEN value END),
           @lookback_hours = MAX(CASE name WHEN 'lookback_hours'    THEN value END),
           @min_runs       = MAX(CASE name WHEN 'min_runs'          THEN value END),
           @cpu_ratio      = MAX(CASE name WHEN 'cpu_ratio'         THEN value END),
           @min_t          = MAX(CASE name WHEN 'min_t_score'       THEN value END),
           @min_saving_ms  = MAX(CASE name WHEN 'min_saving_ms'     THEN value END),
           @max_error_pct  = MAX(CASE name WHEN 'max_error_pct'     THEN value END),
           @max_new        = MAX(CASE name WHEN 'max_new_forces'    THEN value END),
           @max_active     = MAX(CASE name WHEN 'max_active_forces' THEN value END),
           @cooldown_hours = MAX(CASE name WHEN 'cooldown_hours'    THEN value END)
    FROM plancorrector.effective_setting WHERE database_name = @database_name;

    DECLARE @recent_start datetime2(3) = DATEADD(MINUTE, -@recent_minutes, @now),
            @lookback_start datetime2(3) = DATEADD(HOUR, -@lookback_hours, @now);

    CREATE TABLE #recent (plan_id bigint PRIMARY KEY, query_id bigint, runs bigint, last_run datetimeoffset);
    CREATE TABLE #plan
    (
        plan_id bigint PRIMARY KEY, query_id bigint, usable bit,
        runs bigint, ok_runs bigint, cpu_us float, cpu_var float, ok_cpu_us float, ok_cpu_var float
    );

    /* Plans used in the recent window. */
    EXEC @in_db N'
        INSERT #recent (plan_id, query_id, runs, last_run)
        SELECT p.plan_id, p.query_id, SUM(rs.count_executions), MAX(rs.last_execution_time)
        FROM sys.query_store_runtime_stats AS rs
        JOIN sys.query_store_plan AS p ON p.plan_id = rs.plan_id
        JOIN sys.query_store_query AS q ON q.query_id = p.query_id AND q.is_internal_query = 0
        WHERE rs.last_execution_time >= @since
        GROUP BY p.plan_id, p.query_id;',
        N'@since datetime2(3)', @since = @recent_start;

    /*  Every plan of those queries, measured over the whole look-back. Queries with one plan, or with a plan that is
        already forced by anyone, are left out.
        Query Store keeps a mean and a standard deviation per interval. They combine exactly:
        mean = sum(n * mean) / sum(n), variance = sum(n * (stdev^2 + mean^2)) / sum(n) - mean^2. */
    EXEC @in_db N'
        SELECT p.query_id INTO #query
        FROM sys.query_store_plan AS p
        WHERE p.query_id IN (SELECT query_id FROM #recent)
        GROUP BY p.query_id
        HAVING COUNT(*) > 1 AND MAX(CONVERT(int, p.is_forced_plan)) = 0;

        WITH piece AS (
            SELECT p.plan_id, p.query_id, p.force_failure_count,
                   CONVERT(float, rs.count_executions) AS n,
                   CASE WHEN rs.execution_type = 0 THEN CONVERT(float, rs.count_executions) ELSE 0 END AS ok_n,
                   rs.avg_cpu_time AS m,
                   SQUARE(rs.stdev_cpu_time) + SQUARE(rs.avg_cpu_time) AS m2
            FROM #query AS q
            JOIN sys.query_store_plan AS p ON p.query_id = q.query_id
            JOIN sys.query_store_runtime_stats AS rs ON rs.plan_id = p.plan_id
            WHERE rs.last_execution_time >= @since
        ), summed AS (
            SELECT plan_id, query_id, CASE WHEN MAX(force_failure_count) = 0 THEN 1 ELSE 0 END AS usable,
                   SUM(n) AS n, SUM(ok_n) AS ok_n,
                   SUM(n * m) / SUM(n) AS mean, SUM(n * m2) / SUM(n) AS mean2,
                   SUM(ok_n * m) / NULLIF(SUM(ok_n), 0) AS ok_mean, SUM(ok_n * m2) / NULLIF(SUM(ok_n), 0) AS ok_mean2
            FROM piece GROUP BY plan_id, query_id
        )
        INSERT #plan (plan_id, query_id, usable, runs, ok_runs, cpu_us, cpu_var, ok_cpu_us, ok_cpu_var)
        SELECT plan_id, query_id, usable, n, ok_n, mean,
               CASE WHEN mean2 > mean * mean THEN mean2 - mean * mean ELSE 0 END, ok_mean,
               CASE WHEN ok_mean2 > ok_mean * ok_mean THEN ok_mean2 - ok_mean * ok_mean ELSE 0 END
        FROM summed;',
        N'@since datetime2(3)', @since = @lookback_start;

    /* The current plan (last one used) against the cheapest reliable alternative. */
    SELECT c.query_id, c.plan_id AS regressed_plan, b.plan_id AS better_plan,
           c.runs AS regressed_runs, c.cpu_us / 1000 AS regressed_cpu_ms, b.ok_runs AS better_runs, b.ok_cpu_us / 1000 AS better_cpu_ms,
           t.t_score, u.recent_runs * (c.cpu_us - b.ok_cpu_us) / 1000 AS saving_ms
    INTO #regression
    FROM (SELECT query_id, plan_id, runs AS recent_runs,
                 ROW_NUMBER() OVER (PARTITION BY query_id ORDER BY last_run DESC, plan_id DESC) AS rn FROM #recent) AS u
    JOIN #plan AS c ON c.plan_id = u.plan_id
    CROSS APPLY (
        SELECT TOP (1) p.plan_id, p.ok_runs, p.ok_cpu_us, p.ok_cpu_var
        FROM #plan AS p
        WHERE p.query_id = c.query_id AND p.plan_id <> c.plan_id AND p.usable = 1
          AND p.ok_runs >= @min_runs AND (p.runs - p.ok_runs) * 100.0 / p.runs <= @max_error_pct
        ORDER BY p.ok_cpu_us
    ) AS b
    CROSS APPLY (SELECT ISNULL((c.cpu_us - b.ok_cpu_us)
                    / NULLIF(SQRT(c.cpu_var / c.runs + b.ok_cpu_var / b.ok_runs), 0), 1e6) AS t_score) AS t
    WHERE u.rn = 1 AND c.runs >= @min_runs
      AND c.cpu_us > b.ok_cpu_us * @cpu_ratio
      AND t.t_score >= @min_t
      AND u.recent_runs * (c.cpu_us - b.ok_cpu_us) / 1000 >= @min_saving_ms
      AND NOT EXISTS (SELECT 1 FROM plancorrector.finding AS f
                      WHERE f.database_name = @database_name AND f.query_id = c.query_id
                        AND f.status IN ('reverted', 'released', 'failed')
                        AND f.closed_at > DATEADD(HOUR, -@cooldown_hours, @now));
    SET @regressions = @@ROWCOUNT;
    IF @regressions = 0 RETURN;

    UPDATE f SET regressed_plan = r.regressed_plan, better_plan = r.better_plan,
                 regressed_runs = r.regressed_runs, regressed_cpu_ms = r.regressed_cpu_ms,
                 better_runs = r.better_runs, better_cpu_ms = r.better_cpu_ms,
                 t_score = r.t_score, saving_ms = r.saving_ms, last_seen_at = @now
    FROM plancorrector.finding AS f JOIN #regression AS r ON r.query_id = f.query_id
    WHERE f.database_name = @database_name AND f.status = 'recommended';

    INSERT plancorrector.finding (database_name, query_id, regressed_plan, better_plan, status, regressed_runs, regressed_cpu_ms,
                               better_runs, better_cpu_ms, t_score, saving_ms)
    SELECT @database_name, r.query_id, r.regressed_plan, r.better_plan, 'recommended', r.regressed_runs, r.regressed_cpu_ms,
           r.better_runs, r.better_cpu_ms, r.t_score, r.saving_ms
    FROM #regression AS r
    WHERE NOT EXISTS (SELECT 1 FROM plancorrector.finding AS f WHERE f.database_name = @database_name
                        AND f.query_id = r.query_id AND f.status IN ('recommended', 'verifying', 'confirmed'));

    IF @mode <> 'enforce' RETURN;

    DECLARE @room int = @max_active - (SELECT COUNT(*) FROM plancorrector.finding
                                       WHERE database_name = @database_name AND status IN ('verifying', 'confirmed')),
            @query_id bigint, @plan_id bigint;
    IF @room > @max_new SET @room = @max_new;

    WHILE @room > 0
    BEGIN
        SELECT TOP (1) @query_id = query_id, @plan_id = better_plan FROM #regression ORDER BY saving_ms DESC, query_id;
        IF @@ROWCOUNT = 0 BREAK;
        DELETE #regression WHERE query_id = @query_id;
        SET @room -= 1;

        /* Recorded first: a plan must never be forced without a row that says so. */
        UPDATE plancorrector.finding SET status = 'verifying', forced_at = SYSUTCDATETIME()
        WHERE database_name = @database_name AND query_id = @query_id AND status = 'recommended';
        BEGIN TRY
            EXEC @force @query_id = @query_id, @plan_id = @plan_id;
            SET @forced += 1;
            EXEC plancorrector.evict_plans @database_name = @database_name, @query_id = @query_id;
        END TRY
        BEGIN CATCH
            UPDATE plancorrector.finding SET status = 'failed', closed_at = SYSUTCDATETIME(), note = ERROR_MESSAGE()
            WHERE database_name = @database_name AND query_id = @query_id AND status = 'verifying';
        END CATCH;
    END;
END;
GO
/* One full check of one database. */
CREATE OR ALTER PROCEDURE plancorrector.check_database
    @database_name sysname
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @mode varchar(10) = (SELECT mode FROM plancorrector.target WHERE database_name = @database_name);
    IF @mode IS NULL THROW 50002, N'Not a PlanCorrector target. Add it with plancorrector.set_target.', 1;
    IF @mode = 'off' RETURN;

    DECLARE @lock nvarchar(255) = CONCAT(N'plancorrector:', DB_ID(@database_name)), @lock_result int,
            @run_id bigint, @skip nvarchar(400), @regressions int = 0, @forced int = 0, @reverted int = 0,
            @cpu_before int = (SELECT cpu_time FROM sys.dm_exec_requests WHERE session_id = @@SPID);

    INSERT plancorrector.run (database_name, mode) VALUES (@database_name, @mode);
    SET @run_id = SCOPE_IDENTITY();

    EXEC @lock_result = sys.sp_getapplock @Resource = @lock, @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 0;
    BEGIN TRY
        IF @lock_result < 0
            SET @skip = N'Another check of this database is running';
        ELSE IF ISNULL(DATABASEPROPERTYEX(@database_name, 'Status'), '') <> 'ONLINE'
            SET @skip = N'Database is missing or not online';
        ELSE IF sys.fn_hadr_is_primary_replica(@database_name) = 0
             OR DATABASEPROPERTYEX(@database_name, 'Updateability') <> 'READ_WRITE'
            SET @skip = N'Database is read-only here';
        ELSE
        BEGIN
            DECLARE @in_db nvarchar(300) = QUOTENAME(@database_name) + N'.sys.sp_executesql', @state nvarchar(60);
            EXEC @in_db N'SELECT @state = actual_state_desc FROM sys.database_query_store_options;',
                 N'@state nvarchar(60) OUTPUT', @state = @state OUTPUT;
            IF ISNULL(@state, N'OFF') <> N'READ_WRITE' SET @skip = CONCAT(N'Query Store is ', ISNULL(@state, N'OFF'));
        END;

        IF @skip IS NULL
        BEGIN
            EXEC plancorrector.review_forces @database_name = @database_name, @reverted = @reverted OUTPUT;
            EXEC plancorrector.find_regressions @database_name = @database_name, @mode = @mode,
                 @regressions = @regressions OUTPUT, @forced = @forced OUTPUT;

            DECLARE @keep_from datetime2(3) = DATEADD(DAY, -(SELECT CONVERT(int, value) FROM plancorrector.effective_setting
                WHERE database_name = @database_name AND name = 'retention_days'), SYSUTCDATETIME());
            DELETE plancorrector.run WHERE database_name = @database_name AND started_at < @keep_from;
            DELETE plancorrector.finding WHERE database_name = @database_name AND last_seen_at < @keep_from
                AND (closed_at < @keep_from OR status = 'recommended');
        END;

        UPDATE plancorrector.run
        SET finished_at = SYSUTCDATETIME(), outcome = CASE WHEN @skip IS NULL THEN 'ok' ELSE 'skipped' END, message = @skip,
            regressions = @regressions, forced = @forced, reverted = @reverted,
            cpu_ms = (SELECT cpu_time FROM sys.dm_exec_requests WHERE session_id = @@SPID) - @cpu_before
        WHERE run_id = @run_id;
        IF @lock_result >= 0 EXEC sys.sp_releaseapplock @Resource = @lock, @LockOwner = 'Session';
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        IF @lock_result >= 0 EXEC sys.sp_releaseapplock @Resource = @lock, @LockOwner = 'Session';
        UPDATE plancorrector.run
        SET finished_at = SYSUTCDATETIME(), outcome = 'error', message = ERROR_MESSAGE(),
            regressions = @regressions, forced = @forced, reverted = @reverted
        WHERE run_id = @run_id;
        THROW;
    END CATCH;
END;
GO
/* Checks every target. One failing database does not stop the others. This is what the Agent job runs. */
CREATE OR ALTER PROCEDURE plancorrector.run_all
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @database_name sysname = N'', @failed nvarchar(2000) = N'';
    WHILE 1 = 1
    BEGIN
        SELECT TOP (1) @database_name = database_name FROM plancorrector.target
        WHERE database_name > @database_name AND mode <> 'off' ORDER BY database_name;
        IF @@ROWCOUNT = 0 BREAK;
        BEGIN TRY
            EXEC plancorrector.check_database @database_name = @database_name;
        END TRY
        BEGIN CATCH
            SET @failed = CONCAT(@failed, QUOTENAME(@database_name), N': ', LEFT(ERROR_MESSAGE(), 300), N' ');
        END CATCH;
    END;
    IF @failed <> N'' THROW 50003, @failed, 1;
END;
GO
