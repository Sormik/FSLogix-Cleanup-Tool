<#
.SYNOPSIS
    FSLogix Cleanup Tool - bereinigt Profile Container anhand der
    Redirections.xml und gibt den belegten Speicherplatz der VHDX wieder frei.

.DESCRIPTION
    Startskript fuer den Einsatz per Konsole oder geplantem Task. Es laedt das
    mitgelieferte Modul FSLogixCleanup und ruft Invoke-FslCleanup auf.

    Ablauf je Container:
        1. Sperre pruefen (angemeldete Benutzer werden uebersprungen)
        2. Container einbinden
        3. Inhalte gemaess Redirections.xml loeschen
        4. Retrim (freie Bloecke an die virtuelle Platte melden)
        5. Abhaengen
        6. Kompaktieren (Optimize-VHD, ersatzweise diskpart)
        7. Report schreiben

    Erfordert eine Sitzung mit administrativen Rechten.

.PARAMETER Path
    Freigabe mit den Containern oder Pfad einzelner VHD/VHDX-Dateien.

.PARAMETER RedirectionsXml
    Redirections.xml, aus der die Loeschregeln abgeleitet werden.

.PARAMETER ReportOnly
    Analyselauf ohne Aenderungen. Empfohlener erster Schritt.

.PARAMETER IncludeDefaultRules
    Zusaetzlich die mitgelieferten Cache-/Temp-Regeln anwenden.

.PARAMETER IncludeCommonFolders
    Auch die per ExcludeCommonFolders markierten Known Folders loeschen
    (Desktop, Dokumente, Bilder ...). Ohne den Schalter werden sie nur berichtet.

.PARAMETER ContainerType
    Profile, ODFC oder All (Standard).

.PARAMETER MinimumFileAgeDays
    Nur Dateien loeschen, die seit N Tagen nicht mehr geaendert wurden.

.PARAMETER MinimumSizeMB
    Container unterhalb dieser Groesse ueberspringen.

.PARAMETER EmptyRecycleBin
    Papierkorb im Container ebenfalls leeren.

.PARAMETER SkipCleanup
    Nur kompaktieren.

.PARAMETER SkipCompact
    Nur bereinigen.

.PARAMETER CompactMode
    Full (Standard), Quick, Retrim, Pretrimmed oder Prezeroed.

.PARAMETER CompactMethod
    Auto (Standard), OptimizeVHD oder DiskPart.

.PARAMETER LogPath
    Logdatei. Standard: .\Logs\FSLogixCleanup_<Zeitstempel>.log

.PARAMETER ReportPath
    Basispfad des Reports; es entstehen <ReportPath>.csv und <ReportPath>.json.
    Standard: .\Logs\FSLogixCleanup_<Zeitstempel>

.PARAMETER Force
    Ohne Rueckfrage ausfuehren (fuer geplante Tasks).

.EXAMPLE
    .\Invoke-FSLogixCleanup.ps1 -Path \\fs01\fslogix$ -RedirectionsXml \\fs01\fslogix$\Redirections.xml -ReportOnly

    Analysiert alle Container und zeigt das Einsparpotenzial.

.EXAMPLE
    .\Invoke-FSLogixCleanup.ps1 -Path \\fs01\fslogix$ `
        -RedirectionsXml \\fs01\fslogix$\Redirections.xml `
        -IncludeDefaultRules -EmptyRecycleBin -Force

    Scharfer Lauf, geeignet fuer einen naechtlichen geplanten Task.

.NOTES
    Hintergrund zur Kompaktierung:
    https://learn.microsoft.com/de-de/fslogix/concepts-vhd-disk-compaction
#>
#Requires -Version 5.1
#Requires -RunAsAdministrator

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateNotNullOrEmpty()]
    [string[]] $Path,

    [Parameter(Position = 1)]
    [string] $RedirectionsXml,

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
    [ValidateSet('Profile', 'ODFC', 'All')]
    [string] $ContainerType = 'All',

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

# --- Modul laden ---------------------------------------------------------
$modulePath = Join-Path -Path $PSScriptRoot -ChildPath 'FSLogixCleanup\FSLogixCleanup.psd1'
if (-not (Test-Path -LiteralPath $modulePath)) {
    throw "Modul nicht gefunden: '$modulePath'. Das Skript muss im Repository-Stamm liegen."
}
Import-Module -Name $modulePath -Force -ErrorAction Stop

# --- Standardpfade fuer Log und Report -----------------------------------
$timestamp = (Get-Date).ToString('yyyyMMdd_HHmmss')
$logDirectory = Join-Path -Path $PSScriptRoot -ChildPath 'Logs'

if (-not $LogPath)    { $LogPath    = Join-Path $logDirectory ("FSLogixCleanup_{0}.log" -f $timestamp) }
if (-not $ReportPath) { $ReportPath = Join-Path $logDirectory ("FSLogixCleanup_{0}" -f $timestamp) }

# --- Voraussetzungen anzeigen --------------------------------------------
$prerequisites = Test-FslPrerequisite
$prerequisites | Format-Table -Property Name, Passed, Required, Detail -AutoSize -Wrap | Out-Host

$missing = @($prerequisites | Where-Object { $_.Required -and -not $_.Passed })
if ($missing.Count -gt 0) {
    throw ("Voraussetzungen nicht erfuellt: {0}" -f (($missing | ForEach-Object Name) -join ', '))
}

# --- Sicherheitsabfrage vor dem scharfen Lauf ----------------------------
if (-not $ReportOnly -and -not $Force -and -not $WhatIfPreference) {
    Write-Host ''
    Write-Host 'ACHTUNG: Dieser Lauf loescht Daten in den Profile Containern und' -ForegroundColor Yellow
    Write-Host 'veraendert die VHD/VHDX-Dateien. Ein Backup wird dringend empfohlen.' -ForegroundColor Yellow
    Write-Host 'Fuer eine gefahrlose Voranalyse: -ReportOnly verwenden.' -ForegroundColor Yellow
    Write-Host ''

    $answer = Read-Host 'Fortfahren? [j/N]'
    if ($answer -notmatch '^(j|ja|y|yes)$') {
        Write-Host 'Abgebrochen.' -ForegroundColor Cyan
        return
    }
}

# --- Lauf starten --------------------------------------------------------
$arguments = @{
    Path                = $Path
    ContainerType       = $ContainerType
    MinimumFileAgeDays  = $MinimumFileAgeDays
    MinimumSizeMB       = $MinimumSizeMB
    CompactMode         = $CompactMode
    CompactMethod       = $CompactMethod
    LogPath             = $LogPath
    ReportPath          = $ReportPath
    IncludeDefaultRules = $IncludeDefaultRules
    IncludeCommonFolders = $IncludeCommonFolders
    EmptyRecycleBin     = $EmptyRecycleBin
    SkipCleanup         = $SkipCleanup
    SkipCompact         = $SkipCompact
    SkipSizeCalculation = $SkipSizeCalculation
    ReportOnly          = $ReportOnly
    InformationAction   = 'Continue'
}

if ($RedirectionsXml)  { $arguments['RedirectionsXml']  = $RedirectionsXml }
if ($CleanupRulesFile) { $arguments['CleanupRulesFile'] = $CleanupRulesFile }
if ($RuleCategory)     { $arguments['RuleCategory']     = $RuleCategory }
if ($MountRoot)        { $arguments['MountRoot']        = $MountRoot }

# Die Rueckfrage ist oben bereits erfolgt - hier nicht erneut nachfragen.
$results = Invoke-FslCleanup @arguments -Confirm:$false

if ($results) {
    $results |
        Format-Table -AutoSize -Property Container, UserName, Status,
                                          SizeBeforeFriendly, SizeAfterFriendly,
                                          SavedFriendly, BytesDeletedFriendly, DurationSeconds |
        Out-Host

    Write-Host ("Log:    {0}" -f $LogPath) -ForegroundColor Cyan
    Write-Host ("Report: {0}.csv / {0}.json" -f $ReportPath) -ForegroundColor Cyan
}

$results
