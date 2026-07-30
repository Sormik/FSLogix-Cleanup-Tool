function Import-FslRedirection {
    <#
    .SYNOPSIS
        Reads an FSLogix Redirections.xml and turns it into cleanup rules.

    .DESCRIPTION
        Redirections.xml controls which profile content is kept OUT of the
        Profile Container. When it is introduced or extended after the fact,
        the previously collected data stays inside the container and keeps
        occupying space forever.

        This function translates the XML into rule objects:
          - <Exclude> entries become delete rules (Action = 'Remove')
          - <Include> entries become protection rules (Action = 'Keep') and
            always win against a parent Exclude rule
          - ExcludeCommonFolders is evaluated as a bit mask and mapped to the
            affected known folders

        All paths are relative to the profile root (%USERPROFILE%, i.e. the
        'Profile' folder inside the mounted container).

    .PARAMETER Path
        Path to Redirections.xml.

    .PARAMETER IncludeCommonFolders
        Also turn the known folders flagged via ExcludeCommonFolders (Desktop,
        Documents, Pictures, ...) into delete rules. Without this switch they
        are only listed with Action = 'Report' - real user data lives there, so
        deleting it must be a deliberate decision.

    .EXAMPLE
        Import-FslRedirection -Path \\server\fslogix\Redirections.xml

    .OUTPUTS
        PSCustomObject with SourcePath, ExcludeCommonFolders and Rules.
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
        # Bit mask from the FSLogix documentation (ExcludeCommonFolders attribute).
        # Deliberately an array rather than [ordered]@{1='Contacts';...}: the
        # indexer of an OrderedDictionary treats an int as a POSITION, not a
        # key, so $map[4] would return the fifth entry instead of bit 4.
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
            throw "Redirections.xml not found: '$Path'"
        }

        Write-FslLog -Message ("Reading Redirections.xml: {0}" -f $Path) -Level Verbose

        try {
            [xml] $xml = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop
        } catch {
            throw "Redirections.xml could not be parsed as XML ('$Path'): $($_.Exception.Message)"
        }

        $root = $xml.FrxProfileFolderRedirection
        if ($null -eq $root) {
            throw "Invalid Redirections.xml ('$Path'): root element <FrxProfileFolderRedirection> is missing."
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
                Description  = "Exclude from Redirections.xml (Copy=$copyValue)"
            })
        }

        # --- <Includes> ----------------------------------------------------
        # Includes selectively re-enable a path inside a parent Exclude.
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
                Description  = 'Include from Redirections.xml - protected'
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
                    Description  = "ExcludeCommonFolders bit $($folder.Bit) ($($folder.Name))"
                })
            }
        }

        if ($matchedCommonFolders.Count -gt 0 -and -not $IncludeCommonFolders) {
            Write-FslLog -Level Verbose -Message (
                "ExcludeCommonFolders={0} is set ({1}). These folders are only reported. " +
                "Use -IncludeCommonFolders to delete them." -f $commonFoldersValue, ($matchedCommonFolders -join ', ')
            )
        }

        Write-FslLog -Level Verbose -Message (
            "Redirections.xml parsed: {0} exclude, {1} include, {2} common-folder rules." -f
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
        Loads additional cleanup rules from a JSON file.

    .DESCRIPTION
        Extends the rules derived from Redirections.xml with well-known cache
        and temp paths (browsers, Teams, Windows Error Reporting, ...) that
        FSLogix does not exclude by itself but which permanently occupy space
        inside the container. Default file: Config\DefaultCleanupRules.json.

        Rule format:
          {
            "Path": "AppData\\Local\\Temp",   path relative to the profile root, wildcards allowed
            "Action": "Remove",                Remove | Keep | Report
            "ContentOnly": true,               delete content only, keep the folder
            "MinimumAgeDays": 7,               only files older than N days
            "Description": "User temp"
          }

    .PARAMETER Path
        Path to the JSON rule file.

    .PARAMETER Category
        Optional filter on the categories defined in the rule file.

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
        throw "Rule file not found: '$Path'"
    }

    try {
        $json = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
    } catch {
        throw "Rule file could not be parsed as JSON ('$Path'): $($_.Exception.Message)"
    }

    $rules = [System.Collections.Generic.List[PSCustomObject]]::new()

    # Optional fields may be absent from the JSON, so read everything through
    # Get-FslProperty instead of accessing properties directly.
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

    Write-FslLog -Message ("Loaded {0} cleanup rules from '{1}'." -f $rules.Count, $Path) -Level Verbose

    [PSCustomObject]@{
        PSTypeName = 'FSLogix.CleanupRuleSet'
        SourcePath = (Resolve-Path -LiteralPath $Path).ProviderPath
        Rules      = $rules.ToArray()
    }
}
