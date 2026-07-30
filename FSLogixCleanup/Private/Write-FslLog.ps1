function Write-FslLog {
    <#
    .SYNOPSIS
        Writes a log line to the console and, if configured, to a log file.

    .DESCRIPTION
        Central logging function of the module. The log file target is set by
        Start-FslLogFile and held in $script:FslLogFile.

        Console output goes through the regular PowerShell streams
        (Verbose/Warning/Error/Information) so that callers keep full control
        via the standard preference variables.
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
                # Several processes may append to the same file. A failed log
                # write must never abort the run.
                Add-Content -LiteralPath $script:FslLogFile -Value $line -Encoding UTF8 -ErrorAction Stop
            } catch {
                Write-Debug ("Log file not writable: {0}" -f $_.Exception.Message)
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
        Sets the log file for the current run and writes the header.

    .PARAMETER Path
        Target log file. Parent directories are created if missing.

    .PARAMETER Append
        Keep an existing file and append to it instead of overwriting. Used by
        the GUI, which invokes the cleanup once per container but wants a
        single consolidated log.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        [Parameter()]
        [switch] $Append
    )

    $directory = Split-Path -Path $Path -Parent
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        $null = New-Item -Path $directory -ItemType Directory -Force
    }

    $script:FslLogFile = $Path

    if ($Append -and (Test-Path -LiteralPath $Path)) {
        return
    }

    $header = @(
        '=' * 100
        'FSLogix Cleanup Tool - run started {0}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        'Host          : {0}' -f $env:COMPUTERNAME
        'User          : {0}\{1}' -f $env:USERDOMAIN, $env:USERNAME
        'PowerShell    : {0} ({1})' -f $PSVersionTable.PSVersion, $PSVersionTable.PSEdition
        'Module version: {0}' -f $MyInvocation.MyCommand.Module.Version
        '=' * 100
    ) -join [Environment]::NewLine

    Set-Content -LiteralPath $Path -Value $header -Encoding UTF8
}

function Stop-FslLogFile {
    <#
    .SYNOPSIS
        Stops logging to a file.
    #>
    [CmdletBinding()]
    param()

    if ($script:FslLogFile) {
        Write-FslLog -Message ('Run finished {0}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')) -Level Info
        $script:FslLogFile = $null
    }
}
