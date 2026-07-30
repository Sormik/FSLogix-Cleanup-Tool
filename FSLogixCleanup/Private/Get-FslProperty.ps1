function Get-FslProperty {
    <#
    .SYNOPSIS
        Reads a property that is allowed to be absent from the object.

    .DESCRIPTION
        Rule files may omit optional fields. A direct property access would
        either fail or silently return $null depending on the caller's
        StrictMode setting. This function makes the case explicit and allows a
        default value.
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
