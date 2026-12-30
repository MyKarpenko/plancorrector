/*
    PlanCorrector - schema, tables and settings.
    SQLCMD variable: ToolDatabase. Safe to run again: existing data and changed settings are kept.
    SPDX-License-Identifier: MIT
*/
USE [$(ToolDatabase)];
GO
SET ANSI_NULLS, QUOTED_IDENTIFIER ON;
SET NOCOUNT ON;
GO
IF SCHEMA_ID(N'plancorrector') IS NULL EXEC (N'CREATE SCHEMA plancorrector AUTHORIZATION dbo;');
GO
/* The databases to look after. */
IF OBJECT_ID(N'plancorrector.target', N'U') IS NULL
CREATE TABLE plancorrector.target
(
    database_name sysname      NOT NULL CONSTRAINT pk_target PRIMARY KEY,
    mode          varchar(10)  NOT NULL CONSTRAINT ck_target_mode CHECK (mode IN ('off', 'observe', 'enforce')),
    changed_at    datetime2(0) NOT NULL CONSTRAINT df_target_changed DEFAULT (SYSUTCDATETIME())
);

/* One row per setting. value applies to every target without an override. */
IF OBJECT_ID(N'plancorrector.setting', N'U') IS NULL
CREATE TABLE plancorrector.setting
(
    name        varchar(40)   NOT NULL CONSTRAINT pk_setting PRIMARY KEY,
    value       decimal(18,4) NOT NULL CONSTRAINT ck_setting_value CHECK (value >= 0),
    description varchar(300)  NOT NULL
);

IF OBJECT_ID(N'plancorrector.setting_override', N'U') IS NULL
CREATE TABLE plancorrector.setting_override
(
    database_name sysname       NOT NULL,
    name          varchar(40)   NOT NULL CONSTRAINT fk_override_setting REFERENCES plancorrector.setting (name),
    value         decimal(18,4) NOT NULL CONSTRAINT ck_override_value CHECK (value >= 0),
    CONSTRAINT pk_setting_override PRIMARY KEY (database_name, name)
);

/* One row per check of one database. */
IF OBJECT_ID(N'plancorrector.run', N'U') IS NULL
CREATE TABLE plancorrector.run
(
    run_id        bigint IDENTITY NOT NULL CONSTRAINT pk_run PRIMARY KEY,
    database_name sysname         NOT NULL,
    mode          varchar(10)     NOT NULL,
    started_at    datetime2(3)    NOT NULL CONSTRAINT df_run_started DEFAULT (SYSUTCDATETIME()),
    finished_at   datetime2(3)    NULL,
    outcome       varchar(10)     NOT NULL CONSTRAINT df_run_outcome DEFAULT ('running')
                  CONSTRAINT ck_run_outcome CHECK (outcome IN ('running', 'ok', 'skipped', 'error')),
    regressions   int             NOT NULL CONSTRAINT df_run_regressions DEFAULT (0),
    forced        int             NOT NULL CONSTRAINT df_run_forced DEFAULT (0),
    reverted      int             NOT NULL CONSTRAINT df_run_reverted DEFAULT (0),
    cpu_ms        int             NULL,
    message       nvarchar(2048)  NULL
);

/* One row per regression, from first sight to its end. CPU values are averages per execution. */
IF OBJECT_ID(N'plancorrector.finding', N'U') IS NULL
CREATE TABLE plancorrector.finding
(
    finding_id       bigint IDENTITY NOT NULL CONSTRAINT pk_finding PRIMARY KEY,
    database_name    sysname         NOT NULL,
    query_id         bigint          NOT NULL,
    regressed_plan   bigint          NOT NULL,
    better_plan      bigint          NOT NULL,
    status           varchar(12)     NOT NULL CONSTRAINT ck_finding_status CHECK
                     (status IN ('recommended', 'verifying', 'confirmed', 'reverted', 'released', 'failed')),
    regressed_runs   bigint          NOT NULL,
    regressed_cpu_ms float           NOT NULL,
    better_runs      bigint          NOT NULL,
    better_cpu_ms    float           NOT NULL,
    t_score          float           NOT NULL,
    saving_ms        float           NOT NULL,   -- CPU the recent window would have saved
    first_seen_at    datetime2(3)    NOT NULL CONSTRAINT df_finding_first DEFAULT (SYSUTCDATETIME()),
    last_seen_at     datetime2(3)    NOT NULL CONSTRAINT df_finding_last DEFAULT (SYSUTCDATETIME()),
    forced_at        datetime2(3)    NULL,
    after_runs       bigint          NULL,
    after_cpu_ms     float           NULL,
    closed_at        datetime2(3)    NULL,
    note             nvarchar(2048)  NULL,
    evictions        int             NOT NULL CONSTRAINT df_finding_evictions DEFAULT (0),   -- times the old plan had to be cleared again
    evicted_at       datetime2(3)    NULL
);

/* Added later: upgrade tables of earlier versions. */
IF COL_LENGTH(N'plancorrector.finding', N'evictions') IS NULL
    ALTER TABLE plancorrector.finding ADD evictions int NOT NULL CONSTRAINT df_finding_evictions DEFAULT (0), evicted_at datetime2(3) NULL;

/* At most one open finding per query. */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'plancorrector.finding') AND name = N'ux_finding_open')
    CREATE UNIQUE INDEX ux_finding_open ON plancorrector.finding (database_name, query_id)
        WHERE status IN ('recommended', 'verifying', 'confirmed');
GO
INSERT plancorrector.setting (name, value, description)
SELECT d.name, d.value, d.description
FROM (VALUES
    ('recent_minutes',     60,    'A plan is current if it is the last one the query used in this many minutes'),
    ('lookback_hours',     72,    'How far back both plans are measured'),
    ('min_runs',           30,    'Executions each plan needs before the two are compared'),
    ('cpu_ratio',          2,     'The current plan must use this many times the CPU of the better plan'),
    ('min_t_score',        4,     'Welch t statistic the CPU difference must reach, so that noise is not acted on'),
    ('min_saving_ms',      10000, 'CPU milliseconds the better plan would have saved in the recent window'),
    ('max_error_pct',      1,     'Executions of the better plan, or of a forced plan, that may fail, in percent'),
    ('max_new_forces',     3,     'Plans forced per run, largest saving first'),
    ('max_active_forces',  25,    'Plans PlanCorrector keeps forced at once in a database'),
    ('verify_runs',        30,    'Executions after a force before it is judged'),
    ('verify_max_cpu_pct', 80,    'A forced plan stays if its CPU is at most this percentage of the regressed plan''s'),
    ('cooldown_hours',     168,   'A query is left alone this long after its force was undone'),
    ('retention_days',     60,    'Age at which runs and closed or stale findings are deleted')
) AS d (name, value, description)
WHERE NOT EXISTS (SELECT 1 FROM plancorrector.setting AS s WHERE s.name = d.name);
GO
CREATE OR ALTER VIEW plancorrector.effective_setting
AS
SELECT t.database_name, s.name, COALESCE(o.value, s.value) AS value,
       CASE WHEN o.name IS NULL THEN 'global' ELSE 'override' END AS source, s.description
FROM plancorrector.target AS t
CROSS JOIN plancorrector.setting AS s
LEFT JOIN plancorrector.setting_override AS o ON o.database_name = t.database_name AND o.name = s.name;
GO
