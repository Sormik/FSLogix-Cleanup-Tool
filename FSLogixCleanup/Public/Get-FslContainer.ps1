function Get-FslContainer {
    <#
    .SYNOPSIS
        Finds FSLogix containers (VHD/VHDX) and returns metadata about them.

    .DESCRIPTION
        Scans a share or folder for profile and Office containers. FSLogix
        normally stores them as
            <Share>\<SID>_<user>\Profile_<user>.vhdx        (default)
            <Share>\<user>_<SID>\Profile_<user>.vhdx        (FlipFlopProfileDirectoryName = 1)
        Office containers are named ODFC_<user>.vhdx accordingly.

        Read-write differencing disks (RW.vhdx, RW_*.vhdx, *_RW.vhdx) are
        reported with ContainerType 'RW' and IsDifferencing = $true. They are
        child disks, not the profile store itself, and must not be compacted
        offline - Invoke-FslCleanup therefore skips them unless explicitly told
        otherwise.

        Each container is also checked for an exclusive lock (= user signed
        in). Locked containers must never be processed - writing to one during
        an active session corrupts the profile.

    .PARAMETER Path
        Root directory of the container share, or the direct path to a
        VHD/VHDX file. Multiple paths are allowed.

    .PARAMETER ContainerType
        Filter on profile containers, Office containers (ODFC), read-write
        differencing disks (RW), or all of them.

    .PARAMETER Depth
        Search depth below -Path. Default 2 (share -> user folder -> file).

    .PARAMETER IncludeLocked
        Also return containers that are currently in use. Without this switch
        they are skipped and noted in the verbose log.

    .PARAMETER MinimumSizeMB
        Ignore containers smaller than this (default 0 = all).

    .EXAMPLE
        Get-FslContainer -Path \\fileserver\fslogix$ -ContainerType Profile

    .EXAMPLE
        Get-FslContainer -Path \\fs01\profiles$ | Where-Object SizeGB -gt 20 | Sort-Object SizeGB -Descending
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [ValidateNotNullOrEmpty()]
        [Alias('FullName')]
        [string[]] $Path,

        [Parameter()]
        [ValidateSet('Profile', 'ODFC', 'RW', 'All')]
        [string] $ContainerType = 'All',

        [Parameter()]
        [ValidateRange(0, 32)]
        [int] $Depth = 2,

        [Parameter()]
        [switch] $IncludeLocked,

        [Parameter()]
        [int] $MinimumSizeMB = 0
    )

    process {
        foreach ($currentPath in $Path) {
            if (-not (Test-Path -LiteralPath $currentPath)) {
                Write-FslLog -Message ("Path not reachable: '{0}'" -f $currentPath) -Level Warning
                continue
            }

            $files = if (Test-Path -LiteralPath $currentPath -PathType Leaf) {
                @(Get-Item -LiteralPath $currentPath)
            } else {
                Write-FslLog -Message ("Scanning for containers below '{0}' (depth {1})..." -f $currentPath, $Depth) -Level Verbose
                @(Get-ChildItem -LiteralPath $currentPath -Recurse -Depth $Depth -File -Force -ErrorAction SilentlyContinue |
                    Where-Object { $_.Extension -in '.vhd', '.vhdx' })
            }

            foreach ($file in $files) {
                # RW patterns are tested first on purpose: a differencing disk
                # can be named Profile_<user>_RW.vhdx, which would otherwise be
                # misread as the profile container itself.
                $type = switch -Regex ($file.BaseName) {
                    '^RW$'          { 'RW';      break }
                    '^RW[_\-]'      { 'RW';      break }
                    '[_\-]RW$'      { 'RW';      break }
                    '^ODFC[_\-]'    { 'ODFC';    break }
                    '^Profile[_\-]' { 'Profile'; break }
                    default         { 'Unknown' }
                }

                if ($ContainerType -ne 'All' -and $type -ne $ContainerType) { continue }
                if ($MinimumSizeMB -gt 0 -and $file.Length -lt ($MinimumSizeMB * 1MB)) { continue }

                $isLocked = Test-FslContainerLocked -Path $file.FullName

                if ($isLocked -and -not $IncludeLocked) {
                    Write-FslLog -Message ("Skipped (in use): '{0}'" -f $file.FullName) -Level Verbose
                    continue
                }

                [PSCustomObject]@{
                    PSTypeName     = 'FSLogix.Container'
                    Path           = $file.FullName
                    Name           = $file.Name
                    ContainerType  = $type
                    UserName       = Get-FslUserNameFromPath -Path $file.FullName
                    SizeBytes      = $file.Length
                    SizeGB         = [Math]::Round($file.Length / 1GB, 2)
                    LastWriteTime  = $file.LastWriteTime
                    IsLocked       = $isLocked
                    IsDifferencing = ($type -eq 'RW')
                    StorageType    = if ($file.Extension -eq '.vhdx') { 'VHDX' } else { 'VHD' }
                    Directory      = $file.DirectoryName
                }
            }
        }
    }
}

function Test-FslContainerLocked {
    <#
    .SYNOPSIS
        Tests whether a container file is exclusively locked.

    .DESCRIPTION
        A signed-in user holds their container open with exclusive write
        access. Trying to open the file with FileShare.None is the most
        reliable test for that - it costs no wait time and does not modify the
        file.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string] $Path
    )

    $stream = $null
    try {
        $stream = [System.IO.File]::Open(
            (Get-FslLongPath -Path $Path),
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::ReadWrite,
            [System.IO.FileShare]::None)
        return $false
    } catch [System.IO.IOException] {
        return $true
    } catch [System.UnauthorizedAccessException] {
        # Missing permission is not a lock, but processing is impossible either
        # way - treat it defensively as "locked".
        Write-FslLog -Message ("No write access to '{0}': {1}" -f $Path, $_.Exception.Message) -Level Warning
        return $true
    } finally {
        if ($stream) { $stream.Dispose() }
    }
}

function Get-FslUserNameFromPath {
    <#
    .SYNOPSIS
        Derives the user name from the container file or folder name.

    .DESCRIPTION
        The file name is evaluated first (Profile_<user>.vhdx), then the parent
        folder in both layouts supported by FSLogix: <SID>_<user> and
        <user>_<SID>.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string] $Path
    )

    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($Path)
    if ($baseName -match '^(?:Profile|ODFC)[_\-](?<user>.+)$') {
        return $Matches['user']
    }

    $folderName = Split-Path -Path (Split-Path -Path $Path -Parent) -Leaf
    $sidPattern = 'S-\d-\d+(?:-\d+)+'

    if ($folderName -match "^$sidPattern[_\-](?<user>.+)$") { return $Matches['user'] }
    if ($folderName -match "^(?<user>.+?)[_\-]$sidPattern$") { return $Matches['user'] }

    $folderName
}
