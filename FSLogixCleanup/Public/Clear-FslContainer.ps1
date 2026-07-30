function Clear-FslContainer {
    <#
    .SYNOPSIS
        Wendet Bereinigungsregeln auf einen eingebundenen FSLogix Container an.

    .DESCRIPTION
        Verarbeitet die aus Redirections.xml und optionalen JSON-Regeln
        abgeleiteten Regeln gegen den Profilstamm des Containers.

        Regelsemantik:
          Action = 'Remove'  Pfad wird geloescht
          Action = 'Keep'    Pfad wird geschuetzt und gewinnt gegen jede
                             uebergeordnete Remove-Regel (Include > Exclude)
          Action = 'Report'  Pfad wird nur vermessen und berichtet

        Schutzmechanismen:
          - Eine feste Sperrliste (Registry-Hives, FSLogix-Metadaten) kann
            niemals geloescht werden, auch nicht durch eine eigene Regel.
          - Der Profilstamm selbst wird nie geloescht.
          - Reparse Points werden als Link entfernt, nie rekursiv verfolgt,
            damit keine Daten ausserhalb des Containers betroffen sind.
          - Bei -MinimumFileAgeDays wird dateiweise statt baumweise geloescht.

    .PARAMETER MountedContainer
        Ergebnisobjekt von Mount-FslContainer.

    .PARAMETER Rule
        Regelobjekte mit RelativePath und Action.

    .PARAMETER MinimumFileAgeDays
        Nur Dateien loeschen, deren letzte Aenderung mindestens N Tage
        zurueckliegt. 0 = keine Altersbeschraenkung.

    .PARAMETER EmptyRecycleBin
        Leert zusaetzlich den Papierkorb innerhalb des Containers.

    .PARAMETER SkipSizeCalculation
        Verzichtet auf die Vorab-Vermessung. Deutlich schneller, aber der
        Report enthaelt dann keine belastbaren Byte-Angaben je Regel.

    .PARAMETER ReportOnly
        Vermisst alle Regelziele, loescht aber nichts. Funktioniert auch auf
        einem schreibgeschuetzt eingebundenen Container und ist der empfohlene
        Weg, um vor dem ersten scharfen Lauf das Einsparpotenzial zu ermitteln.

    .EXAMPLE
        Clear-FslContainer -MountedContainer $mount -Rule $ruleSet.Rules -ReportOnly

    .OUTPUTS
        PSCustomObject vom Typ FSLogix.CleanupResult.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline)]
        [PSTypeName('FSLogix.MountedContainer')]
        [PSCustomObject] $MountedContainer,

        [Parameter(Mandatory, Position = 1)]
        [PSCustomObject[]] $Rule,

        [Parameter()]
        [ValidateRange(0, 3650)]
        [int] $MinimumFileAgeDays = 0,

        [Parameter()]
        [switch] $EmptyRecycleBin,

        [Parameter()]
        [switch] $SkipSizeCalculation,

        [Parameter()]
        [switch] $ReportOnly
    )

    begin {
        # Diese Pfade tragen die Profilidentitaet. Ihr Verlust macht den
        # Container unbrauchbar - deshalb sind sie hart gesperrt.
        $protectedRelativePaths = @(
            'NTUSER.DAT'
            'NTUSER.DAT.LOG1'
            'NTUSER.DAT.LOG2'
            'ntuser.ini'
            'AppData\Local\Microsoft\Windows\UsrClass.dat'
            'AppData\Local\Microsoft\Windows\UsrClass.dat.LOG1'
            'AppData\Local\Microsoft\Windows\UsrClass.dat.LOG2'
        )
    }

    process {
        $containerName = Split-Path $MountedContainer.Path -Leaf
        $profileRoot = $MountedContainer.ProfileRoot

        if ($MountedContainer.ReadOnly -and -not $ReportOnly) {
            throw "Container '$containerName' ist schreibgeschuetzt eingebunden - Bereinigung nur mit -ReportOnly moeglich."
        }
        if (-not (Test-Path -LiteralPath $profileRoot)) {
            throw "Profilstamm '$profileRoot' existiert nicht."
        }
        if (-not $ReportOnly -and -not $PSCmdlet.ShouldProcess($MountedContainer.Path, 'Profilinhalte gemaess Regelwerk loeschen')) {
            return
        }

        $ageThreshold = if ($MinimumFileAgeDays -gt 0) { (Get-Date).AddDays(-$MinimumFileAgeDays) } else { $null }

        # --- Keep-Regeln zu absoluten Pfaden aufloesen ---------------------
        $keepPaths = [System.Collections.Generic.List[string]]::new()
        foreach ($protected in $protectedRelativePaths) {
            $keepPaths.Add((Join-Path -Path $profileRoot -ChildPath $protected))
        }
        foreach ($keepRule in @($Rule | Where-Object { $_.Action -eq 'Keep' })) {
            foreach ($resolved in Resolve-FslRulePath -ProfileRoot $profileRoot -Pattern $keepRule.RelativePath) {
                $keepPaths.Add($resolved)
            }
        }

        $details = [System.Collections.Generic.List[PSCustomObject]]::new()
        $totalBytes = [long]0
        $totalFiles = [long]0
        $failures = 0

        # --- Remove-/Report-Regeln abarbeiten ------------------------------
        foreach ($currentRule in @($Rule | Where-Object { $_.Action -in 'Remove', 'Report' })) {
            $resolvedPaths = @(Resolve-FslRulePath -ProfileRoot $profileRoot -Pattern $currentRule.RelativePath)

            if ($resolvedPaths.Count -eq 0) {
                Write-FslLog -Message ("Regel ohne Treffer: '{0}'" -f $currentRule.RelativePath) -Level Debug -Container $containerName
                continue
            }

            foreach ($target in $resolvedPaths) {
                # Der Profilstamm selbst darf unter keinen Umstaenden fallen.
                if ([string]::Equals($target.TrimEnd('\'), $profileRoot.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) {
                    Write-FslLog -Message ("Regel '{0}' zeigt auf den Profilstamm und wird ignoriert." -f $currentRule.RelativePath) -Level Warning -Container $containerName
                    continue
                }

                # Ein geschuetzter Pfad kann selbst Ziel sein - dann Regel verwerfen.
                if ($keepPaths | Where-Object { Test-FslPathIsUnder -ChildPath $target -ParentPath $_ -IncludeSelf }) {
                    Write-FslLog -Message ("Regel '{0}' uebersprungen: Ziel ist geschuetzt." -f $currentRule.RelativePath) -Level Verbose -Container $containerName
                    continue
                }

                $ruleAgeDays = if ($currentRule.PSObject.Properties['MinimumAgeDays'] -and $currentRule.MinimumAgeDays -gt 0) {
                    $currentRule.MinimumAgeDays
                } else {
                    $MinimumFileAgeDays
                }
                $ruleThreshold = if ($ruleAgeDays -gt 0) { (Get-Date).AddDays(-$ruleAgeDays) } else { $ageThreshold }

                $contentOnly = [bool]($currentRule.PSObject.Properties['ContentOnly'] -and $currentRule.ContentOnly)

                if ($ReportOnly -or $currentRule.Action -eq 'Report') {
                    $measured = Measure-FslDirectorySize -Path $target
                    $label = if ($currentRule.Action -eq 'Report') { 'Reported' } else { 'WouldRemove' }

                    # Im Report-Modus zaehlt das Potenzial als "freigebbar" mit,
                    # damit die Zusammenfassung dieselbe Aussagekraft hat.
                    if ($ReportOnly -and $currentRule.Action -eq 'Remove') {
                        $totalBytes += $measured.Bytes
                        $totalFiles += $measured.FileCount
                    }

                    $details.Add((New-FslCleanupDetail -Rule $currentRule -Path $target -ProfileRoot $profileRoot `
                        -Bytes $measured.Bytes -FileCount $measured.FileCount -Action $label -Success $true))
                    continue
                }

                $outcome = Remove-FslRuleTarget `
                    -Target $target `
                    -KeepPaths $keepPaths `
                    -AgeThreshold $ruleThreshold `
                    -ContentOnly $contentOnly `
                    -SkipSizeCalculation:$SkipSizeCalculation

                $totalBytes += $outcome.Bytes
                $totalFiles += $outcome.FileCount
                if (-not $outcome.Success) { $failures++ }

                $details.Add((New-FslCleanupDetail -Rule $currentRule -Path $target -ProfileRoot $profileRoot `
                    -Bytes $outcome.Bytes -FileCount $outcome.FileCount -Action 'Removed' -Success $outcome.Success -ErrorMessage $outcome.Error))

                Write-FslLog -Level Verbose -Container $containerName -Message (
                    "Regel '{0}': {1} in {2} Dateien freigegeben." -f
                        $currentRule.RelativePath, (Format-FslByteSize $outcome.Bytes), $outcome.FileCount)
            }
        }

        # --- Papierkorb im Container ---------------------------------------
        if ($EmptyRecycleBin) {
            $recycleBin = Join-Path -Path $MountedContainer.MountPath -ChildPath '$Recycle.Bin'
            if (Test-Path -LiteralPath $recycleBin) {
                if ($ReportOnly) {
                    $measured = Measure-FslDirectorySize -Path $recycleBin
                    $outcome = [PSCustomObject]@{ Success = $true; Bytes = $measured.Bytes; FileCount = $measured.FileCount; Error = $null }
                    $binAction = 'WouldRemove'
                } else {
                    $outcome = Remove-FslRuleTarget -Target $recycleBin -KeepPaths @() -AgeThreshold $null `
                        -ContentOnly $true -SkipSizeCalculation:$SkipSizeCalculation
                    $binAction = 'Removed'
                }

                $totalBytes += $outcome.Bytes
                $totalFiles += $outcome.FileCount

                $details.Add([PSCustomObject]@{
                    Rule         = '$Recycle.Bin'
                    Source       = 'RecycleBin'
                    RelativePath = '$Recycle.Bin'
                    Path         = $recycleBin
                    Action       = $binAction
                    Bytes        = $outcome.Bytes
                    SizeFriendly = Format-FslByteSize $outcome.Bytes
                    FileCount    = $outcome.FileCount
                    Success      = $outcome.Success
                    Error        = $outcome.Error
                })

                Write-FslLog -Message ("Papierkorb geleert: {0}" -f (Format-FslByteSize $outcome.Bytes)) -Level Verbose -Container $containerName
            }
        }

        [PSCustomObject]@{
            PSTypeName       = 'FSLogix.CleanupResult'
            ContainerPath    = $MountedContainer.Path
            ProfileRoot      = $profileRoot
            BytesFreed       = $totalBytes
            BytesFreedFriendly = Format-FslByteSize $totalBytes
            FilesDeleted     = $totalFiles
            RulesApplied     = $details.Count
            Failures         = $failures
            Details          = $details.ToArray()
        }
    }
}

function New-FslCleanupDetail {
    <#
    .SYNOPSIS
        Erzeugt einen einheitlichen Detaileintrag fuer den Bereinigungsreport.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [PSCustomObject] $Rule,
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $ProfileRoot,
        [Parameter(Mandatory)] [long] $Bytes,
        [Parameter(Mandatory)] [long] $FileCount,
        [Parameter(Mandatory)] [string] $Action,
        [Parameter(Mandatory)] [bool] $Success,
        [Parameter()] [string] $ErrorMessage
    )

    [PSCustomObject]@{
        Rule         = $Rule.RelativePath
        Source       = $Rule.Source
        RelativePath = ConvertTo-FslRelativePath -Path $Path -BasePath $ProfileRoot
        Path         = $Path
        Action       = $Action
        Bytes        = $Bytes
        SizeFriendly = Format-FslByteSize $Bytes
        FileCount    = $FileCount
        Success      = $Success
        Error        = $ErrorMessage
    }
}

function Resolve-FslRulePath {
    <#
    .SYNOPSIS
        Loest einen relativen Regelpfad (optional mit Platzhaltern) zu real
        vorhandenen absoluten Pfaden auf.

    .DESCRIPTION
        Ohne Platzhalter wird direkt geprueft, ob der Pfad existiert - das ist
        der Regelfall und vermeidet teure Verzeichnisdurchlaeufe. Mit
        Platzhaltern werden die Pfadsegmente schrittweise expandiert; '**'
        ueberschreitet dabei Verzeichnisgrenzen.

        Ein Ausbruch aus dem Profilstamm (z.B. durch '..' in der XML) wird
        abgefangen und die Regel verworfen.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string] $ProfileRoot,

        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Pattern
    )

    if ([string]::IsNullOrWhiteSpace($Pattern)) { return }

    # Regelpfade werden in der XML/JSON immer mit '\' notiert, unabhaengig von
    # der Plattform. Segmentweise zusammensetzen statt den Rohstring anzuhaengen -
    # nur so bleibt das Trennzeichen konsistent und '..' faellt sofort auf.
    $segments = @($Pattern.Replace('/', '\').Trim('\') -split '\\' | Where-Object { $_ -ne '' -and $_ -ne '.' })
    if ($segments.Count -eq 0) { return }

    if ($segments -contains '..') {
        Write-FslLog -Message ("Regelpfad '{0}' enthaelt '..' und wird verworfen." -f $Pattern) -Level Warning
        return
    }

    if (-not (Test-FslContainsWildcard -Pattern $Pattern)) {
        $fullPath = $ProfileRoot
        foreach ($segment in $segments) {
            $fullPath = Join-Path -Path $fullPath -ChildPath $segment
        }

        if (-not (Test-FslPathIsUnder -ChildPath $fullPath -ParentPath $ProfileRoot)) {
            Write-FslLog -Message ("Regelpfad '{0}' verlaesst den Profilstamm und wird verworfen." -f $Pattern) -Level Warning
            return
        }

        if (Get-FslItemInfo -Path $fullPath) { return $fullPath }
        return
    }

    # --- Wildcard-Expansion --------------------------------------------
    $current = @($ProfileRoot)

    foreach ($segment in $segments) {
        $next = [System.Collections.Generic.List[string]]::new()

        foreach ($base in $current) {
            if ($segment -eq '**') {
                # Globstar: aktueller Ordner plus alle Nachfahren.
                $next.Add($base)
                try {
                    foreach ($descendant in [System.IO.Directory]::EnumerateDirectories((Get-FslLongPath $base), '*', [System.IO.SearchOption]::AllDirectories)) {
                        $next.Add((Get-FslNormalPath $descendant))
                    }
                } catch {
                    Write-FslLog -Message ("Globstar-Expansion unvollstaendig unter '{0}'." -f $base) -Level Debug
                }
                continue
            }

            if (-not (Test-FslContainsWildcard -Pattern $segment)) {
                $child = Join-Path -Path $base -ChildPath $segment
                if (Get-FslItemInfo -Path $child) { $next.Add($child) }
                continue
            }

            try {
                foreach ($entry in [System.IO.Directory]::EnumerateFileSystemEntries((Get-FslLongPath $base), $segment)) {
                    $next.Add((Get-FslNormalPath $entry))
                }
            } catch {
                Write-FslLog -Message ("Platzhalter-Expansion fehlgeschlagen unter '{0}': {1}" -f $base, $_.Exception.Message) -Level Debug
            }
        }

        $current = $next.ToArray() | Select-Object -Unique
        if ($current.Count -eq 0) { return }
    }

    $current | Where-Object { Test-FslPathIsUnder -ChildPath $_ -ParentPath $ProfileRoot }
}

function Remove-FslRuleTarget {
    <#
    .SYNOPSIS
        Loescht ein Regelziel unter Beruecksichtigung von Schutzpfaden und Alter.

    .DESCRIPTION
        Waehlt zwischen drei Strategien:
          1. Ganzer Baum - wenn kein Schutzpfad darin liegt, kein Altersfilter
             gesetzt ist und der Ordner selbst entfallen darf. Schnellster Weg.
          2. Nur Inhalt  - wie 1., aber der Ordner selbst bleibt bestehen
             (z.B. AppData\Local\Temp, das Anwendungen erwarten).
          3. Rekursiv    - sobald Schutzpfade oder ein Altersfilter im Spiel
             sind, wird Element fuer Element entschieden.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
    param(
        [Parameter(Mandatory)]
        [string] $Target,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $KeepPaths,

        [Parameter()]
        [AllowNull()]
        [System.Nullable[datetime]] $AgeThreshold,

        [Parameter()]
        [bool] $ContentOnly = $false,

        [Parameter()]
        [switch] $SkipSizeCalculation
    )

    $item = Get-FslItemInfo -Path $Target
    if ($null -eq $item) {
        return [PSCustomObject]@{ Success = $true; Bytes = 0L; FileCount = 0L; Error = $null }
    }

    $relevantKeepPaths = @($KeepPaths | Where-Object { Test-FslPathIsUnder -ChildPath $_ -ParentPath $Target -IncludeSelf })
    $needsWalk = ($relevantKeepPaths.Count -gt 0) -or ($null -ne $AgeThreshold)

    # Einzeldatei oder Reparse Point: immer als Ganzes behandeln.
    if ($item -is [System.IO.FileInfo] -or (Test-FslIsReparsePoint -Item $item)) {
        if ($null -ne $AgeThreshold -and $item.LastWriteTime -gt $AgeThreshold) {
            return [PSCustomObject]@{ Success = $true; Bytes = 0L; FileCount = 0L; Error = $null }
        }
        $removal = Remove-FslFileSystemItem -Path $Target -SkipSizeCalculation:$SkipSizeCalculation
        return [PSCustomObject]@{
            Success   = $removal.Success
            Bytes     = $removal.Bytes
            FileCount = $removal.FileCount
            Error     = $removal.Error
        }
    }

    if (-not $needsWalk -and -not $ContentOnly) {
        $removal = Remove-FslFileSystemItem -Path $Target -SkipSizeCalculation:$SkipSizeCalculation
        return [PSCustomObject]@{
            Success   = $removal.Success
            Bytes     = $removal.Bytes
            FileCount = $removal.FileCount
            Error     = $removal.Error
        }
    }

    # Rekursiver bzw. inhaltsbezogener Weg.
    $bytes = [long]0
    $files = [long]0
    $success = $true
    $errorMessage = $null

    try {
        $children = @([System.IO.Directory]::EnumerateFileSystemEntries((Get-FslLongPath $Target)) |
            ForEach-Object { Get-FslNormalPath $_ })
    } catch {
        return [PSCustomObject]@{ Success = $false; Bytes = 0L; FileCount = 0L; Error = $_.Exception.Message }
    }

    foreach ($child in $children) {
        # Schutzpfad selbst -> unangetastet lassen.
        if ($KeepPaths | Where-Object { [string]::Equals($_.TrimEnd('\'), $child.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase) }) {
            continue
        }

        # Schutzpfad liegt darunter -> weiter absteigen statt komplett loeschen.
        if ($KeepPaths | Where-Object { Test-FslPathIsUnder -ChildPath $_ -ParentPath $child }) {
            $nested = Remove-FslRuleTarget -Target $child -KeepPaths $KeepPaths -AgeThreshold $AgeThreshold `
                -ContentOnly $false -SkipSizeCalculation:$SkipSizeCalculation
            $bytes += $nested.Bytes
            $files += $nested.FileCount
            if (-not $nested.Success) { $success = $false; $errorMessage = $nested.Error }
            continue
        }

        $childInfo = Get-FslItemInfo -Path $child
        if ($null -eq $childInfo) { continue }

        if ($null -ne $AgeThreshold) {
            if ($childInfo -is [System.IO.FileInfo]) {
                if ($childInfo.LastWriteTime -gt $AgeThreshold) { continue }
            } elseif (-not (Test-FslIsReparsePoint -Item $childInfo)) {
                # Verzeichnisse: absteigen, damit junge Dateien erhalten bleiben.
                $nested = Remove-FslRuleTarget -Target $child -KeepPaths $KeepPaths -AgeThreshold $AgeThreshold `
                    -ContentOnly $true -SkipSizeCalculation:$SkipSizeCalculation
                $bytes += $nested.Bytes
                $files += $nested.FileCount
                if (-not $nested.Success) { $success = $false; $errorMessage = $nested.Error }
                continue
            }
        }

        $removal = Remove-FslFileSystemItem -Path $child -SkipSizeCalculation:$SkipSizeCalculation
        $bytes += $removal.Bytes
        $files += $removal.FileCount
        if (-not $removal.Success) { $success = $false; $errorMessage = $removal.Error }
    }

    # Leere Ordnerhuellen nach altersbasierter Bereinigung entfernen.
    if ($null -ne $AgeThreshold) {
        $null = Remove-FslEmptyDirectory -Path $Target -KeepRoot
    }

    [PSCustomObject]@{ Success = $success; Bytes = $bytes; FileCount = $files; Error = $errorMessage }
}
