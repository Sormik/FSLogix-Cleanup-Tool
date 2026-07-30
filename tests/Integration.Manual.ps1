<#
.SYNOPSIS
    Manual integration test on a Windows host with administrative rights.

.DESCRIPTION
    Creates a real, dynamically expanding VHDX container with an FSLogix-style
    profile structure, runs the tool against it and verifies that space was
    actually reclaimed.

    This covers exactly the part the Pester tests cannot: mounting, retrim,
    compaction and dismounting.

    Only temporary files created by this script are touched - never production
    containers.

.PARAMETER WorkPath
    Working directory for the test container.
    Default: <temp>\FslIntegrationTest

.PARAMETER SizeGB
    Maximum size of the test container. Default 5 GB (dynamic, so it initially
    occupies only a few MB).

.PARAMETER CompactPassCount
    Number of compaction passes to exercise. Default 2, matching the tool's
    default.

.PARAMETER KeepArtifacts
    Do not delete the test container afterwards (for troubleshooting).

.EXAMPLE
    .\tests\Integration.Manual.ps1 -Verbose
#>
#Requires -Version 5.1
#Requires -RunAsAdministrator

[CmdletBinding()]
param(
    [Parameter()]
    [string] $WorkPath = (Join-Path ([System.IO.Path]::GetTempPath()) 'FslIntegrationTest'),

    [Parameter()]
    [ValidateRange(1, 64)]
    [int] $SizeGB = 5,

    [Parameter()]
    [ValidateRange(1, 10)]
    [int] $CompactPassCount = 2,

    [Parameter()]
    [switch] $KeepArtifacts
)

$ErrorActionPreference = 'Stop'

$script:passed = 0
$script:failed = 0

function Assert-True {
    param([string] $Name, [bool] $Condition, [string] $Detail)
    if ($Condition) {
        $script:passed++
        Write-Host "  PASS  $Name" -ForegroundColor Green
    } else {
        $script:failed++
        Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red
    }
}

# --- Load the module -----------------------------------------------------
$repoRoot = Split-Path -Path $PSScriptRoot -Parent
Import-Module (Join-Path $repoRoot 'FSLogixCleanup/FSLogixCleanup.psd1') -Force

Write-Host ''
Write-Host '=== FSLogix Cleanup Tool - integration test ===' -ForegroundColor Cyan
Write-Host ''

$prerequisites = Test-FslPrerequisite
$prerequisites | Format-Table Name, Passed, Required -AutoSize | Out-Host
if (@($prerequisites | Where-Object { $_.Required -and -not $_.Passed }).Count -gt 0) {
    throw 'Prerequisites not met - the test cannot run.'
}

if (-not (Test-Path -LiteralPath $WorkPath)) {
    $null = New-Item -Path $WorkPath -ItemType Directory -Force
}

$userDirectory = Join-Path $WorkPath 'S-1-5-21-1111111111-2222222222-3333333333-1001_testuser'
$null = New-Item -Path $userDirectory -ItemType Directory -Force
$containerPath = Join-Path $userDirectory 'Profile_testuser.vhdx'

$redirectionsXml = Join-Path $WorkPath 'Redirections.xml'
@'
<?xml version="1.0" encoding="UTF-8"?>
<FrxProfileFolderRedirection ExcludeCommonFolders="0">
  <Excludes>
    <Exclude Copy="0">AppData\Local\Temp</Exclude>
    <Exclude Copy="0">AppData\Local\BigCache</Exclude>
    <Exclude Copy="0">AppData\Local\MyApplication</Exclude>
  </Excludes>
  <Includes>
    <Include Copy="0">AppData\Local\MyApplication\config</Include>
  </Includes>
</FrxProfileFolderRedirection>
'@ | Set-Content -LiteralPath $redirectionsXml -Encoding UTF8

try {
    # --- 1. Create the test container ------------------------------------
    Write-Host '--- Creating the test container ---' -ForegroundColor Cyan

    if (Test-Path -LiteralPath $containerPath) { Remove-Item -LiteralPath $containerPath -Force }

    $createScript = Join-Path $WorkPath 'create.txt'
    @(
        'create vdisk file="{0}" maximum={1} type=expandable' -f $containerPath, ($SizeGB * 1024)
        'select vdisk file="{0}"' -f $containerPath
        'attach vdisk'
        'create partition primary'
        'format fs=ntfs quick label="Profile"'
        'detach vdisk'
        'exit'
    ) -join [Environment]::NewLine | Set-Content -LiteralPath $createScript -Encoding ASCII

    $output = & diskpart.exe /s $createScript
    if ($LASTEXITCODE -ne 0) { throw "diskpart could not create the test container: $($output -join ' ')" }
    Remove-Item -LiteralPath $createScript -Force

    Write-Host ('  Container created: {0}' -f $containerPath)

    # --- 2. Fill the profile structure with ballast ----------------------
    Write-Host '--- Filling the profile structure ---' -ForegroundColor Cyan

    $mount = Mount-FslContainer -Path $containerPath
    try {
        $profileRoot = Join-Path $mount.MountPath 'Profile'
        $null = New-Item -Path $profileRoot -ItemType Directory -Force

        # Registry hive placeholder - must survive the run.
        Set-Content -LiteralPath (Join-Path $profileRoot 'NTUSER.DAT') -Value 'hive' -NoNewline

        # Ballast: 3 x 200 MB in excluded paths.
        $buffer = New-Object byte[] (10MB)
        (New-Object Random).NextBytes($buffer)   # incompressible, so the VHDX really grows

        foreach ($relative in @('AppData\Local\Temp', 'AppData\Local\BigCache', 'AppData\Local\MyApplication')) {
            $directory = Join-Path $profileRoot $relative
            $null = New-Item -Path $directory -ItemType Directory -Force

            for ($i = 1; $i -le 20; $i++) {
                [System.IO.File]::WriteAllBytes((Join-Path $directory ("ballast_$i.bin")), $buffer)
            }
        }

        # Protected include path inside an exclude tree.
        $configDirectory = Join-Path $profileRoot 'AppData\Local\MyApplication\config'
        $null = New-Item -Path $configDirectory -ItemType Directory -Force
        Set-Content -LiteralPath (Join-Path $configDirectory 'settings.json') -Value '{"important":true}' -NoNewline

        # Path that is not excluded - must remain untouched.
        $documents = Join-Path $profileRoot 'Documents'
        $null = New-Item -Path $documents -ItemType Directory -Force
        Set-Content -LiteralPath (Join-Path $documents 'report.docx') -Value 'user data' -NoNewline
    } finally {
        Dismount-FslContainer -InputObject $mount
    }

    $sizeAfterFill = (Get-Item -LiteralPath $containerPath).Length
    Write-Host ('  Container size after filling: {0:N0} MB' -f ($sizeAfterFill / 1MB))
    Assert-True 'Container grew due to the test data' ($sizeAfterFill -gt 500MB) ("($([Math]::Round($sizeAfterFill/1MB)) MB)")

    # --- 3. Analysis run --------------------------------------------------
    Write-Host ''
    Write-Host '--- Analysis run (-ReportOnly) ---' -ForegroundColor Cyan

    $analysis = Invoke-FslCleanup -Path $containerPath -RedirectionsXml $redirectionsXml -ReportOnly -InformationAction Continue

    Assert-True 'Analysis reports savings potential' ($analysis.BytesDeleted -gt 500MB) ("($($analysis.BytesDeletedFriendly))")
    Assert-True 'Analysis leaves the file untouched' ((Get-Item -LiteralPath $containerPath).Length -eq $sizeAfterFill)
    Assert-True 'Analysis status is Analyzed' ($analysis.Status -eq 'Analyzed') "($($analysis.Status))"

    # --- 4. Real run ------------------------------------------------------
    Write-Host ''
    Write-Host '--- Real run (cleanup + compaction) ---' -ForegroundColor Cyan

    $result = Invoke-FslCleanup -Path $containerPath -RedirectionsXml $redirectionsXml `
                -EmptyRecycleBin -CompactPassCount $CompactPassCount -Confirm:$false -InformationAction Continue

    Assert-True 'Run succeeded' ($result.Status -eq 'Completed') "($($result.Status): $($result.Error))"
    Assert-True 'Data was deleted' ($result.BytesDeleted -gt 500MB) "($($result.BytesDeletedFriendly))"
    Assert-True 'VHDX shrank' ($result.SavedBytes -gt 400MB) "($($result.SavedFriendly))"
    Assert-True 'Compaction method recorded' (-not [string]::IsNullOrEmpty($result.CompactionMethod)) "($($result.CompactionMethod))"
    Assert-True 'At least one compaction pass ran' ($result.CompactionPasses -ge 1) "($($result.CompactionPasses))"

    Write-Host ('  {0} -> {1} (reclaimed: {2}, {3} %, {4} pass(es))' -f
        $result.SizeBeforeFriendly, $result.SizeAfterFriendly, $result.SavedFriendly,
        $result.SavedPercent, $result.CompactionPasses)

    # --- 5. Verify the content after the run ------------------------------
    Write-Host ''
    Write-Host '--- Content after the run ---' -ForegroundColor Cyan

    $mount = Mount-FslContainer -Path $containerPath -ReadOnly
    try {
        $profileRoot = $mount.ProfileRoot

        Assert-True 'NTUSER.DAT preserved'       (Test-Path (Join-Path $profileRoot 'NTUSER.DAT'))
        Assert-True 'Documents untouched'        (Test-Path (Join-Path $profileRoot 'Documents\report.docx'))
        Assert-True 'Include path protected'     (Test-Path (Join-Path $profileRoot 'AppData\Local\MyApplication\config\settings.json'))
        Assert-True 'Excluded Temp deleted'      (-not (Test-Path (Join-Path $profileRoot 'AppData\Local\Temp')))
        Assert-True 'Excluded cache deleted'     (-not (Test-Path (Join-Path $profileRoot 'AppData\Local\BigCache')))
        Assert-True 'Ballast in exclude tree gone' (-not (Test-Path (Join-Path $profileRoot 'AppData\Local\MyApplication\ballast_1.bin')))
    } finally {
        Dismount-FslContainer -InputObject $mount
    }

    # --- 6. A second run must be stable ------------------------------------
    Write-Host ''
    Write-Host '--- Repeat run (must complete without errors) ---' -ForegroundColor Cyan

    $second = Invoke-FslCleanup -Path $containerPath -RedirectionsXml $redirectionsXml -Confirm:$false -InformationAction SilentlyContinue
    Assert-True 'Second run succeeded' ($second.Status -eq 'Completed') "($($second.Status): $($second.Error))"
    Assert-True 'Second run deletes nothing more' ($second.BytesDeleted -eq 0) "($($second.BytesDeletedFriendly))"

} finally {
    if (-not $KeepArtifacts) {
        Write-Host ''
        Write-Host 'Cleaning up test artifacts...' -ForegroundColor DarkGray
        Dismount-DiskImage -ImagePath $containerPath -ErrorAction SilentlyContinue | Out-Null
        Remove-Item -LiteralPath $WorkPath -Recurse -Force -ErrorAction SilentlyContinue
    } else {
        Write-Host ''
        Write-Host ("Artifacts kept under: {0}" -f $WorkPath) -ForegroundColor DarkGray
    }
}

Write-Host ''
Write-Host ('Result: {0} passed, {1} failed' -f $script:passed, $script:failed) -ForegroundColor $(if ($script:failed) { 'Red' } else { 'Green' })
if ($script:failed -gt 0) { exit 1 }
