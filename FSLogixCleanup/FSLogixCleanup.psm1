#Requires -Version 5.1

# Version 1.0 statt Latest: sie faengt nicht initialisierte Variablen ab, laesst
# aber den Zugriff auf optionale Felder aus JSON-/XML-Objekten zu, die je nach
# Konfigurationsdatei fehlen duerfen.
Set-StrictMode -Version 1.0

# Modulwurzel fuer den Zugriff auf Config\DefaultCleanupRules.json.
$script:FslModuleRoot = $PSScriptRoot

# Ziel der Logdatei des aktuellen Laufs (siehe Start-FslLogFile).
$script:FslLogFile = $null

$privateFiles = @(Get-ChildItem -Path (Join-Path $PSScriptRoot 'Private') -Filter '*.ps1' -ErrorAction SilentlyContinue)
$publicFiles  = @(Get-ChildItem -Path (Join-Path $PSScriptRoot 'Public')  -Filter '*.ps1' -ErrorAction SilentlyContinue)

foreach ($file in ($privateFiles + $publicFiles)) {
    try {
        . $file.FullName
    } catch {
        throw "Modulfunktion '$($file.Name)' konnte nicht geladen werden: $($_.Exception.Message)"
    }
}

# Nur die Cmdlets des oeffentlichen Vertrags exportieren. Hilfsfunktionen wie
# Resolve-FslRulePath oder Invoke-FslDiskPartCompact bleiben modulintern.
Export-ModuleMember -Function @(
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
