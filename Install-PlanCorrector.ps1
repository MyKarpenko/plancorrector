<#
.SYNOPSIS
    Installs or upgrades PlanCorrector on one or more SQL Server instances, with dbatools.

.DESCRIPTION
    Creates the plancorrector schema in the tool database, registers the target databases, applies setting
    overrides, and creates one SQL Agent job that checks every target. Safe to run again.

    Values come from, in order: the parameters, the config file (-ConfigPath), the defaults.

.EXAMPLE
    ./Install-PlanCorrector.ps1 -SqlInstance sql01 -TargetDatabase Sales -Mode observe

.EXAMPLE
    ./Install-PlanCorrector.ps1 -SqlInstance sql01 -ToolDatabase DBA -TargetDatabase Sales, Billing -Mode enforce `
        -Settings @{ cpu_ratio = 3; max_new_forces = 1 }

.EXAMPLE
    ./Install-PlanCorrector.ps1 -ConfigPath ./plancorrector.config.psd1
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string[]]     $SqlInstance,
    [pscredential] $SqlCredential,
    [string]       $ConfigPath,
    [string]       $ToolDatabase,
    [string[]]     $TargetDatabase,
    [ValidateSet('off', 'observe', 'enforce')]
    [string]       $Mode,
    # Overrides for every target installed by this call. Names are listed in plancorrector.setting.
    [hashtable]    $Settings,
    [ValidateRange(1, 1440)]
    [int]          $ScheduleMinutes,
    [string]       $JobName,
    [string]       $JobOwner,
    [switch]       $CreateToolDatabase,
    [switch]       $SkipJob
)

$ErrorActionPreference = 'Stop'
Import-Module dbatools -ErrorAction Stop

$given = $PSBoundParameters
$config = if ($ConfigPath) { Import-PowerShellDataFile -Path $ConfigPath } else { @{} }
function Resolve-Value([string] $Name, $Default) {
    if ($given.ContainsKey($Name)) { $given[$Name] } elseif ($config.ContainsKey($Name)) { $config[$Name] } else { $Default }
}

$instances = @(Resolve-Value SqlInstance 'localhost')
$tool      = Resolve-Value ToolDatabase 'dbatools'
$create    = [bool](Resolve-Value CreateToolDatabase $false)
$noJob     = [bool](Resolve-Value SkipJob $false)
$jobVars   = @{
    ToolDatabase    = $tool
    JobName         = Resolve-Value JobName 'PlanCorrector'
    ScheduleMinutes = Resolve-Value ScheduleMinutes 15
    JobOwner        = Resolve-Value JobOwner ''
}

# Command-line targets replace the config's list. Later sources win: config, target entry, command line.
$entries = if ($given.ContainsKey('TargetDatabase')) { $TargetDatabase | ForEach-Object { @{ Database = $_ } } } else { $config.Targets }
$targets = foreach ($entry in $entries) {
    $overrides = @{}
    foreach ($source in $config.Settings, $entry.Settings, $given['Settings']) {
        if ($source) { foreach ($key in $source.Keys) { $overrides[$key] = $source[$key] } }
    }
    $targetMode = if ($given.ContainsKey('Mode')) { $Mode } elseif ($entry.Mode) { $entry.Mode } else { Resolve-Value Mode 'observe' }
    if ($targetMode -notin 'off', 'observe', 'enforce') { throw "Invalid Mode '$targetMode' for $($entry.Database)." }
    [pscustomobject]@{ Database = $entry.Database; Mode = $targetMode.ToLowerInvariant(); Overrides = $overrides }
}

# These names are substituted into the SQL scripts.
foreach ($name in $tool, $jobVars.JobName) {
    if ([string]::IsNullOrWhiteSpace($name) -or $name -match "[\]'\r\n]") { throw "Invalid name '$name': it must not be empty or contain ] or '." }
}
if ($jobVars.JobOwner -match "['\r\n]") { throw "Invalid JobOwner '$($jobVars.JobOwner)'." }

function Invoke-Script($Server, [string] $File, [hashtable] $Variables) {
    $text = Get-Content -Raw -Path (Join-Path $PSScriptRoot "sql/$File")
    foreach ($key in $Variables.Keys) { $text = $text.Replace("`$($key)", [string]$Variables[$key]) }
    Invoke-DbaQuery -SqlInstance $Server -Database master -Query $text -MessagesToOutput -EnableException |
        Where-Object { $_ -is [string] -and $_ -notlike 'Changed database context*' } | ForEach-Object { Write-Host "  $_" }
}

foreach ($instance in $instances) {
    $server = Connect-DbaInstance -SqlInstance $instance -SqlCredential $SqlCredential
    if (-not $PSCmdlet.ShouldProcess($server.Name, "Install PlanCorrector in [$tool]")) { continue }
    Write-Host "$($server.Name): installing PlanCorrector in [$tool]"

    if (-not (Get-DbaDatabase -SqlInstance $server -Database $tool)) {
        if (-not $create) { throw "$($server.Name) has no database [$tool]. Create it, or pass -CreateToolDatabase." }
        $null = New-DbaDatabase -SqlInstance $server -Name $tool -EnableException
        Write-Host "  created database [$tool]"
    }

    Invoke-Script $server '01_schema.sql' @{ ToolDatabase = $tool }
    Invoke-Script $server '02_procedures.sql' @{ ToolDatabase = $tool }

    foreach ($target in $targets) {
        $store = Get-DbaDbQueryStoreOption -SqlInstance $server -Database $target.Database -WarningAction SilentlyContinue
        if (-not $store) { Write-Warning "$($server.Name): no database [$($target.Database)], skipped."; continue }
        if ($store.ActualState -ne 'ReadWrite') {
            Write-Warning "$($server.Name): Query Store on [$($target.Database)] is $($store.ActualState). Checks are skipped until it is ReadWrite."
        }
        # Settings first, so that enforcing never starts with the wrong thresholds.
        foreach ($key in $target.Overrides.Keys) {
            Invoke-DbaQuery -SqlInstance $server -Database $tool -EnableException `
                -Query 'EXEC plancorrector.set_setting @name = @n, @value = @v, @database_name = @d;' `
                -SqlParameter @{ n = $key; v = $target.Overrides[$key]; d = $target.Database }
        }
        Invoke-DbaQuery -SqlInstance $server -Database $tool -EnableException `
            -Query 'EXEC plancorrector.set_target @database_name = @d, @mode = @m;' -SqlParameter @{ d = $target.Database; m = $target.Mode }
        Write-Host "  [$($target.Database)]: $($target.Mode)$(if ($target.Overrides.Count) { ", $($target.Overrides.Count) setting override(s)" })"
    }

    if (-not $noJob) { Invoke-Script $server '03_job.sql' $jobVars }
}
