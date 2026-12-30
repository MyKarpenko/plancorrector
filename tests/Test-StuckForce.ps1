<#
.SYNOPSIS
    Checks that PlanCorrector gives up on a force when the old plan keeps running.

.DESCRIPTION
    A real case is rare and cannot be produced on demand. So after each round of runs, this test tells PlanCorrector that the
    plan that just ran is the regressed one. To PlanCorrector, the force then never takes effect.
    It must clear the plan cache three times, not count a check without new runs, and then undo the force.

    Drops and recreates the databases PlanCorrectorStuck and PlanCorrectorStuckTool. No Agent job: the checks are run by hand.
#>
#Requires -Version 7.0
[CmdletBinding()]
param(
    [string[]] $SqlInstance = @('localhost,14319', 'localhost,14329', 'localhost,14322', 'localhost,14332', 'localhost,14325', 'localhost,14335'),
    [string]   $SqlLogin = 'sa',
    [string]   $SaPassword = $(if ($env:PLANCORRECTOR_SA_PASSWORD) { $env:PLANCORRECTOR_SA_PASSWORD } else { 'PlanCorrector_Test_2026!' })
)
$ErrorActionPreference = 'Stop'
Import-Module dbatools
Set-DbatoolsConfig -FullName sql.connection.trustcert -Value $true
Set-DbatoolsConfig -FullName sql.connection.encrypt -Value $false
$cred = [pscredential]::new($SqlLogin, (ConvertTo-SecureString $SaPassword -AsPlainText -Force))
$db = 'PlanCorrectorStuck'; $tool = 'PlanCorrectorStuckTool'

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
        EXEC (N'CREATE PROCEDURE dbo.probe @k int AS SELECT COUNT(*), MAX(pad) FROM dbo.t WHERE k = @k;');"
}
& (Join-Path $PSScriptRoot '../Install-PlanCorrector.ps1') -SqlInstance $SqlInstance -SqlCredential $cred -ToolDatabase $tool -TargetDatabase $db -Mode enforce -CreateToolDatabase -SkipJob `
    -Settings @{ cpu_ratio = 1.5; min_saving_ms = 1000 }

$failed = $SqlInstance | ForEach-Object -ThrottleLimit 6 -Parallel {
    $i = $_; $db = $using:db; $tool = $using:tool
    $c = [Microsoft.Data.SqlClient.SqlConnection]::new("Server=$i;Database=$db;User ID=$($using:SqlLogin);Password=$($using:SaPassword);TrustServerCertificate=True;Encrypt=False")
    $c.Open()
    function Q([string] $Sql) {
        $k = $c.CreateCommand(); $k.CommandText = $Sql; $k.CommandTimeout = 300
        $t = [System.Data.DataTable]::new(); $t.Load($k.ExecuteReader()); , @($t.Rows)
    }
    function X([string] $Sql) { $k = $c.CreateCommand(); $k.CommandText = $Sql; $k.CommandTimeout = 300; $null = $k.ExecuteNonQuery() }
    function Run([int] $K, [int] $Times) { X "DECLARE @i int = 0; WHILE @i < $Times BEGIN EXEC dbo.probe @k = $K; SET @i += 1; END;" }
    function Check { X "EXEC [$tool].plancorrector.check_database @database_name = N'$db';" }
    function Finding { (Q "SELECT TOP (1) * FROM [$tool].plancorrector.finding ORDER BY finding_id DESC;")[0] }
    function Expect([bool] $Ok, [string] $What) { if ($Ok) { Write-Host "  PASS  $i  $What" } else { Write-Host "  FAIL  $i  $What"; "$i $What" } }
    # Runs the query, then marks the plan it used as the regressed one.
    function RunStuck {
        Run 1 5
        X "UPDATE [$tool].plancorrector.finding SET regressed_plan = (
               SELECT TOP (1) p.plan_id FROM sys.query_store_plan AS p JOIN sys.query_store_runtime_stats AS rs ON rs.plan_id = p.plan_id
               WHERE p.query_id = finding.query_id ORDER BY rs.last_execution_time DESC) WHERE status = 'verifying';"
    }

    X "EXEC sp_recompile N'dbo.probe';"; Run 1 100
    Start-Sleep -Seconds (62 - (Get-Date).Second)
    X "EXEC sp_recompile N'dbo.probe';"; Run 2 1; Run 1 100
    Check
    $f = Finding
    Expect ($f.status -eq 'verifying' -and $f.evictions -eq 0) "the better plan is forced (got $($f.status), $($f.evictions) evictions)"

    foreach ($n in 1..3) {
        RunStuck; Check
        $f = Finding
        Expect ($f.status -eq 'verifying' -and $f.evictions -eq $n) "attempt $n is counted (got $($f.status), $($f.evictions))"
        if ($n -eq 1) {
            Check
            $f = Finding
            Expect ($f.status -eq 'verifying' -and $f.evictions -eq 1) "a check without new runs is not an attempt (got $($f.evictions))"
        }
    }
    RunStuck; Check
    $f = Finding
    Expect ($f.status -eq 'reverted' -and $f.note -like 'Gave up after 3 attempts*') "then the force is undone (got $($f.status): $($f.note))"
    $n = (Q 'SELECT COUNT(*) AS n FROM sys.query_store_plan WHERE is_forced_plan = 1;')[0].n
    Expect ($n -eq 0) 'nothing is forced any more'
    $c.Dispose()
}
if ($failed) { Write-Host 'Some checks failed.' -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed.' -ForegroundColor Green
