<#
.SYNOPSIS
    Measures how long a regression lasts with default settings, the real Agent job and 60-minute Query Store intervals.

.DESCRIPTION
    Four queries regress at the same moment and keep running at different rates. The script waits for the job to notice.
    Takes more than an hour. Drops and recreates the databases PlanCorrectorTiming and PlanCorrectorTimingTool, and the job PlanCorrectorTiming.
#>
#Requires -Version 7.0
[CmdletBinding()]
param(
    [string] $SqlInstance = 'localhost,14322',
    [string] $SqlLogin = 'sa',
    [string] $SaPassword = $(if ($env:PLANCORRECTOR_SA_PASSWORD) { $env:PLANCORRECTOR_SA_PASSWORD } else { 'PlanCorrector_Test_2026!' }),
    [int]    $ScheduleMinutes = 15,
    [int]    $MaxMinutes = 80
)
$ErrorActionPreference = 'Stop'
Import-Module dbatools
Set-DbatoolsConfig -FullName sql.connection.trustcert -Value $true
Set-DbatoolsConfig -FullName sql.connection.encrypt -Value $false
$cred = [pscredential]::new($SqlLogin, (ConvertTo-SecureString $SaPassword -AsPlainText -Force))
$db = 'PlanCorrectorTiming'; $tool = 'PlanCorrectorTimingTool'
$queries = @(
    @{ Name = 'every_second';     Rows = 100000; Seconds = 1 }
    @{ Name = 'ten_per_second';   Rows = 5000;   Seconds = 0.1 }
    @{ Name = 'every_minute';     Rows = 100000; Seconds = 60 }
    @{ Name = 'ten_per_hour';     Rows = 100000; Seconds = 360 }
)
$s = Connect-DbaInstance -SqlInstance $SqlInstance -SqlCredential $cred
function Q([string] $Sql, [string] $Database = $db) { Invoke-DbaQuery -SqlInstance $s -Database $Database -Query $Sql -EnableException -QueryTimeout 600 }
Q "IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = N'PlanCorrectorTiming') EXEC msdb.dbo.sp_delete_job @job_name = N'PlanCorrectorTiming';" master
foreach ($d in $db, $tool) { Q "IF DB_ID(N'$d') IS NOT NULL BEGIN ALTER DATABASE [$d] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$d]; END;" master }
Q "CREATE DATABASE [$db];" master
Q "ALTER DATABASE [$db] SET QUERY_STORE = ON; ALTER DATABASE [$db] SET QUERY_STORE (OPERATION_MODE = READ_WRITE, INTERVAL_LENGTH_MINUTES = 60, QUERY_CAPTURE_MODE = ALL);" master
Q "IF EXISTS (SELECT 1 FROM sys.database_scoped_configurations WHERE name = N'PARAMETER_SENSITIVE_PLAN_OPTIMIZATION')
    EXEC (N'ALTER DATABASE SCOPED CONFIGURATION SET PARAMETER_SENSITIVE_PLAN_OPTIMIZATION = OFF;');"
foreach ($q in $queries) {
    Q "CREATE TABLE dbo.t_$($q.Name) (id int IDENTITY PRIMARY KEY, k int NOT NULL, pad char(200) NOT NULL DEFAULT ('x'));
       INSERT dbo.t_$($q.Name) (k) SELECT TOP ($($q.Rows)) 1 FROM sys.all_columns a CROSS JOIN sys.all_columns b;
       INSERT dbo.t_$($q.Name) (k) SELECT TOP (5) 2 FROM sys.all_columns;
       CREATE INDEX IX_k ON dbo.t_$($q.Name) (k);
       EXEC (N'CREATE PROCEDURE dbo.$($q.Name) @k int AS SELECT COUNT(*), MAX(pad) FROM dbo.t_$($q.Name) WHERE k = @k;');"
}
& (Join-Path $PSScriptRoot '../Install-PlanCorrector.ps1') -SqlInstance $SqlInstance -SqlCredential $cred -ToolDatabase $tool -TargetDatabase $db -Mode enforce `
    -CreateToolDatabase -JobName PlanCorrectorTiming -ScheduleMinutes $ScheduleMinutes

foreach ($q in $queries) { Q "EXEC sp_recompile N'dbo.$($q.Name)'; DECLARE @i int = 0; WHILE @i < 60 BEGIN EXEC dbo.$($q.Name) @k = 1; SET @i += 1; END;" | Out-Null }
foreach ($q in $queries) { Q "EXEC sp_recompile N'dbo.$($q.Name)'; EXEC dbo.$($q.Name) @k = 2;" | Out-Null }
$start = (Q 'SELECT SYSUTCDATETIME() AS t').t
Write-Host "$($start.ToString('HH:mm:ss')) UTC  all four queries have regressed"

$load = $queries | ForEach-Object -ThrottleLimit 4 -AsJob -Parallel {
    $c = [Microsoft.Data.SqlClient.SqlConnection]::new("Server=$($using:SqlInstance);Database=$($using:db);User ID=$($using:SqlLogin);Password=$($using:SaPassword);TrustServerCertificate=True;Encrypt=False")
    $c.Open(); $k = $c.CreateCommand(); $k.CommandText = "EXEC dbo.$($_.Name) @k = 1;"; $k.CommandTimeout = 60
    $clock = [Diagnostics.Stopwatch]::StartNew(); $n = 0
    while ($clock.Elapsed.TotalMinutes -lt $using:MaxMinutes) {
        $null = $k.ExecuteNonQuery(); $n++
        $wait = $n * $_.Seconds - $clock.Elapsed.TotalSeconds
        if ($wait -gt 0) { Start-Sleep -Milliseconds ([int]($wait * 1000)) }
    }
}
$seen = @{}
$sql = "SELECT f.*, OBJECT_NAME(q.object_id, DB_ID()) AS name FROM [$tool].plancorrector.finding AS f JOIN sys.query_store_query AS q ON q.query_id = f.query_id;"
try {
    while (((Get-Date).ToUniversalTime() - $start).TotalMinutes -lt $MaxMinutes) {
        $found = @(Q $sql)
        foreach ($f in $found) {
            if ($seen[$f.name] -eq $f.status) { continue }
            $seen[$f.name] = $f.status
            $now = (Q 'SELECT SYSUTCDATETIME() AS t').t
            Write-Host ("{0:HH:mm:ss}  {1,-15} {2,-10} after {3,5:N1} min   regressed {4:N1} ms ({5} runs), better {6:N1} ms, after the force {7} ms ({8} runs)" -f $now, $f.name, $f.status,
                ($now - $start).TotalMinutes, $f.regressed_cpu_ms, $f.regressed_runs, $f.better_cpu_ms, $(if ($f.after_cpu_ms -is [DBNull]) { '-' } else { [math]::Round($f.after_cpu_ms, 1) }), $f.after_runs)
        }
        if ($load.State -eq 'Failed' -or ($load.ChildJobs | Where-Object State -eq Failed)) { throw 'A workload failed.' }
        if ($seen.every_second -eq 'confirmed' -and $seen.ten_per_second -eq 'confirmed' -and $seen.every_minute) { break }
        Start-Sleep 5
    }
}
finally { $load | Stop-Job; $load | Remove-Job -Force }
Q "SELECT started_at, outcome, regressions, forced, reverted, cpu_ms FROM plancorrector.run ORDER BY run_id;" $tool | Format-Table | Out-String | Write-Host
Q "EXEC msdb.dbo.sp_delete_job @job_name = N'PlanCorrectorTiming';" master
Write-Host "Not found: $(($queries.Name | Where-Object { -not $seen[$_] }) -join ', ')"
