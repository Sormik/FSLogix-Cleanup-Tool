function Write-FslLog {
    <#
    .SYNOPSIS
        Schreibt eine Log-Zeile in die Konsole und optional in eine Logdatei.

    .DESCRIPTION
        Zentrale Logging-Funktion des Moduls. Das Ziel der Logdatei wird ueber
        Start-FslLogFile gesetzt und in $script:FslLogFile gehalten.
        Die Ausgabe auf der Konsole erfolgt ueber die regulaeren PowerShell-Streams
        (Verbose/Warning/Error/Information), damit das Verhalten ueber die
        Standard-Preference-Variablen steuerbar bleibt.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline)]
        [AllowEmptyString()]
        [string] $Message,

        [Parameter()]
        [ValidateSet('Debug', 'Verbose', 'Info', 'Warning', 'Error', 'Success')]
        [string] $Level = 'Info',

        [Parameter()]
        [string] $Container
    )

    process {
        $timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')
        $prefix = if ($Container) { "[{0}] " -f $Container } else { '' }
        $line = '{0} [{1,-7}] {2}{3}' -f $timestamp, $Level.ToUpperInvariant(), $prefix, $Message

        if ($script:FslLogFile) {
            try {
                # Mehrere Prozesse koennen parallel auf dieselbe Datei schreiben.
                # Ein fehlgeschlagener Log-Schreibvorgang darf den Lauf nie abbrechen.
                Add-Content -LiteralPath $script:FslLogFile -Value $line -Encoding UTF8 -ErrorAction Stop
            } catch {
                Write-Debug ("Logdatei nicht beschreibbar: {0}" -f $_.Exception.Message)
            }
        }

        switch ($Level) {
            'Debug'   { Write-Debug   $line }
            'Verbose' { Write-Verbose $line }
            'Warning' { Write-Warning ($prefix + $Message) }
            'Error'   { Write-Error   ($prefix + $Message) -ErrorAction Continue }
            'Success' { Write-Information -MessageData $line -InformationAction Continue }
            default   { Write-Information -MessageData $line -InformationAction Continue }
        }
    }
}

function Start-FslLogFile {
    <#
    .SYNOPSIS
        Legt die Logdatei fuer den aktuellen Lauf fest und schreibt den Kopf.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $directory = Split-Path -Path $Path -Parent
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        $null = New-Item -Path $directory -ItemType Directory -Force
    }

    $script:FslLogFile = $Path

    $header = @(
        '=' * 100
        'FSLogix Cleanup Tool - Lauf gestartet {0}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        'Host          : {0}' -f $env:COMPUTERNAME
        'Benutzer      : {0}\{1}' -f $env:USERDOMAIN, $env:USERNAME
        'PowerShell    : {0} ({1})' -f $PSVersionTable.PSVersion, $PSVersionTable.PSEdition
        'Modulversion  : {0}' -f $MyInvocation.MyCommand.Module.Version
        '=' * 100
    ) -join [Environment]::NewLine

    Set-Content -LiteralPath $Path -Value $header -Encoding UTF8
}

function Stop-FslLogFile {
    <#
    .SYNOPSIS
        Beendet das Logging in eine Datei.
    #>
    [CmdletBinding()]
    param()

    if ($script:FslLogFile) {
        Write-FslLog -Message ('Lauf beendet {0}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')) -Level Info
        $script:FslLogFile = $null
    }
}
