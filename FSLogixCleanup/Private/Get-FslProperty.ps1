function Get-FslProperty {
    <#
    .SYNOPSIS
        Liest eine Eigenschaft, die auf dem Objekt fehlen darf.

    .DESCRIPTION
        Regeldateien duerfen optionale Felder weglassen. Ein direkter Zugriff
        wuerde je nach StrictMode-Einstellung des Aufrufers fehlschlagen oder
        stillschweigend $null liefern. Diese Funktion macht den Fall explizit
        und erlaubt einen Standardwert.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)]
        [AllowNull()]
        [object] $InputObject,

        [Parameter(Mandatory, Position = 1)]
        [string] $Name,

        [Parameter(Position = 2)]
        [AllowNull()]
        [object] $Default = $null
    )

    if ($null -eq $InputObject) { return $Default }

    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return $Default }

    $property.Value
}
