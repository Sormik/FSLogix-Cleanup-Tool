function Format-FslByteSize {
    <#
    .SYNOPSIS
        Formats a byte count in human readable form (KB/MB/GB/TB).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline)]
        [AllowNull()]
        [System.Nullable[double]] $Bytes,

        [Parameter()]
        [int] $Decimals = 2
    )

    process {
        if ($null -eq $Bytes) { return 'n/a' }

        $sign = if ($Bytes -lt 0) { '-' } else { '' }
        $value = [Math]::Abs([double]$Bytes)
        $units = @('B', 'KB', 'MB', 'GB', 'TB', 'PB')
        $index = 0

        while ($value -ge 1024 -and $index -lt ($units.Count - 1)) {
            $value = $value / 1024
            $index++
        }

        if ($index -eq 0) {
            return '{0}{1} {2}' -f $sign, [int]$value, $units[$index]
        }

        '{0}{1} {2}' -f $sign, [Math]::Round($value, $Decimals), $units[$index]
    }
}
