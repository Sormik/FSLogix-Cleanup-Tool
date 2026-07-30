function ConvertTo-FslWildcardRegex {
    <#
    .SYNOPSIS
        Uebersetzt ein Pfadmuster mit Platzhaltern in einen regulaeren Ausdruck.

    .DESCRIPTION
        '*'  matcht beliebig viele Zeichen innerhalb einer Pfadkomponente,
        '**' ueberschreitet Verzeichnisgrenzen,
        '?'  matcht genau ein Zeichen.
        Der Vergleich erfolgt case-insensitiv (Windows-Dateisystemsemantik).

    .EXAMPLE
        ConvertTo-FslWildcardRegex -Pattern 'AppData\Local\Google\Chrome\User Data\*\Cache'
        Ergibt: ^AppData\\Local\\Google\\Chrome\\User\ Data\\[^\\]*\\Cache$
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string] $Pattern
    )

    # Steuerzeichen als Zwischenmarker - in Windows-Pfaden nicht zulaessig und
    # daher kollisionsfrei, wenn '**' vor '*' aufgeloest wird.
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
        Prueft, ob ein Muster Platzhalterzeichen enthaelt.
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
