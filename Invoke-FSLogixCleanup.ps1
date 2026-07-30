<#
.SYNOPSIS
    FSLogix Cleanup Tool - cleans profile containers based on Redirections.xml
    and reclaims the allocated space of the VHD/VHDX.

.DESCRIPTION
    Launcher for console use or a scheduled task. Loads the bundled
    FSLogixCleanup module and calls Invoke-FslCleanup.

    Sequence per container:
        1. Check lock (containers of signed-in users are skipped)
        2. Mount the container
        3. Delete content according to Redirections.xml
        4. Retrim (report free blocks to the virtual disk)
        5. Dismount
        6. Compact (Optimize-VHD, or diskpart as fallback), repeated
           -CompactPassCount times (default 2)
        7. Write the report

    Requires an elevated session. Use -Gui for the graphical interface.

.PARAMETER Path
    Share holding the containers, or paths to individual VHD/VHDX files.

.PARAMETER RedirectionsXml
    Redirections.xml the delete rules are derived from.

.PARAMETER Gui
    Open the graphical interface instead of running headless. -Path and
    -RedirectionsXml are used to pre-fill the fields.

.PARAMETER ReportOnly
    Analysis run without changes. Recommended first step.

.PARAMETER IncludeDefaultRules
    Also apply the bundled cache/temp rules.

.PARAMETER IncludeCommonFolders
    Also delete the known folders flagged via ExcludeCommonFolders (Desktop,
    Documents, Pictures, ...). Without the switch they are only reported.

.PARAMETER ContainerType
    Profile, ODFC, RW or All (default).

.PARAMETER IncludeDifferencingDisk
    Also process read-write differencing disks (RW.vhdx, *_RW.vhdx). Skipped by
    default: they are child disks and must not be compacted offline.

.PARAMETER MinimumFileAgeDays
    Only delete files untouched for at least N days.

.PARAMETER MinimumSizeMB
    Skip containers smaller than this.

.PARAMETER EmptyRecycleBin
    Also empty the recycle bin inside the container.

.PARAMETER SkipCleanup
    Compact only.

.PARAMETER SkipCompact
    Clean only.

.PARAMETER CompactMode
    Full (default), Quick, Retrim, Pretrimmed or Prezeroed.

.PARAMETER CompactMethod
    Auto (default), OptimizeVHD or DiskPart.

.PARAMETER CompactPassCount
    How many compaction passes to run per container. Default 2; stops early
    once a pass reclaims nothing.

.PARAMETER LogPath
    Log file. Default: .\Logs\FSLogixCleanup_<timestamp>.log

.PARAMETER ReportPath
    Base path for the report; produces <ReportPath>.csv and <ReportPath>.json.
    Default: .\Logs\FSLogixCleanup_<timestamp>

.PARAMETER Force
    Run without the confirmation prompt (for scheduled tasks).

.EXAMPLE
    .\Invoke-FSLogixCleanup.ps1 -Path \\fs01\fslogix$ -RedirectionsXml \\fs01\fslogix$\Redirections.xml -ReportOnly

    Analyses all containers and reports the savings potential.

.EXAMPLE
    .\Invoke-FSLogixCleanup.ps1 -Path \\fs01\fslogix$ `
        -RedirectionsXml \\fs01\fslogix$\Redirections.xml `
        -IncludeDefaultRules -EmptyRecycleBin -Force

    Real run, suitable for a nightly scheduled task.

.EXAMPLE
    .\Invoke-FSLogixCleanup.ps1 -Gui -Path \\fs01\fslogix$

    Opens the graphical interface with the location pre-filled.

.NOTES
    Background on compaction:
    https://learn.microsoft.com/en-us/fslogix/concepts-vhd-disk-compaction
#>
#Requires -Version 5.1

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Position = 0)]
    [string[]] $Path,

    [Parameter(Position = 1)]
    [string] $RedirectionsXml,

    [Parameter()]
    [switch] $Gui,

    [Parameter()]
    [switch] $ReportOnly,

    [Parameter()]
    [switch] $IncludeDefaultRules,

    [Parameter()]
    [string] $CleanupRulesFile,

    [Parameter()]
    [string[]] $RuleCategory,

    [Parameter()]
    [switch] $IncludeCommonFolders,

    [Parameter()]
    [ValidateSet('Profile', 'ODFC', 'RW', 'All')]
    [string] $ContainerType = 'All',

    [Parameter()]
    [switch] $IncludeDifferencingDisk,

    [Parameter()]
    [ValidateRange(0, 3650)]
    [int] $MinimumFileAgeDays = 0,

    [Parameter()]
    [int] $MinimumSizeMB = 0,

    [Parameter()]
    [switch] $EmptyRecycleBin,

    [Parameter()]
    [switch] $SkipCleanup,

    [Parameter()]
    [switch] $SkipCompact,

    [Parameter()]
    [ValidateSet('Full', 'Quick', 'Retrim', 'Pretrimmed', 'Prezeroed')]
    [string] $CompactMode = 'Full',

    [Parameter()]
    [ValidateSet('Auto', 'OptimizeVHD', 'DiskPart')]
    [string] $CompactMethod = 'Auto',

    [Parameter()]
    [ValidateRange(1, 10)]
    [int] $CompactPassCount = 2,

    [Parameter()]
    [string] $MountRoot,

    [Parameter()]
    [string] $LogPath,

    [Parameter()]
    [string] $ReportPath,

    [Parameter()]
    [switch] $SkipSizeCalculation,

    [Parameter()]
    [switch] $Force
)

$ErrorActionPreference = 'Stop'

# --- Load the module -----------------------------------------------------
$modulePath = Join-Path -Path $PSScriptRoot -ChildPath 'FSLogixCleanup/FSLogixCleanup.psd1'
if (-not (Test-Path -LiteralPath $modulePath)) {
    throw "Module not found: '$modulePath'. This script must stay in the repository root."
}
Import-Module -Name $modulePath -Force -ErrorAction Stop

# --- Graphical interface -------------------------------------------------
if ($Gui) {
    Show-FslCleanupGui -Path ($Path | Select-Object -First 1) -RedirectionsXml $RedirectionsXml
    return
}

if (-not $Path) {
    throw '-Path is required unless -Gui is specified.'
}

# --- Default log and report paths ----------------------------------------
$timestamp = (Get-Date).ToString('yyyyMMdd_HHmmss')
$logDirectory = Join-Path -Path $PSScriptRoot -ChildPath 'Logs'

if (-not $LogPath)    { $LogPath    = Join-Path $logDirectory ("FSLogixCleanup_{0}.log" -f $timestamp) }
if (-not $ReportPath) { $ReportPath = Join-Path $logDirectory ("FSLogixCleanup_{0}" -f $timestamp) }

# --- Show prerequisites --------------------------------------------------
$prerequisites = Test-FslPrerequisite
$prerequisites | Format-Table -Property Name, Passed, Required, Detail -AutoSize -Wrap | Out-Host

$missing = @($prerequisites | Where-Object { $_.Required -and -not $_.Passed })
if ($missing.Count -gt 0) {
    throw ("Prerequisites not met: {0}" -f (($missing | ForEach-Object Name) -join ', '))
}

# --- Safety prompt before a real run -------------------------------------
if (-not $ReportOnly -and -not $Force -and -not $WhatIfPreference) {
    Write-Host ''
    Write-Host 'WARNING: This run deletes data inside the profile containers and' -ForegroundColor Yellow
    Write-Host 'rewrites the VHD/VHDX files. A backup is strongly recommended.' -ForegroundColor Yellow
    Write-Host 'For a safe preview, use -ReportOnly.' -ForegroundColor Yellow
    Write-Host ''

    $answer = Read-Host 'Continue? [y/N]'
    if ($answer -notmatch '^(y|yes)$') {
        Write-Host 'Aborted.' -ForegroundColor Cyan
        return
    }
}

# --- Run -----------------------------------------------------------------
$arguments = @{
    Path                 = $Path
    ContainerType        = $ContainerType
    IncludeDifferencingDisk = $IncludeDifferencingDisk
    MinimumFileAgeDays   = $MinimumFileAgeDays
    MinimumSizeMB        = $MinimumSizeMB
    CompactMode          = $CompactMode
    CompactMethod        = $CompactMethod
    CompactPassCount     = $CompactPassCount
    LogPath              = $LogPath
    ReportPath           = $ReportPath
    IncludeDefaultRules  = $IncludeDefaultRules
    IncludeCommonFolders = $IncludeCommonFolders
    EmptyRecycleBin      = $EmptyRecycleBin
    SkipCleanup          = $SkipCleanup
    SkipCompact          = $SkipCompact
    SkipSizeCalculation  = $SkipSizeCalculation
    ReportOnly           = $ReportOnly
    InformationAction    = 'Continue'
}

if ($RedirectionsXml)  { $arguments['RedirectionsXml']  = $RedirectionsXml }
if ($CleanupRulesFile) { $arguments['CleanupRulesFile'] = $CleanupRulesFile }
if ($RuleCategory)     { $arguments['RuleCategory']     = $RuleCategory }
if ($MountRoot)        { $arguments['MountRoot']        = $MountRoot }

# The confirmation prompt already happened above - do not ask again.
$results = Invoke-FslCleanup @arguments -Confirm:$false

if ($results) {
    $results |
        Format-Table -AutoSize -Property Container, UserName, Status,
                                          SizeBeforeFriendly, SizeAfterFriendly,
                                          SavedFriendly, BytesDeletedFriendly, DurationSeconds |
        Out-Host

    # Totals across all containers - the figure that matters on a run covering
    # dozens of profiles, printed where it cannot be missed.
    $total = Get-FslCleanupTotal -Summary $results

    Write-Host ''
    Write-Host ('=' * 62) -ForegroundColor Cyan
    Write-Host ('  TOTAL OVER {0} CONTAINER(S){1}' -f $total.ContainerCount,
        $(if ($total.ErrorCount -gt 0) { " - $($total.ErrorCount) with errors" } else { '' })) -ForegroundColor Cyan
    Write-Host ('=' * 62) -ForegroundColor Cyan

    if ($ReportOnly) {
        Write-Host ('  Reclaimable (potential): {0,10:N2} GB   ({1})' -f $total.DeletedGB, $total.DeletedFriendly) -ForegroundColor Yellow
        Write-Host ('  Files affected         : {0,10:N0}' -f $total.FilesDeleted)
        Write-Host ('  Current total size     : {0,10:N2} GB' -f $total.SizeBeforeGB)
        Write-Host ''
        Write-Host '  Analysis mode - nothing was modified.' -ForegroundColor Yellow
    } else {
        Write-Host ('  Data deleted           : {0,10:N2} GB   ({1})' -f $total.DeletedGB, $total.DeletedFriendly)
        Write-Host ('  Files deleted          : {0,10:N0}' -f $total.FilesDeleted)
        Write-Host ('  Container size before  : {0,10:N2} GB' -f $total.SizeBeforeGB)
        Write-Host ('  Container size after   : {0,10:N2} GB' -f $total.SizeAfterGB)
        Write-Host ('  RECLAIMED ON STORAGE   : {0,10:N2} GB   ({1} %)' -f $total.ReclaimedGB, $total.ReclaimedPercent) -ForegroundColor Green
        Write-Host ('  Average per container  : {0,10:N2} GB' -f $total.AverageReclaimedGB)
    }

    Write-Host ('=' * 62) -ForegroundColor Cyan
    Write-Host ''
    Write-Host ("Log:    {0}" -f $LogPath) -ForegroundColor Cyan
    Write-Host ("Report: {0}.csv / {0}.json" -f $ReportPath) -ForegroundColor Cyan
}

$results
