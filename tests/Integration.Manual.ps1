<#
.SYNOPSIS
    Manueller Integrationstest auf einem Windows-Host mit administrativen Rechten.

.DESCRIPTION
    Erzeugt einen echten, dynamisch wachsenden VHDX-Container mit einer
    FSLogix-typischen Profilstruktur, laesst das Tool darauf laufen und prueft,
    dass am Ende tatsaechlich Speicherplatz freigegeben wurde.

    Damit ist genau der Teil abgedeckt, den die Pester-Tests nicht abdecken
    koennen: Mount, Retrim, Kompaktierung und Abhaengen.

    Es werden ausschliesslich temporaer erzeugte Dateien angefasst - keine
    produktiven Container.

.PARAMETER WorkPath
    Arbeitsverzeichnis fuer den Testcontainer. Standard: %TEMP%\FslIntegrationTest

.PARAMETER SizeGB
    Maximalgroesse des Testcontainers. Standard 5 GB (dynamisch, belegt anfangs
    nur wenige MB).

.PARAMETER KeepArtifacts
    Testcontainer nach dem Lauf nicht loeschen (zur Fehlersuche).

.EXAMPLE
    .\tests\Integration.Manual.ps1 -Verbose
#>
#Requires -Version 5.1
#Requires -RunAsAdministrator

[CmdletBinding()]
param(
    [Parameter()]
    [string] $WorkPath = (Join-Path ([System.IO.Path]::GetTempPath()) 'FslIntegrationTest'),

    [Parameter()]
    [ValidateRange(1, 64)]
    [int] $SizeGB = 5,

    [Parameter()]
    [switch] $KeepArtifacts
)

$ErrorActionPreference = 'Stop'

$script:passed = 0
$script:failed = 0

function Assert-True {
    param([string] $Name, [bool] $Condition, [string] $Detail)
    if ($Condition) {
        $script:passed++
        Write-Host "  PASS  $Name" -ForegroundColor Green
    } else {
        $script:failed++
        Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red
    }
}

# --- Modul laden ---------------------------------------------------------
$repoRoot = Split-Path -Path $PSScriptRoot -Parent
Import-Module (Join-Path $repoRoot 'FSLogixCleanup\FSLogixCleanup.psd1') -Force

Write-Host ''
Write-Host '=== FSLogix Cleanup Tool - Integrationstest ===' -ForegroundColor Cyan
Write-Host ''

$prerequisites = Test-FslPrerequisite
$prerequisites | Format-Table Name, Passed, Required -AutoSize | Out-Host
if (@($prerequisites | Where-Object { $_.Required -and -not $_.Passed }).Count -gt 0) {
    throw 'Voraussetzungen nicht erfuellt - Test kann nicht laufen.'
}

if (-not (Test-Path -LiteralPath $WorkPath)) {
    $null = New-Item -Path $WorkPath -ItemType Directory -Force
}

$userDirectory = Join-Path $WorkPath 'S-1-5-21-1111111111-2222222222-3333333333-1001_testuser'
$null = New-Item -Path $userDirectory -ItemType Directory -Force
$containerPath = Join-Path $userDirectory 'Profile_testuser.vhdx'

$redirectionsXml = Join-Path $WorkPath 'Redirections.xml'
@'
<?xml version="1.0" encoding="UTF-8"?>
<FrxProfileFolderRedirection ExcludeCommonFolders="0">
  <Excludes>
    <Exclude Copy="0">AppData\Local\Temp</Exclude>
    <Exclude Copy="0">AppData\Local\GrosserCache</Exclude>
    <Exclude Copy="0">AppData\Local\MeineAnwendung</Exclude>
  </Excludes>
  <Includes>
    <Include Copy="0">AppData\Local\MeineAnwendung\config</Include>
  </Includes>
</FrxProfileFolderRedirection>
'@ | Set-Content -LiteralPath $redirectionsXml -Encoding UTF8

try {
    # --- 1. Testcontainer erzeugen ---------------------------------------
    Write-Host '--- Testcontainer erzeugen ---' -ForegroundColor Cyan

    if (Test-Path -LiteralPath $containerPath) { Remove-Item -LiteralPath $containerPath -Force }

    $createScript = Join-Path $WorkPath 'create.txt'
    @(
        'create vdisk file="{0}" maximum={1} type=expandable' -f $containerPath, ($SizeGB * 1024)
        'select vdisk file="{0}"' -f $containerPath
        'attach vdisk'
        'create partition primary'
        'format fs=ntfs quick label="Profile"'
        'detach vdisk'
        'exit'
    ) -join [Environment]::NewLine | Set-Content -LiteralPath $createScript -Encoding ASCII

    $output = & diskpart.exe /s $createScript
    if ($LASTEXITCODE -ne 0) { throw "diskpart konnte den Testcontainer nicht erzeugen: $($output -join ' ')" }
    Remove-Item -LiteralPath $createScript -Force

    Write-Host ('  Container erzeugt: {0}' -f $containerPath)

    # --- 2. Profilstruktur mit Ballast befuellen -------------------------
    Write-Host '--- Profilstruktur befuellen ---' -ForegroundColor Cyan

    $mount = Mount-FslContainer -Path $containerPath
    try {
        $profileRoot = Join-Path $mount.MountPath 'Profile'
        $null = New-Item -Path $profileRoot -ItemType Directory -Force

        # Registry-Hive-Platzhalter, muss den Lauf ueberleben.
        Set-Content -LiteralPath (Join-Path $profileRoot 'NTUSER.DAT') -Value 'hive' -NoNewline

        # Ballast: 3 x 200 MB in ausgeschlossenen Pfaden.
        $buffer = New-Object byte[] (10MB)
        (New-Object Random).NextBytes($buffer)   # inkompressibel, damit die VHDX wirklich waechst

        foreach ($relative in @('AppData\Local\Temp', 'AppData\Local\GrosserCache', 'AppData\Local\MeineAnwendung')) {
            $directory = Join-Path $profileRoot $relative
            $null = New-Item -Path $directory -ItemType Directory -Force

            for ($i = 1; $i -le 20; $i++) {
                [System.IO.File]::WriteAllBytes((Join-Path $directory ("ballast_$i.bin")), $buffer)
            }
        }

        # Geschuetzter Include-Pfad innerhalb eines Exclude-Baums.
        $configDirectory = Join-Path $profileRoot 'AppData\Local\MeineAnwendung\config'
        $null = New-Item -Path $configDirectory -ItemType Directory -Force
        Set-Content -LiteralPath (Join-Path $configDirectory 'settings.json') -Value '{"wichtig":true}' -NoNewline

        # Nicht ausgeschlossener Pfad, muss unberuehrt bleiben.
        $documents = Join-Path $profileRoot 'Documents'
        $null = New-Item -Path $documents -ItemType Directory -Force
        Set-Content -LiteralPath (Join-Path $documents 'bericht.docx') -Value 'Nutzdaten' -NoNewline
    } finally {
        Dismount-FslContainer -InputObject $mount
    }

    $sizeAfterFill = (Get-Item -LiteralPath $containerPath).Length
    Write-Host ('  Containergroesse nach dem Befuellen: {0:N0} MB' -f ($sizeAfterFill / 1MB))
    Assert-True 'Container ist durch die Testdaten gewachsen' ($sizeAfterFill -gt 500MB) ("($([Math]::Round($sizeAfterFill/1MB)) MB)")

    # --- 3. Analyselauf --------------------------------------------------
    Write-Host ''
    Write-Host '--- Analyselauf (-ReportOnly) ---' -ForegroundColor Cyan

    $analysis = Invoke-FslCleanup -Path $containerPath -RedirectionsXml $redirectionsXml -ReportOnly -InformationAction Continue

    Assert-True 'Analyse meldet Einsparpotenzial' ($analysis.BytesDeleted -gt 500MB) ("($($analysis.BytesDeletedFriendly))")
    Assert-True 'Analyse veraendert die Datei nicht' ((Get-Item -LiteralPath $containerPath).Length -eq $sizeAfterFill)
    Assert-True 'Analyse-Status ist Analyzed' ($analysis.Status -eq 'Analyzed') "($($analysis.Status))"

    # --- 4. Scharfer Lauf ------------------------------------------------
    Write-Host ''
    Write-Host '--- Scharfer Lauf (Bereinigung + Kompaktierung) ---' -ForegroundColor Cyan

    $result = Invoke-FslCleanup -Path $containerPath -RedirectionsXml $redirectionsXml `
                -EmptyRecycleBin -Confirm:$false -InformationAction Continue

    Assert-True 'Lauf erfolgreich' ($result.Status -eq 'Completed') "($($result.Status): $($result.Error))"
    Assert-True 'Daten wurden geloescht' ($result.BytesDeleted -gt 500MB) "($($result.BytesDeletedFriendly))"
    Assert-True 'VHDX ist geschrumpft' ($result.SavedBytes -gt 400MB) "($($result.SavedFriendly))"
    Assert-True 'Kompaktierungsmethode gesetzt' (-not [string]::IsNullOrEmpty($result.CompactionMethod)) "($($result.CompactionMethod))"

    Write-Host ('  {0} -> {1} (freigegeben: {2}, {3} %)' -f
        $result.SizeBeforeFriendly, $result.SizeAfterFriendly, $result.SavedFriendly, $result.SavedPercent)

    # --- 5. Inhalt nach dem Lauf pruefen ---------------------------------
    Write-Host ''
    Write-Host '--- Inhalt nach dem Lauf ---' -ForegroundColor Cyan

    $mount = Mount-FslContainer -Path $containerPath -ReadOnly
    try {
        $profileRoot = $mount.ProfileRoot

        Assert-True 'NTUSER.DAT erhalten'         (Test-Path (Join-Path $profileRoot 'NTUSER.DAT'))
        Assert-True 'Documents unberuehrt'        (Test-Path (Join-Path $profileRoot 'Documents\bericht.docx'))
        Assert-True 'Include-Pfad geschuetzt'     (Test-Path (Join-Path $profileRoot 'AppData\Local\MeineAnwendung\config\settings.json'))
        Assert-True 'Exclude Temp geloescht'      (-not (Test-Path (Join-Path $profileRoot 'AppData\Local\Temp')))
        Assert-True 'Exclude Cache geloescht'     (-not (Test-Path (Join-Path $profileRoot 'AppData\Local\GrosserCache')))
        Assert-True 'Ballast im Exclude-Baum weg' (-not (Test-Path (Join-Path $profileRoot 'AppData\Local\MeineAnwendung\ballast_1.bin')))
    } finally {
        Dismount-FslContainer -InputObject $mount
    }

    # --- 6. Zweiter Lauf muss stabil sein --------------------------------
    Write-Host ''
    Write-Host '--- Wiederholungslauf (muss ohne Fehler durchlaufen) ---' -ForegroundColor Cyan

    $second = Invoke-FslCleanup -Path $containerPath -RedirectionsXml $redirectionsXml -Confirm:$false -InformationAction SilentlyContinue
    Assert-True 'Zweiter Lauf erfolgreich' ($second.Status -eq 'Completed') "($($second.Status): $($second.Error))"
    Assert-True 'Zweiter Lauf loescht nichts mehr' ($second.BytesDeleted -eq 0) "($($second.BytesDeletedFriendly))"

} finally {
    if (-not $KeepArtifacts) {
        Write-Host ''
        Write-Host 'Raeume Testartefakte auf...' -ForegroundColor DarkGray
        Dismount-DiskImage -ImagePath $containerPath -ErrorAction SilentlyContinue | Out-Null
        Remove-Item -LiteralPath $WorkPath -Recurse -Force -ErrorAction SilentlyContinue
    } else {
        Write-Host ''
        Write-Host ("Artefakte bleiben unter: {0}" -f $WorkPath) -ForegroundColor DarkGray
    }
}

Write-Host ''
Write-Host ('Ergebnis: {0} bestanden, {1} fehlgeschlagen' -f $script:passed, $script:failed) -ForegroundColor $(if ($script:failed) { 'Red' } else { 'Green' })
if ($script:failed -gt 0) { exit 1 }
