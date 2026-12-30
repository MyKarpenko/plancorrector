<#
.SYNOPSIS
    Compares PlanCorrector's job on Standard edition with the built-in FORCE_LAST_GOOD_PLAN on Developer edition.

.DESCRIPTION
    Every server gets the same calls at the same moments. Times are measured by the caller, not by either tool.

      cpu1..n   the plan turns into a full scan, one query after the other
      timeout   the new plan exceeds a 1-second command timeout
      human     somebody forces the bad plan by hand: it must be left alone
      blocking  a new, equally good plan becomes slow only because of locks
      dropped   the index behind the forced plan is dropped later
      traffic   the forced plan becomes the wrong one later, because callers ask for other values

    Suite Versions:  2019, 2022 and 2025, a job every minute and 1-minute Query Store intervals. About 15 minutes.
    Suite Schedules: 2022, a job every 5 and every 15 minutes and 60-minute intervals. 40 to 100 minutes.
    PlanCorrector's own settings are the defaults in both. Start the servers with docker/compose-compare.yml.
    Drops and recreates the databases PlanCorrectorNative and PlanCorrectorNativeTool, and the job PlanCorrectorNative.
#>
#Requires -Version 7.0
[CmdletBinding()]
param(
    [ValidateSet('Versions', 'Schedules')] [string] $Suite = 'Versions',
    [string] $SqlLogin = 'sa',
    [string] $SaPassword = $(if ($env:PLANCORRECTOR_SA_PASSWORD) { $env:PLANCORRECTOR_SA_PASSWORD } else { 'PlanCorrector_Test_2026!' }),
    [string] $OutputPath = (Join-Path $PSScriptRoot "compare-$($Suite.ToLower())"),
    # Seconds after the first plan turns bad. 0 = the suite's own value
    [int]    $ChangeAt = 0,
    [int]    $EndAt = 0,
    # Only recalculate the summary from the files of an earlier run
    [switch] $AnalyzeOnly
)
$ErrorActionPreference = 'Stop'
Import-Module dbatools
Set-DbatoolsConfig -FullName sql.connection.trustcert -Value $true
Set-DbatoolsConfig -FullName sql.connection.encrypt -Value $false
$cred = [pscredential]::new($SqlLogin, (ConvertTo-SecureString $SaPassword -AsPlainText -Force))
$db = 'PlanCorrectorNative'; $tool = 'PlanCorrectorNativeTool'

if ($Suite -eq 'Versions') {
    $servers = @(
        @{ Name = 'job2019'; Port = 14401; Kind = 'job'; Every = 1 }, @{ Name = 'native2019'; Port = 14402; Kind = 'native' }
        @{ Name = 'job2022'; Port = 14403; Kind = 'job'; Every = 1 }, @{ Name = 'native2022'; Port = 14404; Kind = 'native' }
        @{ Name = 'job2025'; Port = 14405; Kind = 'job'; Every = 1 }, @{ Name = 'native2025'; Port = 14406; Kind = 'native' }
        @{ Name = 'none2022'; Port = 14407; Kind = 'none' })
    $interval = 1; $events = 6; $gap = 23; $warm = 90; if (-not $ChangeAt) { $ChangeAt = 240 }; if (-not $EndAt) { $EndAt = 660 }
}
else {
    $servers = @(
        @{ Name = 'job2022'; Port = 14403; Kind = 'job'; Every = 5 }, @{ Name = 'slow2022'; Port = 14408; Kind = 'job'; Every = 15 }
        @{ Name = 'native2022'; Port = 14404; Kind = 'native' }, @{ Name = 'none2022'; Port = 14407; Kind = 'none' })
    $interval = 60; $events = 8; $gap = 107; $warm = 180; if (-not $ChangeAt) { $ChangeAt = 1020 }; 
}
# Good = the value the plan should be compiled for. Bad = the value that breaks it. 1 = most of the table, 2 = five rows.
$cases = @(1..$events | ForEach-Object { @{ Name = "cpu$_"; Rows = 200000; Good = 2; Bad = 1; BreakAt = ($_ - 1) * $gap; Timeout = 30 } })
$cases += @{ Name = 'timeout'; Rows = 900000; Good = 1; Bad = 2; BreakAt = 5; Timeout = 1 }
$cases += @{ Name = 'human'; Rows = 200000; Good = 2; Bad = 1; BreakAt = 0; Timeout = 30 }
$cases += @{ Name = 'blocking'; Rows = 20000; Good = 2; Bad = 2; BreakAt = 0; Timeout = 1 }
$cases += @{ Name = 'dropped'; Rows = 200000; Good = 2; Bad = 1; BreakAt = 0; Timeout = 30 }
$cases += @{ Name = 'traffic'; Rows = 200000; Good = 2; Bad = 1; BreakAt = 0; Timeout = 30 }

if (-not $AnalyzeOnly) {
New-Item -ItemType Directory -Force $OutputPath | Out-Null
Get-ChildItem $OutputPath -Filter *.csv | Remove-Item

Write-Host "Preparing $($servers.Count) servers"
$servers | ForEach-Object -ThrottleLimit 8 -Parallel {
    $v = $_; $ErrorActionPreference = 'Stop'; Import-Module dbatools
    $db = $using:db; $tool = $using:tool; $i = "localhost,$($v.Port)"
    $s = Connect-DbaInstance -SqlInstance $i -SqlCredential $using:cred
    function Q([string] $Sql, [string] $Database = $db) { Invoke-DbaQuery -SqlInstance $s -Database $Database -Query $Sql -EnableException -QueryTimeout 600 }
    Q "IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = N'PlanCorrectorNative') EXEC msdb.dbo.sp_delete_job @job_name = N'PlanCorrectorNative';" master
    foreach ($d in $db, $tool) { Q "IF DB_ID(N'$d') IS NOT NULL BEGIN ALTER DATABASE [$d] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$d]; END;" master }
    Q "CREATE DATABASE [$db];" master
    Q "ALTER DATABASE [$db] SET RECOVERY SIMPLE; ALTER DATABASE [$db] SET QUERY_STORE = ON;
       ALTER DATABASE [$db] SET QUERY_STORE (OPERATION_MODE = READ_WRITE, INTERVAL_LENGTH_MINUTES = $($using:interval), QUERY_CAPTURE_MODE = ALL);" master
    # The same regression on every version: this feature of 2022 and later would avoid it
    Q "ALTER DATABASE SCOPED CONFIGURATION SET MAXDOP = 1;
       IF EXISTS (SELECT 1 FROM sys.database_scoped_configurations WHERE name = N'PARAMETER_SENSITIVE_PLAN_OPTIMIZATION')
           EXEC (N'ALTER DATABASE SCOPED CONFIGURATION SET PARAMETER_SENSITIVE_PLAN_OPTIMIZATION = OFF;');"
    foreach ($c in $using:cases) {
        $few = if ($c.Name -eq 'blocking') { 500 } else { 5 }
        $include = if ($c.Name -eq 'blocking') { 'INCLUDE (v, pad)' } else { '' }
        Q "CREATE TABLE dbo.t_$($c.Name) (id int IDENTITY PRIMARY KEY, k int NOT NULL, v int NOT NULL DEFAULT (1), pad char(60) NOT NULL DEFAULT ('x'));
           INSERT dbo.t_$($c.Name) (k) SELECT TOP ($($c.Rows)) 1 FROM sys.all_columns a CROSS JOIN sys.all_columns b;
           INSERT dbo.t_$($c.Name) (k) SELECT TOP ($few) 2 FROM sys.all_columns;
           CREATE INDEX IX_k ON dbo.t_$($c.Name) (k) $include;
           EXEC (N'CREATE PROCEDURE dbo.$($c.Name) @k int AS SELECT SUM(CONVERT(bigint, v)) AS s FROM dbo.t_$($c.Name) WHERE k = @k;');"
    }
    if ($v.Kind -eq 'native') { Q "ALTER DATABASE [$db] SET AUTOMATIC_TUNING (FORCE_LAST_GOOD_PLAN = ON);" }
    if ($v.Kind -eq 'job') {
        & (Join-Path $using:PSScriptRoot '../Install-PlanCorrector.ps1') -SqlInstance $i -SqlCredential $using:cred -ToolDatabase $tool -TargetDatabase $db -Mode enforce `
            -CreateToolDatabase -JobName PlanCorrectorNative -ScheduleMinutes $v.Every *> $null
    }
    $tuning = (Q "SELECT actual_state_desc AS s FROM sys.database_automatic_tuning_options WHERE name = N'FORCE_LAST_GOOD_PLAN';").s
    Write-Host "  $($v.Name): $((Q "SELECT CONCAT(CONVERT(varchar(20), SERVERPROPERTY('ProductVersion')), ' ', CONVERT(varchar(40), SERVERPROPERTY('Edition'))) AS v").v), built-in correction $tuning"
}

# T0 = the moment the first plan turns bad. Everything is timed against it.
$t0 = [DateTime]::UtcNow.AddSeconds($warm + 15)
if (-not $EndAt) {
    # A wrong force can be undone in the first check after the next full hour: wait for that, plus the slowest job
    $changeTime = $t0.AddSeconds($ChangeAt)
    $EndAt = [int]($changeTime.Date.AddHours($changeTime.Hour + 1) - $t0).TotalSeconds + 17 * 60
}
Write-Host "Workload starts. First plan turns bad at $($t0.ToString('HH:mm:ss')) UTC, traffic changes and an index is dropped at +$ChangeAt s, end at +$EndAt s"
$work = foreach ($v in $servers) {
    foreach ($c in $cases) { @{ V = $v; C = $c; Role = 'caller' } }
    @{ V = $v; Role = 'watch' }; @{ V = $v; Role = 'blocker' }
}
$problems = $work | ForEach-Object -ThrottleLimit 200 -Parallel {
    $w = $_; $v = $w.V; $c = $w.C; $t0 = $using:t0; $end = $using:EndAt; $change = $using:ChangeAt
    $file = Join-Path $using:OutputPath "$($v.Name)-$(if ($c) { $c.Name } else { $w.Role }).csv"
    $rows = [Collections.Generic.List[string]]::new()
    function Now { ([DateTime]::UtcNow - $t0).TotalSeconds }
    try {
        $n = [Microsoft.Data.SqlClient.SqlConnection]::new("Server=localhost,$($v.Port);Database=$($using:db);User ID=$($using:SqlLogin);Password=$($using:SaPassword);TrustServerCertificate=True;Encrypt=False;Application Name=compare")
        $n.Open()
        function Run([string] $Sql, [int] $Timeout = 120) { $x = $n.CreateCommand(); $x.CommandText = $Sql; $x.CommandTimeout = $Timeout; $x.ExecuteScalar() }
        if ($w.Role -eq 'watch') {
            $rows.Add('t,query,plan_id,forced,kind'); $seen = @{}
            while ((Now) -lt $end) {
                $x = $n.CreateCommand(); $x.CommandText = "SELECT OBJECT_NAME(q.object_id) AS q, p.plan_id, p.is_forced_plan AS f, p.plan_forcing_type_desc AS d
                    FROM sys.query_store_plan AS p JOIN sys.query_store_query AS q ON q.query_id = p.query_id WHERE q.object_id > 0;"
                $r = $x.ExecuteReader(); $t = Now
                while ($r.Read()) {
                    $key = "$($r[0]),$($r[1])"; $value = "$([int]$r[2]),$($r[3])"
                    if ($seen[$key] -ne $value) { $seen[$key] = $value; $rows.Add(('{0:F1},{1},{2}' -f $t, $key, $value)) }
                }
                $r.Close(); Start-Sleep -Milliseconds 1000
            }
        }
        elseif ($w.Role -eq 'blocker') {
            while ((Now) -lt 3) { Start-Sleep -Milliseconds 200 }
            while ((Now) -lt [math]::Min($change, 600)) {
                $null = Run "BEGIN TRAN; UPDATE dbo.t_blocking SET v = v + 1 WHERE k = 2; WAITFOR DELAY '00:00:04'; ROLLBACK;"
                Start-Sleep -Milliseconds 1000
            }
        }
        else {
            $rows.Add('t,ms,ok'); $k = $c.Good; $broken = $false; $changed = $false
            $x = $n.CreateCommand(); $x.CommandTimeout = $c.Timeout; $x.CommandText = "EXEC dbo.$($c.Name) @k = $k;"
            $null = Run "EXEC sp_recompile N'dbo.$($c.Name)';"
            $begin = Now; $i = 0
            while (($t = Now) -lt $end) {
                if (-not $broken -and $t -ge $c.BreakAt) {
                    $broken = $true
                    if ($c.Name -eq 'blocking') { $null = Run 'CREATE INDEX IX_k2 ON dbo.t_blocking (k) INCLUDE (v);' }
                    else { $null = Run "EXEC sp_recompile N'dbo.$($c.Name)'; EXEC dbo.$($c.Name) @k = $($c.Bad);" }
                    if ($c.Name -eq 'human') {
                        1..3 | ForEach-Object { $null = $x.ExecuteScalar() }
                        $null = Run "DECLARE @q bigint, @p bigint; SELECT TOP (1) @q = p.query_id, @p = p.plan_id FROM sys.query_store_plan AS p JOIN sys.query_store_query AS q ON q.query_id = p.query_id
                            WHERE q.object_id = OBJECT_ID(N'dbo.human') ORDER BY p.last_execution_time DESC, p.plan_id DESC; EXEC sys.sp_query_store_force_plan @q, @p;"
                    }
                }
                if (-not $changed -and $t -ge $change) {
                    $changed = $true
                    if ($c.Name -eq 'dropped') { $null = Run 'DROP INDEX IX_k ON dbo.t_dropped;' }
                    if ($c.Name -eq 'traffic') { $x.CommandText = 'EXEC dbo.traffic @k = 1;' }
                }
                $t = Now; $clock = [Diagnostics.Stopwatch]::StartNew(); $ok = 1
                try { $null = $x.ExecuteScalar() }
                catch { if ("$($_.Exception.InnerException.Number)" -ne '-2') { throw }; $ok = 0 }
                $rows.Add(('{0:F2},{1:F2},{2}' -f $t, $clock.Elapsed.TotalMilliseconds, $ok))
                # Ten calls per second; a slow call is not made up for later
                $i++; $wait = $begin + $i * 0.1 - (Now)
                if ($wait -gt 0) { Start-Sleep -Milliseconds ([int]($wait * 1000)) } else { $begin = (Now) - $i * 0.1 }
            }
        }
        $n.Dispose()
    }
    catch { "$($v.Name) $($w.Role) $($c.Name) at $([int](Now)) s: $($_.Exception.Message)" }
    if ($rows.Count) { [IO.File]::WriteAllLines($file, $rows) }
}
$problems | ForEach-Object { Write-Warning $_ }
}

function Median($x) { $x = @($x | Sort-Object); if ($x.Count) { $x[[int][math]::Floor(($x.Count - 1) / 2)] } }
if (-not $EndAt) { $EndAt = 1e6 }
$result = foreach ($v in $servers) {
    $watch = @(Import-Csv (Join-Path $OutputPath "$($v.Name)-watch.csv"))
    foreach ($c in $cases) {
        $calls = @(Import-Csv (Join-Path $OutputPath "$($v.Name)-$($c.Name).csv") | ForEach-Object { [pscustomobject]@{ T = [double]$_.t; Ms = [double]$_.ms; Ok = $_.ok -eq '1' } })
        $stop = if ($c.Name -in 'dropped', 'traffic', 'blocking') { $ChangeAt } else { $EndAt }
        $good = Median ($calls | Where-Object { $_.T -lt $c.BreakAt -and $_.T -gt -30 }).Ms
        $after = @($calls | Where-Object { $_.T -gt $c.BreakAt -and $_.T -lt $stop })
        $bad = Median ($after | Select-Object -Skip 1 -First 5).Ms
        # Fixed = the first of 20 calls in a row without a timeout that take less than 3 times the good plan's time
        $limit = if ($c.Name -eq 'timeout') { 900 } else { 3 * $good }; $run = 0; $fixed = $null; $slow = 0
        for ($j = 0; $j -lt $after.Count; $j++) {
            if ($after[$j].Ok -and $after[$j].Ms -lt $limit) { $run++; if ($run -eq 20) { $fixed = $after[$j - 19].T - $c.BreakAt; $slow = $j - 19; break } } else { $run = 0 }
        }
        $forces = @($watch | Where-Object { $_.query -eq $c.Name })
        $on = $forces | Where-Object { $_.forced -eq '1' } | Select-Object -First 1
        $off = $forces | Where-Object { $_.forced -eq '0' -and $on -and $_.plan_id -eq $on.plan_id -and [double]$_.t -gt [double]$on.t } | Select-Object -First 1
        [pscustomobject]@{
            Server = $v.Name; Case = $c.Name; GoodMs = [math]::Round($good, 1); BadMs = [math]::Round($bad, 1)
            FixedAfterS = if ($null -ne $fixed -and $c.Name -notin 'human', 'blocking') { [math]::Round($fixed, 1) }; SlowRuns = if ($null -ne $fixed -and $c.Name -notin 'human', 'blocking') { $slow }
            Timeouts = @($calls | Where-Object { -not $_.Ok }).Count
            ForcedAt = $on.t; ForcedBy = $on.kind; UnforcedAt = $off.t; Plans = @($forces.plan_id | Select-Object -Unique).Count
            LastMs = [math]::Round((Median ($calls | Select-Object -Last 50).Ms), 1)
        }
    }
}
$result | Export-Csv (Join-Path $OutputPath 'summary.csv')
$result | Format-Table Server, Case, GoodMs, BadMs, FixedAfterS, SlowRuns, Timeouts, ForcedAt, ForcedBy, UnforcedAt, Plans, LastMs | Out-String -Width 220 | Write-Host
foreach ($v in $servers | Where-Object Kind -eq 'job') {
    Write-Host $v.Name; $s = Connect-DbaInstance -SqlInstance "localhost,$($v.Port)" -SqlCredential $cred
    Invoke-DbaQuery -SqlInstance $s -Database $db -Query "SELECT OBJECT_NAME(q.object_id) AS query, f.status, f.regressed_cpu_ms, f.better_cpu_ms, f.after_cpu_ms, f.after_runs, f.note FROM $tool.plancorrector.finding f JOIN sys.query_store_query q ON q.query_id = f.query_id;
        SELECT COUNT(*) AS runs, AVG(cpu_ms) AS avg_cpu_ms, MAX(cpu_ms) AS max_cpu_ms, SUM(CASE WHEN outcome <> 'ok' THEN 1 ELSE 0 END) AS not_ok FROM $tool.plancorrector.run;" -As DataSet | ForEach-Object { $_.Tables | ForEach-Object { $_ | Format-Table -AutoSize | Out-String -Width 220 | Write-Host } }
}
if ($problems) { exit 1 }
