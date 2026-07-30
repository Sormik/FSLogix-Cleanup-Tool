function Mount-FslContainer {
    <#
    .SYNOPSIS
        Mounts an FSLogix container (VHD/VHDX).

    .DESCRIPTION
        The container is attached without a drive letter and exposed through a
        directory mount point instead. That has two advantages over drive
        letters:
          - no limit of 26 concurrent mounts
          - the mount point is short, so paths inside the container hit
            MAX_PATH far less often

        The data partition is then determined (the largest basic partition
        carrying a file system) and the profile root resolved: FSLogix stores
        profile data in the subfolder 'Profile' (profile container) or 'ODFC'
        (Office container).

    .PARAMETER Path
        Path to the VHD/VHDX file.

    .PARAMETER MountRoot
        Base directory for mount points. Default: <temp>\FSLogixCleanup.

    .PARAMETER ReadOnly
        Mount read-only (for analysis and reporting).

    .PARAMETER TimeoutSeconds
        How long to wait for partition and volume to become available after
        attaching.

    .EXAMPLE
        $mount = Mount-FslContainer -Path \\fs01\fslogix$\S-1-5-21-..._jdoe\Profile_jdoe.vhdx
        Get-ChildItem $mount.ProfileRoot

    .OUTPUTS
        PSCustomObject of type FSLogix.MountedContainer.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName)]
        [ValidateNotNullOrEmpty()]
        [string] $Path,

        # GetTempPath() rather than $env:TEMP: the .NET API is always defined,
        # including in the SYSTEM context of a scheduled task with no profile.
        [Parameter()]
        [string] $MountRoot = (Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath 'FSLogixCleanup'),

        [Parameter()]
        [switch] $ReadOnly,

        [Parameter()]
        [ValidateRange(1, 300)]
        [int] $TimeoutSeconds = 30
    )

    process {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
            throw "Container not found: '$Path'"
        }

        if (-not $PSCmdlet.ShouldProcess($Path, 'Mount container')) { return }

        $storageType = if ([System.IO.Path]::GetExtension($Path) -eq '.vhd') { 'VHD' } else { 'VHDX' }
        $mountPath = Join-Path -Path $MountRoot -ChildPath ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $diskImage = $null

        try {
            if (-not (Test-Path -LiteralPath $mountPath)) {
                $null = New-Item -Path $mountPath -ItemType Directory -Force
            }

            Write-FslLog -Message ("Mounting container -> '{0}'" -f $mountPath) -Level Verbose -Container (Split-Path $Path -Leaf)

            $mountParams = @{
                ImagePath     = $Path
                StorageType   = $storageType
                NoDriveLetter = $true
                PassThru      = $true
                ErrorAction   = 'Stop'
            }
            if ($ReadOnly) { $mountParams['Access'] = 'ReadOnly' }

            $diskImage = Mount-DiskImage @mountParams

            $disk = Get-DiskImage -ImagePath $Path -ErrorAction Stop | Get-Disk -ErrorAction Stop

            # Freshly attached virtual disks can come up offline or read-only -
            # correct both explicitly.
            if ($disk.IsOffline) {
                Set-Disk -Number $disk.Number -IsOffline $false -ErrorAction SilentlyContinue
            }
            if (-not $ReadOnly -and $disk.IsReadOnly) {
                Set-Disk -Number $disk.Number -IsReadOnly $false -ErrorAction SilentlyContinue
            }

            $partition = Wait-FslPartition -DiskNumber $disk.Number -TimeoutSeconds $TimeoutSeconds
            if ($null -eq $partition) {
                throw "No usable partition found in the container (disk $($disk.Number))."
            }

            Add-PartitionAccessPath -DiskNumber $disk.Number -PartitionNumber $partition.PartitionNumber -AccessPath $mountPath -ErrorAction Stop

            $volume = Get-Partition -DiskNumber $disk.Number -PartitionNumber $partition.PartitionNumber | Get-Volume -ErrorAction SilentlyContinue

            $profileRoot = Resolve-FslProfileRoot -MountPath $mountPath

            Write-FslLog -Message ("Mounted: disk {0}, partition {1}, profile root '{2}'" -f $disk.Number, $partition.PartitionNumber, $profileRoot) -Level Verbose -Container (Split-Path $Path -Leaf)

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
            # A partially successful mount would otherwise leave a dangling disk.
            Write-FslLog -Message ("Mount failed: {0}" -f $_.Exception.Message) -Level Warning -Container (Split-Path $Path -Leaf)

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
        Detaches a previously mounted container.

    .DESCRIPTION
        Removes the directory mount point first, then the disk image, and
        finally cleans up the mount directory. Retried on purpose: right after
        delete operations, antivirus or the indexing service may still hold
        handles open briefly.

    .PARAMETER InputObject
        The object returned by Mount-FslContainer.

    .PARAMETER RetryCount
        Number of dismount attempts. Default 5.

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
        if (-not $PSCmdlet.ShouldProcess($InputObject.Path, 'Dismount container')) { return }

        $containerName = Split-Path $InputObject.Path -Leaf

        # Flush the volume write cache before the disk disappears. Without a
        # drive letter this only works through the volume object.
        try {
            Get-Partition -DiskNumber $InputObject.DiskNumber -PartitionNumber $InputObject.PartitionNumber -ErrorAction Stop |
                Get-Volume -ErrorAction Stop |
                Write-VolumeCache -ErrorAction SilentlyContinue
        } catch {
            Write-FslLog -Message ("Could not flush volume cache: {0}" -f $_.Exception.Message) -Level Debug -Container $containerName
        }

        for ($attempt = 1; $attempt -le $RetryCount; $attempt++) {
            try {
                # The mount point is not the critical operation: if removing it
                # fails (e.g. because an earlier attempt already did), that must
                # not block the dismount.
                if ($InputObject.MountPath -and (Test-Path -LiteralPath $InputObject.MountPath)) {
                    try {
                        Remove-PartitionAccessPath `
                            -DiskNumber $InputObject.DiskNumber `
                            -PartitionNumber $InputObject.PartitionNumber `
                            -AccessPath $InputObject.MountPath `
                            -ErrorAction Stop
                    } catch {
                        Write-FslLog -Message ("Could not remove mount point: {0}" -f $_.Exception.Message) -Level Debug -Container $containerName
                    }
                }

                Dismount-DiskImage -ImagePath $InputObject.Path -ErrorAction Stop | Out-Null

                if (Test-Path -LiteralPath $InputObject.MountPath) {
                    Remove-Item -LiteralPath $InputObject.MountPath -Force -Recurse -ErrorAction SilentlyContinue
                }

                Write-FslLog -Message 'Container dismounted.' -Level Verbose -Container $containerName
                return
            } catch {
                if ($attempt -eq $RetryCount) {
                    Write-FslLog -Message ("Dismount failed after {0} attempts: {1}" -f $RetryCount, $_.Exception.Message) -Level Error -Container $containerName

                    # Emergency: release the image no matter what, so the file
                    # does not stay locked forever.
                    Dismount-DiskImage -ImagePath $InputObject.Path -ErrorAction SilentlyContinue | Out-Null
                    throw
                }

                Write-FslLog -Message ("Dismount attempt {0}/{1} failed, waiting..." -f $attempt, $RetryCount) -Level Debug -Container $containerName
                Start-Sleep -Seconds ([Math]::Min(2 * $attempt, 10))
            }
        }
    }
}

function Wait-FslPartition {
    <#
    .SYNOPSIS
        Waits for the data partition of a freshly attached disk.

    .DESCRIPTION
        Between Mount-DiskImage and the partition being available there is a
        short window where Get-Partition returns nothing, or only the reserved
        partition. The largest partition that is neither reserved nor a
        system/recovery partition is selected.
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
        Determines the profile root inside a mounted container.

    .DESCRIPTION
        Profile containers store data under '\Profile', Office containers under
        '\ODFC'. Older or hand-made containers may keep the data in the volume
        root - in that case the mount path itself is used.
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

    Write-FslLog -Message ("No 'Profile'/'ODFC' folder found, using container root '{0}'." -f $MountPath) -Level Verbose
    $MountPath
}
