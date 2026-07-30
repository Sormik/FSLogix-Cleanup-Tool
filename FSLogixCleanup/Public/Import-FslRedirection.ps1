function Import-FslRedirection {
    <#
    .SYNOPSIS
        Liest eine FSLogix Redirections.xml ein und erzeugt daraus Bereinigungsregeln.

    .DESCRIPTION
        Die Redirections.xml steuert, welche Profilinhalte NICHT in den
        Profile Container aufgenommen werden. Wird sie erst nachtraeglich
        eingefuehrt oder erweitert, verbleiben die zuvor eingesammelten Daten
        im Container und belegen dort dauerhaft Platz.

        Diese Funktion uebersetzt die XML in ein Regelobjekt:
          - <Exclude>-Eintraege werden zu Loeschregeln (Action = 'Remove')
          - <Include>-Eintraege werden zu Schutzregeln (Action = 'Keep') und
            gewinnen immer gegen eine uebergeordnete Exclude-Regel
          - ExcludeCommonFolders wird als Bitmaske ausgewertet und auf die
            betroffenen Known Folders abgebildet

        Alle Pfade sind relativ zur Profilwurzel (%USERPROFILE% bzw. dem
        Ordner 'Profile' innerhalb des gemounteten Containers).

    .PARAMETER Path
        Pfad zur Redirections.xml.

    .PARAMETER IncludeCommonFolders
        Uebernimmt die ueber ExcludeCommonFolders markierten Known Folders
        (Desktop, Dokumente, Bilder ...) ebenfalls als Loeschregeln.
        Ohne diesen Schalter werden sie nur als Regel mit Action = 'Report'
        gefuehrt - denn hier liegen echte Benutzerdaten, deren Loeschung
        eine bewusste Entscheidung sein muss.

    .EXAMPLE
        Import-FslRedirection -Path \\server\fslogix\Redirections.xml

    .OUTPUTS
        PSCustomObject mit SourcePath, ExcludeCommonFolders und Rules.
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [ValidateNotNullOrEmpty()]
        [Alias('FullName')]
        [string] $Path,

        [Parameter()]
        [switch] $IncludeCommonFolders
    )

    begin {
        # Bitmaske aus der FSLogix-Dokumentation (Attribut ExcludeCommonFolders).
        # Bewusst ein Array statt [ordered]@{1='Contacts';...}: der Indexer einer
        # OrderedDictionary greift bei einem int auf die POSITION zu, nicht auf
        # den Schluessel - $map[4] lieferte damit das fuenfte Element statt des
        # Eintrags mit Bit 4.
        $commonFolderMap = @(
            [PSCustomObject]@{ Bit = 1;  Name = 'Contacts' }
            [PSCustomObject]@{ Bit = 2;  Name = 'Desktop' }
            [PSCustomObject]@{ Bit = 4;  Name = 'Documents' }
            [PSCustomObject]@{ Bit = 8;  Name = 'Links' }
            [PSCustomObject]@{ Bit = 16; Name = 'Music' }
            [PSCustomObject]@{ Bit = 32; Name = 'Pictures' }
            [PSCustomObject]@{ Bit = 64; Name = 'Videos' }
        )
    }

    process {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
            throw "Redirections.xml nicht gefunden: '$Path'"
        }

        Write-FslLog -Message ("Lese Redirections.xml: {0}" -f $Path) -Level Verbose

        try {
            [xml] $xml = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop
        } catch {
            throw "Redirections.xml konnte nicht als XML gelesen werden ('$Path'): $($_.Exception.Message)"
        }

        $root = $xml.FrxProfileFolderRedirection
        if ($null -eq $root) {
            throw "Ungueltige Redirections.xml ('$Path'): Wurzelelement <FrxProfileFolderRedirection> fehlt."
        }

        $rules = [System.Collections.Generic.List[PSCustomObject]]::new()

        # --- <Excludes> ----------------------------------------------------
        foreach ($exclude in @($root.SelectNodes('Excludes/Exclude'))) {
            $relativePath = ([string]$exclude.InnerText).Trim()
            if ([string]::IsNullOrWhiteSpace($relativePath)) { continue }

            $copyValue = 0
            if ($exclude.HasAttribute('Copy')) {
                [void][int]::TryParse($exclude.GetAttribute('Copy'), [ref] $copyValue)
            }

            $rules.Add([PSCustomObject]@{
                RelativePath = $relativePath.Replace('/', '\').Trim('\')
                Action       = 'Remove'
                Source       = 'Exclude'
                Copy         = $copyValue
                Origin       = $Path
                Description  = "Exclude aus Redirections.xml (Copy=$copyValue)"
            })
        }

        # --- <Includes> ----------------------------------------------------
        # Includes heben eine uebergeordnete Exclude-Regel gezielt wieder auf.
        foreach ($include in @($root.SelectNodes('Includes/Include'))) {
            $relativePath = ([string]$include.InnerText).Trim()
            if ([string]::IsNullOrWhiteSpace($relativePath)) { continue }

            $copyValue = 0
            if ($include.HasAttribute('Copy')) {
                [void][int]::TryParse($include.GetAttribute('Copy'), [ref] $copyValue)
            }

            $rules.Add([PSCustomObject]@{
                RelativePath = $relativePath.Replace('/', '\').Trim('\')
                Action       = 'Keep'
                Source       = 'Include'
                Copy         = $copyValue
                Origin       = $Path
                Description  = 'Include aus Redirections.xml - wird geschuetzt'
            })
        }

        # --- ExcludeCommonFolders ------------------------------------------
        $commonFoldersValue = 0
        if ($root.HasAttribute('ExcludeCommonFolders')) {
            [void][int]::TryParse($root.GetAttribute('ExcludeCommonFolders'), [ref] $commonFoldersValue)
        }

        $matchedCommonFolders = @()
        if ($commonFoldersValue -gt 0) {
            foreach ($folder in $commonFolderMap) {
                if (($commonFoldersValue -band $folder.Bit) -eq 0) { continue }

                $matchedCommonFolders += $folder.Name

                $rules.Add([PSCustomObject]@{
                    RelativePath = $folder.Name
                    Action       = if ($IncludeCommonFolders) { 'Remove' } else { 'Report' }
                    Source       = 'CommonFolder'
                    Copy         = 0
                    Origin       = $Path
                    Description  = "ExcludeCommonFolders-Bit $($folder.Bit) ($($folder.Name))"
                })
            }
        }

        if ($matchedCommonFolders.Count -gt 0 -and -not $IncludeCommonFolders) {
            Write-FslLog -Level Verbose -Message (
                "ExcludeCommonFolders={0} gesetzt ({1}). Diese Ordner werden nur berichtet. " +
                "Zum Loeschen -IncludeCommonFolders verwenden." -f $commonFoldersValue, ($matchedCommonFolders -join ', ')
            )
        }

        Write-FslLog -Level Verbose -Message (
            "Redirections.xml eingelesen: {0} Exclude-, {1} Include-, {2} CommonFolder-Regeln." -f
                @($rules | Where-Object Source -eq 'Exclude').Count,
                @($rules | Where-Object Source -eq 'Include').Count,
                $matchedCommonFolders.Count
        )

        [PSCustomObject]@{
            PSTypeName           = 'FSLogix.RedirectionRuleSet'
            SourcePath           = (Resolve-Path -LiteralPath $Path).ProviderPath
            ExcludeCommonFolders = $commonFoldersValue
            CommonFolders        = $matchedCommonFolders
            Rules                = $rules.ToArray()
        }
    }
}

function Import-FslCleanupRule {
    <#
    .SYNOPSIS
        Laedt zusaetzliche Bereinigungsregeln aus einer JSON-Datei.

    .DESCRIPTION
        Ergaenzt die aus der Redirections.xml abgeleiteten Regeln um bekannte
        Cache- und Temp-Pfade (Browser, Teams, Windows Error Reporting ...),
        die FSLogix selbst nicht ausschliesst, aber dauerhaft Platz im Container
        belegen. Standarddatei: Config\DefaultCleanupRules.json.

        Format je Regel:
          {
            "Path": "AppData\\Local\\Temp",   Pfad relativ zur Profilwurzel, Wildcards erlaubt
            "Action": "Remove",                Remove | Keep | Report
            "ContentOnly": true,               nur Inhalt loeschen, Ordner behalten
            "MinimumAgeDays": 7,               nur Dateien aelter als N Tage
            "Description": "Benutzer-Temp"
          }

    .PARAMETER Path
        Pfad zur JSON-Regeldatei.

    .PARAMETER Category
        Optionaler Filter auf die Kategorien der Regeldatei.

    .EXAMPLE
        Import-FslCleanupRule -Path .\Config\DefaultCleanupRules.json -Category Browser, Temp
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [ValidateNotNullOrEmpty()]
        [string] $Path,

        [Parameter()]
        [string[]] $Category
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Regeldatei nicht gefunden: '$Path'"
    }

    try {
        $json = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
    } catch {
        throw "Regeldatei konnte nicht als JSON gelesen werden ('$Path'): $($_.Exception.Message)"
    }

    $rules = [System.Collections.Generic.List[PSCustomObject]]::new()

    # Optionale Felder duerfen in der JSON fehlen - daher konsequent ueber
    # Get-FslProperty lesen statt direkt zuzugreifen.
    foreach ($entry in @($json.Rules)) {
        $rulePath = [string](Get-FslProperty -InputObject $entry -Name 'Path')
        if ([string]::IsNullOrWhiteSpace($rulePath)) { continue }

        $ruleCategory = [string](Get-FslProperty -InputObject $entry -Name 'Category')
        if ($Category -and $ruleCategory -notin $Category) { continue }

        $rules.Add([PSCustomObject]@{
            RelativePath   = $rulePath.Replace('/', '\').Trim('\')
            Action         = [string](Get-FslProperty -InputObject $entry -Name 'Action' -Default 'Remove')
            Source         = 'CleanupRule'
            ContentOnly    = [bool](Get-FslProperty -InputObject $entry -Name 'ContentOnly' -Default $false)
            MinimumAgeDays = [int](Get-FslProperty -InputObject $entry -Name 'MinimumAgeDays' -Default 0)
            Category       = $ruleCategory
            Copy           = 0
            Origin         = $Path
            Description    = [string](Get-FslProperty -InputObject $entry -Name 'Description')
        })
    }

    Write-FslLog -Message ("{0} Bereinigungsregeln aus '{1}' geladen." -f $rules.Count, $Path) -Level Verbose

    [PSCustomObject]@{
        PSTypeName = 'FSLogix.CleanupRuleSet'
        SourcePath = (Resolve-Path -LiteralPath $Path).ProviderPath
        Rules      = $rules.ToArray()
    }
}
