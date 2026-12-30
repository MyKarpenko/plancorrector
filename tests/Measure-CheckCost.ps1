<#
.SYNOPSIS
    Measures what one PlanCorrector check costs on a Query Store with thousands of queries.

.DESCRIPTION
    Runs many different queries, each with two plans, once per one-minute interval, and measures a check as history grows.
    Drops and recreates the databases PlanCorrectorLarge and PlanCorrectorLargeTool. No Agent job.
#>
#Requires -Version 7.0
[CmdletBinding()]
param(
    [string] $SqlInstance = 'localhost,14325',
    [string] $SqlLogin = 'sa',
    [string] $SaPassword = $(if ($env:PLANCORRECTOR_SA_PASSWORD) { $env:PLANCORRECTOR_SA_PASSWORD } else { 'PlanCorrector_Test_2026!' }),
    [int]    $Queries = 10000,
    [int]    $Minutes = 20,
    # Smaller for servers with little memory: too many new queries at once put Query Store in READ_ONLY.
    [int]    $BatchSize = 200
)
$ErrorActionPreference = 'Stop'
Import-Module dbatools
Set-DbatoolsConfig -FullName sql.connection.trustcert -Value $true
Set-DbatoolsConfig -FullName sql.connection.encrypt -Value $false
$cred = [pscredential]::new($SqlLogin, (ConvertTo-SecureString $SaPassword -AsPlainText -Force))
$db = 'PlanCorrectorLarge'; $tool = 'PlanCorrectorLargeTool'
$s = Connect-DbaInstance -SqlInstance $SqlInstance -SqlCredential $cred
function Q([string] $Sql, [string] $Database = $db) { Invoke-DbaQuery -SqlInstance $s -Database $Database -Query $Sql -EnableException -QueryTimeout 600 }
foreach ($d in $db, $tool) { Q "IF DB_ID(N'$d') IS NOT NULL BEGIN ALTER DATABASE [$d] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$d]; END;" master }
Q "CREATE DATABASE [$db];" master
Q "ALTER DATABASE [$db] SET RECOVERY SIMPLE; ALTER DATABASE [$db] SET QUERY_STORE = ON;
   ALTER DATABASE [$db] SET QUERY_STORE (OPERATION_MODE = READ_WRITE, INTERVAL_LENGTH_MINUTES = 1, QUERY_CAPTURE_MODE = ALL, DATA_FLUSH_INTERVAL_SECONDS = 60, MAX_STORAGE_SIZE_MB = 4000);" master
Q "IF EXISTS (SELECT 1 FROM sys.database_scoped_configurations WHERE name = N'PARAMETER_SENSITIVE_PLAN_OPTIMIZATION')
    EXEC (N'ALTER DATABASE SCOPED CONFIGURATION SET PARAMETER_SENSITIVE_PLAN_OPTIMIZATION = OFF;');
   CREATE TABLE dbo.t (id int IDENTITY PRIMARY KEY, k int NOT NULL, pad char(200) NOT NULL DEFAULT ('x'));
   INSERT dbo.t (k) SELECT TOP (2000) 1 FROM sys.all_columns; INSERT dbo.t (k) SELECT TOP (5) 2 FROM sys.all_columns; CREATE INDEX IX_t_k ON dbo.t (k);"
& (Join-Path $PSScriptRoot '../Install-PlanCorrector.ps1') -SqlInstance $SqlInstance -SqlCredential $cred -ToolDatabase $tool -TargetDatabase $db -Mode observe -CreateToolDatabase -SkipJob

function Wait-Writable {
    Q 'EXEC sys.sp_query_store_flush_db;' | Out-Null
    foreach ($try in 1..60) {
        if ((Q 'SELECT actual_state_desc AS s FROM sys.database_query_store_options').s -eq 'READ_WRITE') { return }
        Start-Sleep 2
    }
    throw 'Query Store stays READ_ONLY: the server has too little memory for this load. Try a smaller -BatchSize.'
}

foreach ($minute in 1..$Minutes) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    # Every query gets one plan in the first round and another in the second, in small batches. Later rounds only run them.
    $k = 1 + $minute % 2
    $batch = if ($minute -le 2) { $BatchSize } else { $Queries }
    if ($minute -le 2) { Q 'ALTER DATABASE SCOPED CONFIGURATION CLEAR PROCEDURE_CACHE;' }
    # In chunks with a flush after each: thousands of new queries at once put Query Store in READ_ONLY until they are on disk.
    $errors = for ($from = 0; $from -lt $Queries; $from += $batch) {
        0..7 | ForEach-Object -ThrottleLimit 8 -Parallel {
            try {
                $c = [Microsoft.Data.SqlClient.SqlConnection]::new("Server=$($using:SqlInstance);Database=$($using:db);User ID=$($using:SqlLogin);Password=$($using:SaPassword);TrustServerCertificate=True;Encrypt=False")
                $c.Open(); $x = $c.CreateCommand(); $x.CommandTimeout = 600
                $x.CommandText = "SET NOCOUNT ON; DECLARE @n int = $($using:from + $_), @q nvarchar(300);
                    WHILE @n < $($using:from + $using:batch) BEGIN
                        SET @q = CONCAT(N'SELECT COUNT(*) AS c', @n, N', MAX(pad) FROM dbo.t WHERE k = @k');
                        EXEC sys.sp_executesql @q, N'@k int', @k = $($using:k);
                        SET @n += 8;
                    END;"
                $null = $x.ExecuteNonQuery(); $c.Dispose()
            } catch { $_.Exception.Message }
        }
        Wait-Writable
    }
    if ($errors) { throw "Workload failed: $($errors | Select-Object -First 1)" }
    if ($minute -in 2, 5, 10, 20, $Minutes) {
        $took = $clock.Elapsed.TotalSeconds
        Wait-Writable
        1..3 | ForEach-Object { Q "EXEC plancorrector.check_database @database_name = N'$db';" $tool }
        $r = @(Q "SELECT TOP (3) outcome, message, cpu_ms, DATEDIFF(MILLISECOND, started_at, finished_at) AS ms, regressions FROM plancorrector.run ORDER BY run_id DESC;" $tool)
        $z = Q "SELECT (SELECT COUNT(*) FROM sys.query_store_query) AS q, (SELECT COUNT(*) FROM sys.query_store_plan) AS p, (SELECT COUNT(*) FROM sys.query_store_runtime_stats) AS r,
                       (SELECT current_storage_size_mb FROM sys.database_query_store_options) AS mb, (SELECT actual_state_desc FROM sys.database_query_store_options) AS st;"
        Write-Host ("{0} minute {1,2}: {2:N0} queries, {3:N0} plans, {4:N0} runtime rows, {5} MB, {6} | check CPU {7} ms, elapsed {8} ms, regressions {9}, {10} {11} (workload {12:N0} s)" -f $SqlInstance, $minute, $z.q, $z.p, $z.r, $z.mb, $z.st,
            ($r.cpu_ms -join '/'), ($r.ms -join '/'), $r[0].regressions, $r[0].outcome, $r[0].message, $took)
    }
    $rest = 60 - $clock.Elapsed.TotalSeconds
    if ($rest -gt 0 -and $minute -lt $Minutes) { Start-Sleep -Seconds ([int]$rest) }
}
