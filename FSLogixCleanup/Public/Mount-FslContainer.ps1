function Mount-FslContainer {
    <#
    .SYNOPSIS
        Bindet einen FSLogix Container (VHD/VHDX) ein.

    .DESCRIPTION
        Der Container wird ohne Laufwerksbuchstaben eingebunden und stattdessen
        ueber einen Verzeichnis-Mountpoint verfuegbar gemacht. Das hat zwei
        Vorteile gegenueber Laufwerksbuchstaben:
          - keine Begrenzung auf 26 gleichzeitige Mounts
          - der Mountpoint ist kurz, wodurch Pfade innerhalb des Containers
            deutlich seltener an MAX_PATH stossen

        Anschliessend wird die Nutzdatenpartition ermittelt (die groesste
        Basic-Partition mit Dateisystem) und der Profilstamm bestimmt: FSLogix
        legt die Profildaten im Unterordner 'Profile' (Profile Container) bzw.
        'ODFC' (Office Container) ab.

    .PARAMETER Path
        Pfad zur VHD/VHDX-Datei.

    .PARAMETER MountRoot
        Basisverzeichnis fuer die Mountpoints. Standard: %TEMP%\FSLogixCleanup.

    .PARAMETER ReadOnly
        Bindet den Container schreibgeschuetzt ein (fuer Analyse/Reporting).

    .PARAMETER TimeoutSeconds
        Wartezeit, bis Partition und Volume nach dem Attach bereitstehen.

    .EXAMPLE
        $mount = Mount-FslContainer -Path \\fs01\fslogix$\S-1-5-21-..._jdoe\Profile_jdoe.vhdx
        Get-ChildItem $mount.ProfileRoot

    .OUTPUTS
        PSCustomObject vom Typ FSLogix.MountedContainer.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName)]
        [ValidateNotNullOrEmpty()]
        [string] $Path,

        [Parameter()]
        # GetTempPath() statt $env:TEMP: die .NET-API ist immer gesetzt, auch im
        # SYSTEM-Kontext eines geplanten Tasks ohne Benutzerprofil.
        [string] $MountRoot = (Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath 'FSLogixCleanup'),

        [Parameter()]
        [switch] $ReadOnly,

        [Parameter()]
        [ValidateRange(1, 300)]
        [int] $TimeoutSeconds = 30
    )

    process {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
            throw "Container nicht gefunden: '$Path'"
        }

        if (-not $PSCmdlet.ShouldProcess($Path, 'Container einbinden')) { return }

        $storageType = if ([System.IO.Path]::GetExtension($Path) -eq '.vhd') { 'VHD' } else { 'VHDX' }
        $mountPath = Join-Path -Path $MountRoot -ChildPath ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $diskImage = $null

        try {
            if (-not (Test-Path -LiteralPath $mountPath)) {
                $null = New-Item -Path $mountPath -ItemType Directory -Force
            }

            Write-FslLog -Message ("Binde Container ein -> '{0}'" -f $mountPath) -Level Verbose -Container (Split-Path $Path -Leaf)

            $mountParams = @{
                ImagePath    = $Path
                StorageType  = $storageType
                NoDriveLetter = $true
                PassThru     = $true
                ErrorAction  = 'Stop'
            }
            if ($ReadOnly) { $mountParams['Access'] = 'ReadOnly' }

            $diskImage = Mount-DiskImage @mountParams

            $disk = Get-DiskImage -ImagePath $Path -ErrorAction Stop | Get-Disk -ErrorAction Stop

            # Frisch angebundene virtuelle Datentraeger koennen offline oder
            # schreibgeschuetzt erscheinen - beides hier explizit korrigieren.
            if ($disk.IsOffline) {
                Set-Disk -Number $disk.Number -IsOffline $false -ErrorAction SilentlyContinue
            }
            if (-not $ReadOnly -and $disk.IsReadOnly) {
                Set-Disk -Number $disk.Number -IsReadOnly $false -ErrorAction SilentlyContinue
            }

            $partition = Wait-FslPartition -DiskNumber $disk.Number -TimeoutSeconds $TimeoutSeconds
            if ($null -eq $partition) {
                throw "Keine nutzbare Partition im Container gefunden (Disk $($disk.Number))."
            }

            Add-PartitionAccessPath -DiskNumber $disk.Number -PartitionNumber $partition.PartitionNumber -AccessPath $mountPath -ErrorAction Stop

            $volume = Get-Partition -DiskNumber $disk.Number -PartitionNumber $partition.PartitionNumber | Get-Volume -ErrorAction SilentlyContinue

            $profileRoot = Resolve-FslProfileRoot -MountPath $mountPath

            Write-FslLog -Message ("Eingebunden: Disk {0}, Partition {1}, Profilstamm '{2}'" -f $disk.Number, $partition.PartitionNumber, $profileRoot) -Level Verbose -Container (Split-Path $Path -Leaf)

            [PSCustomObject]@{
                PSTypeName      = 'FSLogix.MountedContainer'
                Path            = $Path
                MountPath       = $mountPath
                ProfileRoot     = $profileRoot
                DiskNumber      = $disk.Number
                PartitionNumber = $partition.PartitionNumber
                StorageType     = $storageType
                ReadOnly        = [bool]$ReadOnly
                VolumeSizeBytes = if ($volume) { $volume.Size } else { $null }
                FreeSpaceBytes  = if ($volume) { $volume.SizeRemaining } else { $null }
                FileSystem      = if ($volume) { $volume.FileSystemType } else { $null }
            }
        } catch {
            # Teilweise erfolgreiche Mounts hinterlassen sonst haengende Disks.
            Write-FslLog -Message ("Einbinden fehlgeschlagen: {0}" -f $_.Exception.Message) -Level Warning -Container (Split-Path $Path -Leaf)

            if ($diskImage) {
                Dismount-DiskImage -ImagePath $Path -ErrorAction SilentlyContinue | Out-Null
            }
            if (Test-Path -LiteralPath $mountPath) {
                Remove-Item -LiteralPath $mountPath -Force -Recurse -ErrorAction SilentlyContinue
            }
            throw
        }
    }
}

function Dismount-FslContainer {
    <#
    .SYNOPSIS
        Loest die Einbindung eines Containers wieder auf.

    .DESCRIPTION
        Entfernt zuerst den Verzeichnis-Mountpoint, danach das Disk-Image und
        raeumt das Mountverzeichnis auf. Wird bewusst mehrfach wiederholt:
        unmittelbar nach Loeschvorgaengen halten Virenscanner oder der
        Indexdienst kurzzeitig noch Handles offen.

    .PARAMETER InputObject
        Das von Mount-FslContainer gelieferte Objekt.

    .PARAMETER RetryCount
        Anzahl der Wiederholungen beim Abhaengen. Standard 5.

    .EXAMPLE
        Dismount-FslContainer -InputObject $mount
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline)]
        [PSTypeName('FSLogix.MountedContainer')]
        [PSCustomObject] $InputObject,

        [Parameter()]
        [ValidateRange(1, 20)]
        [int] $RetryCount = 5
    )

    process {
        if (-not $PSCmdlet.ShouldProcess($InputObject.Path, 'Container abhaengen')) { return }

        $containerName = Split-Path $InputObject.Path -Leaf

        # Schreibpuffer des Volumes leeren, bevor der Datentraeger verschwindet.
        # Ohne Laufwerksbuchstaben geht das nur ueber das Volume-Objekt.
        try {
            Get-Partition -DiskNumber $InputObject.DiskNumber -PartitionNumber $InputObject.PartitionNumber -ErrorAction Stop |
                Get-Volume -ErrorAction Stop |
                Write-VolumeCache -ErrorAction SilentlyContinue
        } catch {
            Write-FslLog -Message ("Volume-Cache nicht leerbar: {0}" -f $_.Exception.Message) -Level Debug -Container $containerName
        }

        for ($attempt = 1; $attempt -le $RetryCount; $attempt++) {
            try {
                # Der Mountpoint ist nicht die kritische Operation: schlaegt das
                # Entfernen fehl (z.B. weil ein frueherer Versuch ihn bereits
                # geloest hat), darf das den Dismount nicht blockieren.
                if ($InputObject.MountPath -and (Test-Path -LiteralPath $InputObject.MountPath)) {
                    try {
                        Remove-PartitionAccessPath `
                            -DiskNumber $InputObject.DiskNumber `
                            -PartitionNumber $InputObject.PartitionNumber `
                            -AccessPath $InputObject.MountPath `
                            -ErrorAction Stop
                    } catch {
                        Write-FslLog -Message ("Mountpoint nicht loesbar: {0}" -f $_.Exception.Message) -Level Debug -Container $containerName
                    }
                }

                Dismount-DiskImage -ImagePath $InputObject.Path -ErrorAction Stop | Out-Null

                if (Test-Path -LiteralPath $InputObject.MountPath) {
                    Remove-Item -LiteralPath $InputObject.MountPath -Force -Recurse -ErrorAction SilentlyContinue
                }

                Write-FslLog -Message 'Container abgehaengt.' -Level Verbose -Container $containerName
                return
            } catch {
                if ($attempt -eq $RetryCount) {
                    Write-FslLog -Message ("Abhaengen nach {0} Versuchen fehlgeschlagen: {1}" -f $RetryCount, $_.Exception.Message) -Level Error -Container $containerName

                    # Notfall: Image auf jeden Fall loesen, damit die Datei nicht
                    # dauerhaft gesperrt bleibt.
                    Dismount-DiskImage -ImagePath $InputObject.Path -ErrorAction SilentlyContinue | Out-Null
                    throw
                }

                Write-FslLog -Message ("Abhaengen Versuch {0}/{1} fehlgeschlagen, warte..." -f $attempt, $RetryCount) -Level Debug -Container $containerName
                Start-Sleep -Seconds ([Math]::Min(2 * $attempt, 10))
            }
        }
    }
}

function Wait-FslPartition {
    <#
    .SYNOPSIS
        Wartet auf die Nutzdatenpartition eines frisch eingebundenen Datentraegers.

    .DESCRIPTION
        Zwischen Mount-DiskImage und der Verfuegbarkeit der Partition liegt ein
        kurzes Zeitfenster, in dem Get-Partition noch nichts oder nur die
        reservierte Partition liefert. Ausgewaehlt wird die groesste Partition,
        die weder reserviert noch eine System-/Recovery-Partition ist.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [int] $DiskNumber,

        [Parameter()]
        [int] $TimeoutSeconds = 30
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)

    do {
        $partitions = @(Get-Partition -DiskNumber $DiskNumber -ErrorAction SilentlyContinue |
            Where-Object { $_.Type -notin 'Reserved', 'Recovery' -and $_.Size -gt 0 } |
            Sort-Object -Property Size -Descending)

        if ($partitions.Count -gt 0) { return $partitions[0] }

        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)

    $null
}

function Resolve-FslProfileRoot {
    <#
    .SYNOPSIS
        Bestimmt den Profilstamm innerhalb eines eingebundenen Containers.

    .DESCRIPTION
        Profile Container legen die Daten unter '\Profile' ab, Office Container
        unter '\ODFC'. Aeltere oder manuell erzeugte Container koennen die Daten
        direkt in der Wurzel halten - dann wird der Mountpfad selbst verwendet.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string] $MountPath
    )

    foreach ($candidate in 'Profile', 'ODFC') {
        $full = Join-Path -Path $MountPath -ChildPath $candidate
        if (Test-Path -LiteralPath $full -PathType Container) { return $full }
    }

    Write-FslLog -Message ("Kein 'Profile'/'ODFC'-Ordner gefunden, verwende Containerwurzel '{0}'." -f $MountPath) -Level Verbose
    $MountPath
}
