# FSLogix Cleanup Tool

A PowerShell tool that mounts FSLogix profile containers, cleans their content
based on `Redirections.xml`, and actually returns the reclaimed space of the
VHD/VHDX to storage through disk compaction. Ships with a graphical interface
for picking containers.

## The problem

A dynamically expanding VHDX grows — it never shrinks on its own.

1. Over months, a user accumulates browser caches, temp files and crash dumps
   inside their profile container.
2. You introduce a `Redirections.xml` that excludes exactly those paths. From
   now on **new** data no longer lands in the container.
3. The **old** data stays — and the VHDX stays large.
4. Even deleting the files inside the container does not return the space: the
   blocks are free in the guest file system but still allocated in the
   container file.

This tool closes that gap.

## How it works

Per container:

| Step | What happens | Why |
|---|---|---|
| 1 | Check lock | A signed-in user holds their container exclusively open. Writing to it during a session corrupts the profile. |
| 2 | Mount | Through a directory mount point rather than a drive letter — no 26-mount limit, shorter paths. |
| 3 | Clean | Apply rules from `Redirections.xml` (+ optional JSON rules) to `\Profile`. |
| 4 | Retrim | `Optimize-Volume -ReTrim` reports the freed blocks to the virtual disk via UNMAP. |
| 5 | Dismount | Compaction only works on a file that is not attached for writing. |
| 6 | Compact | `Optimize-VHD`, or `diskpart compact vdisk` as fallback — run **twice** by default. |
| 7 | Report | One result object per container, plus a log file and CSV/JSON reports. |

Step 4 is the decisive and most commonly forgotten one: **without a retrim,
compaction reclaims almost nothing**, because the VHDX layer still believes the
deleted ranges are in use.

Background:
[Microsoft Learn – VHD disk compaction](https://learn.microsoft.com/en-us/fslogix/concepts-vhd-disk-compaction)

### Why compaction runs twice

The first pass releases the blocks the retrim reported. That pass can itself
relocate metadata and leave further reclaimable blocks behind, so a second pass
regularly gains additional space.

`-CompactPassCount` controls this (default `2`). The loop **exits early** as
soon as a pass reclaims nothing, so a container that is already tight costs you
one extra measurement, not a full second compaction. Cleanup itself always runs
exactly once — repeating it would find nothing to do.

## Requirements

- Windows (Server or client), PowerShell 5.1 or 7.x
- **Administrative rights** (`Mount-DiskImage`, `Add-PartitionAccessPath`, `diskpart`)
- Write access to the container share
- One of the two compaction back ends:
  - **Optimize-VHD** from the Hyper-V PowerShell module — the better option, supports `-Mode Full`
    - Server: `Install-WindowsFeature -Name Hyper-V-PowerShell`
    - Client: `Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-Management-PowerShell`
  - **diskpart.exe** — fallback, always present, used automatically

Check any time with:

```powershell
Import-Module .\FSLogixCleanup\FSLogixCleanup.psd1
Test-FslPrerequisite | Format-Table Name, Passed, Required, Detail -AutoSize
```

### Limits

- Only **dynamically expanding** VHD/VHDX shrink. Fixed disks are detected and
  skipped.
- Containers **in use** are skipped — schedule runs for a maintenance window or
  overnight.
- **Cloud Cache** and differencing disks should not be compacted offline.
- FSLogix 2201 and later ships its own compaction on sign-out
  (`VHDCompactDisk`). That is meant for day-to-day operation; this tool is the
  answer for existing bloat and for containers that never had a suitable
  `Redirections.xml`.

## Graphical interface

```powershell
.\Start-FSLogixCleanupGui.ps1
```

or pre-fill the fields:

```powershell
.\Start-FSLogixCleanupGui.ps1 -Path \\fs01\fslogix$ -RedirectionsXml \\fs01\fslogix$\Redirections.xml
```

The window lets you:

- browse to the container share (**Folder...**) or a single VHD/VHDX (**File...**)
- browse to the **Redirections.xml**
- **Scan** and tick the containers to process — containers currently in use are
  listed in grey and cannot be selected
- **sort by any column** by clicking its header; click again to reverse. The
  list opens sorted by size, largest first. Size and date sort on their real
  values, so 9 GB correctly ranks below 10 GB
- **hide Office containers** (`Hide ODFC`) and **hide differencing disks**
  (`Hide RW`, on by default) to get the list down to the profiles you care about
- set the options: analysis mode, default cache rules, recycle bin, known
  folders, minimum file age, compaction mode/method and the number of
  compaction passes
- follow the run in a live log, watch the **running GB total** in the status
  strip, and **Cancel** between containers

Only what the list currently *shows* is processed. Hiding a container takes it
out of the run even if it was ticked beforehand — the visible list is always the
truth about what will happen.

The work runs in a background runspace, so the window stays responsive.
Scanning works in a normal session; mounting and compaction need an elevated
one — the GUI disables **Start** and says so when you are not elevated.

`Analysis only` is checked by default, so the first click cannot destroy
anything.

## Command line

```powershell
# 1. Always start here: analysis. Changes nothing, shows the savings potential.
.\Invoke-FSLogixCleanup.ps1 -Path \\fs01\fslogix$ `
                            -RedirectionsXml \\fs01\fslogix$\Redirections.xml `
                            -ReportOnly

# 2. Real run
.\Invoke-FSLogixCleanup.ps1 -Path \\fs01\fslogix$ `
                            -RedirectionsXml \\fs01\fslogix$\Redirections.xml `
                            -IncludeDefaultRules -EmptyRecycleBin
```

> **Take a backup before the first real run.** The tool deletes data in
> production profiles.

### More examples

```powershell
# Single container, compaction only
.\Invoke-FSLogixCleanup.ps1 -Path D:\Profiles\Profile_jdoe.vhdx -SkipCleanup -CompactMode Quick

# Office containers only, cache rules only — no Redirections.xml needed
.\Invoke-FSLogixCleanup.ps1 -Path \\fs01\fslogix$ -ContainerType ODFC `
                            -IncludeDefaultRules -RuleCategory Office

# Cautious: only touch files untouched for 30 days
.\Invoke-FSLogixCleanup.ps1 -Path \\fs01\fslogix$ -RedirectionsXml .\Redirections.xml `
                            -MinimumFileAgeDays 30

# Skip small containers, force diskpart, three compaction passes
.\Invoke-FSLogixCleanup.ps1 -Path \\fs01\fslogix$ -RedirectionsXml .\Redirections.xml `
                            -MinimumSizeMB 5120 -CompactMethod DiskPart -CompactPassCount 3

# Profile containers only, ignoring Office containers
.\Invoke-FSLogixCleanup.ps1 -Path \\fs01\fslogix$ -RedirectionsXml .\Redirections.xml `
                            -ContainerType Profile

# Unattended (scheduled task)
.\Invoke-FSLogixCleanup.ps1 -Path \\fs01\fslogix$ -RedirectionsXml .\Redirections.xml `
                            -IncludeDefaultRules -Force

# Open the GUI from the same launcher
.\Invoke-FSLogixCleanup.ps1 -Gui -Path \\fs01\fslogix$
```

### Using the module directly

```powershell
Import-Module .\FSLogixCleanup\FSLogixCleanup.psd1

# Largest containers first
Get-FslContainer -Path \\fs01\fslogix$ |
    Sort-Object SizeGB -Descending |
    Select-Object -First 20 |
    Invoke-FslCleanup -RedirectionsXml .\Redirections.xml -IncludeDefaultRules

# Compaction only
Get-FslContainer -Path \\fs01\fslogix$ | Optimize-FslContainer -Mode Full

# Inspect a container by hand
$mount = Mount-FslContainer -Path D:\Profiles\Profile_jdoe.vhdx -ReadOnly
Get-ChildItem $mount.ProfileRoot
Dismount-FslContainer -InputObject $mount
```

## How Redirections.xml is interpreted

```xml
<FrxProfileFolderRedirection ExcludeCommonFolders="0">
  <Excludes>
    <Exclude Copy="0">AppData\Local\Temp</Exclude>
    <Exclude Copy="0">AppData\Local\MyApplication</Exclude>
  </Excludes>
  <Includes>
    <Include Copy="0">AppData\Local\MyApplication\config</Include>
  </Includes>
</FrxProfileFolderRedirection>
```

| Element | Becomes | Meaning |
|---|---|---|
| `<Exclude>` | `Action = Remove` | The path does not belong in the container and is deleted. |
| `<Include>` | `Action = Keep` | **Always** wins against a parent `<Exclude>`. |
| `ExcludeCommonFolders` | `Action = Report` | Known folders are only reported by default. |

In the example above `AppData\Local\MyApplication` is deleted — except for the
`config` subfolder, which survives.

`ExcludeCommonFolders` is a bit mask:

| Bit | Folder | | Bit | Folder |
|---|---|---|---|---|
| 1 | Contacts | | 16 | Music |
| 2 | Desktop | | 32 | Pictures |
| 4 | Documents | | 64 | Videos |
| 8 | Links | | | |

Example: `100` = 4 + 32 + 64 = Documents, Pictures, Videos.

These folders hold real user data, so they are **only reported**, never deleted
— unless you explicitly pass `-IncludeCommonFolders`.

An annotated template lives in [`examples/Redirections.xml`](examples/Redirections.xml).

## Extra rules (`-IncludeDefaultRules`)

`Redirections.xml` only covers what you put in it. For the usual suspects the
tool ships its own rule set:
[`FSLogixCleanup/Config/DefaultCleanupRules.json`](FSLogixCleanup/Config/DefaultCleanupRules.json)

Categories: `Temp`, `Browser` (Edge, Chrome, Firefox, IE), `Teams` (classic and
new), `Windows` (WER, crash dumps, shader cache, RDP bitmaps), `Office`,
`Installer`, `Misc`.

Format:

```json
{
  "Path": "AppData\\Local\\Google\\Chrome\\User Data\\*\\Cache",
  "Category": "Browser",
  "Action": "Remove",
  "ContentOnly": true,
  "MinimumAgeDays": 0,
  "Description": "Chrome cache, per profile"
}
```

| Field | Meaning |
|---|---|
| `Path` | Relative to the profile root. Wildcards: `*` within one level, `**` across levels, `?` for a single character. |
| `Action` | `Remove`, `Keep` or `Report` |
| `ContentOnly` | Delete the content, keep the folder itself (e.g. `AppData\Local\Temp`) |
| `MinimumAgeDays` | Only delete files untouched for N days |

Custom rule file: `-CleanupRulesFile .\MyRules.json`.
Individual categories: `-RuleCategory Browser, Teams`.

## Container types

`Get-FslContainer` classifies every VHD/VHDX it finds:

| Type | Recognised by | Handling |
|---|---|---|
| `Profile` | `Profile_<user>.vhdx` | Processed normally. |
| `ODFC` | `ODFC_<user>.vhdx` | Processed normally; hideable in the GUI. |
| `RW` | `RW.vhdx`, `RW_*.vhdx`, `*_RW.vhdx` | **Skipped by default.** |
| `Unknown` | anything else | Processed, profile root falls back to the volume root. |

### Why RW containers are skipped

`RW` files are read-write **differencing disks** — child disks of a parent
VHD/VHDX, used by FSLogix in differencing-disk and Cloud Cache setups. They are
not the profile store itself, and compacting a child disk offline is not
supported: it can break the parent/child relationship and take the profile with
it.

So `Invoke-FslCleanup` skips them and says so in the log. Override with
`-IncludeDifferencingDisk` if you know what you are doing. In the GUI they are
hidden behind the `Hide RW` switch (on by default); unhide and tick one and you
get an extra confirmation prompt before anything happens.

Note the ordering: the RW patterns are tested **first**, so
`Profile_jdoe_RW.vhdx` is correctly recognised as a differencing disk rather
than as jdoe's profile container.

## Safety nets

The tool deletes inside production profiles, so it is built defensively:

- **Locked containers are skipped.** Detection works by opening the file
  exclusively — the most reliable test for whether someone is signed in.
- **Differencing disks (RW) are skipped** unless explicitly included — see
  above.
- **Hard protection list.** `NTUSER.DAT`, `UsrClass.dat` and their transaction
  logs survive any rule, including one that names them explicitly.
- **The profile root is never deleted.**
- **Escape attempts are discarded.** A rule path containing `..` cannot reach
  outside the container.
- **Reparse points are removed as a link only**, never traversed — so data
  outside the container is never deleted.
- **Includes win against excludes**, at any nesting depth.
- **`-ReportOnly`** mounts read-only and is guaranteed to change nothing.
- **`-WhatIf`** is passed through.
- **Error isolation:** a broken container does not abort the overall run.
- **Mounts are always cleaned up**, even when a step fails — otherwise the
  container file would stay locked.

## Compaction modes

| Mode | Description |
|---|---|
| `Full` | Full scan. Highest saving, slowest run. **Default.** |
| `Quick` | Uses only the blocks reported by the retrim. Considerably faster. |
| `Retrim` | Reports free space only, does not shrink the file (Hyper-V module only). |
| `Pretrimmed` | Skips the retrim — the caller guarantees it. |
| `Prezeroed` | Skips retrim and zeroing. |

With many containers and a tight maintenance window, `-CompactMode Quick` is
the pragmatic choice: the tool performs a retrim beforehand anyway.

## Output

One object per container:

```
Container       : Profile_jdoe.vhdx
UserName        : jdoe
Status          : Completed
SizeBefore      : 42.3 GB   ->  SizeAfter : 18.7 GB
Saved           : 23.6 GB (55.79 %)
BytesDeleted    : 23.9 GB across 184,291 files
CompactionPasses: 2
Duration        : 312.4 s
Details         : {…}   # per rule: path, bytes, files, success
```

With `-ReportPath` you also get `<path>.csv` (overview) and `<path>.json`
(including every rule detail).

### Totals across all containers

When a run covers many profiles, the per-container rows are not the interesting
part — the sum is. Both the console and the log close with a totals block, and
the GUI keeps a running total visible in its status strip:

```
==============================================================
  TOTAL OVER 24 CONTAINER(S)
==============================================================
  Data deleted           :     412.80 GB   (412.8 GB)
  Files deleted          :  3,914,220
  Container size before  :   1,204.60 GB
  Container size after   :     812.30 GB
  RECLAIMED ON STORAGE   :     392.30 GB   (32.57 %)
  Average per container  :      16.35 GB
==============================================================
```

Two figures are reported deliberately, because they differ and the difference is
the whole point of the tool:

| Figure | Meaning |
|---|---|
| **Data deleted** | How much was removed *inside* the containers. |
| **Reclaimed on storage** | How much the VHD/VHDX files actually shrank — what the storage got back. |

Reclaimed is normally lower than deleted: compaction only releases whole blocks
and a container keeps some slack. **If reclaimed is near zero while deleted is
large, compaction did not work** — a fixed disk, a missing retrim, or a locked
container.

In analysis mode (`-ReportOnly`) the first figure is the savings potential and
the second is 0, since nothing was modified.

The same numbers are available as an object for your own reporting:

```powershell
$results = Invoke-FslCleanup -Path \\fs01\fslogix$ -RedirectionsXml .\Redirections.xml
Get-FslCleanupTotal -Summary $results | Select-Object ContainerCount, DeletedGB, ReclaimedGB, ReclaimedPercent
```

## Scheduled task

```powershell
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument (
    '-NoProfile -ExecutionPolicy Bypass -File "C:\Tools\FSLogix-Cleanup-Tool\Invoke-FSLogixCleanup.ps1" ' +
    '-Path "\\fs01\fslogix$" -RedirectionsXml "\\fs01\fslogix$\Redirections.xml" ' +
    '-IncludeDefaultRules -EmptyRecycleBin -Force')

$trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At 02:00

Register-ScheduledTask -TaskName 'FSLogix Container Cleanup' `
                       -Action $action -Trigger $trigger `
                       -User 'SYSTEM' -RunLevel Highest
```

The account needs full access to the container share. For a network share a
service account is usually a better fit than `SYSTEM` (computer-account access).

## Project layout

```
FSLogix-Cleanup-Tool/
├── Invoke-FSLogixCleanup.ps1        Launcher for console and scheduled task (-Gui opens the UI)
├── Start-FSLogixCleanupGui.ps1      Launcher for the graphical interface
├── FSLogixCleanup/
│   ├── FSLogixCleanup.psd1          Module manifest
│   ├── FSLogixCleanup.psm1          Loader
│   ├── Config/
│   │   └── DefaultCleanupRules.json Cache/temp rule set
│   ├── Public/                      Invoke-FslCleanup, Show-FslCleanupGui,
│   │                                Get-FslContainer, Mount-/Dismount-FslContainer,
│   │                                Clear-FslContainer, Optimize-FslContainer,
│   │                                Import-FslRedirection, Get-FslCleanupTotal,
│   │                                Test-FslPrerequisite
│   └── Private/                     Logging, long-path deletion, path helpers
├── examples/
│   └── Redirections.xml             Annotated template
└── tests/
    ├── FSLogixCleanup.Tests.ps1     Pester 5 (platform independent logic)
    └── Integration.Manual.ps1       Full VHDX cycle, Windows + admin
```

## Tests

```powershell
# Unit tests (no admin needed; also run under PowerShell 7 on Linux)
Invoke-Pester .\tests\FSLogixCleanup.Tests.ps1

# Integration test: creates a real VHDX and verifies the full cycle.
# Requires Windows and administrative rights.
.\tests\Integration.Manual.ps1
```

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| "Container is locked" | The user is signed in. Run it in a maintenance window. |
| "Optimize-VHD is not available" | Install the Hyper-V PowerShell module or use `-CompactMethod DiskPart`. |
| Compaction reclaims nothing | Fixed instead of dynamic disk, or the file system inside really is full. Check with `Get-VHD <path>`. |
| "No usable partition found" | Container damaged or unformatted. |
| Individual paths remain | Antivirus holding handles. Check the debug-level log: `-Debug`. |
| Run is very slow | `-SkipSizeCalculation` skips the up-front measurement, `-CompactMode Quick` the full compaction. |
| GUI does not open | Windows Forms is unavailable (non-Windows, or PowerShell 7 without the Windows Desktop runtime). Use the command line. |
| Selected containers are not processed | They are hidden by a filter, or they are RW differencing disks. Only the visible list runs; RW needs `-IncludeDifferencingDisk`. |
| Deleted GB is large, reclaimed GB is ~0 | Compaction did not take effect: fixed disk, retrim failed, or the container was locked. Check the log for the compaction line. |

Verbose log: `-LogPath C:\Logs\fslogix.log -Verbose`

## License

MIT — see [LICENSE](LICENSE).
