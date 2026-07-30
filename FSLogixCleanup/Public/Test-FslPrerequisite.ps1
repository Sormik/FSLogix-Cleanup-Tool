function Test-FslPrerequisite {
    <#
    .SYNOPSIS
        Prueft, ob die Umgebung fuer Mount und Kompaktierung geeignet ist.

    .DESCRIPTION
        Liefert je Voraussetzung ein Ergebnisobjekt mit Status und Hinweis.
        Mit -Quiet wird nur $true/$false zurueckgegeben, wenn alle als
        zwingend markierten Punkte erfuellt sind.

    .PARAMETER Quiet
        Nur boolesches Gesamtergebnis zurueckgeben.

    .EXAMPLE
        Test-FslPrerequisite | Format-Table Name, Passed, Required, Detail -AutoSize
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter()]
        [switch] $Quiet
    )

    $checks = [System.Collections.Generic.List[PSCustomObject]]::new()

    function Add-Check {
        param([string] $Name, [bool] $Passed, [bool] $Required, [string] $Detail)
        $checks.Add([PSCustomObject]@{
            Name     = $Name
            Passed   = $Passed
            Required = $Required
            Detail   = $Detail
        })
    }

    # --- Betriebssystem --------------------------------------------------
    $isWindows = ($PSVersionTable.PSVersion.Major -lt 6) -or $global:IsWindows
    Add-Check -Name 'Betriebssystem' -Passed $isWindows -Required $true -Detail $(
        if ($isWindows) { 'Windows erkannt.' }
        else { 'Mount-DiskImage und diskpart gibt es nur unter Windows.' })

    # --- PowerShell-Version ----------------------------------------------
    $versionOk = $PSVersionTable.PSVersion -ge [version]'5.1'
    Add-Check -Name 'PowerShell >= 5.1' -Passed $versionOk -Required $true -Detail (
        'Gefunden: {0} ({1})' -f $PSVersionTable.PSVersion, $PSVersionTable.PSEdition)

    # --- Administrative Rechte -------------------------------------------
    $isAdmin = Test-FslElevation
    Add-Check -Name 'Administrative Rechte' -Passed $isAdmin -Required $true -Detail $(
        if ($isAdmin) { 'Sitzung laeuft erhoeht.' }
        else { 'Mount-DiskImage, Add-PartitionAccessPath und diskpart erfordern Administratorrechte.' })

    # --- Storage-Modul ---------------------------------------------------
    $storageOk = [bool](Get-Command -Name 'Mount-DiskImage' -ErrorAction SilentlyContinue)
    Add-Check -Name 'Storage-Modul' -Passed $storageOk -Required $true -Detail $(
        if ($storageOk) { 'Mount-DiskImage verfuegbar.' }
        else { 'Windows-Feature bzw. Modul "Storage" fehlt.' })

    # --- Kompaktierungsmethoden ------------------------------------------
    $optimizeVhdOk = [bool](Get-Command -Name 'Optimize-VHD' -ErrorAction SilentlyContinue)
    Add-Check -Name 'Optimize-VHD (Hyper-V-Modul)' -Passed $optimizeVhdOk -Required $false -Detail $(
        if ($optimizeVhdOk) { 'Vollstaendige Kompaktierung (Mode Full) moeglich.' }
        else { 'Optional. Nachruesten: Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-Management-PowerShell (Client) bzw. Install-WindowsFeature Hyper-V-PowerShell (Server). Ohne das Modul wird diskpart verwendet.' })

    $diskpartOk = [bool](Get-Command -Name 'diskpart.exe' -CommandType Application -ErrorAction SilentlyContinue)
    Add-Check -Name 'diskpart.exe' -Passed $diskpartOk -Required $false -Detail $(
        if ($diskpartOk) { 'Fallback-Kompaktierung verfuegbar.' }
        else { 'Fallback nicht verfuegbar.' })

    $compactionPossible = $optimizeVhdOk -or $diskpartOk
    Add-Check -Name 'Kompaktierung moeglich' -Passed $compactionPossible -Required $true -Detail $(
        if ($compactionPossible) { 'Mindestens eine Methode vorhanden.' }
        else { 'Weder Optimize-VHD noch diskpart gefunden.' })

    # --- Robocopy (Fallback fuer lange Pfade) -----------------------------
    $robocopyOk = [bool](Get-Command -Name 'robocopy.exe' -CommandType Application -ErrorAction SilentlyContinue)
    Add-Check -Name 'robocopy.exe' -Passed $robocopyOk -Required $false -Detail $(
        if ($robocopyOk) { 'Fallback fuer sehr lange Pfade verfuegbar.' }
        else { 'Ohne robocopy koennen einzelne tiefe Pfade unloeschbar bleiben.' })

    if ($Quiet) {
        return -not [bool](@($checks | Where-Object { $_.Required -and -not $_.Passed }).Count)
    }

    $checks
}

function Test-FslElevation {
    <#
    .SYNOPSIS
        Prueft, ob die aktuelle Sitzung mit administrativen Rechten laeuft.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    if ($PSVersionTable.PSVersion.Major -ge 6 -and -not $global:IsWindows) {
        return $false
    }

    try {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = [System.Security.Principal.WindowsPrincipal]::new($identity)
        return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Assert-FslPrerequisite {
    <#
    .SYNOPSIS
        Bricht ab, wenn eine zwingende Voraussetzung fehlt.
    #>
    [CmdletBinding()]
    param()

    $failed = @(Test-FslPrerequisite | Where-Object { $_.Required -and -not $_.Passed })
    if ($failed.Count -gt 0) {
        $message = ($failed | ForEach-Object { "- $($_.Name): $($_.Detail)" }) -join [Environment]::NewLine
        throw "Voraussetzungen nicht erfuellt:$([Environment]::NewLine)$message"
    }
}
