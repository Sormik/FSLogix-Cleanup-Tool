function Show-FslCleanupGui {
    <#
    .SYNOPSIS
        Opens a Windows Forms interface for selecting containers and running
        the cleanup.

    .DESCRIPTION
        Lets an operator work without memorising parameters:
          - browse to the container share or a single VHD/VHDX
          - browse to the Redirections.xml
          - scan, then tick the containers to process
          - sort the list by any column (size sorts numerically) and hide
            Office (ODFC) containers with a single switch
          - set the options (analysis mode, extra rules, compaction passes ...)
          - watch the live log and the running GB total while it works

        The actual work happens in a background runspace, so the window stays
        responsive and the run can be cancelled between containers. Containers
        are processed one at a time through Invoke-FslCleanup, which keeps the
        GUI on exactly the same code path as the command line.

    .PARAMETER Path
        Pre-fills the container location.

    .PARAMETER RedirectionsXml
        Pre-fills the Redirections.xml path.

    .PARAMETER HideOdfc
        Start with Office (ODFC) containers hidden.

    .PARAMETER ShowDifferencingDisk
        Start with read-write differencing disks (RW.vhdx, *_RW.vhdx) visible.
        They are hidden by default because they are child disks of a parent
        VHD/VHDX and must not be compacted offline.

    .EXAMPLE
        Show-FslCleanupGui

    .EXAMPLE
        Show-FslCleanupGui -Path \\fs01\fslogix$ -RedirectionsXml \\fs01\fslogix$\Redirections.xml -HideOdfc

    .NOTES
        Requires Windows with Windows Forms available (Windows PowerShell 5.1
        or PowerShell 7 on Windows). A real run needs an elevated session; the
        scan works without elevation.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)]
        [string] $Path,

        [Parameter(Position = 1)]
        [string] $RedirectionsXml,

        [Parameter()]
        [switch] $HideOdfc,

        [Parameter()]
        [switch] $ShowDifferencingDisk
    )

    # --- Environment check ------------------------------------------------
    # This function deliberately contains no WinForms or System.Drawing type
    # literals. PowerShell compiles a whole function body on first invocation
    # and resolves the type literals in it while doing so - a reference to
    # [System.Drawing.Color] alone triggers the GDI+ static initializer, which
    # fails where the Windows Desktop runtime is missing. That failure would
    # happen before any try/catch in this body could run, leaving the caller
    # with an opaque "type initializer threw an exception".
    #
    # The UI therefore lives in New-FslCleanupWindow, which is only compiled
    # once the checks below have passed.

    if ($PSVersionTable.PSVersion.Major -ge 6 -and -not $global:IsWindows) {
        throw 'The graphical interface requires Windows. Use Invoke-FslCleanup on the command line instead.'
    }

    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        Add-Type -AssemblyName System.Drawing -ErrorAction Stop

        # Add-Type can succeed while the first actual use still fails. Probing
        # through a script block keeps the type resolution inside this try,
        # because a script block body is compiled when it is invoked.
        $null = & { [System.Windows.Forms.Application]::EnableVisualStyles() }
        $null = & { [System.Drawing.Color]::White }
    } catch {
        throw "The graphical interface requires Windows Forms, which is unavailable here ($($_.Exception.Message)). Use Invoke-FslCleanup on the command line instead."
    }

    New-FslCleanupWindow -Path $Path -RedirectionsXml $RedirectionsXml `
                         -HideOdfc:$HideOdfc -ShowDifferencingDisk:$ShowDifferencingDisk
}

function New-FslCleanupWindow {
    <#
    .SYNOPSIS
        Builds and shows the Windows Forms window. Internal to the module.

    .DESCRIPTION
        Separated from Show-FslCleanupGui on purpose: everything that
        references WinForms or System.Drawing types lives here, so it is only
        compiled after Show-FslCleanupGui has confirmed those assemblies
        actually work. See the comment in Show-FslCleanupGui for why that
        matters.
    #>
    [CmdletBinding()]
    param(
        [Parameter()]
        [string] $Path,

        [Parameter()]
        [string] $RedirectionsXml,

        [Parameter()]
        [switch] $HideOdfc,

        [Parameter()]
        [switch] $ShowDifferencingDisk
    )

    $modulePath = Join-Path -Path $script:FslModuleRoot -ChildPath 'FSLogixCleanup.psd1'
    $isElevated = Test-FslElevation

    # Shared state between the UI thread and the worker runspace.
    $state = [hashtable]::Synchronized(@{
        Cancel   = $false
        Queue    = [System.Collections.Queue]::Synchronized([System.Collections.Queue]::new())
        Results  = [System.Collections.ArrayList]::Synchronized([System.Collections.ArrayList]::new())
        Done     = 0
        Total    = 0
        Current  = ''
        Finished = $false
    })

    $script:FslGuiShell     = $null
    $script:FslGuiHandle    = $null
    $script:FslGuiRunspace  = $null

    # All scanned containers plus a path -> container lookup, so list handlers
    # never have to parse display strings back into data.
    $script:FslGuiContainers = @()
    $script:FslGuiByPath     = @{}

    # Checked paths survive re-sorting and re-filtering of the list.
    $script:FslGuiChecked = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

    # Sort state. Size descending by default - the big containers are the ones
    # worth cleaning, so they belong at the top.
    $script:FslGuiSortColumn     = 3
    $script:FslGuiSortDescending = $true

    # Guards the check handlers while the list is being rebuilt.
    $script:FslGuiSuppressEvents = $false

    # Column index -> property to sort by. Size and date sort on the real
    # values, not on the formatted text ('9 GB' would otherwise sort after
    # '10 GB').
    $sortProperties = @{
        0 = 'Name'
        1 = 'UserName'
        2 = 'ContainerType'
        3 = 'SizeBytes'
        4 = 'LastWriteTime'
        5 = 'IsLocked'
    }
    $baseColumnTitles = @('Container', 'User', 'Type', 'Size', 'Last write', 'State')

    # =====================================================================
    #  Form and controls
    # =====================================================================
    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'FSLogix Cleanup Tool'
    $form.Size = New-Object System.Drawing.Size(1080, 830)
    $form.MinimumSize = New-Object System.Drawing.Size(960, 740)
    $form.StartPosition = 'CenterScreen'
    $form.Font = New-Object System.Drawing.Font('Segoe UI', 9)

    # --- Source group ----------------------------------------------------
    $sourceGroup = New-Object System.Windows.Forms.GroupBox
    $sourceGroup.Text = ' Source '
    $sourceGroup.Location = New-Object System.Drawing.Point(12, 10)
    $sourceGroup.Size = New-Object System.Drawing.Size(1040, 108)
    $sourceGroup.Anchor = 'Top, Left, Right'
    $form.Controls.Add($sourceGroup)

    $labelPath = New-Object System.Windows.Forms.Label
    $labelPath.Text = 'Container location:'
    $labelPath.Location = New-Object System.Drawing.Point(14, 28)
    $labelPath.Size = New-Object System.Drawing.Size(130, 20)
    $sourceGroup.Controls.Add($labelPath)

    $textPath = New-Object System.Windows.Forms.TextBox
    $textPath.Location = New-Object System.Drawing.Point(150, 25)
    $textPath.Size = New-Object System.Drawing.Size(700, 23)
    $textPath.Anchor = 'Top, Left, Right'
    $textPath.Text = $Path
    $sourceGroup.Controls.Add($textPath)

    $buttonBrowsePath = New-Object System.Windows.Forms.Button
    $buttonBrowsePath.Text = 'Folder...'
    $buttonBrowsePath.Location = New-Object System.Drawing.Point(858, 24)
    $buttonBrowsePath.Size = New-Object System.Drawing.Size(80, 25)
    $buttonBrowsePath.Anchor = 'Top, Right'
    $sourceGroup.Controls.Add($buttonBrowsePath)

    $buttonBrowseFile = New-Object System.Windows.Forms.Button
    $buttonBrowseFile.Text = 'File...'
    $buttonBrowseFile.Location = New-Object System.Drawing.Point(944, 24)
    $buttonBrowseFile.Size = New-Object System.Drawing.Size(80, 25)
    $buttonBrowseFile.Anchor = 'Top, Right'
    $sourceGroup.Controls.Add($buttonBrowseFile)

    $labelXml = New-Object System.Windows.Forms.Label
    $labelXml.Text = 'Redirections.xml:'
    $labelXml.Location = New-Object System.Drawing.Point(14, 64)
    $labelXml.Size = New-Object System.Drawing.Size(130, 20)
    $sourceGroup.Controls.Add($labelXml)

    $textXml = New-Object System.Windows.Forms.TextBox
    $textXml.Location = New-Object System.Drawing.Point(150, 61)
    $textXml.Size = New-Object System.Drawing.Size(700, 23)
    $textXml.Anchor = 'Top, Left, Right'
    $textXml.Text = $RedirectionsXml
    $sourceGroup.Controls.Add($textXml)

    $buttonBrowseXml = New-Object System.Windows.Forms.Button
    $buttonBrowseXml.Text = 'Browse...'
    $buttonBrowseXml.Location = New-Object System.Drawing.Point(858, 60)
    $buttonBrowseXml.Size = New-Object System.Drawing.Size(80, 25)
    $buttonBrowseXml.Anchor = 'Top, Right'
    $sourceGroup.Controls.Add($buttonBrowseXml)

    $buttonScan = New-Object System.Windows.Forms.Button
    $buttonScan.Text = 'Scan'
    $buttonScan.Location = New-Object System.Drawing.Point(944, 60)
    $buttonScan.Size = New-Object System.Drawing.Size(80, 25)
    $buttonScan.Anchor = 'Top, Right'
    $sourceGroup.Controls.Add($buttonScan)

    # --- Container list --------------------------------------------------
    $listGroup = New-Object System.Windows.Forms.GroupBox
    $listGroup.Text = ' Containers '
    $listGroup.Location = New-Object System.Drawing.Point(12, 126)
    $listGroup.Size = New-Object System.Drawing.Size(740, 300)
    $listGroup.Anchor = 'Top, Bottom, Left, Right'
    $form.Controls.Add($listGroup)

    $listView = New-Object System.Windows.Forms.ListView
    $listView.Location = New-Object System.Drawing.Point(12, 22)
    $listView.Size = New-Object System.Drawing.Size(716, 238)
    $listView.Anchor = 'Top, Bottom, Left, Right'
    $listView.View = 'Details'
    $listView.CheckBoxes = $true
    $listView.FullRowSelect = $true
    $listView.GridLines = $true
    $listView.HideSelection = $false
    $null = $listView.Columns.Add($baseColumnTitles[0], 230)
    $null = $listView.Columns.Add($baseColumnTitles[1], 115)
    $null = $listView.Columns.Add($baseColumnTitles[2], 65)
    $null = $listView.Columns.Add($baseColumnTitles[3], 90)
    $null = $listView.Columns.Add($baseColumnTitles[4], 125)
    $null = $listView.Columns.Add($baseColumnTitles[5], 65)
    $listGroup.Controls.Add($listView)

    $buttonSelectAll = New-Object System.Windows.Forms.Button
    $buttonSelectAll.Text = 'Select all'
    $buttonSelectAll.Location = New-Object System.Drawing.Point(12, 266)
    $buttonSelectAll.Size = New-Object System.Drawing.Size(85, 25)
    $buttonSelectAll.Anchor = 'Bottom, Left'
    $listGroup.Controls.Add($buttonSelectAll)

    $buttonSelectNone = New-Object System.Windows.Forms.Button
    $buttonSelectNone.Text = 'Select none'
    $buttonSelectNone.Location = New-Object System.Drawing.Point(103, 266)
    $buttonSelectNone.Size = New-Object System.Drawing.Size(85, 25)
    $buttonSelectNone.Anchor = 'Bottom, Left'
    $listGroup.Controls.Add($buttonSelectNone)

    $buttonInvert = New-Object System.Windows.Forms.Button
    $buttonInvert.Text = 'Invert'
    $buttonInvert.Location = New-Object System.Drawing.Point(194, 266)
    $buttonInvert.Size = New-Object System.Drawing.Size(66, 25)
    $buttonInvert.Anchor = 'Bottom, Left'
    $listGroup.Controls.Add($buttonInvert)

    $checkHideOdfc = New-Object System.Windows.Forms.CheckBox
    $checkHideOdfc.Text = 'Hide ODFC'
    $checkHideOdfc.Location = New-Object System.Drawing.Point(268, 269)
    $checkHideOdfc.Size = New-Object System.Drawing.Size(92, 22)
    $checkHideOdfc.Anchor = 'Bottom, Left'
    $checkHideOdfc.Checked = [bool]$HideOdfc
    $listGroup.Controls.Add($checkHideOdfc)

    # Differencing disks are hidden by default: they are child disks, not the
    # profile store, and must not be compacted offline.
    $checkHideRw = New-Object System.Windows.Forms.CheckBox
    $checkHideRw.Text = 'Hide RW'
    $checkHideRw.Location = New-Object System.Drawing.Point(364, 269)
    $checkHideRw.Size = New-Object System.Drawing.Size(78, 22)
    $checkHideRw.Anchor = 'Bottom, Left'
    $checkHideRw.Checked = -not $ShowDifferencingDisk
    $listGroup.Controls.Add($checkHideRw)

    $labelSelection = New-Object System.Windows.Forms.Label
    $labelSelection.Text = 'No containers scanned yet.'
    $labelSelection.Location = New-Object System.Drawing.Point(446, 271)
    $labelSelection.Size = New-Object System.Drawing.Size(280, 20)
    $labelSelection.Anchor = 'Bottom, Left, Right'
    $listGroup.Controls.Add($labelSelection)

    # --- Options ---------------------------------------------------------
    $optionsGroup = New-Object System.Windows.Forms.GroupBox
    $optionsGroup.Text = ' Options '
    $optionsGroup.Location = New-Object System.Drawing.Point(760, 126)
    $optionsGroup.Size = New-Object System.Drawing.Size(292, 300)
    $optionsGroup.Anchor = 'Top, Bottom, Right'
    $form.Controls.Add($optionsGroup)

    $checkReportOnly = New-Object System.Windows.Forms.CheckBox
    $checkReportOnly.Text = 'Analysis only (change nothing)'
    $checkReportOnly.Location = New-Object System.Drawing.Point(14, 26)
    $checkReportOnly.Size = New-Object System.Drawing.Size(265, 22)
    $checkReportOnly.Checked = $true
    $optionsGroup.Controls.Add($checkReportOnly)

    $checkDefaultRules = New-Object System.Windows.Forms.CheckBox
    $checkDefaultRules.Text = 'Include default cache rules'
    $checkDefaultRules.Location = New-Object System.Drawing.Point(14, 52)
    $checkDefaultRules.Size = New-Object System.Drawing.Size(265, 22)
    $optionsGroup.Controls.Add($checkDefaultRules)

    $checkRecycleBin = New-Object System.Windows.Forms.CheckBox
    $checkRecycleBin.Text = 'Empty recycle bin'
    $checkRecycleBin.Location = New-Object System.Drawing.Point(14, 78)
    $checkRecycleBin.Size = New-Object System.Drawing.Size(265, 22)
    $optionsGroup.Controls.Add($checkRecycleBin)

    $checkCommonFolders = New-Object System.Windows.Forms.CheckBox
    $checkCommonFolders.Text = 'Also delete known folders'
    $checkCommonFolders.Location = New-Object System.Drawing.Point(14, 104)
    $checkCommonFolders.Size = New-Object System.Drawing.Size(265, 22)
    $optionsGroup.Controls.Add($checkCommonFolders)

    $checkSkipCompact = New-Object System.Windows.Forms.CheckBox
    $checkSkipCompact.Text = 'Clean only (no compaction)'
    $checkSkipCompact.Location = New-Object System.Drawing.Point(14, 130)
    $checkSkipCompact.Size = New-Object System.Drawing.Size(265, 22)
    $optionsGroup.Controls.Add($checkSkipCompact)

    $labelAge = New-Object System.Windows.Forms.Label
    $labelAge.Text = 'Min. file age (days):'
    $labelAge.Location = New-Object System.Drawing.Point(14, 162)
    $labelAge.Size = New-Object System.Drawing.Size(150, 20)
    $optionsGroup.Controls.Add($labelAge)

    $numericAge = New-Object System.Windows.Forms.NumericUpDown
    $numericAge.Location = New-Object System.Drawing.Point(180, 159)
    $numericAge.Size = New-Object System.Drawing.Size(96, 23)
    $numericAge.Minimum = 0
    $numericAge.Maximum = 3650
    $optionsGroup.Controls.Add($numericAge)

    $labelMode = New-Object System.Windows.Forms.Label
    $labelMode.Text = 'Compaction mode:'
    $labelMode.Location = New-Object System.Drawing.Point(14, 192)
    $labelMode.Size = New-Object System.Drawing.Size(150, 20)
    $optionsGroup.Controls.Add($labelMode)

    $comboMode = New-Object System.Windows.Forms.ComboBox
    $comboMode.Location = New-Object System.Drawing.Point(180, 189)
    $comboMode.Size = New-Object System.Drawing.Size(96, 23)
    $comboMode.DropDownStyle = 'DropDownList'
    $null = $comboMode.Items.AddRange(@('Full', 'Quick', 'Pretrimmed', 'Prezeroed'))
    $comboMode.SelectedItem = 'Full'
    $optionsGroup.Controls.Add($comboMode)

    $labelMethod = New-Object System.Windows.Forms.Label
    $labelMethod.Text = 'Compaction method:'
    $labelMethod.Location = New-Object System.Drawing.Point(14, 222)
    $labelMethod.Size = New-Object System.Drawing.Size(150, 20)
    $optionsGroup.Controls.Add($labelMethod)

    $comboMethod = New-Object System.Windows.Forms.ComboBox
    $comboMethod.Location = New-Object System.Drawing.Point(180, 219)
    $comboMethod.Size = New-Object System.Drawing.Size(96, 23)
    $comboMethod.DropDownStyle = 'DropDownList'
    $null = $comboMethod.Items.AddRange(@('Auto', 'OptimizeVHD', 'DiskPart'))
    $comboMethod.SelectedItem = 'Auto'
    $optionsGroup.Controls.Add($comboMethod)

    $labelPasses = New-Object System.Windows.Forms.Label
    $labelPasses.Text = 'Compaction passes:'
    $labelPasses.Location = New-Object System.Drawing.Point(14, 252)
    $labelPasses.Size = New-Object System.Drawing.Size(150, 20)
    $optionsGroup.Controls.Add($labelPasses)

    $numericPasses = New-Object System.Windows.Forms.NumericUpDown
    $numericPasses.Location = New-Object System.Drawing.Point(180, 249)
    $numericPasses.Size = New-Object System.Drawing.Size(96, 23)
    $numericPasses.Minimum = 1
    $numericPasses.Maximum = 10
    $numericPasses.Value = 2
    $optionsGroup.Controls.Add($numericPasses)

    # --- Log -------------------------------------------------------------
    $logGroup = New-Object System.Windows.Forms.GroupBox
    $logGroup.Text = ' Log '
    $logGroup.Location = New-Object System.Drawing.Point(12, 434)
    $logGroup.Size = New-Object System.Drawing.Size(1040, 246)
    $logGroup.Anchor = 'Bottom, Left, Right'
    $form.Controls.Add($logGroup)

    $textLog = New-Object System.Windows.Forms.TextBox
    $textLog.Location = New-Object System.Drawing.Point(12, 22)
    $textLog.Size = New-Object System.Drawing.Size(1016, 214)
    $textLog.Anchor = 'Top, Bottom, Left, Right'
    $textLog.Multiline = $true
    $textLog.ReadOnly = $true
    $textLog.ScrollBars = 'Both'
    $textLog.WordWrap = $false
    $textLog.BackColor = [System.Drawing.Color]::White
    $textLog.Font = New-Object System.Drawing.Font('Consolas', 8.5)
    $logGroup.Controls.Add($textLog)

    # --- Status bar and action buttons ------------------------------------
    $progressBar = New-Object System.Windows.Forms.ProgressBar
    $progressBar.Location = New-Object System.Drawing.Point(12, 690)
    $progressBar.Size = New-Object System.Drawing.Size(500, 22)
    $progressBar.Anchor = 'Bottom, Left'
    $form.Controls.Add($progressBar)

    $labelStatus = New-Object System.Windows.Forms.Label
    $labelStatus.Text = 'Ready.'
    $labelStatus.Location = New-Object System.Drawing.Point(520, 693)
    $labelStatus.Size = New-Object System.Drawing.Size(260, 20)
    $labelStatus.Anchor = 'Bottom, Left'
    $form.Controls.Add($labelStatus)

    $buttonStart = New-Object System.Windows.Forms.Button
    $buttonStart.Text = 'Start'
    $buttonStart.Location = New-Object System.Drawing.Point(796, 686)
    $buttonStart.Size = New-Object System.Drawing.Size(80, 30)
    $buttonStart.Anchor = 'Bottom, Right'
    $form.Controls.Add($buttonStart)

    $buttonCancel = New-Object System.Windows.Forms.Button
    $buttonCancel.Text = 'Cancel'
    $buttonCancel.Location = New-Object System.Drawing.Point(882, 686)
    $buttonCancel.Size = New-Object System.Drawing.Size(80, 30)
    $buttonCancel.Anchor = 'Bottom, Right'
    $buttonCancel.Enabled = $false
    $form.Controls.Add($buttonCancel)

    $buttonClose = New-Object System.Windows.Forms.Button
    $buttonClose.Text = 'Close'
    $buttonClose.Location = New-Object System.Drawing.Point(968, 686)
    $buttonClose.Size = New-Object System.Drawing.Size(80, 30)
    $buttonClose.Anchor = 'Bottom, Right'
    $form.Controls.Add($buttonClose)

    # Running totals - the number the operator actually cares about, kept out
    # of the log so it stays visible without scrolling.
    $labelTotals = New-Object System.Windows.Forms.Label
    $labelTotals.Location = New-Object System.Drawing.Point(12, 724)
    $labelTotals.Size = New-Object System.Drawing.Size(1036, 26)
    $labelTotals.Anchor = 'Bottom, Left, Right'
    $labelTotals.TextAlign = 'MiddleLeft'
    $labelTotals.BorderStyle = 'FixedSingle'
    $labelTotals.Font = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
    $labelTotals.Text = '  Total: 0.00 GB deleted   |   0.00 GB reclaimed on disk   |   0 containers'
    $form.Controls.Add($labelTotals)

    # =====================================================================
    #  Helpers
    # =====================================================================
    $appendLog = {
        param([string] $Text)
        if ([string]::IsNullOrEmpty($Text)) { return }
        $textLog.AppendText($Text + [Environment]::NewLine)
    }

    $formatTotals = {
        param($Total, [string] $Prefix = 'Total')

        '  {0}: {1:N2} GB deleted   |   {2:N2} GB reclaimed on disk   |   {3} container(s){4}' -f
            $Prefix,
            $Total.DeletedGB,
            $Total.ReclaimedGB,
            $Total.ContainerCount,
            $(if ($Total.ErrorCount -gt 0) { "   |   $($Total.ErrorCount) with errors" } else { '' })
    }

    $updateTotals = {
        param([string] $Prefix = 'Total')

        $results = @($state.Results.ToArray())
        $total = Get-FslCleanupTotal -Summary $results
        $labelTotals.Text = & $formatTotals $total $Prefix
        $total
    }

    $updateSelectionLabel = {
        $visible = $listView.Items.Count
        $checkedVisible = @($listView.CheckedItems).Count
        $hidden = $script:FslGuiContainers.Count - $visible

        $text = '{0} of {1} shown container(s) selected' -f $checkedVisible, $visible
        if ($hidden -gt 0) { $text += ' ({0} hidden)' -f $hidden }
        $labelSelection.Text = $text
    }

    # Rebuilds the list from the scanned data, applying the ODFC filter and the
    # current sort. Sorting happens on the objects, so Size is compared
    # numerically rather than as formatted text.
    $refreshList = {
        $script:FslGuiSuppressEvents = $true
        $listView.BeginUpdate()

        try {
            $listView.Items.Clear()

            $visible = @($script:FslGuiContainers)
            if ($checkHideOdfc.Checked) {
                $visible = @($visible | Where-Object { $_.ContainerType -ne 'ODFC' })
            }
            if ($checkHideRw.Checked) {
                $visible = @($visible | Where-Object { $_.ContainerType -ne 'RW' })
            }

            $property = $sortProperties[$script:FslGuiSortColumn]
            if ($property) {
                $visible = @($visible | Sort-Object -Property $property -Descending:$script:FslGuiSortDescending)
            }

            foreach ($container in $visible) {
                $item = New-Object System.Windows.Forms.ListViewItem($container.Name)
                $null = $item.SubItems.Add([string]$container.UserName)
                $null = $item.SubItems.Add([string]$container.ContainerType)
                $null = $item.SubItems.Add((Format-FslByteSize $container.SizeBytes))
                $null = $item.SubItems.Add($container.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))
                $null = $item.SubItems.Add($(if ($container.IsLocked) { 'In use' } else { 'Free' }))
                $item.Tag = $container.Path

                if ($container.IsLocked) {
                    $item.ForeColor = [System.Drawing.Color]::Gray
                } else {
                    $item.Checked = $script:FslGuiChecked.Contains($container.Path)
                }

                $null = $listView.Items.Add($item)
            }

            # Show the sort direction in the header of the active column.
            for ($i = 0; $i -lt $listView.Columns.Count; $i++) {
                $listView.Columns[$i].Text = if ($i -eq $script:FslGuiSortColumn) {
                    '{0} {1}' -f $baseColumnTitles[$i], $(if ($script:FslGuiSortDescending) { [char]0x25BC } else { [char]0x25B2 })
                } else {
                    $baseColumnTitles[$i]
                }
            }
        } finally {
            $listView.EndUpdate()
            $script:FslGuiSuppressEvents = $false
            & $updateSelectionLabel
        }
    }

    $setBusy = {
        param([bool] $Busy)
        $buttonStart.Enabled       = (-not $Busy) -and $isElevated
        $buttonScan.Enabled        = -not $Busy
        $buttonCancel.Enabled      = $Busy
        $buttonBrowsePath.Enabled  = -not $Busy
        $buttonBrowseFile.Enabled  = -not $Busy
        $buttonBrowseXml.Enabled   = -not $Busy
        $optionsGroup.Enabled      = -not $Busy
        $listView.Enabled          = -not $Busy
        $buttonSelectAll.Enabled   = -not $Busy
        $buttonSelectNone.Enabled  = -not $Busy
        $buttonInvert.Enabled      = -not $Busy
        $checkHideOdfc.Enabled     = -not $Busy
    }

    # =====================================================================
    #  Event handlers
    # =====================================================================
    $buttonBrowsePath.Add_Click({
        $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
        $dialog.Description = 'Select the folder containing the FSLogix containers'
        if ($textPath.Text -and (Test-Path -LiteralPath $textPath.Text)) {
            $dialog.SelectedPath = $textPath.Text
        }
        if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            $textPath.Text = $dialog.SelectedPath
        }
    })

    $buttonBrowseFile.Add_Click({
        $dialog = New-Object System.Windows.Forms.OpenFileDialog
        $dialog.Title = 'Select a container file'
        $dialog.Filter = 'FSLogix containers (*.vhdx;*.vhd)|*.vhdx;*.vhd|All files (*.*)|*.*'
        if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            $textPath.Text = $dialog.FileName
        }
    })

    $buttonBrowseXml.Add_Click({
        $dialog = New-Object System.Windows.Forms.OpenFileDialog
        $dialog.Title = 'Select Redirections.xml'
        $dialog.Filter = 'XML files (*.xml)|*.xml|All files (*.*)|*.*'
        if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            $textXml.Text = $dialog.FileName
        }
    })

    $buttonScan.Add_Click({
        if ([string]::IsNullOrWhiteSpace($textPath.Text)) {
            [void][System.Windows.Forms.MessageBox]::Show(
                'Please choose a container location first.', 'FSLogix Cleanup Tool',
                [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
            return
        }
        if (-not (Test-Path -LiteralPath $textPath.Text)) {
            [void][System.Windows.Forms.MessageBox]::Show(
                "Path not reachable:`n$($textPath.Text)", 'FSLogix Cleanup Tool',
                [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
            return
        }

        $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        & $appendLog ('Scanning "{0}" ...' -f $textPath.Text)

        try {
            # -IncludeLocked so that in-use containers are visible but cannot
            # be ticked - far less confusing than silently hiding them.
            $script:FslGuiContainers = @(Get-FslContainer -Path $textPath.Text -IncludeLocked)

            $script:FslGuiByPath = @{}
            $script:FslGuiChecked.Clear()

            foreach ($container in $script:FslGuiContainers) {
                $script:FslGuiByPath[$container.Path] = $container
                # Preselect everything that can actually be processed.
                if (-not $container.IsLocked) { $null = $script:FslGuiChecked.Add($container.Path) }
            }

            & $refreshList

            $locked = @($script:FslGuiContainers | Where-Object IsLocked).Count
            $odfc = @($script:FslGuiContainers | Where-Object { $_.ContainerType -eq 'ODFC' }).Count
            $rw = @($script:FslGuiContainers | Where-Object { $_.ContainerType -eq 'RW' }).Count
            $totalSize = ($script:FslGuiContainers | Measure-Object -Property SizeBytes -Sum).Sum

            & $appendLog ('Found {0} container(s): {1} in use (not selectable), {2} Office (ODFC), {3} differencing (RW). Total size on disk: {4}.' -f
                $script:FslGuiContainers.Count, $locked, $odfc, $rw, (Format-FslByteSize $totalSize))

            if ($rw -gt 0 -and $checkHideRw.Checked) {
                & $appendLog ('{0} differencing disk(s) are hidden - they are child disks and must not be compacted offline.' -f $rw)
            }
        } catch {
            & $appendLog ('Scan failed: {0}' -f $_.Exception.Message)
        } finally {
            $form.Cursor = [System.Windows.Forms.Cursors]::Default
        }
    })

    # Click a column header to sort by it; click the same one again to reverse.
    $listView.Add_ColumnClick({
        param($eventSender, $eventArgs)

        if ($listView.Items.Count -eq 0) { return }

        if ($eventArgs.Column -eq $script:FslGuiSortColumn) {
            $script:FslGuiSortDescending = -not $script:FslGuiSortDescending
        } else {
            $script:FslGuiSortColumn = $eventArgs.Column
            # Size and date are most useful largest/newest first, text A-Z.
            $script:FslGuiSortDescending = $eventArgs.Column -in 3, 4
        }

        & $refreshList
    })

    # A locked container must never become checked, however the user clicks.
    $listView.Add_ItemCheck({
        param($eventSender, $eventArgs)

        if ($script:FslGuiSuppressEvents) { return }

        $item = $listView.Items[$eventArgs.Index]
        $container = $script:FslGuiByPath[[string]$item.Tag]

        if ($eventArgs.NewValue -eq [System.Windows.Forms.CheckState]::Checked -and
            $container -and $container.IsLocked) {
            $eventArgs.NewValue = [System.Windows.Forms.CheckState]::Unchecked
        }
    })

    # Remember the selection by path so it survives sorting and filtering.
    $listView.Add_ItemChecked({
        param($eventSender, $eventArgs)

        if ($script:FslGuiSuppressEvents) { return }

        $path = [string]$eventArgs.Item.Tag
        if ($eventArgs.Item.Checked) {
            $null = $script:FslGuiChecked.Add($path)
        } else {
            $null = $script:FslGuiChecked.Remove($path)
        }

        & $updateSelectionLabel
    })

    $buttonSelectAll.Add_Click({
        foreach ($item in $listView.Items) { $item.Checked = $true }
    })

    $buttonSelectNone.Add_Click({
        foreach ($item in $listView.Items) { $item.Checked = $false }
    })

    $buttonInvert.Add_Click({
        foreach ($item in $listView.Items) { $item.Checked = -not $item.Checked }
    })

    # Hidden containers stay selected in the backing set but are not part of the
    # run - only what the list shows is processed.
    $checkHideOdfc.Add_CheckedChanged({ & $refreshList })
    $checkHideRw.Add_CheckedChanged({ & $refreshList })

    # --- Timer that drains the worker queue -------------------------------
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 200

    $timer.Add_Tick({
        while ($state.Queue.Count -gt 0) {
            & $appendLog ([string]$state.Queue.Dequeue())
        }

        if ($state.Total -gt 0) {
            $percent = [Math]::Min(100, [int](($state.Done / $state.Total) * 100))
            $progressBar.Value = $percent
            $labelStatus.Text = '{0}/{1} - {2}' -f $state.Done, $state.Total, $state.Current
        }

        # Running total, so long runs show progress in GB, not just in count.
        $null = & $updateTotals 'Running total'

        if (-not $state.Finished) { return }

        # --- Run has ended -----------------------------------------------
        $timer.Stop()

        # Drain once more: the worker may have enqueued its final lines between
        # the loop above and setting Finished.
        while ($state.Queue.Count -gt 0) {
            & $appendLog ([string]$state.Queue.Dequeue())
        }

        try {
            if ($script:FslGuiShell -and $script:FslGuiHandle) {
                $null = $script:FslGuiShell.EndInvoke($script:FslGuiHandle)
            }
        } catch {
            & $appendLog ('Worker ended with an error: {0}' -f $_.Exception.Message)
        } finally {
            if ($script:FslGuiShell)    { $script:FslGuiShell.Dispose();    $script:FslGuiShell = $null }
            if ($script:FslGuiRunspace) { $script:FslGuiRunspace.Dispose(); $script:FslGuiRunspace = $null }
            $script:FslGuiHandle = $null
        }

        $total = & $updateTotals 'Total'

        if ($total.ContainerCount -gt 0) {
            & $appendLog ''
            & $appendLog ('=' * 78)
            & $appendLog ('TOTAL OVER {0} CONTAINER(S){1}' -f $total.ContainerCount,
                $(if ($total.ErrorCount -gt 0) { " - $($total.ErrorCount) with errors" } else { '' }))
            & $appendLog ('=' * 78)
            & $appendLog ('Data deleted        : {0:N2} GB  ({1} across {2:N0} files)' -f $total.DeletedGB, $total.DeletedFriendly, $total.FilesDeleted)
            & $appendLog ('Container size before: {0:N2} GB  ({1})' -f $total.SizeBeforeGB, $total.SizeBeforeFriendly)
            & $appendLog ('Container size after : {0:N2} GB  ({1})' -f $total.SizeAfterGB, $total.SizeAfterFriendly)
            & $appendLog ('RECLAIMED ON DISK    : {0:N2} GB  ({1}, {2} %)' -f $total.ReclaimedGB, $total.ReclaimedFriendly, $total.ReclaimedPercent)
            & $appendLog ('Average per container: {0:N2} GB' -f $total.AverageReclaimedGB)
            & $appendLog ('=' * 78)
        }

        $labelStatus.Text = if ($state.Cancel) { 'Cancelled.' } else { 'Finished.' }
        $progressBar.Value = 100
        & $setBusy $false
    })

    # --- Start ------------------------------------------------------------
    $buttonStart.Add_Click({
        # Only what the list currently shows is processed - a hidden ODFC
        # container is never touched, even if it was ticked before hiding.
        $selected = @($listView.CheckedItems | ForEach-Object { [string]$_.Tag })

        if ($selected.Count -eq 0) {
            [void][System.Windows.Forms.MessageBox]::Show(
                'No containers selected.', 'FSLogix Cleanup Tool',
                [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
            return
        }

        $reportOnly = $checkReportOnly.Checked
        $xmlPath = $textXml.Text

        # Without a rule set there is nothing to clean. Compaction on its own is
        # fine, but then the cleanup step has to be skipped explicitly.
        $hasRules = (-not [string]::IsNullOrWhiteSpace($xmlPath)) -or $checkDefaultRules.Checked
        if (-not $hasRules) {
            if ($checkSkipCompact.Checked) {
                [void][System.Windows.Forms.MessageBox]::Show(
                    ("Nothing to do: there is no rule set (no Redirections.xml, default rules off) " +
                     "and compaction is disabled.`n`nSelect a Redirections.xml, enable the default " +
                     "rules, or turn off 'Clean only'."),
                    'FSLogix Cleanup Tool',
                    [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
                return
            }

            $answer = [System.Windows.Forms.MessageBox]::Show(
                "No Redirections.xml selected and default rules are off.`n`nCompact the containers without cleaning them?",
                'FSLogix Cleanup Tool',
                [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
            if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        }

        if ($xmlPath -and -not (Test-Path -LiteralPath $xmlPath -PathType Leaf)) {
            [void][System.Windows.Forms.MessageBox]::Show(
                "Redirections.xml not found:`n$xmlPath", 'FSLogix Cleanup Tool',
                [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
            return
        }

        # If the operator deliberately unhid and ticked differencing disks, the
        # worker has to be allowed to process them - otherwise Invoke-FslCleanup
        # would silently skip them and the selection would appear to do nothing.
        $selectedRw = @($selected | Where-Object {
            $container = $script:FslGuiByPath[$_]
            $container -and $container.ContainerType -eq 'RW'
        })

        if ($selectedRw.Count -gt 0 -and -not $reportOnly) {
            $answer = [System.Windows.Forms.MessageBox]::Show(
                ("{0} of the selected container(s) are read-write differencing disks (RW).`n`n" +
                 "These are child disks of a parent VHD/VHDX. Compacting them offline is not " +
                 "supported and can damage the profile.`n`nProcess them anyway?") -f $selectedRw.Count,
                'Differencing disks selected',
                [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
            if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        }

        if (-not $reportOnly) {
            $answer = [System.Windows.Forms.MessageBox]::Show(
                ("This deletes data inside {0} profile container(s) and rewrites the VHD/VHDX files.`n`n" +
                 "Make sure you have a backup.`n`nContinue?") -f $selected.Count,
                'Confirm cleanup',
                [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
            if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        }

        # Reset the shared state for this run.
        $state.Cancel = $false
        $state.Finished = $false
        $state.Done = 0
        $state.Total = $selected.Count
        $state.Current = ''
        $state.Results.Clear()
        $state.Queue.Clear()

        $textLog.Clear()
        $progressBar.Value = 0
        $labelTotals.Text = '  Running total: 0.00 GB deleted   |   0.00 GB reclaimed on disk   |   0 container(s)'
        & $setBusy $true

        $logFile = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath (
            'FSLogixCleanup_{0}.log' -f (Get-Date).ToString('yyyyMMdd_HHmmss'))

        & $appendLog ('Log file: {0}' -f $logFile)
        & $appendLog ('Mode: {0}' -f $(if ($reportOnly) { 'analysis (no changes)' } else { 'cleanup and compaction' }))
        & $appendLog ('Containers queued: {0}' -f $selected.Count)
        & $appendLog ''

        $arguments = @{
            ModulePath           = $modulePath
            Containers           = $selected
            RedirectionsXml      = $xmlPath
            IncludeDefaultRules  = $checkDefaultRules.Checked
            IncludeCommonFolders = $checkCommonFolders.Checked
            EmptyRecycleBin      = $checkRecycleBin.Checked
            SkipCompact          = $checkSkipCompact.Checked
            SkipCleanup          = (-not $hasRules)
            MinimumFileAgeDays   = [int]$numericAge.Value
            CompactMode          = [string]$comboMode.SelectedItem
            CompactMethod        = [string]$comboMethod.SelectedItem
            CompactPassCount     = [int]$numericPasses.Value
            ReportOnly           = $reportOnly
            LogPath              = $logFile
            IncludeDifferencingDisk = ($selectedRw.Count -gt 0)
        }

        # The worker loops over containers itself so that the run can be
        # cancelled between them and progress is reported per container.
        $worker = {
            param($State, $Arguments)

            try {
                Import-Module -Name $Arguments.ModulePath -Force -ErrorAction Stop

                foreach ($containerPath in $Arguments.Containers) {
                    if ($State.Cancel) {
                        $State.Queue.Enqueue('Cancelled by user.')
                        break
                    }

                    $State.Current = Split-Path $containerPath -Leaf

                    $invokeArgs = @{
                        Path                 = $containerPath
                        IncludeDefaultRules  = $Arguments.IncludeDefaultRules
                        IncludeCommonFolders = $Arguments.IncludeCommonFolders
                        EmptyRecycleBin      = $Arguments.EmptyRecycleBin
                        SkipCompact          = $Arguments.SkipCompact
                        SkipCleanup          = $Arguments.SkipCleanup
                        MinimumFileAgeDays   = $Arguments.MinimumFileAgeDays
                        CompactMode          = $Arguments.CompactMode
                        CompactMethod        = $Arguments.CompactMethod
                        CompactPassCount     = $Arguments.CompactPassCount
                        ReportOnly           = $Arguments.ReportOnly
                        LogPath              = $Arguments.LogPath
                        AppendLog            = $true
                        IncludeDifferencingDisk = $Arguments.IncludeDifferencingDisk
                        Confirm              = $false
                        ErrorAction          = 'Continue'
                    }
                    if ($Arguments.RedirectionsXml) {
                        $invokeArgs['RedirectionsXml'] = $Arguments.RedirectionsXml
                    }

                    try {
                        # Merge error (2), warning (3), verbose (4) and
                        # information (6) into the output stream, then
                        # classify: anything that is not a summary object
                        # becomes a log line.
                        Invoke-FslCleanup @invokeArgs -InformationAction Continue -Verbose 2>&1 3>&1 4>&1 6>&1 |
                            ForEach-Object {
                                if ($_ -is [System.Management.Automation.InformationRecord]) {
                                    $State.Queue.Enqueue([string]$_.MessageData)
                                } elseif ($_ -is [System.Management.Automation.WarningRecord]) {
                                    $State.Queue.Enqueue('WARNING: ' + $_.Message)
                                } elseif ($_ -is [System.Management.Automation.VerboseRecord]) {
                                    $State.Queue.Enqueue($_.Message)
                                } elseif ($_ -is [System.Management.Automation.ErrorRecord]) {
                                    $State.Queue.Enqueue('ERROR: ' + $_.Exception.Message)
                                } elseif ($null -ne $_) {
                                    $null = $State.Results.Add($_)
                                }
                            }
                    } catch {
                        $State.Queue.Enqueue(('ERROR [{0}]: {1}' -f $State.Current, $_.Exception.Message))
                    }

                    $State.Done = $State.Done + 1
                }
            } catch {
                $State.Queue.Enqueue('FATAL: ' + $_.Exception.Message)
            } finally {
                $State.Finished = $true
            }
        }

        $script:FslGuiRunspace = [runspacefactory]::CreateRunspace()
        $script:FslGuiRunspace.ApartmentState = 'STA'
        $script:FslGuiRunspace.ThreadOptions = 'ReuseThread'
        $script:FslGuiRunspace.Open()

        $script:FslGuiShell = [powershell]::Create()
        $script:FslGuiShell.Runspace = $script:FslGuiRunspace
        $null = $script:FslGuiShell.AddScript($worker).AddArgument($state).AddArgument($arguments)
        $script:FslGuiHandle = $script:FslGuiShell.BeginInvoke()

        $timer.Start()
    })

    $buttonCancel.Add_Click({
        $state.Cancel = $true
        $buttonCancel.Enabled = $false
        $labelStatus.Text = 'Cancelling after the current container...'
        & $appendLog 'Cancellation requested - finishing the current container first.'
    })

    $buttonClose.Add_Click({ $form.Close() })

    $form.Add_FormClosing({
        param($eventSender, $eventArgs)

        if ($script:FslGuiShell) {
            $answer = [System.Windows.Forms.MessageBox]::Show(
                "A run is still in progress. Closing now could leave a container mounted.`n`nClose anyway?",
                'FSLogix Cleanup Tool',
                [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)

            if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) {
                $eventArgs.Cancel = $true
                return
            }

            $state.Cancel = $true
        }

        $timer.Stop()
        $timer.Dispose()
    })

    # --- Startup state ----------------------------------------------------
    $form.Add_Shown({
        $form.Activate()

        & $appendLog 'FSLogix Cleanup Tool'
        & $appendLog ('-' * 78)

        foreach ($check in Test-FslPrerequisite) {
            $marker = if ($check.Passed) { 'OK  ' } elseif ($check.Required) { 'FAIL' } else { 'warn' }
            & $appendLog ('[{0}] {1}: {2}' -f $marker, $check.Name, $check.Detail)
        }

        & $appendLog ('-' * 78)

        if (-not $isElevated) {
            $buttonStart.Enabled = $false
            $labelStatus.Text = 'Not elevated - runs are disabled.'
            & $appendLog ''
            & $appendLog 'This session is not elevated. Scanning works, but mounting and'
            & $appendLog 'compaction need administrator rights. Restart PowerShell as'
            & $appendLog 'administrator to run a cleanup.'
        } else {
            & $appendLog 'Tip: start with "Analysis only" to see the savings potential safely.'
            & $appendLog 'Click a column header to sort; the list starts with the largest first.'
        }

        if ($textPath.Text) { $buttonScan.PerformClick() }
    })

    [void]$form.ShowDialog()
    $form.Dispose()
}
