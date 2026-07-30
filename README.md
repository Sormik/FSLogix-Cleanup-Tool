# FSLogix Cleanup Tool

PowerShell-Werkzeug, das FSLogix Profile Container einbindet, ihren Inhalt
anhand der `Redirections.xml` bereinigt und den dadurch frei gewordenen
Speicherplatz der VHD/VHDX per Disk Compaction tatsächlich an das Storage
zurückgibt.

## Das Problem

Eine dynamisch wachsende VHDX wächst — sie schrumpft nie von allein.

1. Ein Benutzer sammelt über Monate Browser-Caches, Temp-Dateien und
   Absturzabbilder im Profile Container an.
2. Sie führen eine `Redirections.xml` ein, die genau diese Pfade ausschließt.
   Ab jetzt landen **neue** Daten nicht mehr im Container.
3. Die **alten** Daten bleiben trotzdem drin — und die VHDX bleibt groß.
4. Selbst wenn Sie die Dateien im Container löschen, gibt die VHDX-Datei den
   Platz nicht zurück: die Blöcke sind im Gastdateisystem frei, in der
   Containerdatei aber weiter belegt.

Dieses Tool schließt genau diese Lücke.

## Ablauf

Pro Container:

| Schritt | Was passiert | Warum |
|---|---|---|
| 1 | Sperre prüfen | Angemeldete Benutzer halten ihren Container exklusiv offen. Ein Schreibzugriff währenddessen zerstört das Profil. |
| 2 | Einbinden | Über einen Verzeichnis-Mountpoint statt Laufwerksbuchstaben — kein 26-Mount-Limit, kürzere Pfade. |
| 3 | Bereinigen | Regeln aus `Redirections.xml` (+ optionale JSON-Regeln) auf `\Profile` anwenden. |
| 4 | Retrim | `Optimize-Volume -ReTrim` meldet die frei gewordenen Blöcke per UNMAP an die virtuelle Platte. |
| 5 | Abhängen | Kompaktiert wird nur an einer nicht schreibend eingebundenen Datei. |
| 6 | Kompaktieren | `Optimize-VHD`, ersatzweise `diskpart compact vdisk`. |
| 7 | Berichten | Ergebnisobjekt je Container, dazu Logdatei sowie CSV- und JSON-Report. |

Schritt 4 ist der entscheidende und meistvergessene: **ohne Retrim bringt die
Kompaktierung kaum etwas**, weil die VHDX-Schicht die gelöschten Bereiche noch
für belegt hält.

Hintergrund:
[Microsoft Learn – VHD-Datenträgerkomprimierung](https://learn.microsoft.com/de-de/fslogix/concepts-vhd-disk-compaction)

## Voraussetzungen

- Windows (Server oder Client), PowerShell 5.1 oder 7.x
- **Administrative Rechte** (`Mount-DiskImage`, `Add-PartitionAccessPath`, `diskpart`)
- Schreibzugriff auf die Container-Freigabe
- Kompaktierung, eines von beidem:
  - **Optimize-VHD** aus dem Hyper-V-PowerShell-Modul — der bessere Weg, unterstützt `-Mode Full`
    - Server: `Install-WindowsFeature -Name Hyper-V-PowerShell`
    - Client: `Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-Management-PowerShell`
  - **diskpart.exe** — Fallback, immer vorhanden, greift automatisch

Prüfen lässt sich das jederzeit mit:

```powershell
Import-Module .\FSLogixCleanup\FSLogixCleanup.psd1
Test-FslPrerequisite | Format-Table Name, Passed, Required, Detail -AutoSize
```

### Grenzen

- Nur **dynamisch wachsende** VHD/VHDX schrumpfen. Feste Datenträger werden
  erkannt und übersprungen.
- Container **in Benutzung** werden übersprungen — der Lauf gehört in ein
  Wartungsfenster oder in die Nacht.
- **Cloud Cache** und Differenzdatenträger sollten nicht offline kompaktiert
  werden.
- FSLogix bringt ab Version 2201 eine eigene Kompaktierung beim Abmelden mit
  (`VHDCompactDisk`). Die ist für den laufenden Betrieb gedacht; dieses Tool
  ist der Weg für Altbestände und für Container, die nie in den Genuss einer
  passenden `Redirections.xml` kamen.

## Schnellstart

```powershell
# 1. Immer zuerst: Analyse. Ändert nichts, zeigt das Einsparpotenzial.
.\Invoke-FSLogixCleanup.ps1 -Path \\fs01\fslogix$ `
                            -RedirectionsXml \\fs01\fslogix$\Redirections.xml `
                            -ReportOnly

# 2. Scharfer Lauf
.\Invoke-FSLogixCleanup.ps1 -Path \\fs01\fslogix$ `
                            -RedirectionsXml \\fs01\fslogix$\Redirections.xml `
                            -IncludeDefaultRules -EmptyRecycleBin
```

> **Machen Sie ein Backup, bevor Sie das erste Mal scharf laufen lassen.**
> Das Tool löscht Daten in Produktivprofilen.

## Weitere Beispiele

```powershell
# Einzelner Container, nur kompaktieren (nichts löschen)
.\Invoke-FSLogixCleanup.ps1 -Path D:\Profiles\Profile_jdoe.vhdx -SkipCleanup -CompactMode Quick

# Nur Office-Container, nur Cache-Regeln — ohne Redirections.xml
.\Invoke-FSLogixCleanup.ps1 -Path \\fs01\fslogix$ -ContainerType ODFC `
                            -IncludeDefaultRules -RuleCategory Office

# Vorsichtig: nur Dateien anfassen, die seit 30 Tagen unverändert sind
.\Invoke-FSLogixCleanup.ps1 -Path \\fs01\fslogix$ -RedirectionsXml .\Redirections.xml `
                            -MinimumFileAgeDays 30

# Kleine Container überspringen, diskpart erzwingen
.\Invoke-FSLogixCleanup.ps1 -Path \\fs01\fslogix$ -RedirectionsXml .\Redirections.xml `
                            -MinimumSizeMB 5120 -CompactMethod DiskPart

# Unbeaufsichtigt (geplanter Task)
.\Invoke-FSLogixCleanup.ps1 -Path \\fs01\fslogix$ -RedirectionsXml .\Redirections.xml `
                            -IncludeDefaultRules -Force
```

### Als Modul verwenden

```powershell
Import-Module .\FSLogixCleanup\FSLogixCleanup.psd1

# Die größten Container zuerst
Get-FslContainer -Path \\fs01\fslogix$ |
    Sort-Object SizeGB -Descending |
    Select-Object -First 20 |
    Invoke-FslCleanup -RedirectionsXml .\Redirections.xml -IncludeDefaultRules

# Nur kompaktieren
Get-FslContainer -Path \\fs01\fslogix$ | Optimize-FslContainer -Mode Full

# Container manuell inspizieren
$mount = Mount-FslContainer -Path D:\Profiles\Profile_jdoe.vhdx -ReadOnly
Get-ChildItem $mount.ProfileRoot
Dismount-FslContainer -InputObject $mount
```

## Wie die Redirections.xml ausgewertet wird

```xml
<FrxProfileFolderRedirection ExcludeCommonFolders="0">
  <Excludes>
    <Exclude Copy="0">AppData\Local\Temp</Exclude>
    <Exclude Copy="0">AppData\Local\MeineAnwendung</Exclude>
  </Excludes>
  <Includes>
    <Include Copy="0">AppData\Local\MeineAnwendung\config</Include>
  </Includes>
</FrxProfileFolderRedirection>
```

| Element | Wird zu | Bedeutung |
|---|---|---|
| `<Exclude>` | `Action = Remove` | Pfad gehört nicht in den Container und wird gelöscht. |
| `<Include>` | `Action = Keep` | Gewinnt **immer** gegen ein übergeordnetes `<Exclude>`. |
| `ExcludeCommonFolders` | `Action = Report` | Known Folders werden standardmäßig nur berichtet. |

Im Beispiel oben wird `AppData\Local\MeineAnwendung` gelöscht — bis auf den
Unterordner `config`, der erhalten bleibt.

`ExcludeCommonFolders` ist eine Bitmaske:

| Bit | Ordner | | Bit | Ordner |
|---|---|---|---|---|
| 1 | Contacts | | 16 | Music |
| 2 | Desktop | | 32 | Pictures |
| 4 | Documents | | 64 | Videos |
| 8 | Links | | | |

Beispiel: `100` = 4 + 32 + 64 = Documents, Pictures, Videos.

Diese Ordner enthalten echte Benutzerdaten. Deshalb werden sie **nur
berichtet**, nicht gelöscht — außer Sie setzen `-IncludeCommonFolders`
ausdrücklich.

Eine kommentierte Vorlage liegt unter [`examples/Redirections.xml`](examples/Redirections.xml).

## Zusätzliche Regeln (`-IncludeDefaultRules`)

`Redirections.xml` deckt nur ab, was Sie dort eingetragen haben. Für die
üblichen Verdächtigen liefert das Tool ein eigenes Regelwerk mit:
[`FSLogixCleanup/Config/DefaultCleanupRules.json`](FSLogixCleanup/Config/DefaultCleanupRules.json)

Kategorien: `Temp`, `Browser` (Edge, Chrome, Firefox, IE), `Teams` (klassisch
und neu), `Windows` (WER, CrashDumps, Shader-Cache, RDP-Bitmaps), `Office`,
`Installer`, `Misc`.

Format:

```json
{
  "Path": "AppData\\Local\\Google\\Chrome\\User Data\\*\\Cache",
  "Category": "Browser",
  "Action": "Remove",
  "ContentOnly": true,
  "MinimumAgeDays": 0,
  "Description": "Chrome-Cache je Profil"
}
```

| Feld | Bedeutung |
|---|---|
| `Path` | Relativ zur Profilwurzel. Platzhalter: `*` innerhalb einer Ebene, `**` über Ebenen hinweg, `?` für ein Zeichen. |
| `Action` | `Remove`, `Keep` oder `Report` |
| `ContentOnly` | Nur den Inhalt löschen, den Ordner selbst behalten (z. B. `AppData\Local\Temp`) |
| `MinimumAgeDays` | Nur Dateien löschen, die seit N Tagen unverändert sind |

Eigene Regeldatei: `-CleanupRulesFile .\MeineRegeln.json`.
Einzelne Kategorien: `-RuleCategory Browser, Teams`.

## Sicherheitsnetze

Das Tool löscht in Produktivprofilen. Entsprechend defensiv ist es gebaut:

- **Gesperrte Container werden übersprungen.** Geprüft wird durch exklusives
  Öffnen der Datei — der zuverlässigste Test dafür, ob jemand angemeldet ist.
- **Harte Sperrliste.** `NTUSER.DAT`, `UsrClass.dat` und die zugehörigen
  Transaktionslogs überleben jede Regel, auch eine, die sie explizit nennt.
- **Der Profilstamm wird nie gelöscht.**
- **Ausbruchsversuche werden verworfen.** Ein Regelpfad mit `..` führt nicht
  aus dem Container heraus.
- **Reparse Points werden nur als Link entfernt**, nie rekursiv verfolgt — es
  werden also niemals Daten außerhalb des Containers gelöscht.
- **Includes gewinnen gegen Excludes**, auch mehrere Ebenen tief.
- **`-ReportOnly`** bindet schreibgeschützt ein und ändert garantiert nichts.
- **`-WhatIf`** wird durchgereicht.
- **Fehlerisolierung:** Ein defekter Container bricht den Gesamtlauf nicht ab.
- **Mounts werden immer aufgeräumt**, auch wenn ein Schritt fehlschlägt — sonst
  bliebe die Containerdatei dauerhaft gesperrt.

## Kompaktierungsmodi

| Modus | Beschreibung |
|---|---|
| `Full` | Vollständiger Scan. Höchste Einsparung, langsamster Lauf. **Standard.** |
| `Quick` | Nutzt nur die per Retrim gemeldeten Blöcke. Deutlich schneller. |
| `Retrim` | Meldet nur frei, verkleinert die Datei nicht (nur mit Hyper-V-Modul). |
| `Pretrimmed` | Überspringt den Retrim — Aufrufer garantiert ihn. |
| `Prezeroed` | Überspringt Retrim und Nullung. |

Bei vielen Containern und knappem Wartungsfenster ist `-CompactMode Quick` die
pragmatische Wahl: das Tool führt vorher ohnehin einen Retrim aus.

## Ausgabe

Je Container ein Objekt:

```
Container   : Profile_jdoe.vhdx
UserName    : jdoe
Status      : Completed
SizeBefore  : 42,3 GB   ->  SizeAfter : 18,7 GB
Saved       : 23,6 GB (55,79 %)
BytesDeleted: 23,9 GB in 184.291 Dateien
Duration    : 312,4 s
Details     : {…}   # je Regel: Pfad, Bytes, Dateien, Erfolg
```

Mit `-ReportPath` entstehen zusätzlich `<Pfad>.csv` (Übersicht) und
`<Pfad>.json` (inklusive aller Regeldetails).

## Geplanter Task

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

Das Konto braucht Vollzugriff auf die Container-Freigabe. Bei einer
Netzwerkfreigabe ist ein Dienstkonto meist besser geeignet als `SYSTEM`
(Computerkonto-Zugriff).

## Projektstruktur

```
FSLogix-Cleanup-Tool/
├── Invoke-FSLogixCleanup.ps1        Startskript für Konsole und geplanten Task
├── FSLogixCleanup/
│   ├── FSLogixCleanup.psd1          Modulmanifest
│   ├── FSLogixCleanup.psm1          Loader
│   ├── Config/
│   │   └── DefaultCleanupRules.json Cache-/Temp-Regelwerk
│   ├── Public/                      Invoke-FslCleanup, Get-FslContainer,
│   │                                Mount-/Dismount-FslContainer,
│   │                                Clear-FslContainer, Optimize-FslContainer,
│   │                                Import-FslRedirection, Test-FslPrerequisite
│   └── Private/                     Logging, Long-Path-Löschen, Pfad-Helfer
├── examples/
│   └── Redirections.xml             Kommentierte Vorlage
└── tests/
    ├── FSLogixCleanup.Tests.ps1     Pester 5 (plattformunabhängige Logik)
    └── Integration.Manual.ps1       Echter VHDX-Zyklus, Windows + Admin
```

## Tests

```powershell
# Unit-Tests (laufen auch ohne Adminrechte, auch unter PowerShell 7 auf Linux)
Invoke-Pester .\tests\FSLogixCleanup.Tests.ps1

# Integrationstest: erzeugt eine echte VHDX und prüft den vollen Zyklus
# Erfordert Windows und administrative Rechte.
.\tests\Integration.Manual.ps1
```

## Fehlersuche

| Symptom | Ursache / Abhilfe |
|---|---|
| „Container ist gesperrt" | Benutzer ist angemeldet. Im Wartungsfenster laufen lassen. |
| „Optimize-VHD nicht verfügbar" | Hyper-V-PowerShell-Modul installieren oder `-CompactMethod DiskPart`. |
| Kompaktierung gibt nichts frei | Fester statt dynamischer Datenträger, oder das Dateisystem im Container ist wirklich voll. Prüfen: `Get-VHD <Pfad>`. |
| „Keine nutzbare Partition gefunden" | Container beschädigt oder unformatiert. |
| Einzelne Pfade bleiben stehen | Antivirus hält Handles. Log auf `Debug`-Ebene prüfen: `-Debug`. |
| Lauf ist sehr langsam | `-SkipSizeCalculation` spart die Vorabvermessung, `-CompactMode Quick` die volle Kompaktierung. |

Ausführliches Log: `-LogPath C:\Logs\fslogix.log -Verbose`

## Lizenz

MIT — siehe [LICENSE](LICENSE).
