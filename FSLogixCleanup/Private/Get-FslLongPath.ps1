function Get-FslLongPath {
    <#
    .SYNOPSIS
        Converts a path to the Win32 extended-length form (\\?\).

    .DESCRIPTION
        Windows PowerShell 5.1 fails on paths longer than MAX_PATH (260 chars).
        The .NET IO APIs accept the \\?\ prefix and bypass that limit. UNC paths
        need the special \\?\UNC\ form.

        Inside FSLogix containers deep paths (browser caches, node_modules) are
        the rule rather than the exception, so this matters in practice.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string] $Path
    )

    if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }
    if ($Path.StartsWith('\\?\', [StringComparison]::Ordinal)) { return $Path }

    # The prefix is pure Win32 semantics. On other platforms (only relevant for
    # tests) it would turn a valid path into an invalid one.
    if ($PSVersionTable.PSVersion.Major -ge 6 -and -not $global:IsWindows) { return $Path }

    # Relative paths must be made absolute first, otherwise \\?\ is invalid.
    if (-not [System.IO.Path]::IsPathRooted($Path)) {
        $Path = [System.IO.Path]::GetFullPath((Join-Path -Path (Get-Location).ProviderPath -ChildPath $Path))
    }

    if ($Path.StartsWith('\\', [StringComparison]::Ordinal)) {
        return '\\?\UNC\' + $Path.Substring(2)
    }

    '\\?\' + $Path
}

function Get-FslNormalPath {
    <#
    .SYNOPSIS
        Strips the \\?\ prefix again (for output and reports).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [AllowEmptyString()]
        [string] $Path
    )

    if ([string]::IsNullOrEmpty($Path)) { return $Path }
    if ($Path.StartsWith('\\?\UNC\', [StringComparison]::Ordinal)) { return '\\' + $Path.Substring(8) }
    if ($Path.StartsWith('\\?\', [StringComparison]::Ordinal))     { return $Path.Substring(4) }
    $Path
}

function Get-FslComparablePath {
    <#
    .SYNOPSIS
        Normalizes a path for textual comparison.

    .DESCRIPTION
        Removes the \\?\ prefix, unifies separators to the platform separator
        and trims trailing separators.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [AllowEmptyString()]
        [string] $Path
    )

    if ([string]::IsNullOrEmpty($Path)) { return $Path }

    $separator = [System.IO.Path]::DirectorySeparatorChar
    $normalized = (Get-FslNormalPath -Path $Path).Replace('\', $separator).Replace('/', $separator)

    $trimmed = $normalized.TrimEnd($separator)

    # A bare root ('/' or 'C:\') must not be trimmed away to an empty string.
    if ([string]::IsNullOrEmpty($trimmed)) { return $normalized }
    $trimmed
}

function Test-FslPathIsUnder {
    <#
    .SYNOPSIS
        Tests whether $ChildPath lies inside $ParentPath.

    .DESCRIPTION
        Purely textual comparison on normalized paths. Prevents a prefix match
        such as "C:\Data" from wrongly matching "C:\Database".
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string] $ChildPath,

        [Parameter(Mandatory, Position = 1)]
        [string] $ParentPath,

        [Parameter()]
        [switch] $IncludeSelf
    )

    $child  = Get-FslComparablePath -Path $ChildPath
    $parent = Get-FslComparablePath -Path $ParentPath

    if ([string]::Equals($child, $parent, [StringComparison]::OrdinalIgnoreCase)) {
        return [bool]$IncludeSelf
    }

    $child.StartsWith($parent + [System.IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)
}

function ConvertTo-FslRelativePath {
    <#
    .SYNOPSIS
        Expresses a path relative to a base path (for report output).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string] $Path,

        [Parameter(Mandatory, Position = 1)]
        [string] $BasePath
    )

    $full = Get-FslComparablePath -Path $Path
    $base = Get-FslComparablePath -Path $BasePath

    if ($full.StartsWith($base + [System.IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        return $full.Substring($base.Length + 1)
    }
    if ([string]::Equals($full, $base, [StringComparison]::OrdinalIgnoreCase)) {
        return '.'
    }
    $full
}
