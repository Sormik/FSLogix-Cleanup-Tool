function Test-FslPrerequisite {
    <#
    .SYNOPSIS
        Checks whether the environment is suitable for mounting and compaction.

    .DESCRIPTION
        Returns one result object per prerequisite with status and hint.
        With -Quiet only $true/$false is returned, indicating whether all
        required checks passed.

    .PARAMETER Quiet
        Return only the boolean overall result.

    .EXAMPLE
        Test-FslPrerequisite | Format-Table Name, Passed, Required, Detail -AutoSize
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter()]
        [switch] $Quiet
    )

    $checks = [System.Collections.Generic.List[PSCustomObject]]::new()

    function Add-Check {
        param([string] $Name, [bool] $Passed, [bool] $Required, [string] $Detail)
        $checks.Add([PSCustomObject]@{
            Name     = $Name
            Passed   = $Passed
            Required = $Required
            Detail   = $Detail
        })
    }

    # --- Operating system -------------------------------------------------
    $isWindows = ($PSVersionTable.PSVersion.Major -lt 6) -or $global:IsWindows
    Add-Check -Name 'Operating system' -Passed $isWindows -Required $true -Detail $(
        if ($isWindows) { 'Windows detected.' }
        else { 'Mount-DiskImage and diskpart exist on Windows only.' })

    # --- PowerShell version -----------------------------------------------
    $versionOk = $PSVersionTable.PSVersion -ge [version]'5.1'
    Add-Check -Name 'PowerShell >= 5.1' -Passed $versionOk -Required $true -Detail (
        'Found: {0} ({1})' -f $PSVersionTable.PSVersion, $PSVersionTable.PSEdition)

    # --- Elevation ---------------------------------------------------------
    $isAdmin = Test-FslElevation
    Add-Check -Name 'Administrative rights' -Passed $isAdmin -Required $true -Detail $(
        if ($isAdmin) { 'Session is elevated.' }
        else { 'Mount-DiskImage, Add-PartitionAccessPath and diskpart require administrator rights.' })

    # --- Storage module ----------------------------------------------------
    $storageOk = [bool](Get-Command -Name 'Mount-DiskImage' -ErrorAction SilentlyContinue)
    Add-Check -Name 'Storage module' -Passed $storageOk -Required $true -Detail $(
        if ($storageOk) { 'Mount-DiskImage available.' }
        else { 'The Windows "Storage" module/feature is missing.' })

    # --- Compaction methods ------------------------------------------------
    $optimizeVhdOk = [bool](Get-Command -Name 'Optimize-VHD' -ErrorAction SilentlyContinue)
    Add-Check -Name 'Optimize-VHD (Hyper-V module)' -Passed $optimizeVhdOk -Required $false -Detail $(
        if ($optimizeVhdOk) { 'Full compaction (mode Full) available.' }
        else { 'Optional. Install with: Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-Management-PowerShell (client) or Install-WindowsFeature Hyper-V-PowerShell (server). Without it diskpart is used.' })

    $diskpartOk = [bool](Get-Command -Name 'diskpart.exe' -CommandType Application -ErrorAction SilentlyContinue)
    Add-Check -Name 'diskpart.exe' -Passed $diskpartOk -Required $false -Detail $(
        if ($diskpartOk) { 'Fallback compaction available.' }
        else { 'Fallback not available.' })

    $compactionPossible = $optimizeVhdOk -or $diskpartOk
    Add-Check -Name 'Compaction possible' -Passed $compactionPossible -Required $true -Detail $(
        if ($compactionPossible) { 'At least one method is present.' }
        else { 'Neither Optimize-VHD nor diskpart was found.' })

    # --- Robocopy (long path fallback) -------------------------------------
    $robocopyOk = [bool](Get-Command -Name 'robocopy.exe' -CommandType Application -ErrorAction SilentlyContinue)
    Add-Check -Name 'robocopy.exe' -Passed $robocopyOk -Required $false -Detail $(
        if ($robocopyOk) { 'Fallback for very long paths available.' }
        else { 'Without robocopy some deep paths may remain undeletable.' })

    if ($Quiet) {
        return -not [bool](@($checks | Where-Object { $_.Required -and -not $_.Passed }).Count)
    }

    $checks
}

function Test-FslElevation {
    <#
    .SYNOPSIS
        Tests whether the current session runs with administrative rights.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    if ($PSVersionTable.PSVersion.Major -ge 6 -and -not $global:IsWindows) {
        return $false
    }

    try {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = [System.Security.Principal.WindowsPrincipal]::new($identity)
        return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Assert-FslPrerequisite {
    <#
    .SYNOPSIS
        Aborts when a required prerequisite is missing.
    #>
    [CmdletBinding()]
    param()

    $failed = @(Test-FslPrerequisite | Where-Object { $_.Required -and -not $_.Passed })
    if ($failed.Count -gt 0) {
        $message = ($failed | ForEach-Object { "- $($_.Name): $($_.Detail)" }) -join [Environment]::NewLine
        throw "Prerequisites not met:$([Environment]::NewLine)$message"
    }
}
