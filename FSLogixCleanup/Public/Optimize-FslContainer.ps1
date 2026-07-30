function Optimize-FslContainer {
    <#
    .SYNOPSIS
        Returns allocated but unused space of a VHD/VHDX back to the file
        system (disk compaction).

    .DESCRIPTION
        A dynamically expanding VHDX never shrinks by itself: deleted files
        leave behind blocks that are free inside the guest file system but
        still allocated in the container file. Only compaction removes them.

        The sequence follows the order documented by Microsoft
        (see https://learn.microsoft.com/fslogix/concepts-vhd-disk-compaction):

          1. RETRIM in the guest - NTFS inside the container reports free
                                   ranges via UNMAP to the virtual disk.
                                   Without this the VHDX layer does not know
                                   which blocks may be discarded.
          2. Dismount            - compaction only works on a file that is not
                                   attached for writing.
          3. COMPACT             - Optimize-VHD (Hyper-V module) or, if that is
                                   unavailable, 'diskpart compact vdisk'.

        Requirements and limits:
          - Only dynamically expanding disks shrink. Fixed VHD/VHDX already
            occupy their full size.
          - The container must not be in use.
          - Optimize-VHD requires a detached or read-only attached disk.
          - Containers with differencing disks / Cloud Cache should not be
            compacted offline.

    .PARAMETER Path
        Path to the VHD/VHDX file. Must be detached and free of locks.

    .PARAMETER Mode
        Full        full scan, highest saving, slowest run (default)
        Quick       uses only blocks reported free by RETRIM
        Retrim      only reports free space, does not shrink the file
        Pretrimmed  skips the retrim (caller guarantees it)
        Prezeroed   skips retrim and zeroing

    .PARAMETER Method
        Auto        Optimize-VHD, otherwise diskpart (default)
        OptimizeVHD force the Hyper-V module
        DiskPart    force diskpart

    .PARAMETER MinimumSavingMB
        The run is only considered worthwhile if at least this much was saved.
        Informational for the report.

    .PARAMETER UnlockTimeoutSeconds
        How long to wait for a remaining lock on the container file to
        disappear. Right after a dismount Windows may keep the handle for a
        moment. 0 = do not wait.

    .EXAMPLE
        Optimize-FslContainer -Path D:\FSLogix\Profile_jdoe.vhdx -Mode Full

    .EXAMPLE
        Get-FslContainer -Path \\fs01\fslogix$ | Optimize-FslContainer -Mode Quick

    .OUTPUTS
        PSCustomObject of type FSLogix.CompactionResult.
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
            throw "Container not found: '$Path'"
        }

        # After a dismount Windows does not always release the handle straight
        # away - a short moment of patience avoids a needless abort right after
        # the cleanup.
        if (-not (Wait-FslContainerUnlocked -Path $Path -TimeoutSeconds $UnlockTimeoutSeconds)) {
            throw "Container '$Path' is locked (user signed in?) - compaction aborted."
        }

        $sizeBefore = (Get-Item -LiteralPath $Path).Length

        $result = [PSCustomObject]@{
            PSTypeName      = 'FSLogix.CompactionResult'
            Path            = $Path
            Mode            = $Mode
            Method          = $null
            SizeBeforeBytes = $sizeBefore
            SizeAfterBytes  = $sizeBefore
            SavedBytes      = 0L
            SavedFriendly   = '0 B'
            SavedPercent    = 0.0
            Success         = $false
            Skipped         = $false
            Error           = $null
            DurationSeconds = 0.0
        }

        if (-not $PSCmdlet.ShouldProcess($Path, "Compact (mode $Mode)")) {
            $result.Skipped = $true
            return $result
        }

        # Fixed disks cannot shrink - save the time when we are able to
        # determine the type at all (requires the Hyper-V module).
        $diskType = Get-FslVirtualDiskType -Path $Path
        if ($diskType -eq 'Fixed') {
            Write-FslLog -Message 'Fixed virtual disk - compaction skipped.' -Level Warning -Container $containerName
            $result.Skipped = $true
            $result.Error = 'A fixed VHD/VHDX cannot be compacted.'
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
                    throw "Mode 'Retrim' is not supported by diskpart - the Hyper-V module is required."
                }
                Invoke-FslDiskPartCompact -Path $Path
            }

            $result.Success = $true
        } catch {
            $result.Error = $_.Exception.Message
            Write-FslLog -Message ("Compaction failed: {0}" -f $_.Exception.Message) -Level Error -Container $containerName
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
                "Compacted ({0}/{1}): {2} -> {3}, reclaimed {4} ({5} %) in {6} s." -f
                    $result.Method, $Mode,
                    (Format-FslByteSize $sizeBefore), (Format-FslByteSize $sizeAfter),
                    $result.SavedFriendly, $result.SavedPercent, $result.DurationSeconds)

            if ($MinimumSavingMB -gt 0 -and $result.SavedBytes -lt ($MinimumSavingMB * 1MB)) {
                Write-FslLog -Level Verbose -Container $containerName -Message (
                    "Saving below the threshold of {0} MB." -f $MinimumSavingMB)
            }
        }

        $result
    }
}

function Wait-FslContainerUnlocked {
    <#
    .SYNOPSIS
        Waits until the container file is no longer exclusively locked.

    .DESCRIPTION
        Directly after Dismount-DiskImage the volume manager may hold the file
        for anything from a fraction of a second to a few seconds. An immediate
        'compact vdisk' would then fail even though nobody is signed in.

    .OUTPUTS
        $true as soon as the file is free; $false once the timeout expires.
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
    Write-FslLog -Message 'Container still locked - waiting for release...' -Level Verbose -Container (Split-Path $Path -Leaf)

    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 1
        if (-not (Test-FslContainerLocked -Path $Path)) { return $true }
    }

    $false
}

function Invoke-FslVolumeRetrim {
    <#
    .SYNOPSIS
        Reports free blocks of the guest file system to the virtual disk (UNMAP).

    .DESCRIPTION
        Must run against the still-mounted, writable container - that is,
        before the dismount. Without this step a subsequent quick compaction
        can reclaim almost nothing, because the VHDX layer still considers the
        deleted ranges to be in use.

        SlabConsolidate/Defrag are deliberately optional: they move data around
        inside the container and can make the file grow temporarily. On tight
        volumes that is undesirable.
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
            Write-FslLog -Message 'Retrim skipped - container mounted read-only.' -Level Verbose -Container $containerName
            return
        }
        if (-not $PSCmdlet.ShouldProcess($MountedContainer.Path, 'Run retrim inside the container')) { return }

        try {
            $volume = Get-Partition -DiskNumber $MountedContainer.DiskNumber -PartitionNumber $MountedContainer.PartitionNumber -ErrorAction Stop |
                Get-Volume -ErrorAction Stop

            $optimizeParams = @{ ReTrim = $true; ErrorAction = 'Stop' }
            if ($SlabConsolidate) { $optimizeParams['SlabConsolidate'] = $true }
            if ($Defragment)      { $optimizeParams['Defrag'] = $true }

            $volume | Optimize-Volume @optimizeParams
            Write-FslLog -Message 'Retrim completed.' -Level Verbose -Container $containerName
        } catch {
            # Not fatal: a full compaction finds free blocks without a retrim
            # too, just more slowly.
            Write-FslLog -Message ("Retrim not possible: {0}" -f $_.Exception.Message) -Level Warning -Container $containerName
        }
    }
}

function Invoke-FslOptimizeVhd {
    <#
    .SYNOPSIS
        Compacts through the Hyper-V cmdlet Optimize-VHD.

    .DESCRIPTION
        Optimize-VHD requires the disk to be detached or attached read-only.
        Mode 'Full' additionally requires a read-only attachment because it
        scans the guest file system for zero blocks. Therefore Full/Retrim get
        an explicit read-only mount which is released afterwards.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        [Parameter(Mandatory)]
        [string] $Mode
    )

    if (-not (Get-Command -Name 'Optimize-VHD' -ErrorAction SilentlyContinue)) {
        throw "Optimize-VHD is not available. Install the Hyper-V PowerShell module or use -Method DiskPart."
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
        Compacts through diskpart - the fallback without the Hyper-V module.

    .DESCRIPTION
        File servers rarely have the Hyper-V PowerShell module installed.
        diskpart on the other hand ships with Windows and supports
        'compact vdisk' for dynamically expanding VHD and VHDX.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $diskpart = Get-Command -Name 'diskpart.exe' -CommandType Application -ErrorAction SilentlyContinue
    if (-not $diskpart) {
        throw 'diskpart.exe not found.'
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
        # ASCII: diskpart does not reliably handle UTF-8 BOM script files.
        Set-Content -LiteralPath $scriptFile -Value $script -Encoding ASCII -ErrorAction Stop

        $output = & $diskpart.Source /s $scriptFile 2>&1
        $exitCode = $LASTEXITCODE
        $outputText = ($output | Out-String).Trim()

        Write-FslLog -Message ("diskpart output: {0}" -f ($outputText -replace '\s+', ' ')) -Level Debug

        if ($exitCode -ne 0) {
            throw "diskpart exited with code $exitCode. Output: $outputText"
        }
        if ($outputText -match 'DiskPart has encountered an error|DiskPart hat einen Fehler') {
            throw "diskpart reported an error. Output: $outputText"
        }
    } finally {
        # Otherwise the disk stays attached if compact aborts midway.
        Dismount-DiskImage -ImagePath $Path -ErrorAction SilentlyContinue | Out-Null

        if (Test-Path -LiteralPath $scriptFile) {
            Remove-Item -LiteralPath $scriptFile -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-FslVirtualDiskType {
    <#
    .SYNOPSIS
        Determines whether a VHD/VHDX is dynamic, fixed or differencing.

    .DESCRIPTION
        Uses Get-VHD when the Hyper-V module is present. Without the module
        'Unknown' is returned - compaction is then attempted anyway, it is
        simply ineffective on fixed disks.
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
        Write-FslLog -Message ("Could not determine VHD type: {0}" -f $_.Exception.Message) -Level Debug
        return 'Unknown'
    }
}
