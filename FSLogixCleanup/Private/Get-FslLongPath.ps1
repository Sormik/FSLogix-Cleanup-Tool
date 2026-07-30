function Get-FslLongPath {
    <#
    .SYNOPSIS
        Wandelt einen Pfad in die erweiterte Win32-Schreibweise (\\?\) um.

    .DESCRIPTION
        Windows PowerShell 5.1 bricht bei Pfaden ueber MAX_PATH (260 Zeichen) ab.
        Die .NET-IO-APIs akzeptieren jedoch das \\?\-Praefix und umgehen damit
        die Laengenbeschraenkung. UNC-Pfade benoetigen die Sonderform \\?\UNC\.
        In FSLogix-Containern sind tiefe Pfade (z.B. Browser-Caches, node_modules)
        die Regel, nicht die Ausnahme.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string] $Path
    )

    if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }
    if ($Path.StartsWith('\\?\', [StringComparison]::Ordinal)) { return $Path }

    # Das Praefix ist reine Win32-Semantik. Auf anderen Plattformen (nur fuer
    # Tests relevant) wuerde es den Pfad ungueltig machen.
    if ($PSVersionTable.PSVersion.Major -ge 6 -and -not $global:IsWindows) { return $Path }

    # Relative Pfade zuerst absolut machen, sonst ist \\?\ ungueltig.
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
        Entfernt das \\?\-Praefix wieder (fuer Ausgaben und Reports).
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
        Normalisiert einen Pfad fuer den textuellen Vergleich.

    .DESCRIPTION
        Entfernt das \\?\-Praefix, vereinheitlicht die Trennzeichen auf das
        Plattformzeichen und schneidet abschliessende Trennzeichen ab.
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

    # Ein reiner Wurzelpfad ('/' bzw. 'C:\') darf nicht leer getrimmt werden.
    if ([string]::IsNullOrEmpty($trimmed)) { return $normalized }
    $trimmed
}

function Test-FslPathIsUnder {
    <#
    .SYNOPSIS
        Prueft, ob $ChildPath innerhalb von $ParentPath liegt.

    .DESCRIPTION
        Rein textueller Vergleich auf normalisierten Pfaden. Verhindert, dass ein
        Praefix-Treffer wie "C:\Daten" faelschlich auch "C:\Datenbank" matcht.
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
        Bildet den Pfad relativ zu einer Basis ab (z.B. fuer Report-Ausgaben).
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
