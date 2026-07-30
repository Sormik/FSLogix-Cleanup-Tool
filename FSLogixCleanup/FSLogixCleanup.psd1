@{
    RootModule        = 'FSLogixCleanup.psm1'
    ModuleVersion     = '1.2.0'
    GUID              = '8f3c1a52-7d64-4b0e-9c21-2a6f5e8d4b17'
    Author            = 'Sormik'
    CompanyName       = 'Sormik'
    Copyright         = '(c) 2026 Sormik. MIT license.'

    Description       = 'Cleans FSLogix profile containers based on Redirections.xml and reclaims the allocated space of the VHD/VHDX through disk compaction. Includes a Windows Forms interface for selecting containers.'

    PowerShellVersion = '5.1'

    # Storage (Mount-DiskImage, Get-Partition, Optimize-Volume) ships with
    # Windows. Hyper-V (Optimize-VHD) is optional - without it the diskpart
    # fallback takes over. Hence no hard dependency on Hyper-V here.
    RequiredModules   = @()

    FunctionsToExport = @(
        'Invoke-FslCleanup'
        'Show-FslCleanupGui'
        'Get-FslContainer'
    'Get-FslCleanupTotal'
        'Import-FslRedirection'
        'Import-FslCleanupRule'
        'Mount-FslContainer'
        'Dismount-FslContainer'
        'Clear-FslContainer'
        'Optimize-FslContainer'
        'Test-FslPrerequisite'
        'Test-FslContainerLocked'
    )
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()

    PrivateData = @{
        PSData = @{
            Tags         = @('FSLogix', 'VHDX', 'ProfileContainer', 'AVD', 'Cleanup', 'Compaction', 'Windows', 'GUI')
            LicenseUri   = 'https://github.com/Sormik/FSLogix-Cleanup-Tool/blob/main/LICENSE'
            ProjectUri   = 'https://github.com/Sormik/FSLogix-Cleanup-Tool'
            ReleaseNotes = @'
1.2.0
- Runs now report the totals across all containers in GB: console, log file and
  the GUI status strip. New Get-FslCleanupTotal aggregates the per-container
  results, reporting both data deleted inside the containers and space actually
  reclaimed on storage.
- Container list in the GUI is sortable by every column (size and date sort on
  their real values, not the formatted text) and opens with the largest first.
- Office containers can be hidden with a switch; read-write differencing disks
  (RW.vhdx, RW_*.vhdx, *_RW.vhdx) are now recognised as ContainerType 'RW' and
  hidden by default.
- Invoke-FslCleanup skips RW differencing disks unless -IncludeDifferencingDisk
  is given: they are child disks and compacting them offline is unsupported.

1.1.0
- Added Show-FslCleanupGui: Windows Forms interface to browse for the container
  location and the Redirections.xml, pick containers from a scanned list and
  follow the run in a live log. Work happens in a background runspace, so the
  window stays responsive and runs can be cancelled between containers.
- Compaction now runs twice per container by default (-CompactPassCount),
  stopping early once a pass reclaims nothing.
- Added -AppendLog so several invocations can share one log file.
- All code, messages and documentation are now in English.

1.0.0
- Initial version: container discovery, mounting via directory mount point,
  rule derivation from Redirections.xml (excludes/includes/ExcludeCommonFolders),
  optional JSON rules for well-known cache paths, retrim and compaction through
  Optimize-VHD with a diskpart fallback, CSV/JSON reporting.
'@
        }
    }
}
