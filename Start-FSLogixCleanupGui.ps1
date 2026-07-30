<#
.SYNOPSIS
    Starts the FSLogix Cleanup Tool graphical interface.

.DESCRIPTION
    Convenience launcher: loads the FSLogixCleanup module shipped alongside this
    script and opens the Windows Forms window.

    In the window you can:
      - browse to the container share or a single VHD/VHDX file
      - browse to the Redirections.xml
      - sort by any column (size sorts numerically) and hide ODFC or RW
        containers with a switch
      - scan and tick the containers to process
      - choose options (analysis mode, default cache rules, compaction passes)
      - watch the run in a live log and cancel between containers

    Scanning works in a normal session. Mounting and compaction require an
    elevated session, so start PowerShell as administrator for real runs.

.PARAMETER Path
    Pre-fills the container location.

.PARAMETER RedirectionsXml
    Pre-fills the Redirections.xml path.

.EXAMPLE
    .\Start-FSLogixCleanupGui.ps1

.EXAMPLE
    .\Start-FSLogixCleanupGui.ps1 -Path \\fs01\fslogix$ -RedirectionsXml \\fs01\fslogix$\Redirections.xml

.NOTES
    Background: https://learn.microsoft.com/en-us/fslogix/concepts-vhd-disk-compaction
#>
#Requires -Version 5.1

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string] $Path,

    [Parameter(Position = 1)]
    [string] $RedirectionsXml,

    [Parameter()]
    [switch] $HideOdfc,

    [Parameter()]
    [switch] $ShowDifferencingDisk
)

$ErrorActionPreference = 'Stop'

$modulePath = Join-Path -Path $PSScriptRoot -ChildPath 'FSLogixCleanup/FSLogixCleanup.psd1'
if (-not (Test-Path -LiteralPath $modulePath)) {
    throw "Module not found: '$modulePath'. This script must stay in the repository root."
}

Import-Module -Name $modulePath -Force -ErrorAction Stop

Show-FslCleanupGui -Path $Path -RedirectionsXml $RedirectionsXml `
                   -HideOdfc:$HideOdfc -ShowDifferencingDisk:$ShowDifferencingDisk
