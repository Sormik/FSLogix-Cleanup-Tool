function Get-FslCleanupTotal {
    <#
    .SYNOPSIS
        Aggregates the per-container results of a run into one total.

    .DESCRIPTION
        A run over many containers produces one summary object each. This
        function sums them up so the operator gets the number that actually
        matters: how many GB were freed in total.

        Two figures are reported deliberately, because they are not the same
        and the difference is the whole point of the tool:

          DeletedGB    how much data was removed inside the containers
          ReclaimedGB  how much the VHD/VHDX files actually shrank, i.e. what
                       the storage got back

        ReclaimedGB is normally lower than DeletedGB: compaction only releases
        whole blocks, and a container keeps some slack. If ReclaimedGB is near
        zero while DeletedGB is large, compaction did not work - a fixed disk,
        a missing retrim or a locked container.

        In analysis mode (-ReportOnly) DeletedGB is the savings potential and
        ReclaimedGB is 0, since nothing was modified.

    .PARAMETER Summary
        The FSLogix.CleanupSummary objects of a run. An empty collection is
        valid and yields a total of zero.

    .EXAMPLE
        $results = Invoke-FslCleanup -Path \\fs01\fslogix$ -RedirectionsXml .\Redirections.xml
        Get-FslCleanupTotal -Summary $results

    .EXAMPLE
        Invoke-FslCleanup -Path \\fs01\fslogix$ -ReportOnly | Get-FslCleanupTotal

    .OUTPUTS
        PSCustomObject of type FSLogix.CleanupTotal.
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Position = 0, ValueFromPipeline)]
        [AllowNull()]
        [AllowEmptyCollection()]
        [PSCustomObject[]] $Summary
    )

    begin {
        $collected = [System.Collections.Generic.List[PSCustomObject]]::new()
    }

    process {
        foreach ($item in @($Summary)) {
            if ($null -ne $item) { $collected.Add($item) }
        }
    }

    end {
        # Measure-Object returns $null for Sum on an empty set - normalise to 0
        # so callers never have to null-check the arithmetic.
        $sum = {
            param($Property)
            $value = ($collected | Measure-Object -Property $Property -Sum).Sum
            if ($null -eq $value) { 0L } else { [long]$value }
        }

        $bytesDeleted   = & $sum 'BytesDeleted'
        $filesDeleted   = & $sum 'FilesDeleted'
        $sizeBefore     = & $sum 'SizeBeforeBytes'
        $sizeAfter      = & $sum 'SizeAfterBytes'
        $reclaimed      = $sizeBefore - $sizeAfter

        $succeeded = @($collected | Where-Object { $_.Status -in 'Completed', 'Analyzed' }).Count
        $withErrors = @($collected | Where-Object { $_.Status -in 'Failed', 'CompletedWithErrors' }).Count

        $reclaimedPercent = if ($sizeBefore -gt 0) {
            [Math]::Round(($reclaimed / $sizeBefore) * 100, 2)
        } else { 0.0 }

        [PSCustomObject]@{
            PSTypeName          = 'FSLogix.CleanupTotal'
            ContainerCount      = $collected.Count
            SucceededCount      = $succeeded
            ErrorCount          = $withErrors
            FilesDeleted        = $filesDeleted

            BytesDeleted        = $bytesDeleted
            DeletedGB           = [Math]::Round($bytesDeleted / 1GB, 2)
            DeletedFriendly     = Format-FslByteSize $bytesDeleted

            SizeBeforeBytes     = $sizeBefore
            SizeBeforeGB        = [Math]::Round($sizeBefore / 1GB, 2)
            SizeBeforeFriendly  = Format-FslByteSize $sizeBefore

            SizeAfterBytes      = $sizeAfter
            SizeAfterGB         = [Math]::Round($sizeAfter / 1GB, 2)
            SizeAfterFriendly   = Format-FslByteSize $sizeAfter

            ReclaimedBytes      = $reclaimed
            ReclaimedGB         = [Math]::Round($reclaimed / 1GB, 2)
            ReclaimedFriendly   = Format-FslByteSize $reclaimed
            ReclaimedPercent    = $reclaimedPercent

            AverageReclaimedGB  = if ($collected.Count -gt 0) {
                                      [Math]::Round(($reclaimed / $collected.Count) / 1GB, 2)
                                  } else { 0.0 }
        }
    }
}
