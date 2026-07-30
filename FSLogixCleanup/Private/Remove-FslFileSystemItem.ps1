function Get-FslItemInfo {
    <#
    .SYNOPSIS
        Liefert FileInfo/DirectoryInfo fuer einen Pfad - long-path-sicher.

    .DESCRIPTION
        Bewusst ueber die .NET-APIs statt Get-Item, weil der FileSystem-Provider
        von Windows PowerShell 5.1 das \\?\-Praefix nicht unterstuetzt.
        Gibt $null zurueck, wenn der Pfad nicht existiert.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string] $Path
    )

    $long = Get-FslLongPath -Path $Path

    try {
        $file = [System.IO.FileInfo]::new($long)
        if ($file.Exists) { return $file }

        $dir = [System.IO.DirectoryInfo]::new($long)
        if ($dir.Exists) { return $dir }
    } catch {
        Write-FslLog -Message ("Pfad nicht lesbar '{0}': {1}" -f $Path, $_.Exception.Message) -Level Debug
    }

    $null
}

function Clear-FslReadOnlyAttribute {
    <#
    .SYNOPSIS
        Entfernt ReadOnly/Hidden/System von einem Element, damit es geloescht werden kann.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)]
        [System.IO.FileSystemInfo] $Item
    )

    $blocking = [System.IO.FileAttributes]::ReadOnly -bor
                [System.IO.FileAttributes]::Hidden   -bor
                [System.IO.FileAttributes]::System

    if (($Item.Attributes -band $blocking) -ne 0) {
        try {
            $Item.Attributes = $Item.Attributes -band (-bnot $blocking)
        } catch {
            Write-FslLog -Message ("Attribute nicht zuruecksetzbar '{0}': {1}" -f $Item.FullName, $_.Exception.Message) -Level Debug
        }
    }
}

function Test-FslIsReparsePoint {
    <#
    .SYNOPSIS
        Prueft, ob ein Element ein Reparse Point (Junction/Symlink) ist.

    .DESCRIPTION
        FSLogix legt fuer umgeleitete Ordner teilweise Junctions im Container an.
        Diese duerfen niemals rekursiv durchlaufen werden - sonst loescht das Tool
        die Daten am Ziel der Junction statt im Container.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [System.IO.FileSystemInfo] $Item
    )

    ($Item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0
}

function Measure-FslDirectorySize {
    <#
    .SYNOPSIS
        Ermittelt Groesse und Dateianzahl eines Verzeichnisbaums.

    .DESCRIPTION
        Bewusst ein eigener Durchlauf statt SearchOption.AllDirectories, aus
        zwei Gruenden:

          - AllDirectories folgt Reparse Points. Der Report wuerde dadurch
            Daten mitzaehlen, die ausserhalb des Containers liegen und die
            spaeter gar nicht geloescht werden (Remove-FslFileSystemItem
            entfernt Junctions nur als Link).
          - AllDirectories bricht die gesamte Aufzaehlung beim ersten
            unlesbaren Unterverzeichnis ab. Hier wird stattdessen pro
            Verzeichnis abgefangen und weitergezaehlt.

    .OUTPUTS
        PSCustomObject mit Bytes und FileCount.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string] $Path
    )

    $bytes = [long]0
    $count = [long]0

    $item = Get-FslItemInfo -Path $Path
    if ($null -eq $item) {
        return [PSCustomObject]@{ Bytes = 0L; FileCount = 0L }
    }
    if ($item -is [System.IO.FileInfo]) {
        return [PSCustomObject]@{ Bytes = [long]$item.Length; FileCount = 1L }
    }
    if (Test-FslIsReparsePoint -Item $item) {
        return [PSCustomObject]@{ Bytes = 0L; FileCount = 0L }
    }

    $pending = [System.Collections.Generic.Stack[string]]::new()
    $pending.Push((Get-FslLongPath -Path $Path))

    while ($pending.Count -gt 0) {
        $current = $pending.Pop()

        try {
            foreach ($file in [System.IO.Directory]::EnumerateFiles($current)) {
                try {
                    $info = [System.IO.FileInfo]::new($file)
                    # Harte Links/Symlinks auf Dateien zaehlen nicht mit.
                    if (-not (Test-FslIsReparsePoint -Item $info)) {
                        $bytes += $info.Length
                        $count++
                    }
                } catch {
                    Write-FslLog -Message ("Groesse nicht lesbar '{0}'" -f (Get-FslNormalPath $file)) -Level Debug
                }
            }

            foreach ($directory in [System.IO.Directory]::EnumerateDirectories($current)) {
                $directoryInfo = Get-FslItemInfo -Path $directory
                if ($null -eq $directoryInfo -or (Test-FslIsReparsePoint -Item $directoryInfo)) { continue }
                $pending.Push($directory)
            }
        } catch {
            Write-FslLog -Message ("Verzeichnis nicht lesbar '{0}': {1}" -f (Get-FslNormalPath $current), $_.Exception.Message) -Level Debug
        }
    }

    [PSCustomObject]@{ Bytes = $bytes; FileCount = $count }
}

function Remove-FslDirectoryWithRobocopy {
    <#
    .SYNOPSIS
        Letzte Rettung fuer widerspenstige Verzeichnisbaeume.

    .DESCRIPTION
        Robocopy spiegelt ein leeres Verzeichnis auf das Ziel (/MIR) und entfernt
        dabei alle Inhalte. Robocopy nutzt intern die erweiterten Pfad-APIs und
        kommt daher mit Pfaden ueber MAX_PATH sowie mit sehr tiefen Baeumen
        zurecht, an denen .NET-Rekursion scheitert.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string] $Path
    )

    $robocopy = Get-Command -Name 'robocopy.exe' -CommandType Application -ErrorAction SilentlyContinue
    if (-not $robocopy) {
        Write-FslLog -Message 'robocopy.exe nicht gefunden - Fallback nicht moeglich.' -Level Debug
        return $false
    }

    $emptyDir = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('fslclean_{0}' -f ([guid]::NewGuid().ToString('N')))
    $target = Get-FslNormalPath -Path $Path

    try {
        $null = New-Item -Path $emptyDir -ItemType Directory -Force
        $arguments = @($emptyDir, $target, '/MIR', '/NFL', '/NDL', '/NJH', '/NJS', '/NC', '/NS', '/NP', '/R:1', '/W:1')
        $output = & $robocopy.Source @arguments 2>&1
        $exitCode = $LASTEXITCODE

        # Robocopy: Exit Codes < 8 sind Erfolg bzw. Hinweise, >= 8 sind Fehler.
        if ($exitCode -ge 8) {
            Write-FslLog -Message ("Robocopy-Fallback fehlgeschlagen (Exit {0}) fuer '{1}': {2}" -f $exitCode, $target, ($output -join ' ')) -Level Debug
            return $false
        }

        [System.IO.Directory]::Delete((Get-FslLongPath -Path $target), $true)
        return $true
    } catch {
        Write-FslLog -Message ("Robocopy-Fallback fehlgeschlagen fuer '{0}': {1}" -f $target, $_.Exception.Message) -Level Debug
        return $false
    } finally {
        if (Test-Path -LiteralPath $emptyDir) {
            Remove-Item -LiteralPath $emptyDir -Force -Recurse -ErrorAction SilentlyContinue
        }
    }
}

function Remove-FslFileSystemItem {
    <#
    .SYNOPSIS
        Loescht eine Datei oder einen kompletten Verzeichnisbaum robust.

    .DESCRIPTION
        Eskalationskette:
          1. Direktes Loeschen ueber die .NET-API (mit \\?\-Praefix).
          2. Attribute (ReadOnly/Hidden/System) rekursiv entfernen, erneut versuchen.
          3. Robocopy-/MIR-Fallback fuer Pfadlaengen- und Tiefenprobleme.
        Reparse Points werden immer nur als Link entfernt, niemals verfolgt.

    .OUTPUTS
        PSCustomObject mit Success, Bytes, FileCount, Path und Error.

    .NOTES
        ConfirmImpact ist bewusst 'Low': die Rueckfrage gehoert auf Container-
        Ebene (Clear-FslContainer), nicht auf jede einzelne Datei. -WhatIf
        wirkt hier trotzdem und liefert die Groessenabschaetzung.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string] $Path,

        [Parameter()]
        [switch] $SkipSizeCalculation
    )

    $normalPath = Get-FslNormalPath -Path $Path
    $longPath = Get-FslLongPath -Path $Path

    $result = [PSCustomObject]@{
        Path      = $normalPath
        Success   = $false
        Bytes     = 0L
        FileCount = 0L
        Error     = $null
    }

    $item = Get-FslItemInfo -Path $Path
    if ($null -eq $item) {
        $result.Success = $true
        return $result
    }

    if (-not $SkipSizeCalculation) {
        $size = Measure-FslDirectorySize -Path $Path
        $result.Bytes = $size.Bytes
        $result.FileCount = $size.FileCount
    }

    if (-not $PSCmdlet.ShouldProcess($normalPath, 'Loeschen')) {
        # WhatIf/-Confirm:Nein - Groesse ist bereits ermittelt und wird
        # als "wuerde freigegeben" gemeldet, geloescht wird nichts.
        $result.Success = $true
        return $result
    }

    $isDirectory = $item -is [System.IO.DirectoryInfo]
    $isReparse = Test-FslIsReparsePoint -Item $item

    try {
        Clear-FslReadOnlyAttribute -Item $item

        if ($isDirectory) {
            # Bei Junctions/Symlinks nur den Link entfernen (recursive = $false).
            [System.IO.Directory]::Delete($longPath, (-not $isReparse))
        } else {
            [System.IO.File]::Delete($longPath)
        }

        $result.Success = $true
        return $result
    } catch {
        Write-FslLog -Message ("Direktes Loeschen fehlgeschlagen '{0}': {1}" -f $normalPath, $_.Exception.Message) -Level Debug
    }

    if ($isDirectory -and -not $isReparse) {
        # Zweiter Versuch: blockierende Attribute im gesamten Baum entfernen.
        try {
            foreach ($entry in [System.IO.Directory]::EnumerateFileSystemEntries($longPath, '*', [System.IO.SearchOption]::AllDirectories)) {
                $entryInfo = Get-FslItemInfo -Path $entry
                if ($entryInfo) { Clear-FslReadOnlyAttribute -Item $entryInfo }
            }
            [System.IO.Directory]::Delete($longPath, $true)
            $result.Success = $true
            return $result
        } catch {
            Write-FslLog -Message ("Loeschen nach Attributbereinigung fehlgeschlagen '{0}': {1}" -f $normalPath, $_.Exception.Message) -Level Debug
        }

        if (Remove-FslDirectoryWithRobocopy -Path $normalPath) {
            $result.Success = $true
            return $result
        }
    }

    $result.Success = $false
    $result.Bytes = 0L
    $result.FileCount = 0L
    $result.Error = "Element konnte nicht geloescht werden: $normalPath"
    $result
}

function Remove-FslEmptyDirectory {
    <#
    .SYNOPSIS
        Entfernt leere Verzeichnisse von innen nach aussen.

    .DESCRIPTION
        Wird nach einer altersbasierten Bereinigung benoetigt: dort bleiben
        leere Ordnerhuellen zurueck, die zwar kaum Platz kosten, aber die
        Profilstruktur unnoetig aufblaehen. Das Wurzelverzeichnis selbst
        bleibt immer bestehen.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string] $Path,

        [Parameter()]
        [switch] $KeepRoot
    )

    $longPath = Get-FslLongPath -Path $Path
    $removed = 0

    try {
        $subDirectories = [System.IO.Directory]::EnumerateDirectories($longPath)
    } catch {
        return 0
    }

    foreach ($subDirectory in $subDirectories) {
        $info = Get-FslItemInfo -Path $subDirectory
        if ($null -eq $info -or (Test-FslIsReparsePoint -Item $info)) { continue }
        $removed += Remove-FslEmptyDirectory -Path $subDirectory
    }

    if (-not $KeepRoot) {
        try {
            # Lazy pruefen statt alles einzulesen - Profilordner koennen sehr breit sein.
            $enumerator = [System.IO.Directory]::EnumerateFileSystemEntries($longPath).GetEnumerator()
            try   { $hasEntries = $enumerator.MoveNext() }
            finally { $enumerator.Dispose() }

            if (-not $hasEntries -and $PSCmdlet.ShouldProcess((Get-FslNormalPath $Path), 'Leeres Verzeichnis entfernen')) {
                [System.IO.Directory]::Delete($longPath, $false)
                $removed++
            }
        } catch {
            Write-FslLog -Message ("Leeres Verzeichnis nicht entfernbar '{0}': {1}" -f (Get-FslNormalPath $Path), $_.Exception.Message) -Level Debug
        }
    }

    $removed
}
