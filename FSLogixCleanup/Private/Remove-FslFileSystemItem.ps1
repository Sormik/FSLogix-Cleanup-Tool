function Get-FslItemInfo {
    <#
    .SYNOPSIS
        Returns FileInfo/DirectoryInfo for a path - long-path safe.

    .DESCRIPTION
        Deliberately uses the .NET APIs instead of Get-Item, because the
        Windows PowerShell 5.1 FileSystem provider does not understand the
        \\?\ prefix. Returns $null when the path does not exist.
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
        Write-FslLog -Message ("Path not readable '{0}': {1}" -f $Path, $_.Exception.Message) -Level Debug
    }

    $null
}

function Clear-FslReadOnlyAttribute {
    <#
    .SYNOPSIS
        Clears ReadOnly/Hidden/System so the item can be deleted.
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
            Write-FslLog -Message ("Cannot reset attributes on '{0}': {1}" -f $Item.FullName, $_.Exception.Message) -Level Debug
        }
    }
}

function Test-FslIsReparsePoint {
    <#
    .SYNOPSIS
        Tests whether an item is a reparse point (junction/symlink).

    .DESCRIPTION
        FSLogix creates junctions inside the container for some redirected
        folders. Those must never be traversed recursively - otherwise the tool
        would delete the data at the junction target instead of inside the
        container.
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
        Determines size and file count of a directory tree.

    .DESCRIPTION
        Deliberately walks the tree manually instead of using
        SearchOption.AllDirectories, for two reasons:

          - AllDirectories follows reparse points. The report would count data
            that lives outside the container and is never actually deleted
            (Remove-FslFileSystemItem removes junctions as a link only).
          - AllDirectories aborts the whole enumeration on the first
            unreadable subdirectory. Here failures are caught per directory and
            counting continues.

    .OUTPUTS
        PSCustomObject with Bytes and FileCount.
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
                    # Hard links / file symlinks are not counted.
                    if (-not (Test-FslIsReparsePoint -Item $info)) {
                        $bytes += $info.Length
                        $count++
                    }
                } catch {
                    Write-FslLog -Message ("Size not readable for '{0}'" -f (Get-FslNormalPath $file)) -Level Debug
                }
            }

            foreach ($directory in [System.IO.Directory]::EnumerateDirectories($current)) {
                $directoryInfo = Get-FslItemInfo -Path $directory
                if ($null -eq $directoryInfo -or (Test-FslIsReparsePoint -Item $directoryInfo)) { continue }
                $pending.Push($directory)
            }
        } catch {
            Write-FslLog -Message ("Directory not readable '{0}': {1}" -f (Get-FslNormalPath $current), $_.Exception.Message) -Level Debug
        }
    }

    [PSCustomObject]@{ Bytes = $bytes; FileCount = $count }
}

function Remove-FslDirectoryWithRobocopy {
    <#
    .SYNOPSIS
        Last resort for stubborn directory trees.

    .DESCRIPTION
        Robocopy mirrors an empty directory onto the target (/MIR), removing
        all of its content. Robocopy uses the extended path APIs internally and
        therefore copes with paths beyond MAX_PATH and with very deep trees
        where .NET recursion fails.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string] $Path
    )

    $robocopy = Get-Command -Name 'robocopy.exe' -CommandType Application -ErrorAction SilentlyContinue
    if (-not $robocopy) {
        Write-FslLog -Message 'robocopy.exe not found - fallback unavailable.' -Level Debug
        return $false
    }

    $emptyDir = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('fslclean_{0}' -f ([guid]::NewGuid().ToString('N')))
    $target = Get-FslNormalPath -Path $Path

    try {
        $null = New-Item -Path $emptyDir -ItemType Directory -Force
        $arguments = @($emptyDir, $target, '/MIR', '/NFL', '/NDL', '/NJH', '/NJS', '/NC', '/NS', '/NP', '/R:1', '/W:1')
        $output = & $robocopy.Source @arguments 2>&1
        $exitCode = $LASTEXITCODE

        # Robocopy: exit codes below 8 are success or informational, 8+ are errors.
        if ($exitCode -ge 8) {
            Write-FslLog -Message ("Robocopy fallback failed (exit {0}) for '{1}': {2}" -f $exitCode, $target, ($output -join ' ')) -Level Debug
            return $false
        }

        [System.IO.Directory]::Delete((Get-FslLongPath -Path $target), $true)
        return $true
    } catch {
        Write-FslLog -Message ("Robocopy fallback failed for '{0}': {1}" -f $target, $_.Exception.Message) -Level Debug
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
        Robustly deletes a file or a whole directory tree.

    .DESCRIPTION
        Escalation chain:
          1. Direct delete via the .NET API (with \\?\ prefix).
          2. Clear ReadOnly/Hidden/System recursively, then retry.
          3. Robocopy /MIR fallback for path length and depth problems.

        Reparse points are always removed as a link only, never followed.

    .OUTPUTS
        PSCustomObject with Success, Bytes, FileCount, Path and Error.

    .NOTES
        ConfirmImpact is deliberately 'Low': the confirmation prompt belongs on
        the container level (Clear-FslContainer), not on every single file.
        -WhatIf still works here and yields the size estimate.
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

    if (-not $PSCmdlet.ShouldProcess($normalPath, 'Delete')) {
        # -WhatIf / declined confirmation: the size has already been measured
        # and is reported as "would be freed"; nothing is deleted.
        $result.Success = $true
        return $result
    }

    $isDirectory = $item -is [System.IO.DirectoryInfo]
    $isReparse = Test-FslIsReparsePoint -Item $item

    try {
        Clear-FslReadOnlyAttribute -Item $item

        if ($isDirectory) {
            # For junctions/symlinks remove only the link (recursive = $false).
            [System.IO.Directory]::Delete($longPath, (-not $isReparse))
        } else {
            [System.IO.File]::Delete($longPath)
        }

        $result.Success = $true
        return $result
    } catch {
        Write-FslLog -Message ("Direct delete failed for '{0}': {1}" -f $normalPath, $_.Exception.Message) -Level Debug
    }

    if ($isDirectory -and -not $isReparse) {
        # Second attempt: clear blocking attributes across the whole tree.
        try {
            foreach ($entry in [System.IO.Directory]::EnumerateFileSystemEntries($longPath, '*', [System.IO.SearchOption]::AllDirectories)) {
                $entryInfo = Get-FslItemInfo -Path $entry
                if ($entryInfo) { Clear-FslReadOnlyAttribute -Item $entryInfo }
            }
            [System.IO.Directory]::Delete($longPath, $true)
            $result.Success = $true
            return $result
        } catch {
            Write-FslLog -Message ("Delete after attribute reset failed for '{0}': {1}" -f $normalPath, $_.Exception.Message) -Level Debug
        }

        if (Remove-FslDirectoryWithRobocopy -Path $normalPath) {
            $result.Success = $true
            return $result
        }
    }

    $result.Success = $false
    $result.Bytes = 0L
    $result.FileCount = 0L
    $result.Error = "Item could not be deleted: $normalPath"
    $result
}

function Remove-FslEmptyDirectory {
    <#
    .SYNOPSIS
        Removes empty directories from the inside out.

    .DESCRIPTION
        Needed after an age-based cleanup: it leaves behind empty directory
        shells that cost almost no space but needlessly bloat the profile
        structure. The root directory itself is always kept.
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
            # Check lazily instead of materializing everything - profile
            # directories can be very wide.
            $enumerator = [System.IO.Directory]::EnumerateFileSystemEntries($longPath).GetEnumerator()
            try   { $hasEntries = $enumerator.MoveNext() }
            finally { $enumerator.Dispose() }

            if (-not $hasEntries -and $PSCmdlet.ShouldProcess((Get-FslNormalPath $Path), 'Remove empty directory')) {
                [System.IO.Directory]::Delete($longPath, $false)
                $removed++
            }
        } catch {
            Write-FslLog -Message ("Cannot remove empty directory '{0}': {1}" -f (Get-FslNormalPath $Path), $_.Exception.Message) -Level Debug
        }
    }

    $removed
}
