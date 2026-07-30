function Optimize-FslContainer {
    <#
    .SYNOPSIS
        Gibt belegten, aber nicht mehr genutzten Speicherplatz einer VHD/VHDX
        wieder an das Dateisystem zurueck (Disk Compaction).

    .DESCRIPTION
        Eine dynamisch wachsende VHDX gibt Platz nicht von selbst zurueck:
        geloeschte Dateien hinterlassen Bloecke, die im Gastdateisystem frei,
        in der Containerdatei aber weiterhin belegt sind. Erst die Kompaktierung
        entfernt diese Bloecke.

        Der Ablauf entspricht der von Microsoft dokumentierten Reihenfolge
        (siehe https://learn.microsoft.com/fslogix/concepts-vhd-disk-compaction):

          1. RETRIM im Gast    - das NTFS im Container meldet freie Bereiche per
                                 UNMAP an die virtuelle Platte. Ohne diesen
                                 Schritt weiss die VHDX-Schicht nicht, welche
                                 Bloecke verworfen werden duerfen.
          2. Abhaengen         - kompaktiert wird nur an einer nicht schreibend
                                 eingebundenen Datei.
          3. COMPACT           - Optimize-VHD (Hyper-V-Modul) oder, falls nicht
                                 vorhanden, 'diskpart compact vdisk'.

        Voraussetzungen und Grenzen:
          - Nur dynamisch wachsende Datentraeger schrumpfen. Feste (fixed) VHD/VHDX
            haben ihre Groesse bereits vollstaendig belegt.
          - Der Container darf nicht in Benutzung sein.
          - Optimize-VHD verlangt einen abgehaengten oder schreibgeschuetzt
            eingebundenen Datentraeger.
          - Ein Container mit Differenzdatentraeger/Cloud Cache sollte nicht
            offline kompaktiert werden.

    .PARAMETER Path
        Pfad zur VHD/VHDX-Datei. Muss abgehaengt und frei von Sperren sein.

    .PARAMETER Mode
        Full        vollstaendiger Scan, hoechste Einsparung, langsamster Lauf (Standard)
        Quick       nutzt nur die per RETRIM als frei gemeldeten Bloecke
        Retrim      meldet nur frei, ohne die Datei zu verkleinern
        Pretrimmed  ueberspringt den Retrim (Aufrufer garantiert ihn)
        Prezeroed   ueberspringt Retrim und Nullung

    .PARAMETER Method
        Auto        Optimize-VHD, sonst diskpart (Standard)
        OptimizeVHD erzwingt das Hyper-V-Modul
        DiskPart    erzwingt diskpart

    .PARAMETER MinimumSavingMB
        Der Lauf wird nur als erfolgreich gewertet, wenn mindestens so viel
        eingespart wurde. Rein informativ fuer den Report.

    .PARAMETER UnlockTimeoutSeconds
        Wartezeit, bis eine noch bestehende Sperre auf der Containerdatei
        verschwindet. Direkt nach einem Dismount haelt Windows das Handle
        kurzzeitig weiter. 0 = nicht warten.

    .EXAMPLE
        Optimize-FslContainer -Path D:\FSLogix\Profile_jdoe.vhdx -Mode Full

    .EXAMPLE
        Get-FslContainer -Path \\fs01\fslogix$ | Optimize-FslContainer -Mode Quick

    .OUTPUTS
        PSCustomObject vom Typ FSLogix.CompactionResult.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [ValidateNotNullOrEmpty()]
        [Alias('FullName')]
        [string] $Path,

        [Parameter()]
        [ValidateSet('Full', 'Quick', 'Retrim', 'Pretrimmed', 'Prezeroed')]
        [string] $Mode = 'Full',

        [Parameter()]
        [ValidateSet('Auto', 'OptimizeVHD', 'DiskPart')]
        [string] $Method = 'Auto',

        [Parameter()]
        [int] $MinimumSavingMB = 0,

        [Parameter()]
        [ValidateRange(0, 600)]
        [int] $UnlockTimeoutSeconds = 30
    )

    process {
        $containerName = Split-Path $Path -Leaf

        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
            throw "Container nicht gefunden: '$Path'"
        }

        # Nach einem Dismount gibt Windows das Handle nicht immer sofort frei -
        # ein kurzer Moment Geduld verhindert einen unnoetigen Abbruch direkt
        # nach der Bereinigung.
        if (-not (Wait-FslContainerUnlocked -Path $Path -TimeoutSeconds $UnlockTimeoutSeconds)) {
            throw "Container '$Path' ist gesperrt (Benutzer angemeldet?) - Kompaktierung abgebrochen."
        }

        $sizeBefore = (Get-Item -LiteralPath $Path).Length

        $result = [PSCustomObject]@{
            PSTypeName         = 'FSLogix.CompactionResult'
            Path               = $Path
            Mode               = $Mode
            Method             = $null
            SizeBeforeBytes    = $sizeBefore
            SizeAfterBytes     = $sizeBefore
            SavedBytes         = 0L
            SavedFriendly      = '0 B'
            SavedPercent       = 0.0
            Success            = $false
            Skipped            = $false
            Error              = $null
            DurationSeconds    = 0.0
        }

        if (-not $PSCmdlet.ShouldProcess($Path, "Kompaktieren (Modus $Mode)")) {
            $result.Skipped = $true
            return $result
        }

        # Feste Datentraeger koennen nicht schrumpfen - Zeit sparen, wenn wir
        # den Typ ueberhaupt ermitteln koennen (setzt das Hyper-V-Modul voraus).
        $diskType = Get-FslVirtualDiskType -Path $Path
        if ($diskType -eq 'Fixed') {
            Write-FslLog -Message 'Fester Datentraeger - Kompaktierung uebersprungen.' -Level Warning -Container $containerName
            $result.Skipped = $true
            $result.Error = 'Fixed VHD/VHDX kann nicht kompaktiert werden.'
            return $result
        }

        $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
        $useOptimizeVhd = switch ($Method) {
            'OptimizeVHD' { $true }
            'DiskPart'    { $false }
            default       { [bool](Get-Command -Name 'Optimize-VHD' -ErrorAction SilentlyContinue) }
        }

        try {
            if ($useOptimizeVhd) {
                $result.Method = 'Optimize-VHD'
                Invoke-FslOptimizeVhd -Path $Path -Mode $Mode
            } else {
                $result.Method = 'DiskPart'
                if ($Mode -eq 'Retrim') {
                    throw "Modus 'Retrim' wird von diskpart nicht unterstuetzt - Hyper-V-Modul erforderlich."
                }
                Invoke-FslDiskPartCompact -Path $Path
            }

            $result.Success = $true
        } catch {
            $result.Error = $_.Exception.Message
            Write-FslLog -Message ("Kompaktierung fehlgeschlagen: {0}" -f $_.Exception.Message) -Level Error -Container $containerName
        } finally {
            $stopwatch.Stop()
            $result.DurationSeconds = [Math]::Round($stopwatch.Elapsed.TotalSeconds, 1)
        }

        $sizeAfter = (Get-Item -LiteralPath $Path).Length
        $result.SizeAfterBytes = $sizeAfter
        $result.SavedBytes = $sizeBefore - $sizeAfter
        $result.SavedFriendly = Format-FslByteSize $result.SavedBytes
        $result.SavedPercent = if ($sizeBefore -gt 0) { [Math]::Round((($sizeBefore - $sizeAfter) / $sizeBefore) * 100, 2) } else { 0.0 }

        if ($result.Success) {
            Write-FslLog -Level Info -Container $containerName -Message (
                "Kompaktiert ({0}/{1}): {2} -> {3}, freigegeben {4} ({5} %) in {6} s." -f
                    $result.Method, $Mode,
                    (Format-FslByteSize $sizeBefore), (Format-FslByteSize $sizeAfter),
                    $result.SavedFriendly, $result.SavedPercent, $result.DurationSeconds)

            if ($MinimumSavingMB -gt 0 -and $result.SavedBytes -lt ($MinimumSavingMB * 1MB)) {
                Write-FslLog -Level Verbose -Container $containerName -Message (
                    "Einsparung unter Schwellwert von {0} MB." -f $MinimumSavingMB)
            }
        }

        $result
    }
}

function Wait-FslContainerUnlocked {
    <#
    .SYNOPSIS
        Wartet, bis die Containerdatei nicht mehr exklusiv gesperrt ist.

    .DESCRIPTION
        Unmittelbar nach Dismount-DiskImage kann der Volume-Manager die Datei
        noch fuer den Bruchteil einer Sekunde bis zu einigen Sekunden halten.
        Ein sofortiges 'compact vdisk' schlaegt dann fehl, obwohl niemand
        angemeldet ist.

    .OUTPUTS
        $true, sobald die Datei frei ist; $false nach Ablauf der Wartezeit.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string] $Path,

        [Parameter()]
        [int] $TimeoutSeconds = 30
    )

    if (-not (Test-FslContainerLocked -Path $Path)) { return $true }
    if ($TimeoutSeconds -le 0) { return $false }

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    Write-FslLog -Message 'Container noch gesperrt - warte auf Freigabe...' -Level Verbose -Container (Split-Path $Path -Leaf)

    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 1
        if (-not (Test-FslContainerLocked -Path $Path)) { return $true }
    }

    $false
}

function Invoke-FslVolumeRetrim {
    <#
    .SYNOPSIS
        Meldet freie Bloecke des Gastdateisystems an die virtuelle Platte (UNMAP).

    .DESCRIPTION
        Muss auf dem noch eingebundenen, schreibbaren Container laufen - also
        vor dem Abhaengen. Ohne diesen Schritt kann eine anschliessende
        Quick-Kompaktierung praktisch nichts freigeben, weil die VHDX-Schicht
        die geloeschten Bereiche noch fuer belegt haelt.

        SlabConsolidate/Defrag sind bewusst optional: sie verschieben Daten
        innerhalb des Containers und lassen die Datei dabei kurzzeitig weiter
        wachsen. Auf knappen Volumes ist das unerwuenscht.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline)]
        [PSTypeName('FSLogix.MountedContainer')]
        [PSCustomObject] $MountedContainer,

        [Parameter()]
        [switch] $SlabConsolidate,

        [Parameter()]
        [switch] $Defragment
    )

    process {
        $containerName = Split-Path $MountedContainer.Path -Leaf

        if ($MountedContainer.ReadOnly) {
            Write-FslLog -Message 'Retrim uebersprungen - Container schreibgeschuetzt eingebunden.' -Level Verbose -Container $containerName
            return
        }
        if (-not $PSCmdlet.ShouldProcess($MountedContainer.Path, 'Retrim im Container ausfuehren')) { return }

        try {
            $volume = Get-Partition -DiskNumber $MountedContainer.DiskNumber -PartitionNumber $MountedContainer.PartitionNumber -ErrorAction Stop |
                Get-Volume -ErrorAction Stop

            $optimizeParams = @{ ReTrim = $true; ErrorAction = 'Stop' }
            if ($SlabConsolidate) { $optimizeParams['SlabConsolidate'] = $true }
            if ($Defragment)      { $optimizeParams['Defrag'] = $true }

            $volume | Optimize-Volume @optimizeParams
            Write-FslLog -Message 'Retrim abgeschlossen.' -Level Verbose -Container $containerName
        } catch {
            # Nicht fatal: die Full-Kompaktierung findet freie Bloecke auch ohne
            # Retrim, nur langsamer.
            Write-FslLog -Message ("Retrim nicht moeglich: {0}" -f $_.Exception.Message) -Level Warning -Container $containerName
        }
    }
}

function Invoke-FslOptimizeVhd {
    <#
    .SYNOPSIS
        Kompaktiert ueber das Hyper-V-Cmdlet Optimize-VHD.

    .DESCRIPTION
        Optimize-VHD verlangt, dass der Datentraeger abgehaengt oder
        schreibgeschuetzt eingebunden ist. Der Modus 'Full' setzt zusaetzlich
        eine schreibgeschuetzte Einbindung voraus, weil er das Gastdateisystem
        nach Null-Bloecken durchsucht. Deshalb wird hier fuer Full/Retrim
        explizit read-only eingebunden und danach wieder geloest.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        [Parameter(Mandatory)]
        [string] $Mode
    )

    if (-not (Get-Command -Name 'Optimize-VHD' -ErrorAction SilentlyContinue)) {
        throw "Optimize-VHD nicht verfuegbar. Hyper-V-PowerShell-Modul installieren oder -Method DiskPart verwenden."
    }

    $needsReadOnlyMount = $Mode -in 'Full', 'Retrim'
    $mounted = $false

    try {
        if ($needsReadOnlyMount) {
            $null = Mount-DiskImage -ImagePath $Path -NoDriveLetter -Access ReadOnly -PassThru -ErrorAction Stop
            $mounted = $true
        }

        Optimize-VHD -Path $Path -Mode $Mode -ErrorAction Stop
    } finally {
        if ($mounted) {
            Dismount-DiskImage -ImagePath $Path -ErrorAction SilentlyContinue | Out-Null
        }
    }
}

function Invoke-FslDiskPartCompact {
    <#
    .SYNOPSIS
        Kompaktiert ueber diskpart - Fallback ohne Hyper-V-Modul.

    .DESCRIPTION
        Auf Dateiservern ist das Hyper-V-PowerShell-Modul selten installiert.
        diskpart gehoert dagegen zum Windows-Grundbestand und beherrscht
        'compact vdisk' fuer dynamisch wachsende VHD und VHDX.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $diskpart = Get-Command -Name 'diskpart.exe' -CommandType Application -ErrorAction SilentlyContinue
    if (-not $diskpart) {
        throw 'diskpart.exe nicht gefunden.'
    }

    $scriptFile = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('fslcompact_{0}.txt' -f ([guid]::NewGuid().ToString('N')))

    $script = @(
        'select vdisk file="{0}"' -f $Path
        'attach vdisk readonly'
        'compact vdisk'
        'detach vdisk'
        'exit'
    ) -join [Environment]::NewLine

    try {
        # ASCII: diskpart interpretiert UTF-8-BOM-Dateien nicht zuverlaessig.
        Set-Content -LiteralPath $scriptFile -Value $script -Encoding ASCII -ErrorAction Stop

        $output = & $diskpart.Source /s $scriptFile 2>&1
        $exitCode = $LASTEXITCODE
        $outputText = ($output | Out-String).Trim()

        Write-FslLog -Message ("diskpart-Ausgabe: {0}" -f ($outputText -replace '\s+', ' ')) -Level Debug

        if ($exitCode -ne 0) {
            throw "diskpart endete mit Exit-Code $exitCode. Ausgabe: $outputText"
        }
        if ($outputText -match 'DiskPart has encountered an error|DiskPart hat einen Fehler') {
            throw "diskpart meldete einen Fehler. Ausgabe: $outputText"
        }
    } finally {
        # Der Datentraeger bleibt sonst haengen, falls compact abbricht.
        Dismount-DiskImage -ImagePath $Path -ErrorAction SilentlyContinue | Out-Null

        if (Test-Path -LiteralPath $scriptFile) {
            Remove-Item -LiteralPath $scriptFile -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-FslVirtualDiskType {
    <#
    .SYNOPSIS
        Ermittelt, ob eine VHD/VHDX dynamisch, fest oder differenzierend ist.

    .DESCRIPTION
        Nutzt Get-VHD, falls das Hyper-V-Modul vorhanden ist. Ohne das Modul
        wird 'Unknown' zurueckgegeben - die Kompaktierung wird dann trotzdem
        versucht, sie ist bei festen Datentraegern lediglich wirkungslos.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string] $Path
    )

    if (-not (Get-Command -Name 'Get-VHD' -ErrorAction SilentlyContinue)) {
        return 'Unknown'
    }

    try {
        return [string](Get-VHD -Path $Path -ErrorAction Stop).VhdType
    } catch {
        Write-FslLog -Message ("VHD-Typ nicht ermittelbar: {0}" -f $_.Exception.Message) -Level Debug
        return 'Unknown'
    }
}
