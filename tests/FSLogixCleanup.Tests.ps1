#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

<#
    Tests for the platform independent logic of the module: rule derivation
    from Redirections.xml, wildcard resolution, path comparison and - most
    importantly - the interplay of Exclude and Include during deletion.

    Mounting and compaction are not covered here: they need Windows,
    administrative rights and real VHDX files. See tests/Integration.Manual.ps1
    for those.
#>

# Defined at file level (not inside BeforeAll) so the helper is available in
# both the discovery and the run phase of Pester 5.
function New-TestProfile {
    <#
        Recreates a profile directory as it exists under \Profile inside a
        mounted container and returns a matching MountedContainer object.
    #>
    param([string] $Name = 'profile')

    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('fsltest_{0}_{1}' -f $Name, [guid]::NewGuid().ToString('N').Substring(0, 8))
    $profileRoot = Join-Path $root 'Profile'

    $files = [ordered]@{
        'NTUSER.DAT'                                               = 'registry'
        'AppData/Local/Temp/old.tmp'                               = 'x' * 2048
        'AppData/Local/Temp/sub/deep.tmp'                          = 'y' * 1024
        'AppData/Local/CrashDumps/app.dmp'                         = 'z' * 4096
        'AppData/Local/MyApplication/data.bin'                     = 'a' * 512
        'AppData/Local/MyApplication/config/settings.json'         = '{}'
        'AppData/Local/MyApplication/config/nested/deep.json'      = '{}'
        'AppData/Local/Google/Chrome/User Data/Default/Cache/c1'   = 'c' * 4096
        'AppData/Local/Google/Chrome/User Data/Profile 1/Cache/c2' = 'c' * 2048
        'AppData/Local/Google/Chrome/User Data/Default/Bookmarks'  = 'important'
        'Documents/report.docx'                                    = 'd' * 1024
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
    <# Builds a path inside the test profile using the platform separator. #>
    param($Mount, [string] $Relative)
    Join-Path $Mount.ProfileRoot ($Relative -replace '/', [System.IO.Path]::DirectorySeparatorChar)
}

function New-TestSummary {
    <# Minimal FSLogix.CleanupSummary stand-in for the aggregation tests. #>
    param(
        [string] $Name,
        [long] $SizeBefore,
        [long] $SizeAfter,
        [long] $Deleted,
        [long] $Files,
        [string] $Status = 'Completed'
    )

    [PSCustomObject]@{
        PSTypeName      = 'FSLogix.CleanupSummary'
        Container       = $Name
        SizeBeforeBytes = $SizeBefore
        SizeAfterBytes  = $SizeAfter
        BytesDeleted    = $Deleted
        FilesDeleted    = $Files
        Status          = $Status
    }
}

BeforeAll {
    $script:ModuleRoot = Split-Path -Path $PSScriptRoot -Parent
    Import-Module (Join-Path $script:ModuleRoot 'FSLogixCleanup/FSLogixCleanup.psd1') -Force

    # Access to the module-internal helpers for testing.
    $script:Module = Get-Module FSLogixCleanup
}

Describe 'Import-FslRedirection' {

    BeforeAll {
        $script:XmlPath = Join-Path ([System.IO.Path]::GetTempPath()) ('redir_{0}.xml' -f [guid]::NewGuid().ToString('N'))
    }

    AfterEach {
        if (Test-Path -LiteralPath $script:XmlPath) { Remove-Item -LiteralPath $script:XmlPath -Force }
    }

    It 'derives Remove rules from excludes' {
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

    It 'derives Keep rules from includes' {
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

    It 'evaluates ExcludeCommonFolders as a bit mask' {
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

    It 'only reports known folders by default instead of deleting them' {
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

    It 'throws when the root element is missing' {
        '<?xml version="1.0"?><Wrong />' | Set-Content -LiteralPath $script:XmlPath -Encoding UTF8
        { Import-FslRedirection -Path $script:XmlPath } | Should -Throw '*FrxProfileFolderRedirection*'
    }

    It 'throws when the file does not exist' {
        { Import-FslRedirection -Path 'X:\nowhere\Redirections.xml' } | Should -Throw '*not found*'
    }
}

Describe 'Import-FslCleanupRule' {

    It 'loads the bundled default rules' {
        $rulesFile = Join-Path $script:ModuleRoot (Join-Path 'FSLogixCleanup' (Join-Path 'Config' 'DefaultCleanupRules.json'))
        $result = Import-FslCleanupRule -Path $rulesFile

        $result.Rules.Count | Should -BeGreaterThan 10
        $result.Rules | ForEach-Object { $_.RelativePath | Should -Not -BeNullOrEmpty }
    }

    It 'filters by category' {
        $rulesFile = Join-Path $script:ModuleRoot (Join-Path 'FSLogixCleanup' (Join-Path 'Config' 'DefaultCleanupRules.json'))
        $result = Import-FslCleanupRule -Path $rulesFile -Category 'Teams'

        $result.Rules.Count | Should -BeGreaterThan 0
        $result.Rules | ForEach-Object { $_.Category | Should -Be 'Teams' }
    }

    It 'copes with missing optional fields' {
        $file = Join-Path ([System.IO.Path]::GetTempPath()) ('rules_{0}.json' -f [guid]::NewGuid().ToString('N'))
        '{ "Rules": [ { "Path": "AppData\\Local\\Only" } ] }' | Set-Content -LiteralPath $file -Encoding UTF8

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

    It 'keeps * within a single path component' {
        $regex = & $script:Module { ConvertTo-FslWildcardRegex -Pattern 'User Data\*\Cache' }

        'User Data\Default\Cache'   | Should -Match $regex
        'User Data\Profile 1\Cache' | Should -Match $regex
        'User Data\a\b\Cache'       | Should -Not -Match $regex
    }

    It 'lets ** cross directory boundaries' {
        $regex = & $script:Module { ConvertTo-FslWildcardRegex -Pattern 'AppData\**\Cache' }

        'AppData\Local\Cache'       | Should -Match $regex
        'AppData\Local\Corp\Cache'  | Should -Match $regex
    }

    It 'escapes regex metacharacters in the literal part' {
        $regex = & $script:Module { ConvertTo-FslWildcardRegex -Pattern 'AppData\Local\App (x86)' }

        'AppData\Local\App (x86)' | Should -Match $regex
        'AppData\Local\App x86'   | Should -Not -Match $regex
    }

    It 'detects wildcards' {
        & $script:Module { Test-FslContainsWildcard -Pattern 'a\*\b' } | Should -BeTrue
        & $script:Module { Test-FslContainsWildcard -Pattern 'a\b' }   | Should -BeFalse
    }
}

Describe 'Path comparison' {

    It 'recognises genuine subpaths' {
        & $script:Module { Test-FslPathIsUnder -ChildPath 'C:\Data\Sub' -ParentPath 'C:\Data' } | Should -BeTrue
    }

    It 'does not fall for prefix matches' {
        & $script:Module { Test-FslPathIsUnder -ChildPath 'C:\Database' -ParentPath 'C:\Data' } | Should -BeFalse
    }

    It 'distinguishes self-reference via -IncludeSelf' {
        & $script:Module { Test-FslPathIsUnder -ChildPath 'C:\Data' -ParentPath 'C:\Data' } | Should -BeFalse
        & $script:Module { Test-FslPathIsUnder -ChildPath 'C:\Data' -ParentPath 'C:\Data' -IncludeSelf } | Should -BeTrue
    }

    It 'formats byte sizes readably' {
        # The decimal separator depends on the locale, hence -Match.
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

    It 'deletes an excluded folder completely' {
        $rules = @([PSCustomObject]@{ RelativePath = 'AppData\Local\CrashDumps'; Action = 'Remove'; Source = 'Exclude' })

        $result = Clear-FslContainer -MountedContainer $script:Mount -Rule $rules -Confirm:$false

        Get-TestPath $script:Mount 'AppData/Local/CrashDumps' | Should -Not -Exist
        $result.BytesFreed | Should -Be 4096
        $result.FilesDeleted | Should -Be 1
    }

    It 'protects include paths inside an exclude tree' {
        $rules = @(
            [PSCustomObject]@{ RelativePath = 'AppData\Local\MyApplication';        Action = 'Remove'; Source = 'Exclude' }
            [PSCustomObject]@{ RelativePath = 'AppData\Local\MyApplication\config'; Action = 'Keep';   Source = 'Include' }
        )

        $null = Clear-FslContainer -MountedContainer $script:Mount -Rule $rules -Confirm:$false

        $appRoot = Get-TestPath $script:Mount 'AppData/Local/MyApplication'
        Join-Path $appRoot 'data.bin'                                          | Should -Not -Exist
        Join-Path $appRoot (Join-Path 'config' 'settings.json')                | Should -Exist
        Join-Path $appRoot (Join-Path 'config' (Join-Path 'nested' 'deep.json')) | Should -Exist
    }

    It 'protects NTUSER.DAT even against an explicit delete rule' {
        $rules = @([PSCustomObject]@{ RelativePath = 'NTUSER.DAT'; Action = 'Remove'; Source = 'Exclude' })

        $null = Clear-FslContainer -MountedContainer $script:Mount -Rule $rules -Confirm:$false

        Get-TestPath $script:Mount 'NTUSER.DAT' | Should -Exist
    }

    It 'never deletes the profile root' {
        $rules = @([PSCustomObject]@{ RelativePath = '.'; Action = 'Remove'; Source = 'Exclude' })

        $null = Clear-FslContainer -MountedContainer $script:Mount -Rule $rules -Confirm:$false

        $script:Mount.ProfileRoot | Should -Exist
        Get-TestPath $script:Mount 'NTUSER.DAT' | Should -Exist
    }

    It 'discards rules that escape the profile root' {
        $rules = @([PSCustomObject]@{ RelativePath = '..\..\outside'; Action = 'Remove'; Source = 'Exclude' })

        $result = Clear-FslContainer -MountedContainer $script:Mount -Rule $rules -Confirm:$false -WarningAction SilentlyContinue

        $result.BytesFreed | Should -Be 0
    }

    It 'resolves wildcards across multiple Chrome profiles' {
        $rules = @([PSCustomObject]@{
            RelativePath = 'AppData\Local\Google\Chrome\User Data\*\Cache'
            Action       = 'Remove'
            Source       = 'CleanupRule'
        })

        $result = Clear-FslContainer -MountedContainer $script:Mount -Rule $rules -Confirm:$false

        $userData = Get-TestPath $script:Mount 'AppData/Local/Google/Chrome/User Data'
        Join-Path $userData (Join-Path 'Default' 'Cache')     | Should -Not -Exist
        Join-Path $userData (Join-Path 'Profile 1' 'Cache')   | Should -Not -Exist
        Join-Path $userData (Join-Path 'Default' 'Bookmarks') | Should -Exist
        $result.BytesFreed | Should -Be 6144
    }

    It 'keeps the folder itself with ContentOnly' {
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

    It 'deletes nothing in report mode but reports the potential' {
        $rules = @([PSCustomObject]@{ RelativePath = 'AppData\Local\CrashDumps'; Action = 'Remove'; Source = 'Exclude' })

        $result = Clear-FslContainer -MountedContainer $script:Mount -Rule $rules -ReportOnly

        Get-TestPath $script:Mount 'AppData/Local/CrashDumps/app.dmp' | Should -Exist
        $result.BytesFreed | Should -Be 4096
        $result.Details[0].Action | Should -Be 'WouldRemove'
    }

    It 'honours -MinimumFileAgeDays' {
        $temp = Get-TestPath $script:Mount 'AppData/Local/Temp'
        $oldFile = Join-Path $temp 'old.tmp'
        (Get-Item -LiteralPath $oldFile).LastWriteTime = (Get-Date).AddDays(-30)

        $rules = @([PSCustomObject]@{
            RelativePath = 'AppData\Local\Temp'
            Action       = 'Remove'
            Source       = 'CleanupRule'
            ContentOnly  = $true
        })

        $null = Clear-FslContainer -MountedContainer $script:Mount -Rule $rules -MinimumFileAgeDays 7 -Confirm:$false

        $oldFile                                      | Should -Not -Exist
        Join-Path $temp (Join-Path 'sub' 'deep.tmp')  | Should -Exist -Because 'the file is recent'
    }

    It 'measures Report rules without deleting them' {
        $rules = @([PSCustomObject]@{ RelativePath = 'Documents'; Action = 'Report'; Source = 'CommonFolder' })

        $result = Clear-FslContainer -MountedContainer $script:Mount -Rule $rules -Confirm:$false

        Get-TestPath $script:Mount 'Documents/report.docx' | Should -Exist
        $result.BytesFreed | Should -Be 0
        $result.Details[0].Action | Should -Be 'Reported'
        $result.Details[0].Bytes  | Should -Be 1024
    }

    It 'refuses to clean a read-only mount' {
        $readOnlyMount = $script:Mount.PSObject.Copy()
        $readOnlyMount.ReadOnly = $true
        $rules = @([PSCustomObject]@{ RelativePath = 'AppData\Local\Temp'; Action = 'Remove'; Source = 'Exclude' })

        { Clear-FslContainer -MountedContainer $readOnlyMount -Rule $rules -Confirm:$false } |
            Should -Throw '*read-only*'
    }

    It 'deletes nothing with -WhatIf' {
        $rules = @([PSCustomObject]@{ RelativePath = 'AppData\Local\CrashDumps'; Action = 'Remove'; Source = 'Exclude' })

        $null = Clear-FslContainer -MountedContainer $script:Mount -Rule $rules -Confirm:$false -WhatIf

        Get-TestPath $script:Mount 'AppData/Local/CrashDumps/app.dmp' | Should -Exist
    }
}

Describe 'Get-FslCleanupTotal' {

    It 'sums deleted and reclaimed space across containers' {
        $total = Get-FslCleanupTotal -Summary @(
            (New-TestSummary -Name 'a' -SizeBefore 10GB -SizeAfter 6GB  -Deleted 5GB -Files 1000)
            (New-TestSummary -Name 'b' -SizeBefore 20GB -SizeAfter 12GB -Deleted 9GB -Files 2000)
            (New-TestSummary -Name 'c' -SizeBefore 2GB  -SizeAfter 2GB  -Deleted 0   -Files 0)
        )

        $total.ContainerCount     | Should -Be 3
        $total.DeletedGB          | Should -Be 14.0
        $total.SizeBeforeGB       | Should -Be 32.0
        $total.SizeAfterGB        | Should -Be 20.0
        $total.ReclaimedGB        | Should -Be 12.0
        $total.ReclaimedPercent   | Should -Be 37.5
        $total.FilesDeleted       | Should -Be 3000
        $total.AverageReclaimedGB | Should -Be 4.0
    }

    It 'returns zeros for an empty set instead of null' {
        $total = Get-FslCleanupTotal -Summary @()

        $total.ContainerCount   | Should -Be 0
        $total.DeletedGB        | Should -Be 0
        $total.ReclaimedGB      | Should -Be 0
        $total.ReclaimedPercent | Should -Be 0
    }

    It 'tolerates $null' {
        (Get-FslCleanupTotal -Summary $null).ContainerCount | Should -Be 0
    }

    It 'accepts pipeline input' {
        $total = @(
            (New-TestSummary -Name 'a' -SizeBefore 1GB -SizeAfter 1GB -Deleted 1GB -Files 5)
            (New-TestSummary -Name 'b' -SizeBefore 1GB -SizeAfter 1GB -Deleted 1GB -Files 5)
        ) | Get-FslCleanupTotal

        $total.ContainerCount | Should -Be 2
        $total.DeletedGB      | Should -Be 2.0
    }

    It 'counts both failure states as errors' {
        $total = Get-FslCleanupTotal -Summary @(
            (New-TestSummary -Name 'a' -SizeBefore 1GB -SizeAfter 1GB -Deleted 0   -Files 0 -Status 'Failed')
            (New-TestSummary -Name 'b' -SizeBefore 2GB -SizeAfter 1GB -Deleted 1GB -Files 9 -Status 'CompletedWithErrors')
            (New-TestSummary -Name 'c' -SizeBefore 1GB -SizeAfter 1GB -Deleted 0   -Files 0 -Status 'Analyzed')
        )

        $total.ErrorCount     | Should -Be 2
        $total.SucceededCount | Should -Be 1
    }
}

Describe 'Compaction passes' {

    <#
        Verifies the -CompactPassCount loop without touching a real VHDX.
        Optimize-FslContainer and Assert-FslPrerequisite are replaced inside the
        module scope; the module is re-imported afterwards to restore them.

        Note: 'Set-Item Function:\...' rather than 'function ... { }' - the
        latter would define the function in the child scope of the script block
        and vanish immediately.
    #>

    BeforeAll {
        $script:PassShare = Join-Path ([System.IO.Path]::GetTempPath()) ('fslpass_{0}' -f [guid]::NewGuid().ToString('N').Substring(0, 8))
        $userDirectory = Join-Path $script:PassShare 'S-1-5-21-1-2-3-1001_jdoe'
        $null = New-Item -Path $userDirectory -ItemType Directory -Force

        $script:PassContainer = Join-Path $userDirectory 'Profile_jdoe.vhdx'
        Set-Content -LiteralPath $script:PassContainer -Value ('x' * 4096) -NoNewline

        & $script:Module { Set-Item -Path Function:\Assert-FslPrerequisite -Value { } }
    }

    AfterAll {
        if (Test-Path -LiteralPath $script:PassShare) {
            Remove-Item -LiteralPath $script:PassShare -Recurse -Force -ErrorAction SilentlyContinue
        }
        Remove-Variable -Name FslPassLog -Scope Global -ErrorAction SilentlyContinue

        # Restore the genuine module functions.
        Import-Module (Join-Path $script:ModuleRoot 'FSLogixCleanup/FSLogixCleanup.psd1') -Force
    }

    BeforeEach {
        $global:FslPassLog = [System.Collections.ArrayList]::new()

        # Stub that reclaims space on the first two passes and nothing after.
        & $script:Module {
            Set-Item -Path Function:\Optimize-FslContainer -Value {
                [CmdletBinding(SupportsShouldProcess)]
                param($Path, $Mode, $Method, $MinimumSavingMB, $UnlockTimeoutSeconds)

                $null = $global:FslPassLog.Add($Mode)
                $saved = if ($global:FslPassLog.Count -le 2) { 1MB } else { 0L }

                [PSCustomObject]@{
                    Path = $Path; Mode = $Mode; Method = 'Stub'
                    SizeBeforeBytes = 100; SizeAfterBytes = 90
                    SavedBytes = $saved; SavedFriendly = 'stub'; SavedPercent = 1.0
                    Success = $true; Skipped = $false; Error = $null; DurationSeconds = 0.1
                }
            }
        }
    }

    It 'runs two passes by default' {
        $result = Invoke-FslCleanup -Path $script:PassContainer -SkipCleanup -Confirm:$false `
                    -InformationAction SilentlyContinue -WarningAction SilentlyContinue

        $global:FslPassLog.Count | Should -Be 2
        $result.CompactionPasses | Should -Be 2
        $result.CompactionMethod | Should -Be 'Stub'
    }

    It 'honours -CompactPassCount 1' {
        $null = Invoke-FslCleanup -Path $script:PassContainer -SkipCleanup -CompactPassCount 1 -Confirm:$false `
                    -InformationAction SilentlyContinue -WarningAction SilentlyContinue

        $global:FslPassLog.Count | Should -Be 1
    }

    It 'stops early once a pass reclaims nothing' {
        $result = Invoke-FslCleanup -Path $script:PassContainer -SkipCleanup -CompactPassCount 5 -Confirm:$false `
                    -InformationAction SilentlyContinue -WarningAction SilentlyContinue

        # Passes 1 and 2 reclaim space, pass 3 does not and ends the loop.
        $global:FslPassLog.Count | Should -Be 3
        $result.CompactionPasses | Should -Be 3
    }

    It 'passes the compaction mode to every pass' {
        $null = Invoke-FslCleanup -Path $script:PassContainer -SkipCleanup -CompactMode Quick -CompactPassCount 2 `
                    -Confirm:$false -InformationAction SilentlyContinue -WarningAction SilentlyContinue

        ($global:FslPassLog -join ',') | Should -Be 'Quick,Quick'
    }

    It 'aborts the loop when a pass fails' {
        & $script:Module {
            Set-Item -Path Function:\Optimize-FslContainer -Value {
                [CmdletBinding(SupportsShouldProcess)]
                param($Path, $Mode, $Method, $MinimumSavingMB, $UnlockTimeoutSeconds)

                $null = $global:FslPassLog.Add($Mode)
                [PSCustomObject]@{
                    Path = $Path; Mode = $Mode; Method = 'Stub'
                    SizeBeforeBytes = 100; SizeAfterBytes = 100
                    SavedBytes = 0L; SavedFriendly = '0 B'; SavedPercent = 0.0
                    Success = $false; Skipped = $false; Error = 'simulated failure'; DurationSeconds = 0.1
                }
            }
        }

        $result = Invoke-FslCleanup -Path $script:PassContainer -SkipCleanup -CompactPassCount 4 -Confirm:$false `
                    -InformationAction SilentlyContinue -WarningAction SilentlyContinue -ErrorAction SilentlyContinue

        $global:FslPassLog.Count | Should -Be 1
        $result.Error | Should -Be 'simulated failure'
        $result.Status | Should -Be 'CompletedWithErrors'
    }

    It 'runs no pass at all with -SkipCompact' {
        $null = Invoke-FslCleanup -Path $script:PassContainer -IncludeDefaultRules -SkipCompact -Confirm:$false `
                    -InformationAction SilentlyContinue -WarningAction SilentlyContinue -ErrorAction SilentlyContinue

        $global:FslPassLog.Count | Should -Be 0
    }

    It 'skips read-write differencing disks by default' {
        # Compacting a child disk offline is unsupported, so RW containers must
        # not reach Optimize-FslContainer without an explicit opt-in.
        #
        # This test needs a stub that always reports a saving: the default one
        # counts globally, so its early-exit would kick in on the second
        # container and blur the numbers being asserted here.
        & $script:Module {
            Set-Item -Path Function:\Optimize-FslContainer -Value {
                [CmdletBinding(SupportsShouldProcess)]
                param($Path, $Mode, $Method, $MinimumSavingMB, $UnlockTimeoutSeconds)

                $null = $global:FslPassLog.Add((Split-Path $Path -Leaf))
                [PSCustomObject]@{
                    Path = $Path; Mode = $Mode; Method = 'Stub'
                    SizeBeforeBytes = 100; SizeAfterBytes = 90
                    SavedBytes = 1MB; SavedFriendly = 'stub'; SavedPercent = 1.0
                    Success = $true; Skipped = $false; Error = $null; DurationSeconds = 0.1
                }
            }
        }

        $shareRoot = Split-Path $script:PassContainer -Parent
        $rwContainer = Join-Path $shareRoot 'RW.vhdx'
        Set-Content -LiteralPath $rwContainer -Value ('r' * 2048) -NoNewline

        try {
            $null = Invoke-FslCleanup -Path $shareRoot -SkipCleanup -Confirm:$false `
                        -InformationAction SilentlyContinue -WarningAction SilentlyContinue

            @($global:FslPassLog).Count | Should -Be 2 -Because 'only the profile container is compacted, twice'
            $global:FslPassLog | Should -Not -Contain 'RW.vhdx'

            $global:FslPassLog.Clear()
            $null = Invoke-FslCleanup -Path $shareRoot -SkipCleanup -IncludeDifferencingDisk -Confirm:$false `
                        -InformationAction SilentlyContinue -WarningAction SilentlyContinue

            @($global:FslPassLog).Count | Should -Be 4 -Because 'both containers are compacted, twice each'
            $global:FslPassLog | Should -Contain 'RW.vhdx'
        } finally {
            Remove-Item -LiteralPath $rwContainer -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe 'Get-FslContainer' {

    BeforeAll {
        $script:ShareRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('fslshare_{0}' -f [guid]::NewGuid().ToString('N').Substring(0, 8))
        $userDirectory = Join-Path $script:ShareRoot 'S-1-5-21-1111111111-2222222222-3333333333-1001_jdoe'
        $null = New-Item -Path $userDirectory -ItemType Directory -Force

        Set-Content -LiteralPath (Join-Path $userDirectory 'Profile_jdoe.vhdx') -Value ('x' * 4096) -NoNewline
        Set-Content -LiteralPath (Join-Path $userDirectory 'ODFC_jdoe.vhdx')    -Value ('y' * 2048) -NoNewline
        Set-Content -LiteralPath (Join-Path $userDirectory 'notes.txt')         -Value 'not a container'

        # Differencing disks in all three naming variants FSLogix produces.
        $script:RwShare = Join-Path ([System.IO.Path]::GetTempPath()) ('fslrw_{0}' -f [guid]::NewGuid().ToString('N').Substring(0, 8))
        $rwDirectory = Join-Path $script:RwShare 'S-1-5-21-1-2-3-1001_jdoe'
        $null = New-Item -Path $rwDirectory -ItemType Directory -Force

        foreach ($name in 'Profile_jdoe.vhdx', 'ODFC_jdoe.vhdx', 'RW.vhdx', 'Profile_jdoe_RW.vhdx', 'RW_cache.vhdx') {
            Set-Content -LiteralPath (Join-Path $rwDirectory $name) -Value ('z' * 2048) -NoNewline
        }
    }

    AfterAll {
        foreach ($directory in $script:ShareRoot, $script:RwShare) {
            if ($directory -and (Test-Path -LiteralPath $directory)) {
                Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    It 'finds both container types' {
        $containers = @(Get-FslContainer -Path $script:ShareRoot)
        $containers.Count | Should -Be 2
    }

    It 'filters by container type' {
        $containers = @(Get-FslContainer -Path $script:ShareRoot -ContainerType Profile)
        $containers.Count | Should -Be 1
        $containers[0].ContainerType | Should -Be 'Profile'
    }

    It 'derives the user name from the file name' {
        (Get-FslContainer -Path $script:ShareRoot -ContainerType Profile).UserName | Should -Be 'jdoe'
    }

    It 'ignores files without a VHD/VHDX extension' {
        @(Get-FslContainer -Path $script:ShareRoot).Name | Should -Not -Contain 'notes.txt'
    }

    It 'honours -MinimumSizeMB' {
        @(Get-FslContainer -Path $script:ShareRoot -MinimumSizeMB 1).Count | Should -Be 0
    }

    It 'classifies read-write differencing disks as RW' {
        $containers = @(Get-FslContainer -Path $script:RwShare)
        $byName = @{}
        foreach ($container in $containers) { $byName[$container.Name] = $container }

        $byName['RW.vhdx'].ContainerType              | Should -Be 'RW'
        $byName['RW_cache.vhdx'].ContainerType        | Should -Be 'RW'
        $byName['Profile_jdoe.vhdx'].ContainerType    | Should -Be 'Profile'
        $byName['ODFC_jdoe.vhdx'].ContainerType       | Should -Be 'ODFC'
    }

    It 'treats Profile_<user>_RW.vhdx as RW, not as a profile container' {
        # The RW suffix has to win: this is a child disk, not the profile store.
        $container = @(Get-FslContainer -Path $script:RwShare) |
            Where-Object Name -eq 'Profile_jdoe_RW.vhdx'

        $container.ContainerType  | Should -Be 'RW'
        $container.IsDifferencing | Should -BeTrue
    }

    It 'sets IsDifferencing only for RW containers' {
        $containers = @(Get-FslContainer -Path $script:RwShare)

        @($containers | Where-Object IsDifferencing).Count     | Should -Be 3
        @($containers | Where-Object { -not $_.IsDifferencing }).Count | Should -Be 2
    }

    It 'filters on -ContainerType RW' {
        @(Get-FslContainer -Path $script:RwShare -ContainerType RW).Count | Should -Be 3
    }
}
