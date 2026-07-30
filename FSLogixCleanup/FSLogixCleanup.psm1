#Requires -Version 5.1

# Version 1.0 rather than Latest: it catches uninitialised variables but still
# allows access to optional fields of JSON/XML objects that may legitimately be
# missing depending on the configuration file.
Set-StrictMode -Version 1.0

# Module root, used to locate Config\DefaultCleanupRules.json and the manifest.
$script:FslModuleRoot = $PSScriptRoot

# Target of the current run's log file (see Start-FslLogFile).
$script:FslLogFile = $null

$privateFiles = @(Get-ChildItem -Path (Join-Path $PSScriptRoot 'Private') -Filter '*.ps1' -ErrorAction SilentlyContinue)
$publicFiles  = @(Get-ChildItem -Path (Join-Path $PSScriptRoot 'Public')  -Filter '*.ps1' -ErrorAction SilentlyContinue)

foreach ($file in ($privateFiles + $publicFiles)) {
    try {
        . $file.FullName
    } catch {
        throw "Failed to load module file '$($file.Name)': $($_.Exception.Message)"
    }
}

# Export only the public contract. Helpers such as Resolve-FslRulePath or
# Invoke-FslDiskPartCompact stay internal to the module.
Export-ModuleMember -Function @(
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
