<#
.SYNOPSIS
    End-to-end test of PlanCorrector against SQL Server 2019, 2022 and 2025, Standard and Developer editions, in Docker.

.DESCRIPTION
    1. Starts docker/compose.yml (unless -SkipDocker): six instances.
    2. Installs PlanCorrector twice (idempotency) into a tool database of its own, for a test user database.
    3. Builds a real plan regression in Query Store with parameter sniffing, using 1-minute intervals.
    4. Observe records a recommendation; enforce forces the better plan; a later run confirms it.
       The same regression also runs in a second database with built-in automatic tuning
       (FORCE_LAST_GOOD_PLAN) and no PlanCorrector, to compare what each one does.
    5. Undoes a force that fails its check, respects the cooldown, and leaves a plan forced by hand alone.
    6. Runs the Agent job, then uninstalls with -UnforcePlans and checks everything is gone.
    7. Prints a side-by-side comparison of the instances.
    Takes about six minutes: Query Store needs whole intervals of history.

.EXAMPLE
    ./tests/Invoke-PlanCorrectorTests.ps1
.EXAMPLE
    ./tests/Invoke-PlanCorrectorTests.ps1 -SkipDocker -SqlInstance 'sqltest01' -SqlLogin plancorrector_test -SaPassword '...'
#>
#Requires -Version 7.0
[CmdletBinding()]
param(
    # SQL Server 2019, 2022 and 2025, each as Standard and Developer (see docker/compose.yml)
    [string[]] $SqlInstance = @('localhost,14319', 'localhost,14329', 'localhost,14322', 'localhost,14332', 'localhost,14325', 'localhost,14335'),
    # A database of its own: the test drops and recreates it. Never point this at a real tool database.
    [string]   $ToolDatabase = 'PlanCorrectorTestTool',
    [string]   $SqlLogin = 'sa',
    [string]   $TestDatabase = 'PlanCorrectorTest',
    # Same workload, no PlanCorrector, built-in automatic tuning FORCE_LAST_GOOD_PLAN on: the comparison
    [string]   $AutoDatabase = 'AutoTuneTest',
    [string]   $JobName = 'PlanCorrectorTest',
    # Executions per workload phase. Built-in automatic tuning only acts on a large enough CPU gain.
    [int]      $Runs = 100,
    [string]   $SaPassword = $(if ($env:PLANCORRECTOR_SA_PASSWORD) { $env:PLANCORRECTOR_SA_PASSWORD } else { 'PlanCorrector_Test_2026!' }),
    # Give each run its own file to run several at once, for example one per version.
    [string]   $ReportPath = (Join-Path $PSScriptRoot 'last-run.csv'),
    [switch]   $SkipDocker,
    [switch]   $KeepContainers
)

$ErrorActionPreference = 'Stop'
Import-Module dbatools -ErrorAction Stop
Set-DbatoolsConfig -FullName sql.connection.trustcert -Value $true
Set-DbatoolsConfig -FullName sql.connection.encrypt -Value $false

$root = Split-Path $PSScriptRoot -Parent
$compose = Join-Path $root 'docker/compose.yml'
$cred = [pscredential]::new($SqlLogin, (ConvertTo-SecureString $SaPassword -AsPlainText -Force))
$failures = [System.Collections.Generic.List[string]]::new()
$report = [ordered]@{}   # instance name -> comparison row

function Step([string] $Text) { Write-Host "`n=== $Text" -ForegroundColor Cyan }
function Assert([bool] $Condition, [string] $Instance, [string] $Message) {
    $row = $report[$Instance]
    if ($Condition) { Write-Host "  PASS  $Instance  $Message" -ForegroundColor Green; if ($row) { $row.Passed++ } }
    else { Write-Host "  FAIL  $Instance  $Message" -ForegroundColor Red; $failures.Add("$Instance  $Message"); if ($row) { $row.Failed++ } }
}
function Q($Server, [string] $Db, [string] $Sql, [hashtable] $Params) {
    $p = @{ SqlInstance = $Server; Database = $Db; Query = $Sql; EnableException = $true; QueryTimeout = 600 }
    if ($Params) { $p.SqlParameter = $Params }
    Invoke-DbaQuery @p
}
function Wait-NextMinute($Server, [int] $PlusSeconds = 3) {
    $now = (Q $Server master 'SELECT SYSDATETIMEOFFSET() AS t').t
    $wait = 60 - $now.Second + $PlusSeconds - $now.Millisecond / 1000
    Write-Host "  waiting $([int]$wait)s for the next Query Store interval"
    Start-Sleep -Milliseconds ([int]($wait * 1000))
}
function Install([string] $Mode, [string[]] $Targets) {
    & (Join-Path $root 'Install-PlanCorrector.ps1') -SqlInstance $SqlInstance -SqlCredential $cred -ToolDatabase $ToolDatabase `
        -TargetDatabase $Targets -Mode $Mode -CreateToolDatabase -JobName $JobName -ScheduleMinutes 15 -Settings @{
            recent_minutes = 10; cpu_ratio = 1.5; min_saving_ms = 1000
        }
}
function Invoke-Check($Server) {
    Q $Server $ToolDatabase 'EXEC plancorrector.check_database @database_name = @db;' @{ db = $TestDatabase }
    Q $Server $ToolDatabase 'SELECT TOP (1) * FROM plancorrector.run ORDER BY run_id DESC;'
}
function Get-Finding($Server) { Q $Server $ToolDatabase 'SELECT TOP (1) * FROM plancorrector.finding ORDER BY finding_id DESC;' }
function Set-Override($Server, [string] $Name, $Value) {
    Q $Server $ToolDatabase 'EXEC plancorrector.set_setting @name = @n, @value = @v, @database_name = @db;' @{ n = $Name; v = $Value; db = $TestDatabase }
}
function Get-ForcedPlan($Server) { @((Q $Server $TestDatabase 'SELECT plan_id FROM sys.query_store_plan WHERE is_forced_plan = 1').plan_id) }
# Runs the workload on every instance and both databases at once, so a phase fits in one Query Store interval.
function Run-Probe([int] $Times, [switch] $Recompile, [switch] $SniffRare) {
    $sql = ''
    if ($Recompile) { $sql += "EXEC sp_recompile N'dbo.probe';`n" }
    if ($SniffRare) { $sql += "EXEC dbo.probe @k = 2;`n" }
    $sql += "DECLARE @i int = 0; WHILE @i < $Times BEGIN EXEC dbo.probe @k = 1; SET @i += 1; END;"
    $work = foreach ($i in $SqlInstance) { foreach ($db in $TestDatabase, $AutoDatabase) {
        "Server=$i;Database=$db;User ID=$SqlLogin;Password=$SaPassword;TrustServerCertificate=True;Encrypt=False"
    } }
    $started = Get-Date
    $errors = $work | ForEach-Object -ThrottleLimit 16 -Parallel {
        try {
            $c = [Microsoft.Data.SqlClient.SqlConnection]::new($_); $c.Open()
            $cmd = $c.CreateCommand(); $cmd.CommandTimeout = 600; $cmd.CommandText = $using:sql
            $null = $cmd.ExecuteNonQuery(); $c.Dispose()
        } catch { "$($_.Exception.Message)" }
    }
    if ($errors) { throw "Workload failed: $($errors -join '; ')" }
    Write-Host "  $($work.Count) workloads x $Times runs in $([int]((Get-Date) - $started).TotalSeconds)s"
}
function Get-AutoState($Server) {
    $r = Q $Server $AutoDatabase "
        SELECT (SELECT COUNT(*) FROM sys.query_store_plan WHERE is_forced_plan = 1) AS forced,
               (SELECT COUNT(*) FROM sys.dm_db_tuning_recommendations) AS recs,
               (SELECT TOP (1) CONCAT(JSON_VALUE(state, '$.currentValue'), ' / ', JSON_VALUE(state, '$.reason'))
                FROM sys.dm_db_tuning_recommendations ORDER BY last_refresh DESC) AS rec_state;"
    if ($r.recs -eq 0) { "no recommendation, forced $($r.forced)" } else { "$($r.rec_state), forced $($r.forced)" }
}

try {
    if (-not $SkipDocker) {
        Step 'Starting the SQL Server containers'
        $env:PLANCORRECTOR_SA_PASSWORD = $SaPassword
        docker compose -f $compose up -d --wait
        if ($LASTEXITCODE -ne 0) { throw 'docker compose up failed.' }
    }

    $servers = foreach ($i in $SqlInstance) {
        $s = $null
        foreach ($try in 1..30) {
            try { $s = Connect-DbaInstance -SqlInstance $i -SqlCredential $cred; break } catch { Start-Sleep 2 }
        }
        if (-not $s) { throw "Cannot connect to $i." }
        Write-Host "  $i  SQL Server $($s.VersionString) $($s.Edition)"
        $report[$s.Name] = [pscustomobject]@{
            Instance = $s.Name; Version = "$($s.VersionMajor) ($($s.VersionString))"; Edition = ($s.Edition -replace ' Edition.*', '')
            SlowMs = $null; GoodMs = $null; ForcedMs = $null; TScore = $null; SavingMs = $null
            CheckCpuMs = $null; AutoTuning = ''; AutoAtDetect = ''; AutoAtEnd = ''; Passed = 0; Failed = 0
        }
        $s
    }

    Step 'Safety checks: the test drops its own databases'
    foreach ($s in $servers) {
        if (Get-DbaDatabase -SqlInstance $s -Database $ToolDatabase) {
            $foreign = @(Q $s $ToolDatabase "SELECT name FROM sys.objects WHERE is_ms_shipped = 0 AND parent_object_id = 0
                AND SCHEMA_NAME(schema_id) <> N'plancorrector';").name
            if ($foreign) {
                throw "$($s.Name): [$ToolDatabase] holds other objects ($(($foreign | Select-Object -First 5) -join ', ')). The test drops it: pass another -ToolDatabase."
            }
            $others = @(Q $s $ToolDatabase "IF OBJECT_ID(N'plancorrector.target') IS NOT NULL
                SELECT database_name FROM plancorrector.target WHERE database_name <> @db;" @{ db = $TestDatabase }).database_name
            if ($others) {
                throw "$($s.Name): PlanCorrector in [$ToolDatabase] looks after $($others -join ', '). The test drops it: pass another -ToolDatabase."
            }
        }
        $null = Q $s msdb "IF EXISTS (SELECT 1 FROM dbo.sysjobs WHERE name = N'$JobName')
            AND NOT EXISTS (SELECT 1 FROM dbo.sysjobs AS j JOIN dbo.sysjobsteps AS p ON p.job_id = j.job_id
                            WHERE j.name = N'$JobName' AND p.database_name = N'$ToolDatabase')
            THROW 50000, N'A job with the test job name exists and is not the test''s. Pass another -JobName.', 1;"
        Write-Host "  $($s.Name)  OK"
    }

    Step "Creating [$TestDatabase] (PlanCorrector) and [$AutoDatabase] (built-in automatic tuning) with skewed data"
    foreach ($s in $servers) {
        foreach ($db in $TestDatabase, $AutoDatabase, $ToolDatabase) {
            $null = Q $s master "IF DB_ID(N'$db') IS NOT NULL
                BEGIN ALTER DATABASE [$db] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$db]; END;"
        }
        foreach ($db in $TestDatabase, $AutoDatabase) {
            $null = Q $s master "CREATE DATABASE [$db];"
            $null = Q $s master "
                ALTER DATABASE [$db] SET QUERY_STORE = ON;
                ALTER DATABASE [$db] SET QUERY_STORE (OPERATION_MODE = READ_WRITE, INTERVAL_LENGTH_MINUTES = 1,
                    QUERY_CAPTURE_MODE = ALL, DATA_FLUSH_INTERVAL_SECONDS = 60);"
            $null = Q $s $db "
                IF EXISTS (SELECT 1 FROM sys.database_scoped_configurations WHERE name = N'PARAMETER_SENSITIVE_PLAN_OPTIMIZATION')
                    EXEC (N'ALTER DATABASE SCOPED CONFIGURATION SET PARAMETER_SENSITIVE_PLAN_OPTIMIZATION = OFF;');
                CREATE TABLE dbo.t (id int IDENTITY PRIMARY KEY, k int NOT NULL, pad char(200) NOT NULL DEFAULT ('x'));
                INSERT dbo.t (k) SELECT TOP (100000) 1 FROM sys.all_columns a CROSS JOIN sys.all_columns b;
                INSERT dbo.t (k) SELECT TOP (50) 2 FROM sys.all_columns;
                CREATE INDEX IX_t_k ON dbo.t (k);"
            $null = Q $s $db 'CREATE PROCEDURE dbo.probe @k int AS SELECT COUNT(*), MAX(pad) FROM dbo.t WHERE k = @k;'
        }
        $msg = ''
        try { $null = Q $s master "ALTER DATABASE [$AutoDatabase] SET AUTOMATIC_TUNING (FORCE_LAST_GOOD_PLAN = ON);" }
        catch { $msg = " (error: $($_.Exception.InnerException.Message ?? $_.Exception.Message))" }
        $t = Q $s $AutoDatabase "SELECT desired_state_desc, actual_state_desc, reason_desc FROM sys.database_automatic_tuning_options WHERE name = N'FORCE_LAST_GOOD_PLAN';"
        $report[$s.Name].AutoTuning = "$($t.actual_state_desc)$(if ($t.reason_desc -isnot [DBNull] -and $t.reason_desc) { " ($($t.reason_desc))" })"
        Write-Host "  $($s.Name)  FORCE_LAST_GOOD_PLAN desired $($t.desired_state_desc), actual $($t.actual_state_desc) $($t.reason_desc)$msg"
    }

    Step "Installing into [$ToolDatabase] (twice, to prove it is safe to run again)"
    Install -Mode observe -Targets $TestDatabase, 'NoSuchDatabase'
    foreach ($s in $servers) { $null = Q $s $ToolDatabase "EXEC plancorrector.set_setting @name = 'cooldown_hours', @value = 100;" }
    Install -Mode observe -Targets $TestDatabase
    foreach ($s in $servers) {
        $n = (Q $s $ToolDatabase "SELECT COUNT(*) AS n FROM sys.objects WHERE schema_id = SCHEMA_ID(N'plancorrector') AND type IN ('U', 'P', 'V');").n
        Assert ($n -eq 13) $s.Name "5 tables, 7 procedures and 1 view exist (got $n)"
        $job = Get-DbaAgentJob -SqlInstance $s -Job $JobName
        Assert ($null -ne $job -and @($job.JobSchedules).Count -eq 1 -and $job.JobSchedules[0].FrequencySubDayInterval -eq 15) $s.Name 'one job with one 15-minute schedule'
        $t = @(Q $s $ToolDatabase 'SELECT * FROM plancorrector.target')
        Assert ($t.Count -eq 1 -and $t[0].database_name -eq $TestDatabase -and $t[0].mode -eq 'observe') $s.Name 'only the existing database is a target'
        $e = Q $s $ToolDatabase "SELECT MAX(CASE name WHEN 'cpu_ratio' THEN value END) AS ratio, MAX(CASE name WHEN 'cooldown_hours' THEN value END) AS cooldown,
            MAX(CASE name WHEN 'min_runs' THEN value END) AS runs FROM plancorrector.effective_setting"
        Assert ($e.ratio -eq 1.5 -and $e.cooldown -eq 100 -and $e.runs -eq 30) $s.Name 'override, kept global value and default all resolve'
        $rejected = $false
        try { Set-Override $s 'no_such_setting' 1 } catch { $rejected = $true }
        Assert $rejected $s.Name 'an unknown setting is refused'
    }

    Step 'Mode off does nothing'
    Install -Mode off -Targets $TestDatabase
    foreach ($s in $servers) {
        $null = Q $s $ToolDatabase 'EXEC plancorrector.check_database @database_name = @db;' @{ db = $TestDatabase }
        Assert ((Q $s $ToolDatabase 'SELECT COUNT(*) AS n FROM plancorrector.run').n -eq 0) $s.Name 'an off target leaves no run'
    }
    Install -Mode observe -Targets $TestDatabase

    Step 'Phase 1: the good plan (scan, compiled for the common value)'
    Wait-NextMinute $servers[0]
    Run-Probe -Times $Runs -Recompile

    Step 'Phase 2: regression (seek + lookups, compiled for the rare value)'
    Wait-NextMinute $servers[0]
    Run-Probe -Times $Runs -Recompile -SniffRare

    Wait-NextMinute $servers[0] -PlusSeconds 5
    Step 'Observe'
    foreach ($s in $servers) {
        $run = Invoke-Check $s
        Assert ($run.outcome -eq 'ok' -and $run.regressions -eq 1) $s.Name "run is ok with one regression (got $($run.outcome), $($run.regressions) $($run.message))"
        $null = Invoke-Check $s
        $all = @(Q $s $ToolDatabase 'SELECT * FROM plancorrector.finding')
        Assert ($all.Count -eq 1 -and $all[0].status -eq 'recommended') $s.Name "two checks leave one recommendation (got $($all.Count), $($all.status))"
        Assert (-not (Get-ForcedPlan $s)) $s.Name 'observe forces nothing'
        $r = $report[$s.Name]
        if ($all) {
            $f = $all[0]
            $r.SlowMs = [math]::Round($f.regressed_cpu_ms, 1); $r.GoodMs = [math]::Round($f.better_cpu_ms, 1)
            $r.TScore = [math]::Round($f.t_score, 1); $r.SavingMs = [math]::Round($f.saving_ms); $r.CheckCpuMs = $run.cpu_ms
            Write-Host "        CPU per run $($r.SlowMs) ms, better plan $($r.GoodMs) ms, t = $($r.TScore), saving $($r.SavingMs) ms"
        }
        $r.AutoAtDetect = Get-AutoState $s
        Write-Host "        built-in automatic tuning: $($r.AutoAtDetect)"
    }

    Step 'Enforce'
    Install -Mode enforce -Targets $TestDatabase
    foreach ($s in $servers) {
        $run = Invoke-Check $s
        Assert ($run.outcome -eq 'ok' -and $run.forced -eq 1) $s.Name "one plan forced (got $($run.outcome), $($run.forced) $($run.message))"
        $f = Get-Finding $s
        Assert ($f.status -eq 'verifying' -and (Get-ForcedPlan $s) -eq $f.better_plan) $s.Name 'the better plan is forced in Query Store and is being verified'
    }

    Step 'Verification: runs under the forced plan are judged'
    Wait-NextMinute $servers[0]
    Run-Probe -Times $Runs
    foreach ($s in $servers) {
        $run = Invoke-Check $s
        $f = Get-Finding $s
        if ($f.after_cpu_ms -isnot [DBNull]) { $report[$s.Name].ForcedMs = [math]::Round($f.after_cpu_ms, 1) }
        Assert ($run.outcome -eq 'ok' -and $run.reverted -eq 0 -and $f.status -eq 'confirmed' -and $f.after_runs -eq $Runs) $s.Name `
            "force confirmed (got $($f.status), $($f.after_runs) runs, $($report[$s.Name].ForcedMs) ms)"
    }

    foreach ($s in $servers) {
        $report[$s.Name].AutoAtEnd = Get-AutoState $s
        Write-Host "  $($s.Name)  built-in automatic tuning at the end: $($report[$s.Name].AutoAtEnd)"
    }

    Step 'Agent job runs'
    foreach ($s in $servers) {
        $before = (Q $s $ToolDatabase 'SELECT COUNT(*) AS n FROM plancorrector.run').n
        $null = Start-DbaAgentJob -SqlInstance $s -Job $JobName -Wait -EnableException
        $h = Get-DbaAgentJobHistory -SqlInstance $s -Job $JobName -ExcludeJobSteps | Select-Object -First 1
        $after = (Q $s $ToolDatabase 'SELECT COUNT(*) AS n FROM plancorrector.run').n
        Assert ($h.Status -eq 'Succeeded' -and $after -gt $before) $s.Name "job succeeded and checked the target (got $($h.Status))"
    }

    Step 'A force that does not pass its check is undone, and the query is left alone'
    foreach ($s in $servers) {
        Set-Override $s 'verify_max_cpu_pct' 1    # nothing can be this good
        $run = Invoke-Check $s
        $f = Get-Finding $s
        Assert ($run.reverted -eq 1 -and $f.status -eq 'reverted' -and -not (Get-ForcedPlan $s)) $s.Name "force undone: $($f.note)"
        Set-Override $s 'verify_max_cpu_pct' $null
    }

    Step 'The regression comes back'
    Wait-NextMinute $servers[0]
    Run-Probe -Times $Runs -Recompile -SniffRare
    foreach ($s in $servers) {
        $run = Invoke-Check $s
        Assert ($run.outcome -eq 'ok' -and $run.forced -eq 0) $s.Name 'cooldown: not forced again'
        Set-Override $s 'cooldown_hours' 0

        $f = Get-Finding $s
        $key = @{ q = $f.query_id; p = $f.regressed_plan }
        $null = Q $s $TestDatabase 'EXEC sys.sp_query_store_force_plan @query_id = @q, @plan_id = @p;' $key
        $run = Invoke-Check $s
        Assert ($run.forced -eq 0 -and (Get-ForcedPlan $s) -eq $f.regressed_plan) $s.Name 'a plan forced by hand is left alone, even a bad one'
        $null = Q $s $TestDatabase 'EXEC sys.sp_query_store_unforce_plan @query_id = @q, @plan_id = @p;' $key

        $run = Invoke-Check $s
        Assert ($run.forced -eq 1) $s.Name "forced again after the cooldown (got $($run.outcome), $($run.forced) $($run.message))"
        $f = Get-Finding $s
        $null = Q $s $TestDatabase 'EXEC sys.sp_query_store_unforce_plan @query_id = @q, @plan_id = @p;' @{ q = $f.query_id; p = $f.better_plan }
        Set-Override $s 'cooldown_hours' $null
        $null = Invoke-Check $s
        Assert ((Get-Finding $s).status -eq 'released' -and -not (Get-ForcedPlan $s)) $s.Name 'a force undone by hand is released, not repeated'
        Set-Override $s 'cooldown_hours' 0
        $null = Invoke-Check $s
        Assert (@(Get-ForcedPlan $s).Count -eq 1) $s.Name 'one plan is forced before the uninstall'
    }

    Step 'Uninstall with -UnforcePlans'
    & (Join-Path $root 'Uninstall-PlanCorrector.ps1') -SqlInstance $SqlInstance -SqlCredential $cred -ToolDatabase $ToolDatabase -UnforcePlans -Confirm:$false
    foreach ($s in $servers) {
        $objects = Q $s $ToolDatabase "SELECT name FROM sys.schemas WHERE name = N'plancorrector';"
        Assert (@($objects).Count -eq 0) $s.Name 'schema and objects removed'
        $jobs = (Q $s msdb "SELECT COUNT(*) AS n FROM dbo.sysjobs WHERE name = N'$JobName'").n
        Assert ($jobs -eq 0) $s.Name 'job removed'
        $forced = (Q $s $TestDatabase 'SELECT COUNT(*) AS n FROM sys.query_store_plan WHERE is_forced_plan = 1').n
        Assert ($forced -eq 0) $s.Name 'forced plan unforced'
    }
}
finally {
    if (-not $SkipDocker -and -not $KeepContainers) {
        Step 'Stopping containers'
        docker compose -f $compose down -v
    }
}

Step 'Comparison'
$report.Values | Format-Table Instance, Version, Edition,
    @{ n = 'Regressed CPU ms'; e = { $_.SlowMs } }, @{ n = 'Better CPU ms'; e = { $_.GoodMs } }, @{ n = 'Forced CPU ms'; e = { $_.ForcedMs } },
    @{ n = 't'; e = { $_.TScore } }, @{ n = 'Saving ms'; e = { $_.SavingMs } }, @{ n = 'Check CPU ms'; e = { $_.CheckCpuMs } }, Passed, Failed -AutoSize |
    Out-String -Width 200 | Write-Host
Write-Host 'Built-in automatic tuning (FORCE_LAST_GOOD_PLAN), same workload, no PlanCorrector:'
$report.Values | Format-Table Instance, Edition, AutoTuning,
    @{ n = 'When PlanCorrector detected'; e = { $_.AutoAtDetect } }, @{ n = 'At the end'; e = { $_.AutoAtEnd } } -AutoSize |
    Out-String -Width 220 | Write-Host
$report.Values | Export-Csv -NoTypeInformation -Path $ReportPath

Step 'Result'
if ($failures.Count) {
    Write-Host "$($failures.Count) check(s) failed:" -ForegroundColor Red
    $failures | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
    exit 1
}
Write-Host 'All checks passed.' -ForegroundColor Green
