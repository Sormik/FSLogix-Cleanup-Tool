function Invoke-FslCleanup {
    <#
    .SYNOPSIS
        Cleans FSLogix containers based on Redirections.xml and reclaims the
        allocated space of the VHD/VHDX.

    .DESCRIPTION
        Runs the full sequence per container:

            1. Check lock      - containers of signed-in users are skipped
            2. Mount           - via directory mount point, no drive letter
            3. Clean           - rules from Redirections.xml (+ optional JSON rules)
            4. Retrim          - report free blocks to the virtual disk (UNMAP)
            5. Dismount
            6. Compact         - Optimize-VHD or diskpart, repeated
                                 -CompactPassCount times (default 2)
            7. Report          - one object per container, optionally CSV/JSON

        Each container is handled independently: a failure does not abort the
        overall run, it is recorded in the result object instead.

        Why compaction runs twice by default: the first pass frees the blocks
        that the retrim reported. It can itself relocate metadata and leave
        further reclaimable blocks behind, so a second pass regularly gains
        additional space. The loop exits early once a pass reclaims nothing.

    .PARAMETER Path
        Root directory of the container share, or paths to individual VHD/VHDX
        files.

    .PARAMETER RedirectionsXml
        Path to the Redirections.xml the delete rules are derived from.
        Optional when -IncludeDefaultRules or -CleanupRulesFile supplies a rule
        set instead.

    .PARAMETER CleanupRulesFile
        Additional rule file in JSON format. Without it, -IncludeDefaultRules
        uses Config\DefaultCleanupRules.json.

    .PARAMETER IncludeDefaultRules
        Enable the shipped rules for well-known cache and temp paths
        (browsers, Teams, Windows Error Reporting, ...).

    .PARAMETER RuleCategory
        Restrict the JSON rules to individual categories.

    .PARAMETER IncludeCommonFolders
        Also delete the known folders flagged via ExcludeCommonFolders
        (Desktop, Documents, Pictures, ...). Without the switch they are only
        reported - real user data lives there.

    .PARAMETER ContainerType
        Profile, ODFC, RW or All (default).

    .PARAMETER IncludeDifferencingDisk
        Also process read-write differencing disks (RW.vhdx, *_RW.vhdx). They
        are skipped by default: they are child disks of a parent VHD/VHDX, and
        compacting them offline is unsupported and risks the profile.

    .PARAMETER MinimumFileAgeDays
        Only delete files untouched for at least N days.

    .PARAMETER MinimumSizeMB
        Skip containers smaller than this.

    .PARAMETER EmptyRecycleBin
        Also empty the recycle bin inside the container.

    .PARAMETER SkipCleanup
        Compact only, delete nothing.

    .PARAMETER SkipCompact
        Clean only, do not compact.

    .PARAMETER CompactMode
        Compaction mode, see Optimize-FslContainer. Default 'Full'.

    .PARAMETER CompactMethod
        Auto (default), OptimizeVHD or DiskPart.

    .PARAMETER CompactPassCount
        How many times compaction runs per container. Default 2. The loop stops
        early as soon as a pass reclaims no further space.

    .PARAMETER ReportOnly
        Analysis run: mounts the containers read-only, determines the savings
        potential and changes nothing. The recommended first step.

    .PARAMETER MountRoot
        Base directory for mount points. Default <temp>\FSLogixCleanup.

    .PARAMETER LogPath
        Log file path. Without it output only goes to the PowerShell streams.

    .PARAMETER AppendLog
        Append to an existing log file instead of overwriting it. Used when
        several invocations should share one log (for example from the GUI).

    .PARAMETER ReportPath
        Base path for the report. Produces <ReportPath>.csv and
        <ReportPath>.json.

    .PARAMETER ContinueOnError
        Default behaviour; disable explicitly with -ContinueOnError:$false to
        make the first container failure abort the run.

    .EXAMPLE
        Invoke-FslCleanup -Path \\fs01\fslogix$ -RedirectionsXml \\fs01\fslogix$\Redirections.xml -ReportOnly

        Analyses all containers and shows the savings potential without
        changing anything.

    .EXAMPLE
        Invoke-FslCleanup -Path \\fs01\fslogix$ `
                          -RedirectionsXml \\fs01\fslogix$\Redirections.xml `
                          -IncludeDefaultRules -EmptyRecycleBin `
                          -LogPath C:\Logs\fslogix.log -ReportPath C:\Logs\fslogix-report

        Real run with the default rules, recycle bin and a full report.

    .EXAMPLE
        Invoke-FslCleanup -Path D:\Profiles\Profile_jdoe.vhdx -SkipCleanup -CompactMode Quick

        Compaction only, for a single container.

    .OUTPUTS
        PSCustomObject of type FSLogix.CleanupSummary, one per container.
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
        [ValidateSet('Profile', 'ODFC', 'RW', 'All')]
        [string] $ContainerType = 'All',

        [Parameter()]
        [switch] $IncludeDifferencingDisk,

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
        [ValidateRange(1, 10)]
        [int] $CompactPassCount = 2,

        [Parameter()]
        [switch] $ReportOnly,

        # GetTempPath() rather than $env:TEMP: the .NET API is always defined,
        # including in the SYSTEM context of a scheduled task with no profile.
        [Parameter()]
        [string] $MountRoot = (Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath 'FSLogixCleanup'),

        [Parameter()]
        [string] $LogPath,

        [Parameter()]
        [switch] $AppendLog,

        [Parameter()]
        [string] $ReportPath,

        [Parameter()]
        [switch] $SkipSizeCalculation,

        [Parameter()]
        [bool] $ContinueOnError = $true
    )

    begin {
        if ($LogPath) { Start-FslLogFile -Path $LogPath -Append:$AppendLog }

        Assert-FslPrerequisite

        if ($SkipCleanup -and $SkipCompact) {
            throw '-SkipCleanup and -SkipCompact are mutually exclusive - nothing would be left to do.'
        }

        # --- Assemble the rule set -----------------------------------------
        $rules = [System.Collections.Generic.List[PSCustomObject]]::new()

        if ($RedirectionsXml) {
            $ruleSet = Import-FslRedirection -Path $RedirectionsXml -IncludeCommonFolders:$IncludeCommonFolders
            foreach ($rule in $ruleSet.Rules) { $rules.Add($rule) }
        }

        if ($IncludeDefaultRules -or $CleanupRulesFile) {
            $rulesFile = if ($CleanupRulesFile) {
                $CleanupRulesFile
            } else {
                Join-Path -Path $script:FslModuleRoot -ChildPath 'Config/DefaultCleanupRules.json'
            }

            $cleanupSet = Import-FslCleanupRule -Path $rulesFile -Category $RuleCategory
            foreach ($rule in $cleanupSet.Rules) { $rules.Add($rule) }
        }

        # A rule set consisting only of JSON rules is valid - a Redirections.xml
        # is not mandatory, only some rule set is.
        if (-not $SkipCleanup -and $rules.Count -eq 0) {
            throw 'No rule set available. Provide -RedirectionsXml and/or -IncludeDefaultRules or -CleanupRulesFile, or set -SkipCleanup.'
        }

        Write-FslLog -Message ('Rule set: {0} active rules.' -f $rules.Count) -Level Info
        if ($ReportOnly) {
            Write-FslLog -Message 'ANALYSIS MODE (-ReportOnly): nothing will be modified.' -Level Info
        }

        $summaries = [System.Collections.Generic.List[PSCustomObject]]::new()
        $ruleArray = $rules.ToArray()
    }

    process {
        $containers = @(Get-FslContainer -Path $Path -ContainerType $ContainerType -MinimumSizeMB $MinimumSizeMB)

        # Read-write differencing disks are child disks of a parent VHD/VHDX.
        # Compacting them offline is not supported and risks the profile, so
        # they are skipped unless the caller explicitly opts in.
        if (-not $IncludeDifferencingDisk) {
            $differencing = @($containers | Where-Object { $_.ContainerType -eq 'RW' })
            if ($differencing.Count -gt 0) {
                Write-FslLog -Level Warning -Message (
                    'Skipping {0} read-write differencing disk(s): {1}. These are child disks and must not be compacted offline. Use -IncludeDifferencingDisk to override.' -f
                        $differencing.Count, (($differencing | ForEach-Object Name) -join ', '))

                $containers = @($containers | Where-Object { $_.ContainerType -ne 'RW' })
            }
        }

        if ($containers.Count -eq 0) {
            Write-FslLog -Message 'No processable containers found.' -Level Warning
            return
        }

        Write-FslLog -Message ('{0} container(s) queued for processing.' -f $containers.Count) -Level Info

        $index = 0
        foreach ($container in $containers) {
            $index++
            $containerName = $container.Name

            $activity = 'FSLogix Cleanup'
            $status = '{0}/{1}: {2}' -f $index, $containers.Count, $containerName
            Write-Progress -Activity $activity -Status $status -PercentComplete (($index / $containers.Count) * 100)

            $action = if ($ReportOnly) { 'Analyse' } else { 'Clean and compact' }
            if (-not $ReportOnly -and -not $PSCmdlet.ShouldProcess($container.Path, $action)) { continue }

            $summary = [PSCustomObject]@{
                PSTypeName           = 'FSLogix.CleanupSummary'
                Container            = $containerName
                Path                 = $container.Path
                UserName             = $container.UserName
                ContainerType        = $container.ContainerType
                SizeBeforeBytes      = $container.SizeBytes
                SizeBeforeFriendly   = Format-FslByteSize $container.SizeBytes
                SizeAfterBytes       = $container.SizeBytes
                SizeAfterFriendly    = Format-FslByteSize $container.SizeBytes
                SavedBytes           = 0L
                SavedFriendly        = '0 B'
                SavedPercent         = 0.0
                BytesDeleted         = 0L
                BytesDeletedFriendly = '0 B'
                FilesDeleted         = 0L
                CompactionMethod     = $null
                CompactionPasses     = 0
                Status               = 'Pending'
                Error                = $null
                DurationSeconds      = 0.0
                StartTime            = Get-Date
                Details              = @()
            }

            $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
            $mount = $null

            try {
                Write-FslLog -Message ('Start ({0}, {1})' -f $container.ContainerType, (Format-FslByteSize $container.SizeBytes)) -Level Info -Container $containerName

                # --- 1. Mount and clean ------------------------------------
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

                    # --- 2. Retrim before dismounting ----------------------
                    if (-not $ReportOnly -and -not $SkipCompact) {
                        Invoke-FslVolumeRetrim -MountedContainer $mount -Confirm:$false
                    }

                    Dismount-FslContainer -InputObject $mount -Confirm:$false
                    $mount = $null
                }

                # --- 3. Compact (repeated) ---------------------------------
                if (-not $SkipCompact -and -not $ReportOnly) {
                    for ($pass = 1; $pass -le $CompactPassCount; $pass++) {
                        Write-FslLog -Message ('Compaction pass {0}/{1}...' -f $pass, $CompactPassCount) -Level Verbose -Container $containerName

                        $compaction = Optimize-FslContainer `
                            -Path $container.Path `
                            -Mode $CompactMode `
                            -Method $CompactMethod `
                            -Confirm:$false

                        $summary.CompactionMethod = $compaction.Method
                        $summary.CompactionPasses = $pass

                        if (-not $compaction.Success -and -not $compaction.Skipped) {
                            $summary.Error = $compaction.Error
                            break
                        }
                        if ($compaction.Skipped) { break }

                        # A pass that reclaims nothing means the following ones
                        # would not either - stop and save the runtime.
                        if ($compaction.SavedBytes -le 0) {
                            if ($pass -lt $CompactPassCount) {
                                Write-FslLog -Message ('Pass {0} reclaimed nothing - skipping the remaining passes.' -f $pass) -Level Verbose -Container $containerName
                            }
                            break
                        }
                    }
                }

                $summary.Status = if ($ReportOnly) { 'Analyzed' } elseif ($summary.Error) { 'CompletedWithErrors' } else { 'Completed' }
            } catch {
                $summary.Status = 'Failed'
                $summary.Error = $_.Exception.Message
                Write-FslLog -Message ('Error: {0}' -f $_.Exception.Message) -Level Error -Container $containerName

                if (-not $ContinueOnError) {
                    if ($mount) {
                        Dismount-FslContainer -InputObject $mount -Confirm:$false -ErrorAction SilentlyContinue
                        $mount = $null
                    }
                    throw
                }
            } finally {
                # A dangling mount locks the container file permanently, so
                # clean up unconditionally.
                if ($mount) {
                    try { Dismount-FslContainer -InputObject $mount -Confirm:$false } catch {
                        Write-FslLog -Message ('Cleanup failed: {0}' -f $_.Exception.Message) -Level Error -Container $containerName
                    }
                }

                $stopwatch.Stop()
                $summary.DurationSeconds = [Math]::Round($stopwatch.Elapsed.TotalSeconds, 1)

                # Deliberately no 'try as expression' - that only exists in
                # PowerShell 7 and later.
                $sizeAfter = $container.SizeBytes
                try {
                    $sizeAfter = (Get-Item -LiteralPath $container.Path -ErrorAction Stop).Length
                } catch {
                    Write-FslLog -Message ('Size after the run not readable: {0}' -f $_.Exception.Message) -Level Debug -Container $containerName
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
                '{0}: deleted {1} ({2} files), container {3} -> {4} ({5} reclaimed, {6} s)' -f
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
        Writes the overall run summary to the log.

    .DESCRIPTION
        Reports the totals across every container in GB, because that is the
        figure the operator is after when a run covers dozens of profiles.

        Two numbers are shown deliberately: how much was deleted inside the
        containers, and how much the container files actually shrank. The
        latter is what the storage got back.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [PSCustomObject[]] $Summary,

        [Parameter()]
        [switch] $ReportOnly
    )

    $total = Get-FslCleanupTotal -Summary $Summary

    $lines = @(
        ''
        '=' * 78
        $(if ($ReportOnly) { 'TOTAL (analysis mode - nothing was modified)' } else { 'TOTAL' })
        '=' * 78
        'Containers processed  : {0}' -f $total.ContainerCount
        'With errors           : {0}' -f $total.ErrorCount
        'Files deleted         : {0:N0}' -f $total.FilesDeleted
        ''
        $(if ($ReportOnly) {
            'Reclaimable (potential): {0:N2} GB   ({1})' -f $total.DeletedGB, $total.DeletedFriendly
        } else {
            'Data deleted          : {0:N2} GB   ({1})' -f $total.DeletedGB, $total.DeletedFriendly
        })
        'Container size before : {0:N2} GB   ({1})' -f $total.SizeBeforeGB, $total.SizeBeforeFriendly
        'Container size after  : {0:N2} GB   ({1})' -f $total.SizeAfterGB, $total.SizeAfterFriendly
        'RECLAIMED ON STORAGE  : {0:N2} GB   ({1}, {2} %)' -f $total.ReclaimedGB, $total.ReclaimedFriendly, $total.ReclaimedPercent
        'Average per container : {0:N2} GB' -f $total.AverageReclaimedGB
        '=' * 78
    )

    foreach ($line in $lines) { Write-FslLog -Message $line -Level Info }
}

function Export-FslReport {
    <#
    .SYNOPSIS
        Writes the run as CSV (overview) and JSON (including rule details).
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
                          BytesDeletedFriendly, FilesDeleted, CompactionMethod, CompactionPasses,
                          DurationSeconds, Error |
            Export-Csv -LiteralPath $csvPath -NoTypeInformation -Encoding UTF8 -Force

        $Summary | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $jsonPath -Encoding UTF8 -Force

        Write-FslLog -Message ("Report written: '{0}' and '{1}'." -f $csvPath, $jsonPath) -Level Info
    } catch {
        Write-FslLog -Message ("Could not write the report: {0}" -f $_.Exception.Message) -Level Warning
    }
}
