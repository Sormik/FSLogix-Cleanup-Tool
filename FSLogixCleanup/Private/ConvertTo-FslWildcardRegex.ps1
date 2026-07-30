function ConvertTo-FslWildcardRegex {
    <#
    .SYNOPSIS
        Translates a path pattern with wildcards into a regular expression.

    .DESCRIPTION
        '*'  matches any number of characters within one path component,
        '**' crosses directory boundaries,
        '?'  matches exactly one character.
        Matching is case-insensitive (Windows file system semantics).

    .EXAMPLE
        ConvertTo-FslWildcardRegex -Pattern 'AppData\Local\Google\Chrome\User Data\*\Cache'
        Returns: ^AppData\\Local\\Google\\Chrome\\User\ Data\\[^\\]*\\Cache$
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string] $Pattern
    )

    # Control character used as an intermediate marker - it cannot occur in a
    # Windows path, so resolving '**' before '*' is collision free.
    $globStarMarker = [char]1

    $normalized = $Pattern.Replace('/', '\').Trim('\')
    $escaped = [regex]::Escape($normalized)

    $escaped = $escaped -replace '\\\*\\\*', $globStarMarker
    $escaped = $escaped -replace '\\\*',     '[^\\]*'
    $escaped = $escaped -replace '\\\?',     '[^\\]'
    $escaped = $escaped.Replace([string]$globStarMarker, '.*')

    '^' + $escaped + '$'
}

function Test-FslContainsWildcard {
    <#
    .SYNOPSIS
        Tests whether a pattern contains wildcard characters.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [AllowEmptyString()]
        [string] $Pattern
    )

    $Pattern -match '[\*\?]'
}
