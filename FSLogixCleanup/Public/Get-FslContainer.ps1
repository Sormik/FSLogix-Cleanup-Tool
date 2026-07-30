function Get-FslContainer {
    <#
    .SYNOPSIS
        Findet FSLogix Container (VHD/VHDX) und liefert Metadaten dazu.

    .DESCRIPTION
        Durchsucht einen Freigabe- oder Ordnerpfad nach Profile- und
        Office-Containern. FSLogix legt die Container ueblicherweise unter
            <Share>\<SID>_<Benutzer>\Profile_<Benutzer>.vhdx        (Standard)
            <Share>\<Benutzer>_<SID>\Profile_<Benutzer>.vhdx        (FlipFlopProfileDirectoryName = 1)
        ab; Office-Container heissen entsprechend ODFC_<Benutzer>.vhdx.

        Zusaetzlich wird geprueft, ob der Container aktuell exklusiv gesperrt ist
        (= Benutzer angemeldet). Gesperrte Container duerfen niemals bearbeitet
        werden - ein Schreibzugriff waehrend einer aktiven Sitzung fuehrt zu
        Profilkorruption.

    .PARAMETER Path
        Wurzelverzeichnis der Container-Freigabe oder direkter Pfad zu einer
        VHD/VHDX-Datei. Mehrere Pfade sind zulaessig.

    .PARAMETER ContainerType
        Filtert auf Profile-Container, Office-Container (ODFC) oder beides.

    .PARAMETER Depth
        Suchtiefe unterhalb von -Path. Standard 2 (Share -> Benutzerordner -> Datei).

    .PARAMETER IncludeLocked
        Gibt auch Container zurueck, die aktuell in Benutzung sind. Ohne diesen
        Schalter werden sie uebersprungen und im Verbose-Log vermerkt.

    .PARAMETER MinimumSizeMB
        Ignoriert Container unterhalb dieser Groesse (Standard 0 = alle).

    .EXAMPLE
        Get-FslContainer -Path \\fileserver\fslogix$ -ContainerType Profile

    .EXAMPLE
        Get-FslContainer -Path \\fs01\profiles$ | Where-Object SizeGB -gt 20 | Sort-Object SizeGB -Descending
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [ValidateNotNullOrEmpty()]
        [Alias('FullName')]
        [string[]] $Path,

        [Parameter()]
        [ValidateSet('Profile', 'ODFC', 'All')]
        [string] $ContainerType = 'All',

        [Parameter()]
        [ValidateRange(0, 32)]
        [int] $Depth = 2,

        [Parameter()]
        [switch] $IncludeLocked,

        [Parameter()]
        [int] $MinimumSizeMB = 0
    )

    process {
        foreach ($currentPath in $Path) {
            if (-not (Test-Path -LiteralPath $currentPath)) {
                Write-FslLog -Message ("Pfad nicht erreichbar: '{0}'" -f $currentPath) -Level Warning
                continue
            }

            $files = if (Test-Path -LiteralPath $currentPath -PathType Leaf) {
                @(Get-Item -LiteralPath $currentPath)
            } else {
                Write-FslLog -Message ("Suche Container unter '{0}' (Tiefe {1})..." -f $currentPath, $Depth) -Level Verbose
                @(Get-ChildItem -LiteralPath $currentPath -Recurse -Depth $Depth -File -Force -ErrorAction SilentlyContinue |
                    Where-Object { $_.Extension -in '.vhd', '.vhdx' })
            }

            foreach ($file in $files) {
                $type = switch -Regex ($file.BaseName) {
                    '^ODFC[_\-]'    { 'ODFC';    break }
                    '^Profile[_\-]' { 'Profile'; break }
                    default         { 'Unknown' }
                }

                if ($ContainerType -ne 'All' -and $type -ne $ContainerType) { continue }
                if ($MinimumSizeMB -gt 0 -and $file.Length -lt ($MinimumSizeMB * 1MB)) { continue }

                $isLocked = Test-FslContainerLocked -Path $file.FullName

                if ($isLocked -and -not $IncludeLocked) {
                    Write-FslLog -Message ("Uebersprungen (in Benutzung): '{0}'" -f $file.FullName) -Level Verbose
                    continue
                }

                [PSCustomObject]@{
                    PSTypeName    = 'FSLogix.Container'
                    Path          = $file.FullName
                    Name          = $file.Name
                    ContainerType = $type
                    UserName      = Get-FslUserNameFromPath -Path $file.FullName
                    SizeBytes     = $file.Length
                    SizeGB        = [Math]::Round($file.Length / 1GB, 2)
                    LastWriteTime = $file.LastWriteTime
                    IsLocked      = $isLocked
                    StorageType   = if ($file.Extension -eq '.vhdx') { 'VHDX' } else { 'VHD' }
                    Directory     = $file.DirectoryName
                }
            }
        }
    }
}

function Test-FslContainerLocked {
    <#
    .SYNOPSIS
        Prueft, ob eine Container-Datei exklusiv gesperrt ist.

    .DESCRIPTION
        Ein angemeldeter Benutzer haelt seinen Container mit exklusivem
        Schreibzugriff offen. Der Versuch, die Datei mit FileShare.None zu
        oeffnen, ist der zuverlaessigste Test dafuer - er kostet keine
        Wartezeit und veraendert die Datei nicht.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string] $Path
    )

    $stream = $null
    try {
        $stream = [System.IO.File]::Open(
            (Get-FslLongPath -Path $Path),
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::ReadWrite,
            [System.IO.FileShare]::None)
        return $false
    } catch [System.IO.IOException] {
        return $true
    } catch [System.UnauthorizedAccessException] {
        # Keine Berechtigung ist kein Lock, aber eine Bearbeitung ist trotzdem
        # nicht moeglich - defensiv als "gesperrt" behandeln.
        Write-FslLog -Message ("Kein Schreibzugriff auf '{0}': {1}" -f $Path, $_.Exception.Message) -Level Warning
        return $true
    } finally {
        if ($stream) { $stream.Dispose() }
    }
}

function Get-FslUserNameFromPath {
    <#
    .SYNOPSIS
        Leitet den Benutzernamen aus Container-Datei- bzw. Ordnernamen ab.

    .DESCRIPTION
        Zuerst wird der Dateiname ausgewertet (Profile_<user>.vhdx), danach
        der uebergeordnete Ordner in den beiden von FSLogix unterstuetzten
        Varianten <SID>_<user> und <user>_<SID>.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string] $Path
    )

    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($Path)
    if ($baseName -match '^(?:Profile|ODFC)[_\-](?<user>.+)$') {
        return $Matches['user']
    }

    $folderName = Split-Path -Path (Split-Path -Path $Path -Parent) -Leaf
    $sidPattern = 'S-\d-\d+(?:-\d+)+'

    if ($folderName -match "^$sidPattern[_\-](?<user>.+)$") { return $Matches['user'] }
    if ($folderName -match "^(?<user>.+?)[_\-]$sidPattern$") { return $Matches['user'] }

    $folderName
}
