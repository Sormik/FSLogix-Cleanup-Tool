function Clear-FslContainer {
    <#
    .SYNOPSIS
        Applies cleanup rules to a mounted FSLogix container.

    .DESCRIPTION
        Processes the rules derived from Redirections.xml and optional JSON
        rule files against the container's profile root.

        Rule semantics:
          Action = 'Remove'  the path is deleted
          Action = 'Keep'    the path is protected and wins against any parent
                             Remove rule (Include > Exclude)
          Action = 'Report'  the path is only measured and reported

        Safety mechanisms:
          - A hard-coded protection list (registry hives, FSLogix metadata) can
            never be deleted, not even by an explicit rule.
          - The profile root itself is never deleted.
          - Reparse points are removed as a link, never traversed, so no data
            outside the container is ever touched.
          - With -MinimumFileAgeDays deletion happens file by file instead of
            tree by tree.

    .PARAMETER MountedContainer
        Result object from Mount-FslContainer.

    .PARAMETER Rule
        Rule objects carrying RelativePath and Action.

    .PARAMETER MinimumFileAgeDays
        Only delete files whose last write time is at least N days ago.
        0 = no age restriction.

    .PARAMETER EmptyRecycleBin
        Also empty the recycle bin inside the container.

    .PARAMETER SkipSizeCalculation
        Skip the up-front measurement. Considerably faster, but the report will
        not contain meaningful per-rule byte figures.

    .PARAMETER ReportOnly
        Measure every rule target but delete nothing. Works on a read-only
        mount and is the recommended way to determine the savings potential
        before the first real run.

    .EXAMPLE
        Clear-FslContainer -MountedContainer $mount -Rule $ruleSet.Rules -ReportOnly

    .OUTPUTS
        PSCustomObject of type FSLogix.CleanupResult.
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
        # These paths carry the profile identity. Losing them makes the
        # container unusable, so they are hard-protected.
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
            throw "Container '$containerName' is mounted read-only - cleanup is only possible with -ReportOnly."
        }
        if (-not (Test-Path -LiteralPath $profileRoot)) {
            throw "Profile root '$profileRoot' does not exist."
        }
        if (-not $ReportOnly -and -not $PSCmdlet.ShouldProcess($MountedContainer.Path, 'Delete profile content according to rule set')) {
            return
        }

        $ageThreshold = if ($MinimumFileAgeDays -gt 0) { (Get-Date).AddDays(-$MinimumFileAgeDays) } else { $null }

        # --- Resolve Keep rules to absolute paths --------------------------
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

        # --- Process Remove/Report rules -----------------------------------
        foreach ($currentRule in @($Rule | Where-Object { $_.Action -in 'Remove', 'Report' })) {
            $resolvedPaths = @(Resolve-FslRulePath -ProfileRoot $profileRoot -Pattern $currentRule.RelativePath)

            if ($resolvedPaths.Count -eq 0) {
                Write-FslLog -Message ("Rule matched nothing: '{0}'" -f $currentRule.RelativePath) -Level Debug -Container $containerName
                continue
            }

            foreach ($target in $resolvedPaths) {
                # The profile root itself must never be removed.
                if ([string]::Equals($target.TrimEnd('\'), $profileRoot.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) {
                    Write-FslLog -Message ("Rule '{0}' points at the profile root and is ignored." -f $currentRule.RelativePath) -Level Warning -Container $containerName
                    continue
                }

                # A protected path may itself be the target - drop the rule.
                if ($keepPaths | Where-Object { Test-FslPathIsUnder -ChildPath $target -ParentPath $_ -IncludeSelf }) {
                    Write-FslLog -Message ("Rule '{0}' skipped: target is protected." -f $currentRule.RelativePath) -Level Verbose -Container $containerName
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

                    # In report mode the potential counts as "reclaimable" so
                    # the summary carries the same meaning as a real run.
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
                    "Rule '{0}': freed {1} across {2} files." -f
                        $currentRule.RelativePath, (Format-FslByteSize $outcome.Bytes), $outcome.FileCount)
            }
        }

        # --- Recycle bin inside the container -------------------------------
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

                Write-FslLog -Message ("Recycle bin emptied: {0}" -f (Format-FslByteSize $outcome.Bytes)) -Level Verbose -Container $containerName
            }
        }

        [PSCustomObject]@{
            PSTypeName         = 'FSLogix.CleanupResult'
            ContainerPath      = $MountedContainer.Path
            ProfileRoot        = $profileRoot
            BytesFreed         = $totalBytes
            BytesFreedFriendly = Format-FslByteSize $totalBytes
            FilesDeleted       = $totalFiles
            RulesApplied       = $details.Count
            Failures           = $failures
            Details            = $details.ToArray()
        }
    }
}

function New-FslCleanupDetail {
    <#
    .SYNOPSIS
        Builds a uniform detail entry for the cleanup report.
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
        Resolves a relative rule path (optionally containing wildcards) to
        absolute paths that actually exist.

    .DESCRIPTION
        Without wildcards the path is checked directly - that is the common
        case and avoids expensive directory walks. With wildcards the path
        segments are expanded step by step; '**' crosses directory boundaries.

        An attempt to escape the profile root (e.g. via '..' in the XML) is
        caught and the rule is discarded.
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

    # Rule paths are always written with '\' in XML/JSON regardless of
    # platform. Build them up segment by segment instead of appending the raw
    # string - only that keeps the separator consistent and makes '..' visible.
    $segments = @($Pattern.Replace('/', '\').Trim('\') -split '\\' | Where-Object { $_ -ne '' -and $_ -ne '.' })
    if ($segments.Count -eq 0) { return }

    if ($segments -contains '..') {
        Write-FslLog -Message ("Rule path '{0}' contains '..' and is discarded." -f $Pattern) -Level Warning
        return
    }

    if (-not (Test-FslContainsWildcard -Pattern $Pattern)) {
        $fullPath = $ProfileRoot
        foreach ($segment in $segments) {
            $fullPath = Join-Path -Path $fullPath -ChildPath $segment
        }

        if (-not (Test-FslPathIsUnder -ChildPath $fullPath -ParentPath $ProfileRoot)) {
            Write-FslLog -Message ("Rule path '{0}' escapes the profile root and is discarded." -f $Pattern) -Level Warning
            return
        }

        if (Get-FslItemInfo -Path $fullPath) { return $fullPath }
        return
    }

    # --- Wildcard expansion --------------------------------------------
    $current = @($ProfileRoot)

    foreach ($segment in $segments) {
        $next = [System.Collections.Generic.List[string]]::new()

        foreach ($base in $current) {
            if ($segment -eq '**') {
                # Globstar: the current folder plus all descendants.
                $next.Add($base)
                try {
                    foreach ($descendant in [System.IO.Directory]::EnumerateDirectories((Get-FslLongPath $base), '*', [System.IO.SearchOption]::AllDirectories)) {
                        $next.Add((Get-FslNormalPath $descendant))
                    }
                } catch {
                    Write-FslLog -Message ("Globstar expansion incomplete below '{0}'." -f $base) -Level Debug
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
                Write-FslLog -Message ("Wildcard expansion failed below '{0}': {1}" -f $base, $_.Exception.Message) -Level Debug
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
        Deletes a rule target honouring protected paths and file age.

    .DESCRIPTION
        Chooses between three strategies:
          1. Whole tree  - when no protected path lies inside, no age filter is
             set and the folder itself may go. Fastest path.
          2. Content only - like 1., but the folder itself stays (e.g.
             AppData\Local\Temp, which applications expect to exist).
          3. Recursive   - as soon as protected paths or an age filter are
             involved, every item is decided individually.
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

    # Single file or reparse point: always handled as a whole.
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

    # Recursive / content-only path.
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
        # The protected path itself -> leave untouched.
        if ($KeepPaths | Where-Object { [string]::Equals($_.TrimEnd('\'), $child.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase) }) {
            continue
        }

        # A protected path lies below -> descend instead of deleting wholesale.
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
                # Directories: descend so that recent files survive.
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

    # Remove empty directory shells left behind by an age-based cleanup.
    if ($null -ne $AgeThreshold) {
        $null = Remove-FslEmptyDirectory -Path $Target -KeepRoot
    }

    [PSCustomObject]@{ Success = $success; Bytes = $bytes; FileCount = $files; Error = $errorMessage }
}
