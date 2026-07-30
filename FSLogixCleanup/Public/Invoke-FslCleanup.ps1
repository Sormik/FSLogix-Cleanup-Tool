function Invoke-FslCleanup {
    <#
    .SYNOPSIS
        Bereinigt FSLogix Container anhand der Redirections.xml und gibt den
        belegten Speicherplatz der VHDX wieder frei.

    .DESCRIPTION
        Fuehrt den kompletten Ablauf je Container aus:

            1. Sperre pruefen  - angemeldete Benutzer werden uebersprungen
            2. Einbinden       - ueber Verzeichnis-Mountpoint, ohne Laufwerksbuchstabe
            3. Bereinigen      - Regeln aus Redirections.xml (+ optionale JSON-Regeln)
            4. Retrim          - freie Bloecke im Gast per UNMAP melden
            5. Abhaengen
            6. Kompaktieren    - Optimize-VHD oder diskpart
            7. Berichten       - Objekt je Container, optional CSV/JSON

        Jeder Container wird unabhaengig behandelt: ein Fehler bricht den
        Gesamtlauf nicht ab, sondern wird im Ergebnisobjekt vermerkt.

    .PARAMETER Path
        Wurzelverzeichnis der Container-Freigabe oder Pfade einzelner
        VHD/VHDX-Dateien.

    .PARAMETER RedirectionsXml
        Pfad zur Redirections.xml, aus der die Loeschregeln abgeleitet werden.
        Optional, wenn stattdessen -IncludeDefaultRules oder -CleanupRulesFile
        ein Regelwerk liefert.

    .PARAMETER CleanupRulesFile
        Zusaetzliche Regeldatei im JSON-Format. Ohne Angabe und mit
        -IncludeDefaultRules wird Config\DefaultCleanupRules.json verwendet.

    .PARAMETER IncludeDefaultRules
        Aktiviert die mitgelieferten Regeln fuer bekannte Cache- und
        Temp-Pfade (Browser, Teams, Windows Error Reporting ...).

    .PARAMETER RuleCategory
        Beschraenkt die JSON-Regeln auf einzelne Kategorien.

    .PARAMETER IncludeCommonFolders
        Loescht auch die ueber ExcludeCommonFolders markierten Known Folders
        (Desktop, Dokumente, Bilder ...). Ohne den Schalter werden sie nur
        berichtet - dort liegen echte Benutzerdaten.

    .PARAMETER ContainerType
        Profile, ODFC oder All (Standard).

    .PARAMETER MinimumFileAgeDays
        Nur Dateien loeschen, die mindestens N Tage nicht mehr geaendert wurden.

    .PARAMETER MinimumSizeMB
        Container unterhalb dieser Groesse ueberspringen.

    .PARAMETER EmptyRecycleBin
        Leert zusaetzlich den Papierkorb im Container.

    .PARAMETER SkipCleanup
        Nur kompaktieren, nichts loeschen.

    .PARAMETER SkipCompact
        Nur bereinigen, nicht kompaktieren.

    .PARAMETER CompactMode
        Kompaktierungsmodus, siehe Optimize-FslContainer. Standard 'Full'.

    .PARAMETER CompactMethod
        Auto (Standard), OptimizeVHD oder DiskPart.

    .PARAMETER ReportOnly
        Analyselauf: bindet die Container schreibgeschuetzt ein, ermittelt das
        Einsparpotenzial und veraendert nichts. Der empfohlene erste Schritt.

    .PARAMETER MountRoot
        Basisverzeichnis der Mountpoints. Standard %TEMP%\FSLogixCleanup.

    .PARAMETER LogPath
        Pfad der Logdatei. Ohne Angabe wird nur in die PowerShell-Streams
        geschrieben.

    .PARAMETER ReportPath
        Basispfad fuer den Report. Es entstehen <ReportPath>.csv und
        <ReportPath>.json.

    .PARAMETER ContinueOnError
        Standardverhalten; explizit deaktivierbar mit -ContinueOnError:$false,
        dann bricht der erste Containerfehler den Lauf ab.

    .EXAMPLE
        Invoke-FslCleanup -Path \\fs01\fslogix$ -RedirectionsXml \\fs01\fslogix$\Redirections.xml -ReportOnly

        Analysiert alle Container und zeigt das Einsparpotenzial, ohne etwas
        zu veraendern.

    .EXAMPLE
        Invoke-FslCleanup -Path \\fs01\fslogix$ `
                          -RedirectionsXml \\fs01\fslogix$\Redirections.xml `
                          -IncludeDefaultRules -EmptyRecycleBin `
                          -LogPath C:\Logs\fslogix.log -ReportPath C:\Logs\fslogix-report

        Scharfer Lauf mit Standardregeln, Papierkorb und vollstaendigem Report.

    .EXAMPLE
        Invoke-FslCleanup -Path D:\Profiles\Profile_jdoe.vhdx -SkipCleanup -CompactMode Quick

        Nur Kompaktierung eines einzelnen Containers.

    .OUTPUTS
        PSCustomObject vom Typ FSLogix.CleanupSummary je Container.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High', DefaultParameterSetName = 'Default')]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [ValidateNotNullOrEmpty()]
        [Alias('FullName')]
        [string[]] $Path,

        [Parameter(Position = 1)]
        [string] $RedirectionsXml,

        [Parameter()]
        [string] $CleanupRulesFile,

        [Parameter()]
        [switch] $IncludeDefaultRules,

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
        [switch] $ReportOnly,

        [Parameter()]
        # GetTempPath() statt $env:TEMP: die .NET-API ist immer gesetzt, auch im
        # SYSTEM-Kontext eines geplanten Tasks ohne Benutzerprofil.
        [string] $MountRoot = (Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath 'FSLogixCleanup'),

        [Parameter()]
        [string] $LogPath,

        [Parameter()]
        [string] $ReportPath,

        [Parameter()]
        [switch] $SkipSizeCalculation,

        [Parameter()]
        [bool] $ContinueOnError = $true
    )

    begin {
        if ($LogPath) { Start-FslLogFile -Path $LogPath }

        Assert-FslPrerequisite

        if ($SkipCleanup -and $SkipCompact) {
            throw '-SkipCleanup und -SkipCompact schliessen einander aus - es bliebe nichts zu tun.'
        }

        # --- Regelwerk zusammenstellen -------------------------------------
        $rules = [System.Collections.Generic.List[PSCustomObject]]::new()

        if ($RedirectionsXml) {
            $ruleSet = Import-FslRedirection -Path $RedirectionsXml -IncludeCommonFolders:$IncludeCommonFolders
            foreach ($rule in $ruleSet.Rules) { $rules.Add($rule) }
        }

        if ($IncludeDefaultRules -or $CleanupRulesFile) {
            $rulesFile = if ($CleanupRulesFile) {
                $CleanupRulesFile
            } else {
                Join-Path -Path $script:FslModuleRoot -ChildPath 'Config\DefaultCleanupRules.json'
            }

            $cleanupSet = Import-FslCleanupRule -Path $rulesFile -Category $RuleCategory
            foreach ($rule in $cleanupSet.Rules) { $rules.Add($rule) }
        }

        # Ein Regelwerk aus reinen JSON-Regeln ist zulaessig - eine
        # Redirections.xml ist nicht zwingend, nur irgendein Regelwerk.
        if (-not $SkipCleanup -and $rules.Count -eq 0) {
            throw 'Kein Regelwerk vorhanden. -RedirectionsXml und/oder -IncludeDefaultRules bzw. -CleanupRulesFile angeben, oder -SkipCleanup setzen.'
        }

        Write-FslLog -Message ('Regelwerk: {0} Regeln aktiv.' -f $rules.Count) -Level Info
        if ($ReportOnly) {
            Write-FslLog -Message 'ANALYSEMODUS (-ReportOnly): es werden keine Daten veraendert.' -Level Info
        }

        $summaries = [System.Collections.Generic.List[PSCustomObject]]::new()
        $ruleArray = $rules.ToArray()
    }

    process {
        $containers = @(Get-FslContainer -Path $Path -ContainerType $ContainerType -MinimumSizeMB $MinimumSizeMB)

        if ($containers.Count -eq 0) {
            Write-FslLog -Message 'Keine bearbeitbaren Container gefunden.' -Level Warning
            return
        }

        Write-FslLog -Message ('{0} Container zur Bearbeitung.' -f $containers.Count) -Level Info

        $index = 0
        foreach ($container in $containers) {
            $index++
            $containerName = $container.Name

            $activity = 'FSLogix Cleanup'
            $status = '{0}/{1}: {2}' -f $index, $containers.Count, $containerName
            Write-Progress -Activity $activity -Status $status -PercentComplete (($index / $containers.Count) * 100)

            $action = if ($ReportOnly) { 'Analysieren' } else { 'Bereinigen und kompaktieren' }
            if (-not $ReportOnly -and -not $PSCmdlet.ShouldProcess($container.Path, $action)) { continue }

            $summary = [PSCustomObject]@{
                PSTypeName          = 'FSLogix.CleanupSummary'
                Container           = $containerName
                Path                = $container.Path
                UserName            = $container.UserName
                ContainerType       = $container.ContainerType
                SizeBeforeBytes     = $container.SizeBytes
                SizeBeforeFriendly  = Format-FslByteSize $container.SizeBytes
                SizeAfterBytes      = $container.SizeBytes
                SizeAfterFriendly   = Format-FslByteSize $container.SizeBytes
                SavedBytes          = 0L
                SavedFriendly       = '0 B'
                SavedPercent        = 0.0
                BytesDeleted        = 0L
                BytesDeletedFriendly = '0 B'
                FilesDeleted        = 0L
                CompactionMethod    = $null
                Status              = 'Pending'
                Error               = $null
                DurationSeconds     = 0.0
                StartTime           = Get-Date
                Details             = @()
            }

            $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
            $mount = $null

            try {
                Write-FslLog -Message ('Start ({0}, {1})' -f $container.ContainerType, (Format-FslByteSize $container.SizeBytes)) -Level Info -Container $containerName

                # --- 1. Einbinden und bereinigen ---------------------------
                if (-not $SkipCleanup) {
                    $mount = Mount-FslContainer -Path $container.Path -MountRoot $MountRoot -ReadOnly:$ReportOnly

                    $cleanupResult = Clear-FslContainer `
                        -MountedContainer $mount `
                        -Rule $ruleArray `
                        -MinimumFileAgeDays $MinimumFileAgeDays `
                        -EmptyRecycleBin:$EmptyRecycleBin `
                        -SkipSizeCalculation:$SkipSizeCalculation `
                        -ReportOnly:$ReportOnly `
                        -Confirm:$false

                    if ($cleanupResult) {
                        $summary.BytesDeleted = $cleanupResult.BytesFreed
                        $summary.BytesDeletedFriendly = $cleanupResult.BytesFreedFriendly
                        $summary.FilesDeleted = $cleanupResult.FilesDeleted
                        $summary.Details = $cleanupResult.Details
                    }

                    # --- 2. Retrim vor dem Abhaengen -----------------------
                    if (-not $ReportOnly -and -not $SkipCompact) {
                        Invoke-FslVolumeRetrim -MountedContainer $mount -Confirm:$false
                    }

                    Dismount-FslContainer -InputObject $mount -Confirm:$false
                    $mount = $null
                }

                # --- 3. Kompaktieren ---------------------------------------
                if (-not $SkipCompact -and -not $ReportOnly) {
                    # Nach dem Retrim sind die freien Bloecke bereits gemeldet;
                    # 'Full' bleibt trotzdem gruendlicher und ist Standard.
                    $compaction = Optimize-FslContainer `
                        -Path $container.Path `
                        -Mode $CompactMode `
                        -Method $CompactMethod `
                        -Confirm:$false

                    $summary.CompactionMethod = $compaction.Method

                    if (-not $compaction.Success -and -not $compaction.Skipped) {
                        $summary.Error = $compaction.Error
                    }
                }

                $summary.Status = if ($ReportOnly) { 'Analyzed' } elseif ($summary.Error) { 'CompletedWithErrors' } else { 'Completed' }
            } catch {
                $summary.Status = 'Failed'
                $summary.Error = $_.Exception.Message
                Write-FslLog -Message ('Fehler: {0}' -f $_.Exception.Message) -Level Error -Container $containerName

                if (-not $ContinueOnError) {
                    if ($mount) {
                        Dismount-FslContainer -InputObject $mount -Confirm:$false -ErrorAction SilentlyContinue
                        $mount = $null
                    }
                    throw
                }
            } finally {
                # Ein haengender Mount sperrt die Containerdatei dauerhaft -
                # deshalb hier bedingungslos aufraeumen.
                if ($mount) {
                    try { Dismount-FslContainer -InputObject $mount -Confirm:$false } catch {
                        Write-FslLog -Message ('Aufraeumen fehlgeschlagen: {0}' -f $_.Exception.Message) -Level Error -Container $containerName
                    }
                }

                $stopwatch.Stop()
                $summary.DurationSeconds = [Math]::Round($stopwatch.Elapsed.TotalSeconds, 1)

                # Bewusst kein 'try as expression' - das gibt es erst ab PowerShell 7.
                $sizeAfter = $container.SizeBytes
                try {
                    $sizeAfter = (Get-Item -LiteralPath $container.Path -ErrorAction Stop).Length
                } catch {
                    Write-FslLog -Message ('Groesse nach dem Lauf nicht lesbar: {0}' -f $_.Exception.Message) -Level Debug -Container $containerName
                }

                $summary.SizeAfterBytes = $sizeAfter
                $summary.SizeAfterFriendly = Format-FslByteSize $sizeAfter
                $summary.SavedBytes = $container.SizeBytes - $sizeAfter
                $summary.SavedFriendly = Format-FslByteSize $summary.SavedBytes
                $summary.SavedPercent = if ($container.SizeBytes -gt 0) {
                    [Math]::Round((($container.SizeBytes - $sizeAfter) / $container.SizeBytes) * 100, 2)
                } else { 0.0 }
            }

            Write-FslLog -Level Info -Container $containerName -Message (
                '{0}: geloescht {1} ({2} Dateien), Container {3} -> {4} ({5} freigegeben, {6} s)' -f
                    $summary.Status, $summary.BytesDeletedFriendly, $summary.FilesDeleted,
                    $summary.SizeBeforeFriendly, $summary.SizeAfterFriendly,
                    $summary.SavedFriendly, $summary.DurationSeconds)

            $summaries.Add($summary)
            $summary
        }

        Write-Progress -Activity 'FSLogix Cleanup' -Completed
    }

    end {
        if ($summaries.Count -gt 0) {
            Write-FslSummary -Summary $summaries.ToArray() -ReportOnly:$ReportOnly

            if ($ReportPath) {
                Export-FslReport -Summary $summaries.ToArray() -Path $ReportPath
            }
        }

        if ($LogPath) { Stop-FslLogFile }
    }
}

function Write-FslSummary {
    <#
    .SYNOPSIS
        Schreibt die Gesamtauswertung eines Laufs ins Log.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [PSCustomObject[]] $Summary,

        [Parameter()]
        [switch] $ReportOnly
    )

    $totalBefore  = ($Summary | Measure-Object -Property SizeBeforeBytes -Sum).Sum
    $totalAfter   = ($Summary | Measure-Object -Property SizeAfterBytes -Sum).Sum
    $totalDeleted = ($Summary | Measure-Object -Property BytesDeleted -Sum).Sum
    $totalFiles   = ($Summary | Measure-Object -Property FilesDeleted -Sum).Sum
    $failed       = @($Summary | Where-Object { $_.Status -in 'Failed', 'CompletedWithErrors' }).Count

    $savedPercent = if ($totalBefore -gt 0) { [Math]::Round((($totalBefore - $totalAfter) / $totalBefore) * 100, 2) } else { 0 }

    $lines = @(
        ''
        '-' * 78
        $(if ($ReportOnly) { 'ZUSAMMENFASSUNG (Analysemodus - nichts veraendert)' } else { 'ZUSAMMENFASSUNG' })
        '-' * 78
        'Container verarbeitet   : {0}' -f $Summary.Count
        'Davon mit Fehlern       : {0}' -f $failed
        'Geloeschte Daten        : {0} in {1} Dateien' -f (Format-FslByteSize $totalDeleted), $totalFiles
        'Containergroesse vorher : {0}' -f (Format-FslByteSize $totalBefore)
        'Containergroesse nachher: {0}' -f (Format-FslByteSize $totalAfter)
        'Auf dem Storage frei    : {0} ({1} %)' -f (Format-FslByteSize ($totalBefore - $totalAfter)), $savedPercent
        '-' * 78
    )

    foreach ($line in $lines) { Write-FslLog -Message $line -Level Info }
}

function Export-FslReport {
    <#
    .SYNOPSIS
        Schreibt den Lauf als CSV (Uebersicht) und JSON (inkl. Regeldetails).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [PSCustomObject[]] $Summary,

        [Parameter(Mandatory)]
        [string] $Path
    )

    $directory = Split-Path -Path $Path -Parent
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        $null = New-Item -Path $directory -ItemType Directory -Force
    }

    $csvPath  = "$Path.csv"
    $jsonPath = "$Path.json"

    try {
        $Summary |
            Select-Object Container, UserName, ContainerType, Status,
                          SizeBeforeFriendly, SizeAfterFriendly, SavedFriendly, SavedPercent,
                          BytesDeletedFriendly, FilesDeleted, CompactionMethod, DurationSeconds, Error |
            Export-Csv -LiteralPath $csvPath -NoTypeInformation -Encoding UTF8 -Force

        $Summary | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $jsonPath -Encoding UTF8 -Force

        Write-FslLog -Message ("Report geschrieben: '{0}' und '{1}'." -f $csvPath, $jsonPath) -Level Info
    } catch {
        Write-FslLog -Message ("Report konnte nicht geschrieben werden: {0}" -f $_.Exception.Message) -Level Warning
    }
}
