<#
.SYNOPSIS
    Removes PlanCorrector's job, procedures and tables from a tool database.

.DESCRIPTION
    With -UnforcePlans, first unforces the plans PlanCorrector forced and still manages. Without it they stay forced.
    Plans forced by anyone else are never touched. The tool database itself is kept.

.EXAMPLE
    ./Uninstall-PlanCorrector.ps1 -SqlInstance sql01 -ToolDatabase dbatools -UnforcePlans
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)] [string[]] $SqlInstance,
    [pscredential] $SqlCredential,
    [string] $ToolDatabase = 'dbatools',
    [switch] $UnforcePlans
)

$ErrorActionPreference = 'Stop'
Import-Module dbatools -ErrorAction Stop
if ([string]::IsNullOrWhiteSpace($ToolDatabase) -or $ToolDatabase -match "[\]'\r\n]") { throw "Invalid database name '$ToolDatabase'." }

foreach ($instance in $SqlInstance) {
    $server = Connect-DbaInstance -SqlInstance $instance -SqlCredential $SqlCredential
    if (-not $PSCmdlet.ShouldProcess($server.Name, "Remove PlanCorrector from [$ToolDatabase]")) { continue }

    if ($UnforcePlans) {
        # Switch every target off first, so that the job cannot force anything new meanwhile.
        $active = Invoke-DbaQuery -SqlInstance $server -Database $ToolDatabase -EnableException -Query "
            IF OBJECT_ID(N'plancorrector.finding', N'U') IS NOT NULL
            BEGIN
                UPDATE plancorrector.target SET mode = 'off';
                SELECT database_name, query_id, better_plan FROM plancorrector.finding WHERE status IN ('verifying', 'confirmed');
            END;"
        foreach ($row in $active) {
            try {
                Invoke-DbaQuery -SqlInstance $server -Database $row.database_name -EnableException `
                    -Query 'IF EXISTS (SELECT 1 FROM sys.query_store_plan WHERE plan_id = @p AND query_id = @q AND is_forced_plan = 1)
                                EXEC sys.sp_query_store_unforce_plan @query_id = @q, @plan_id = @p;' `
                    -SqlParameter @{ q = $row.query_id; p = $row.better_plan }
                Write-Host "  unforced plan $($row.better_plan) of query $($row.query_id) in [$($row.database_name)]"
            } catch {
                # Stop before the tables go: they are the only record of what is still forced.
                throw "$($server.Name): could not unforce plan $($row.better_plan) of query $($row.query_id) in [$($row.database_name)]. Nothing was removed; every target is now off. $_"
            }
        }
    }

    $text = (Get-Content -Raw -Path (Join-Path $PSScriptRoot 'sql/99_uninstall.sql')).Replace('$(ToolDatabase)', $ToolDatabase)
    Invoke-DbaQuery -SqlInstance $server -Database master -Query $text -MessagesToOutput -EnableException |
        Where-Object { $_ -is [string] -and $_ -notlike 'Changed database context*' } | ForEach-Object { Write-Host "  $_" }
}
