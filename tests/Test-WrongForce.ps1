<#
.SYNOPSIS
    Leads PlanCorrector into forcing the wrong plan, with default settings, and checks that it undoes the damage.

.DESCRIPTION
    A plan can look cheap only because it ran with easy parameter values. Here a seek runs for a value with 50 rows, then a
    scan runs for a value with 100,000 rows. The seek looks far cheaper, so it gets forced, and is wrong for the common value.

    probe_a: the common value keeps running. The force must be undone at the first check with 30 runs.
    probe_b: only the rare value runs at first, so the force is confirmed. Then the common value returns: it must still be undone.

    Drops and recreates the databases PlanCorrectorWrong and PlanCorrectorWrongTool. No Agent job: the checks are run by hand.
#>
#Requires -Version 7.0
[CmdletBinding()]
param(
    [string[]] $SqlInstance = @('localhost,14319', 'localhost,14329', 'localhost,14322', 'localhost,14332', 'localhost,14325', 'localhost,14335'),
    [string]   $SqlLogin = 'sa',
    [string]   $SaPassword = $(if ($env:PLANCORRECTOR_SA_PASSWORD) { $env:PLANCORRECTOR_SA_PASSWORD } else { 'PlanCorrector_Test_2026!' }),
    [string]   $ReportPath = (Join-Path $PSScriptRoot 'last-run-wrong-force.csv')
)
$ErrorActionPreference = 'Stop'
Import-Module dbatools
Set-DbatoolsConfig -FullName sql.connection.trustcert -Value $true
Set-DbatoolsConfig -FullName sql.connection.encrypt -Value $false
$cred = [pscredential]::new($SqlLogin, (ConvertTo-SecureString $SaPassword -AsPlainText -Force))
$db = 'PlanCorrectorWrong'; $tool = 'PlanCorrectorWrongTool'

foreach ($i in $SqlInstance) {
    $s = Connect-DbaInstance -SqlInstance $i -SqlCredential $cred
    $sql = foreach ($d in $db, $tool) { "IF DB_ID(N'$d') IS NOT NULL BEGIN ALTER DATABASE [$d] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$d]; END;" }
    Invoke-DbaQuery -SqlInstance $s -Query ($sql + "CREATE DATABASE [$db];" -join "`n") -EnableException
    Invoke-DbaQuery -SqlInstance $s -EnableException -Query "ALTER DATABASE [$db] SET QUERY_STORE = ON;
        ALTER DATABASE [$db] SET QUERY_STORE (OPERATION_MODE = READ_WRITE, INTERVAL_LENGTH_MINUTES = 1, QUERY_CAPTURE_MODE = ALL);"
    Invoke-DbaQuery -SqlInstance $s -Database $db -EnableException -Query "
        IF EXISTS (SELECT 1 FROM sys.database_scoped_configurations WHERE name = N'PARAMETER_SENSITIVE_PLAN_OPTIMIZATION')
            EXEC (N'ALTER DATABASE SCOPED CONFIGURATION SET PARAMETER_SENSITIVE_PLAN_OPTIMIZATION = OFF;');
        CREATE TABLE dbo.t (id int IDENTITY PRIMARY KEY, k int NOT NULL, pad char(200) NOT NULL DEFAULT ('x'));
        INSERT dbo.t (k) SELECT TOP (100000) 1 FROM sys.all_columns a CROSS JOIN sys.all_columns b;
        INSERT dbo.t (k) SELECT TOP (50) 2 FROM sys.all_columns;
        CREATE INDEX IX_t_k ON dbo.t (k);
        EXEC (N'CREATE PROCEDURE dbo.probe_a @k int AS SELECT COUNT(*) AS a, MAX(pad) FROM dbo.t WHERE k = @k;');
        EXEC (N'CREATE PROCEDURE dbo.probe_b @k int AS SELECT COUNT(*) AS b, MAX(pad) FROM dbo.t WHERE k = @k;');"
}
& (Join-Path $PSScriptRoot '../Install-PlanCorrector.ps1') -SqlInstance $SqlInstance -SqlCredential $cred -ToolDatabase $tool -TargetDatabase $db -Mode enforce -CreateToolDatabase -SkipJob

$results = $SqlInstance | ForEach-Object -ThrottleLimit 6 -Parallel {
    $i = $_; $db = $using:db; $tool = $using:tool
    $c = [Microsoft.Data.SqlClient.SqlConnection]::new("Server=$i;Database=$db;User ID=$($using:SqlLogin);Password=$($using:SaPassword);TrustServerCertificate=True;Encrypt=False")
    $c.Open()
    function Q([string] $Sql) {
        $k = $c.CreateCommand(); $k.CommandText = $Sql; $k.CommandTimeout = 300
        $t = [System.Data.DataTable]::new(); $t.Load($k.ExecuteReader()); , @($t.Rows)
    }
    function Run([string] $Proc, [int] $K, [int] $Times, [switch] $Recompile) {
        $x = $c.CreateCommand(); $x.CommandTimeout = 300
        $x.CommandText = "$(if ($Recompile) { "EXEC sp_recompile N'dbo.$Proc';" }) DECLARE @i int = 0; WHILE @i < $Times BEGIN EXEC dbo.$Proc @k = $K; SET @i += 1; END;"
        $null = $x.ExecuteNonQuery()
    }
    function Check { $x = $c.CreateCommand(); $x.CommandTimeout = 300; $x.CommandText = "EXEC [$tool].plancorrector.check_database @database_name = N'$db';"; $null = $x.ExecuteNonQuery() }
    function Finding([string] $Proc) {
        (Q "SELECT TOP (1) f.* FROM [$tool].plancorrector.finding AS f JOIN sys.query_store_query AS q ON q.query_id = f.query_id
            WHERE q.object_id = OBJECT_ID(N'dbo.$Proc') ORDER BY f.finding_id DESC;")[0]
    }
    function LastPlan([string] $Proc) {
        (Q "SELECT TOP (1) p.plan_id FROM sys.query_store_plan AS p JOIN sys.query_store_query AS q ON q.query_id = p.query_id
            JOIN sys.query_store_runtime_stats AS rs ON rs.plan_id = p.plan_id WHERE q.object_id = OBJECT_ID(N'dbo.$Proc')
            ORDER BY rs.last_execution_time DESC;")[0].plan_id
    }
    $out = [ordered]@{ Instance = $i }; $fail = @()
    function Expect([bool] $Ok, [string] $What) { if ($Ok) { Write-Host "  PASS  $i  $What" } else { Write-Host "  FAIL  $i  $What"; $script:fail += $What } }
    function NextMinute { Start-Sleep -Seconds (62 - (Get-Date).Second) }

    foreach ($p in 'probe_a', 'probe_b') { Run $p 2 100 -Recompile }
    NextMinute
    foreach ($p in 'probe_a', 'probe_b') { Run $p 1 150 -Recompile }   # well over the default minimum saving of 10 s
    Check
    $a = Finding probe_a; $b = Finding probe_b
    Expect ($a.status -eq 'verifying' -and $b.status -eq 'verifying') "the wrong plan is forced for both queries (got $($a.status), $($b.status))"
    $out.ScanMs = [math]::Round($a.regressed_cpu_ms, 1); $out.SeekLookedLikeMs = [math]::Round($a.better_cpu_ms, 2)

    Run probe_a 1 20; Run probe_b 2 40
    Check
    Expect ((Finding probe_a).status -eq 'verifying') 'after 20 runs, no verdict yet'
    Expect ((Finding probe_b).status -eq 'confirmed') "easy values only: confirmed (got $((Finding probe_b).status))"

    Run probe_a 1 20; Run probe_b 1 40
    Check
    $a = Finding probe_a; $b = Finding probe_b
    Expect ($a.status -eq 'reverted') "after 40 runs, the wrong force is undone (got $($a.status): $($a.note))"
    Expect ($b.status -eq 'reverted') "a confirmed force that turns bad is undone too (got $($b.status): $($b.note))"
    $out.ForcedMs = [math]::Round($a.after_cpu_ms, 1); $out.ExtraCpuMs = [math]::Round(40 * ($a.after_cpu_ms - $a.regressed_cpu_ms))
    $forced = (Q 'SELECT COUNT(*) AS n FROM sys.query_store_plan WHERE is_forced_plan = 1;')[0].n
    Expect ($forced -eq 0) 'nothing is forced any more'

    NextMinute
    Run probe_a 1 20    # no recompile: does the query really leave the wrong plan?
    $last = LastPlan probe_a
    Expect ($last -ne $a.better_plan) "after the undo, the query no longer runs the wrong plan (runs plan $last, wrong plan $($a.better_plan))"
    $out.PlanAfterUndo = $(if ($last -eq $a.better_plan) { 'still the wrong plan' } else { 'good plan' })
    Check
    Expect ((Finding probe_a).finding_id -eq $a.finding_id) 'it is not forced again'
    $null = Q "EXEC [$tool].plancorrector.set_setting @name = 'cooldown_hours', @value = 0;"
    Run probe_a 1 100 -Recompile
    Check
    Expect ((Finding probe_a).finding_id -eq $a.finding_id) 'even without a cooldown: its real cost is known by now'
    # A server short of memory puts Query Store in READ_ONLY and loses runs. Then the other results mean nothing.
    $n = (Q "SELECT SUM(rs.count_executions) AS n FROM sys.query_store_runtime_stats AS rs JOIN sys.query_store_plan AS p ON p.plan_id = rs.plan_id
             JOIN sys.query_store_query AS q ON q.query_id = p.query_id WHERE q.object_id = OBJECT_ID(N'dbo.probe_a');")[0].n
    Expect ($n -eq 410) "Query Store recorded every run (got $n of 410)"
    $out.Failed = $fail.Count
    $c.Dispose()
    [pscustomobject] $out
}
$results | Sort-Object Instance | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
$results | Sort-Object Instance | Export-Csv -NoTypeInformation $ReportPath
if ($results.Count -ne $SqlInstance.Count -or ($results | Measure-Object Failed -Sum).Sum) { Write-Host 'Some checks failed.' -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed.' -ForegroundColor Green
