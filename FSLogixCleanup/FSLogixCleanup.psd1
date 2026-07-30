@{
    RootModule        = 'FSLogixCleanup.psm1'
    ModuleVersion     = '1.0.0'
    GUID              = '8f3c1a52-7d64-4b0e-9c21-2a6f5e8d4b17'
    Author            = 'Sormik'
    CompanyName       = 'Sormik'
    Copyright         = '(c) 2026 Sormik. MIT-Lizenz.'

    Description       = 'Bereinigt FSLogix Profile Container anhand der Redirections.xml und gibt den belegten Speicherplatz der VHD/VHDX durch Disk Compaction wieder frei.'

    PowerShellVersion = '5.1'

    # Storage (Mount-DiskImage, Get-Partition, Optimize-Volume) gehoert zum
    # Windows-Grundbestand. Hyper-V (Optimize-VHD) ist optional - ohne das
    # Modul greift der diskpart-Fallback. Deshalb hier bewusst keine harte
    # Abhaengigkeit auf Hyper-V.
    RequiredModules   = @()

    FunctionsToExport = @(
        'Invoke-FslCleanup'
        'Get-FslContainer'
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
            Tags         = @('FSLogix', 'VHDX', 'ProfileContainer', 'AVD', 'Cleanup', 'Compaction', 'Windows')
            LicenseUri   = 'https://github.com/Sormik/FSLogix-Cleanup-Tool/blob/main/LICENSE'
            ProjectUri   = 'https://github.com/Sormik/FSLogix-Cleanup-Tool'
            ReleaseNotes = @'
1.0.0
- Erstversion: Container-Erkennung, Mount ueber Verzeichnis-Mountpoint,
  Regelableitung aus Redirections.xml (Excludes/Includes/ExcludeCommonFolders),
  optionale JSON-Regeln fuer bekannte Cache-Pfade, Retrim und Kompaktierung
  ueber Optimize-VHD mit diskpart-Fallback, CSV-/JSON-Report.
'@
        }
    }
}
