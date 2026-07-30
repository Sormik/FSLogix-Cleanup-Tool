#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

<#
    Tests fuer die plattformunabhaengige Logik des Moduls: Regelableitung aus
    der Redirections.xml, Platzhalteraufloesung, Pfadvergleiche und - der
    wichtigste Teil - das Zusammenspiel von Exclude und Include beim Loeschen.

    Mount und Kompaktierung sind nicht abgedeckt: sie erfordern Windows,
    administrative Rechte und echte VHDX-Dateien. Dafuer existiert
    tests\Integration.Manual.ps1.
#>

# Auf Dateiebene definiert (nicht in BeforeAll): so steht die Hilfsfunktion
# sowohl in der Discovery- als auch in der Run-Phase von Pester 5 bereit.
function New-TestProfile {
    <#
        Baut ein Profilverzeichnis nach, wie es im gemounteten Container unter
        \Profile liegt, und liefert ein passendes MountedContainer-Objekt.
    #>
    param([string] $Name = 'profile')

    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('fsltest_{0}_{1}' -f $Name, [guid]::NewGuid().ToString('N').Substring(0, 8))
    $profileRoot = Join-Path $root 'Profile'

    $files = [ordered]@{
        'NTUSER.DAT'                                               = 'registry'
        'AppData/Local/Temp/alt.tmp'                               = 'x' * 2048
        'AppData/Local/Temp/sub/tief.tmp'                          = 'y' * 1024
        'AppData/Local/CrashDumps/app.dmp'                         = 'z' * 4096
        'AppData/Local/MeineAnwendung/daten.bin'                   = 'a' * 512
        'AppData/Local/MeineAnwendung/config/settings.json'        = '{}'
        'AppData/Local/MeineAnwendung/config/nested/tief.json'     = '{}'
        'AppData/Local/Google/Chrome/User Data/Default/Cache/c1'   = 'c' * 4096
        'AppData/Local/Google/Chrome/User Data/Profile 1/Cache/c2' = 'c' * 2048
        'AppData/Local/Google/Chrome/User Data/Default/Bookmarks'  = 'wichtig'
        'Documents/bericht.docx'                                   = 'd' * 1024
    }

    foreach ($relative in $files.Keys) {
        $full = Join-Path $profileRoot ($relative -replace '/', [System.IO.Path]::DirectorySeparatorChar)
        $null = New-Item -Path (Split-Path $full -Parent) -ItemType Directory -Force
        Set-Content -LiteralPath $full -Value $files[$relative] -NoNewline
    }

    [PSCustomObject]@{
        PSTypeName      = 'FSLogix.MountedContainer'
        Path            = Join-Path $root 'Profile_test.vhdx'
        MountPath       = $root
        ProfileRoot     = $profileRoot
        DiskNumber      = 99
        PartitionNumber = 2
        StorageType     = 'VHDX'
        ReadOnly        = $false
        VolumeSizeBytes = 1GB
        FreeSpaceBytes  = 512MB
        FileSystem      = 'NTFS'
    }
}

function Get-TestPath {
    <# Pfad innerhalb des Testprofils, plattformgerecht zusammengesetzt. #>
    param($Mount, [string] $Relative)
    Join-Path $Mount.ProfileRoot ($Relative -replace '/', [System.IO.Path]::DirectorySeparatorChar)
}

BeforeAll {
    $script:ModuleRoot = Split-Path -Path $PSScriptRoot -Parent
    Import-Module (Join-Path $script:ModuleRoot 'FSLogixCleanup/FSLogixCleanup.psd1') -Force

    # Zugriff auf die modulinternen Hilfsfunktionen fuer die Tests.
    $script:Module = Get-Module FSLogixCleanup
}

Describe 'Import-FslRedirection' {

    BeforeAll {
        $script:XmlPath = Join-Path ([System.IO.Path]::GetTempPath()) ('redir_{0}.xml' -f [guid]::NewGuid().ToString('N'))
    }

    AfterEach {
        if (Test-Path -LiteralPath $script:XmlPath) { Remove-Item -LiteralPath $script:XmlPath -Force }
    }

    It 'leitet aus Excludes Remove-Regeln ab' {
        @'
<?xml version="1.0" encoding="UTF-8"?>
<FrxProfileFolderRedirection ExcludeCommonFolders="0">
  <Excludes>
    <Exclude Copy="0">AppData\Local\Temp</Exclude>
    <Exclude Copy="1">AppData\Local\CrashDumps</Exclude>
  </Excludes>
  <Includes />
</FrxProfileFolderRedirection>
'@ | Set-Content -LiteralPath $script:XmlPath -Encoding UTF8

        $result = Import-FslRedirection -Path $script:XmlPath

        $result.Rules.Count | Should -Be 2
        $result.Rules[0].RelativePath | Should -Be 'AppData\Local\Temp'
        $result.Rules[0].Action | Should -Be 'Remove'
        $result.Rules[0].Source | Should -Be 'Exclude'
        $result.Rules[1].Copy | Should -Be 1
    }

    It 'leitet aus Includes Keep-Regeln ab' {
        @'
<?xml version="1.0" encoding="UTF-8"?>
<FrxProfileFolderRedirection>
  <Excludes>
    <Exclude>AppData\Local\App</Exclude>
  </Excludes>
  <Includes>
    <Include>AppData\Local\App\config</Include>
  </Includes>
</FrxProfileFolderRedirection>
'@ | Set-Content -LiteralPath $script:XmlPath -Encoding UTF8

        $result = Import-FslRedirection -Path $script:XmlPath
        $keep = @($result.Rules | Where-Object Action -eq 'Keep')

        $keep.Count | Should -Be 1
        $keep[0].RelativePath | Should -Be 'AppData\Local\App\config'
    }

    It 'wertet ExcludeCommonFolders als Bitmaske aus' {
        # 4 = Documents, 32 = Pictures, 64 = Videos
        @'
<?xml version="1.0" encoding="UTF-8"?>
<FrxProfileFolderRedirection ExcludeCommonFolders="100">
  <Excludes />
  <Includes />
</FrxProfileFolderRedirection>
'@ | Set-Content -LiteralPath $script:XmlPath -Encoding UTF8

        $result = Import-FslRedirection -Path $script:XmlPath

        $result.ExcludeCommonFolders | Should -Be 100
        $result.CommonFolders | Should -Be @('Documents', 'Pictures', 'Videos')
    }

    It 'meldet Known Folders standardmaessig nur, statt sie zu loeschen' {
        @'
<?xml version="1.0" encoding="UTF-8"?>
<FrxProfileFolderRedirection ExcludeCommonFolders="4">
  <Excludes />
  <Includes />
</FrxProfileFolderRedirection>
'@ | Set-Content -LiteralPath $script:XmlPath -Encoding UTF8

        (Import-FslRedirection -Path $script:XmlPath).Rules[0].Action |
            Should -Be 'Report'

        (Import-FslRedirection -Path $script:XmlPath -IncludeCommonFolders).Rules[0].Action |
            Should -Be 'Remove'
    }

    It 'wirft bei fehlendem Wurzelelement' {
        '<?xml version="1.0"?><Falsch />' | Set-Content -LiteralPath $script:XmlPath -Encoding UTF8
        { Import-FslRedirection -Path $script:XmlPath } | Should -Throw '*FrxProfileFolderRedirection*'
    }

    It 'wirft bei nicht vorhandener Datei' {
        { Import-FslRedirection -Path 'X:\gibtsnicht\Redirections.xml' } | Should -Throw '*nicht gefunden*'
    }
}

Describe 'Import-FslCleanupRule' {

    It 'laedt die mitgelieferten Standardregeln' {
        $rulesFile = Join-Path $script:ModuleRoot (Join-Path 'FSLogixCleanup' (Join-Path 'Config' 'DefaultCleanupRules.json'))
        $result = Import-FslCleanupRule -Path $rulesFile

        $result.Rules.Count | Should -BeGreaterThan 10
        $result.Rules | ForEach-Object { $_.RelativePath | Should -Not -BeNullOrEmpty }
    }

    It 'filtert nach Kategorie' {
        $rulesFile = Join-Path $script:ModuleRoot (Join-Path 'FSLogixCleanup' (Join-Path 'Config' 'DefaultCleanupRules.json'))
        $result = Import-FslCleanupRule -Path $rulesFile -Category 'Teams'

        $result.Rules.Count | Should -BeGreaterThan 0
        $result.Rules | ForEach-Object { $_.Category | Should -Be 'Teams' }
    }

    It 'kommt mit fehlenden optionalen Feldern zurecht' {
        $file = Join-Path ([System.IO.Path]::GetTempPath()) ('rules_{0}.json' -f [guid]::NewGuid().ToString('N'))
        '{ "Rules": [ { "Path": "AppData\\Local\\Nur" } ] }' | Set-Content -LiteralPath $file -Encoding UTF8

        try {
            $result = Import-FslCleanupRule -Path $file
            $result.Rules[0].Action | Should -Be 'Remove'
            $result.Rules[0].ContentOnly | Should -BeFalse
            $result.Rules[0].MinimumAgeDays | Should -Be 0
        } finally {
            Remove-Item -LiteralPath $file -Force
        }
    }
}

Describe 'ConvertTo-FslWildcardRegex' {

    It 'behandelt * innerhalb einer Pfadkomponente' {
        $regex = & $script:Module { ConvertTo-FslWildcardRegex -Pattern 'User Data\*\Cache' }

        'User Data\Default\Cache'   | Should -Match $regex
        'User Data\Profile 1\Cache' | Should -Match $regex
        'User Data\a\b\Cache'       | Should -Not -Match $regex
    }

    It 'laesst ** Verzeichnisgrenzen ueberschreiten' {
        $regex = & $script:Module { ConvertTo-FslWildcardRegex -Pattern 'AppData\**\Cache' }

        'AppData\Local\Cache'         | Should -Match $regex
        'AppData\Local\Firma\Cache'   | Should -Match $regex
    }

    It 'maskiert Regex-Sonderzeichen im Literalteil' {
        $regex = & $script:Module { ConvertTo-FslWildcardRegex -Pattern 'AppData\Local\App (x86)' }

        'AppData\Local\App (x86)' | Should -Match $regex
        'AppData\Local\App x86'   | Should -Not -Match $regex
    }

    It 'erkennt Platzhalter' {
        & $script:Module { Test-FslContainsWildcard -Pattern 'a\*\b' } | Should -BeTrue
        & $script:Module { Test-FslContainsWildcard -Pattern 'a\b' }   | Should -BeFalse
    }
}

Describe 'Pfadvergleiche' {

    It 'erkennt echte Unterpfade' {
        & $script:Module { Test-FslPathIsUnder -ChildPath 'C:\Daten\Unter' -ParentPath 'C:\Daten' } | Should -BeTrue
    }

    It 'faellt nicht auf Praefix-Treffer herein' {
        & $script:Module { Test-FslPathIsUnder -ChildPath 'C:\Datenbank' -ParentPath 'C:\Daten' } | Should -BeFalse
    }

    It 'unterscheidet Selbstbezug ueber -IncludeSelf' {
        & $script:Module { Test-FslPathIsUnder -ChildPath 'C:\Daten' -ParentPath 'C:\Daten' } | Should -BeFalse
        & $script:Module { Test-FslPathIsUnder -ChildPath 'C:\Daten' -ParentPath 'C:\Daten' -IncludeSelf } | Should -BeTrue
    }

    It 'formatiert Byte-Angaben lesbar' {
        # Das Dezimaltrennzeichen haengt vom Gebietsschema ab, daher -Match.
        & $script:Module { Format-FslByteSize -Bytes 512 }        | Should -Be '512 B'
        & $script:Module { Format-FslByteSize -Bytes 1536 }       | Should -Match '^1[.,]5 KB$'
        & $script:Module { Format-FslByteSize -Bytes 1073741824 } | Should -Match '^1([.,]0+)? GB$'
        & $script:Module { Format-FslByteSize -Bytes $null }      | Should -Be 'n/a'
    }
}

Describe 'Clear-FslContainer' {

    BeforeEach {
        $script:Mount = New-TestProfile
    }

    AfterEach {
        if ($script:Mount -and (Test-Path -LiteralPath $script:Mount.MountPath)) {
            Remove-Item -LiteralPath $script:Mount.MountPath -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'loescht einen ausgeschlossenen Ordner vollstaendig' {
        $rules = @([PSCustomObject]@{ RelativePath = 'AppData\Local\CrashDumps'; Action = 'Remove'; Source = 'Exclude' })

        $result = Clear-FslContainer -MountedContainer $script:Mount -Rule $rules -Confirm:$false

        Get-TestPath $script:Mount 'AppData/Local/CrashDumps' | Should -Not -Exist
        $result.BytesFreed | Should -Be 4096
        $result.FilesDeleted | Should -Be 1
    }

    It 'schuetzt Include-Pfade innerhalb eines Exclude-Baums' {
        $rules = @(
            [PSCustomObject]@{ RelativePath = 'AppData\Local\MeineAnwendung';        Action = 'Remove'; Source = 'Exclude' }
            [PSCustomObject]@{ RelativePath = 'AppData\Local\MeineAnwendung\config'; Action = 'Keep';   Source = 'Include' }
        )

        $null = Clear-FslContainer -MountedContainer $script:Mount -Rule $rules -Confirm:$false

        $appRoot = Get-TestPath $script:Mount 'AppData/Local/MeineAnwendung'
        Join-Path $appRoot 'daten.bin'              | Should -Not -Exist
        Join-Path $appRoot (Join-Path 'config' 'settings.json')   | Should -Exist
        Join-Path $appRoot (Join-Path 'config' (Join-Path 'nested' 'tief.json')) | Should -Exist
    }

    It 'schuetzt NTUSER.DAT auch gegen eine explizite Loeschregel' {
        $rules = @([PSCustomObject]@{ RelativePath = 'NTUSER.DAT'; Action = 'Remove'; Source = 'Exclude' })

        $null = Clear-FslContainer -MountedContainer $script:Mount -Rule $rules -Confirm:$false

        Get-TestPath $script:Mount 'NTUSER.DAT' | Should -Exist
    }

    It 'loescht den Profilstamm niemals' {
        $rules = @([PSCustomObject]@{ RelativePath = '.'; Action = 'Remove'; Source = 'Exclude' })

        $null = Clear-FslContainer -MountedContainer $script:Mount -Rule $rules -Confirm:$false

        $script:Mount.ProfileRoot | Should -Exist
        Get-TestPath $script:Mount 'NTUSER.DAT' | Should -Exist
    }

    It 'verwirft Regeln, die aus dem Profilstamm ausbrechen' {
        $rules = @([PSCustomObject]@{ RelativePath = '..\..\ausserhalb'; Action = 'Remove'; Source = 'Exclude' })

        $result = Clear-FslContainer -MountedContainer $script:Mount -Rule $rules -Confirm:$false -WarningAction SilentlyContinue

        $result.BytesFreed | Should -Be 0
    }

    It 'loest Platzhalter ueber mehrere Chrome-Profile auf' {
        $rules = @([PSCustomObject]@{
            RelativePath = 'AppData\Local\Google\Chrome\User Data\*\Cache'
            Action       = 'Remove'
            Source       = 'CleanupRule'
        })

        $result = Clear-FslContainer -MountedContainer $script:Mount -Rule $rules -Confirm:$false

        $userData = Get-TestPath $script:Mount 'AppData/Local/Google/Chrome/User Data'
        Join-Path $userData (Join-Path 'Default' 'Cache')    | Should -Not -Exist
        Join-Path $userData (Join-Path 'Profile 1' 'Cache')  | Should -Not -Exist
        Join-Path $userData (Join-Path 'Default' 'Bookmarks') | Should -Exist
        $result.BytesFreed | Should -Be 6144
    }

    It 'behaelt bei ContentOnly den Ordner selbst' {
        $rules = @([PSCustomObject]@{
            RelativePath = 'AppData\Local\Temp'
            Action       = 'Remove'
            Source       = 'CleanupRule'
            ContentOnly  = $true
        })

        $null = Clear-FslContainer -MountedContainer $script:Mount -Rule $rules -Confirm:$false

        $temp = Get-TestPath $script:Mount 'AppData/Local/Temp'
        $temp | Should -Exist
        (Get-ChildItem -LiteralPath $temp -Recurse -Force).Count | Should -Be 0
    }

    It 'loescht im ReportOnly-Modus nichts, meldet aber das Potenzial' {
        $rules = @([PSCustomObject]@{ RelativePath = 'AppData\Local\CrashDumps'; Action = 'Remove'; Source = 'Exclude' })

        $result = Clear-FslContainer -MountedContainer $script:Mount -Rule $rules -ReportOnly

        Get-TestPath $script:Mount 'AppData/Local/CrashDumps/app.dmp' | Should -Exist
        $result.BytesFreed | Should -Be 4096
        $result.Details[0].Action | Should -Be 'WouldRemove'
    }

    It 'respektiert -MinimumFileAgeDays' {
        $temp = Get-TestPath $script:Mount 'AppData/Local/Temp'
        $oldFile = Join-Path $temp 'alt.tmp'
        (Get-Item -LiteralPath $oldFile).LastWriteTime = (Get-Date).AddDays(-30)

        $rules = @([PSCustomObject]@{
            RelativePath = 'AppData\Local\Temp'
            Action       = 'Remove'
            Source       = 'CleanupRule'
            ContentOnly  = $true
        })

        $null = Clear-FslContainer -MountedContainer $script:Mount -Rule $rules -MinimumFileAgeDays 7 -Confirm:$false

        $oldFile                        | Should -Not -Exist
        Join-Path $temp (Join-Path 'sub' 'tief.tmp')  | Should -Exist -Because 'die Datei ist frisch'
    }

    It 'vermisst Report-Regeln, ohne sie zu loeschen' {
        $rules = @([PSCustomObject]@{ RelativePath = 'Documents'; Action = 'Report'; Source = 'CommonFolder' })

        $result = Clear-FslContainer -MountedContainer $script:Mount -Rule $rules -Confirm:$false

        Get-TestPath $script:Mount 'Documents/bericht.docx' | Should -Exist
        $result.BytesFreed | Should -Be 0
        $result.Details[0].Action | Should -Be 'Reported'
        $result.Details[0].Bytes  | Should -Be 1024
    }

    It 'verweigert die Bereinigung auf einem schreibgeschuetzten Mount' {
        $readOnlyMount = $script:Mount.PSObject.Copy()
        $readOnlyMount.ReadOnly = $true
        $rules = @([PSCustomObject]@{ RelativePath = 'AppData\Local\Temp'; Action = 'Remove'; Source = 'Exclude' })

        { Clear-FslContainer -MountedContainer $readOnlyMount -Rule $rules -Confirm:$false } |
            Should -Throw '*schreibgeschuetzt*'
    }
}

Describe 'Get-FslContainer' {

    BeforeAll {
        $script:ShareRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('fslshare_{0}' -f [guid]::NewGuid().ToString('N').Substring(0, 8))
        $userDirectory = Join-Path $script:ShareRoot 'S-1-5-21-1111111111-2222222222-3333333333-1001_jdoe'
        $null = New-Item -Path $userDirectory -ItemType Directory -Force

        Set-Content -LiteralPath (Join-Path $userDirectory 'Profile_jdoe.vhdx') -Value ('x' * 4096) -NoNewline
        Set-Content -LiteralPath (Join-Path $userDirectory 'ODFC_jdoe.vhdx')    -Value ('y' * 2048) -NoNewline
        Set-Content -LiteralPath (Join-Path $userDirectory 'notizen.txt')       -Value 'kein Container'
    }

    AfterAll {
        if (Test-Path -LiteralPath $script:ShareRoot) {
            Remove-Item -LiteralPath $script:ShareRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'findet beide Containertypen' {
        $containers = @(Get-FslContainer -Path $script:ShareRoot)
        $containers.Count | Should -Be 2
    }

    It 'filtert nach Containertyp' {
        $containers = @(Get-FslContainer -Path $script:ShareRoot -ContainerType Profile)
        $containers.Count | Should -Be 1
        $containers[0].ContainerType | Should -Be 'Profile'
    }

    It 'leitet den Benutzernamen aus dem Dateinamen ab' {
        (Get-FslContainer -Path $script:ShareRoot -ContainerType Profile).UserName | Should -Be 'jdoe'
    }

    It 'ignoriert Dateien ohne VHD/VHDX-Endung' {
        @(Get-FslContainer -Path $script:ShareRoot).Name | Should -Not -Contain 'notizen.txt'
    }

    It 'beachtet -MinimumSizeMB' {
        @(Get-FslContainer -Path $script:ShareRoot -MinimumSizeMB 1).Count | Should -Be 0
    }
}
