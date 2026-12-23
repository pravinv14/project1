#Requires -Version 5.1
<#
.SYNOPSIS
    Azure Infrastructure Operations Console (Native Windows PowerShell 5.1 + WPF + Runspaces).
.DESCRIPTION
    3-Zone Operations Console engineered for heavy Azure VM operations and long-term
    alignment with the 5 Azure Well-Architected Framework pillars:
      - Zone 1: Top Context & Auth Bar (Tenant, Account, Subscription, az --version / az account show health)
      - Zone 2: Master-Detail Split-Pane (Filterable VM Targets | Quick Actions / Custom Script / Parameters Tabs)
      - Zone 3: Real-Time Streaming Console Output Drawer
    Includes native PS 5.1 AST param() discovery and one-off script onboarding into Scripts/catalog.json.
#>

# ==============================================================================
# 1. STRICT MODE & STA APARTMENT CHECK
# ==============================================================================
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    $scriptPath = $MyInvocation.MyCommand.Path
    if ([string]::IsNullOrEmpty($scriptPath)) {
        Write-Error "WPF requires STA mode. Restart PowerShell with: powershell.exe -STA -File .\Main.ps1"
        exit 1
    }

    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', "`"$scriptPath`"")
    Start-Process -FilePath 'powershell.exe' -ArgumentList $argList | Out-Null
    exit 0
}

# ==============================================================================
# 2. LOAD WPF ASSEMBLIES & CORE MODULES
# ==============================================================================
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

$script:ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:CoreDir    = Join-Path $script:ScriptRoot 'Core'
$script:UiDir      = Join-Path $script:ScriptRoot 'UI'
$script:ScriptsDir = Join-Path $script:ScriptRoot 'Scripts'
$script:XamlPath   = Join-Path $script:UiDir 'MainWindow.xaml'

. (Join-Path $script:CoreDir 'CSharpHelpers.ps1')
. (Join-Path $script:CoreDir 'AzureCliWrapper.ps1')
. (Join-Path $script:CoreDir 'ScriptCatalog.ps1')
. (Join-Path $script:CoreDir 'OmniSearchEngine.ps1')

if (-not (Test-Path -LiteralPath $script:XamlPath)) {
    throw "Required XAML file not found: $script:XamlPath"
}

# ==============================================================================
# 3. LOAD XAML & MAP NAMED CONTROLS
# ==============================================================================
$xamlContent = [System.IO.File]::ReadAllText($script:XamlPath, [System.Text.Encoding]::UTF8)
[xml]$xamlDoc = $xamlContent
$xmlReader = New-Object System.Xml.XmlNodeReader($xamlDoc)
$script:Window = [System.Windows.Markup.XamlReader]::Load($xmlReader)

$script:Controls = @{}
foreach ($node in $xamlDoc.SelectNodes('//*[@*[local-name()="Name"]]')) {
    $nameAttr = $node.Attributes['x:Name']
    if ($null -ne $nameAttr -and (-not [string]::IsNullOrEmpty($nameAttr.Value))) {
        $script:Controls[$nameAttr.Value] = $script:Window.FindName($nameAttr.Value)
    }
}

# ==============================================================================
# 4. SYNCHRONIZED STATE & RUNSPACE POOL INITIALIZATION
# ==============================================================================
$script:VmCollection         = New-Object 'AzureOps.SafeObservableCollection[AzureOps.VmItem]'
$script:JobCollection        = New-Object 'AzureOps.SafeObservableCollection[AzureOps.ExecutionJob]'
$script:ActionCollection     = New-Object 'AzureOps.SafeObservableCollection[AzureOps.ActionItem]'
$script:ParamCollection      = New-Object 'AzureOps.SafeObservableCollection[AzureOps.ParameterItem]'
$script:SuggestionCollection = New-Object 'AzureOps.SafeObservableCollection[AzureOps.SearchSuggestion]'
$script:AllLogEntries        = New-Object 'System.Collections.Generic.List[AzureOps.LogEntry]'
$script:ActiveTasks          = New-Object 'System.Collections.Generic.List[hashtable]'
$script:ActiveCtsList        = New-Object 'System.Collections.Generic.List[System.Threading.CancellationTokenSource]'

$script:VmView      = [System.Windows.Data.CollectionViewSource]::GetDefaultView($script:VmCollection)
$script:QuickView   = [System.Windows.Data.CollectionViewSource]::GetDefaultView($script:ActionCollection)
$script:LibraryView = New-Object System.Windows.Data.ListCollectionView($script:ActionCollection)

$script:Controls['dgVms'].ItemsSource              = $script:VmCollection
$script:Controls['dgJobs'].ItemsSource             = $script:JobCollection
$script:Controls['dgQuickActions'].ItemsSource     = $script:QuickView
$script:Controls['dgParameters'].ItemsSource       = $script:ParamCollection
$script:Controls['lstScripts'].ItemsSource         = $script:LibraryView
$script:Controls['lstOmniSuggestions'].ItemsSource = $script:SuggestionCollection

$script:SuppressSubChange = $false
$script:SuppressRgChange  = $false
$script:DrawerExpanded    = $true
$script:LastDrawerHeight  = New-Object System.Windows.GridLength(185)
$script:CurrentLibPath    = ''
$script:CurrentAction     = $null
$script:MaxConsoleBlocks  = 1500
$script:MaxStoredLogs     = 5000
$script:ActiveJobCounter  = 0

$script:MaxConcurrentRunspaces = 5
$script:RunspacePool = [runspacefactory]::CreateRunspacePool()
[void]$script:RunspacePool.SetMinRunspaces(1)
[void]$script:RunspacePool.SetMaxRunspaces($script:MaxConcurrentRunspaces)
$script:RunspacePool.Open()

$script:SyncHash = [hashtable]::Synchronized(@{
    Window               = $script:Window
    LogBuffer            = (New-Object AzureOps.LogBuffer(10000))
    UiQueue              = (New-Object 'System.Collections.Concurrent.ConcurrentQueue[hashtable]')
    CoreDir              = $script:CoreDir
    ActiveSubscriptionId = ''
    IsClosing            = $false
})

# ==============================================================================
# 5. UI DISPATCH, LOGGING & STATE HELPERS
# ==============================================================================
function Invoke-UiDispatch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [scriptblock]$Action
    )

    if ($script:SyncHash.IsClosing -or $null -eq $script:Window) {
        return
    }

    if ($script:Window.Dispatcher.CheckAccess()) {
        & $Action
    }
    else {
        $script:Window.Dispatcher.Invoke([Action]$Action)
    }
}

function Write-AppLog {
    [CmdletBinding()]
    param(
        [string]$Level = 'INFO',
        [string]$Source = 'UI',
        [Parameter(Mandatory = $true)]
        [string]$Message
    )

    $script:SyncHash.LogBuffer.Enqueue($Level, $Source, $Message)
}

function Get-LogBrush {
    param([string]$Level)

    switch ($Level.ToUpperInvariant()) {
        'CMD'     { return '#58A6FF' }
        'SUCCESS' { return '#3FB950' }
        'WARN'    { return '#D29922' }
        'ERROR'   { return '#F85149' }
        'OUTPUT'  { return '#DCE6F2' }
        default   { return '#8B949E' }
    }
}

function Add-ConsoleEntries {
    param([AzureOps.LogEntry[]]$Entries)

    if ($null -eq $Entries -or $Entries.Count -eq 0) {
        return
    }

    $doc = $script:Controls['consoleDoc']
    $rtb = $script:Controls['rtbConsole']
    $brushConverter = New-Object System.Windows.Media.BrushConverter
    $needFullLogRefresh = $false

    foreach ($entry in $Entries) {
        $script:AllLogEntries.Add($entry)
        if ($script:AllLogEntries.Count -gt $script:MaxStoredLogs) {
            $script:AllLogEntries.RemoveAt(0)
        }

        $paragraph = New-Object System.Windows.Documents.Paragraph
        $paragraph.Margin = New-Object System.Windows.Thickness(0, 1, 0, 1)
        $run = New-Object System.Windows.Documents.Run($entry.FormattedLine)
        $colorHex = Get-LogBrush -Level $entry.Level
        $run.Foreground = $brushConverter.ConvertFromString($colorHex)
        $paragraph.Inlines.Add($run)
        $doc.Blocks.Add($paragraph)

        while ($doc.Blocks.Count -gt $script:MaxConsoleBlocks) {
            $doc.Blocks.Remove($doc.Blocks.FirstBlock)
        }

        if ($script:Controls['viewLogs'].Visibility -eq [System.Windows.Visibility]::Visible) {
            $needFullLogRefresh = $true
        }
    }

    $script:Controls['txtConsoleMeta'].Text = "$($script:AllLogEntries.Count) line(s)"

    if ($script:Controls['chkAutoScroll'].IsChecked -eq $true) {
        $rtb.ScrollToEnd()
    }

    if ($needFullLogRefresh) {
        Update-FullLogView
    }
}

function Update-FullLogView {
    $showInfo    = ($script:Controls['chkLogInfo'].IsChecked -eq $true)
    $showCmd     = ($script:Controls['chkLogCmd'].IsChecked -eq $true)
    $showSuccess = ($script:Controls['chkLogSuccess'].IsChecked -eq $true)
    $showWarn    = ($script:Controls['chkLogWarn'].IsChecked -eq $true)
    $showError   = ($script:Controls['chkLogError'].IsChecked -eq $true)
    $showOutput  = ($script:Controls['chkLogOutput'].IsChecked -eq $true)
    $search      = $script:Controls['txtLogSearch'].Text.Trim()

    $sb = New-Object System.Text.StringBuilder
    foreach ($entry in $script:AllLogEntries) {
        $include = $false
        switch ($entry.Level) {
            'INFO'    { $include = $showInfo }
            'CMD'     { $include = $showCmd }
            'SUCCESS' { $include = $showSuccess }
            'WARN'    { $include = $showWarn }
            'ERROR'   { $include = $showError }
            'OUTPUT'  { $include = $showOutput }
            default   { $include = $showInfo }
        }

        if (-not $include) { continue }
        if (-not [string]::IsNullOrEmpty($search)) {
            if ($entry.FormattedLine.IndexOf($search, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
                continue
            }
        }
        [void]$sb.AppendLine($entry.FormattedLine)
    }

    $script:Controls['txtFullLogs'].Text = $sb.ToString()
    $script:Controls['txtFullLogs'].ScrollToEnd()
}

function Set-ConnectionStatus {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('Checking', 'Connected', 'Warning', 'Error')]
        [string]$State,

        [Parameter(Mandatory = $true)]
        [string]$Text
    )

    $bc = New-Object System.Windows.Media.BrushConverter
    $color = switch ($State) {
        'Connected' { '#3FB950' }
        'Warning'   { '#D29922' }
        'Error'     { '#F85149' }
        default     { '#D29922' }
    }

    $script:Controls['ellConnectionDot'].Fill = $bc.ConvertFromString($color)
    $script:Controls['txtConnectionStatus'].Text = $Text
}

function Update-ActivityIndicator {
    $hasActive = ($script:ActiveTasks.Count -gt 0)
    $script:Controls['btnCancel'].IsEnabled = $hasActive
    if ($hasActive) {
        $script:Controls['pbGlobal'].Visibility = [System.Windows.Visibility]::Visible
        $script:Controls['pbGlobal'].IsIndeterminate = $true
    }
    else {
        $script:Controls['pbGlobal'].IsIndeterminate = $false
        $script:Controls['pbGlobal'].Visibility = [System.Windows.Visibility]::Collapsed
    }
}

function Update-InventoryStats {
    $total = $script:VmCollection.Count
    $running = 0
    $dealloc = 0
    $selected = 0

    foreach ($vm in $script:VmCollection) {
        if ($vm.PowerState -eq 'running') { $running++ }
        elseif ($vm.PowerState -eq 'deallocated') { $dealloc++ }
        if ($vm.IsSelected) { $selected++ }
    }

    $script:Controls['txtStatTotal'].Text       = [string]$total
    $script:Controls['txtStatRunning'].Text     = [string]$running
    $script:Controls['txtStatDeallocated'].Text = [string]$dealloc
    $script:Controls['txtStatSelected'].Text    = [string]$selected
    $script:Controls['txtBadgeVmCount'].Text    = [string]$total
    $script:Controls['txtSelectedCount'].Text   = "$selected selected"
    $script:Controls['txtEditorTarget'].Text    = "Target: $selected VM(s)"
}

function Update-ResourceGroupFilterItems {
    $rgs = New-Object 'System.Collections.Generic.SortedSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($vm in $script:VmCollection) {
        if (-not [string]::IsNullOrWhiteSpace($vm.ResourceGroup)) {
            [void]$rgs.Add($vm.ResourceGroup)
        }
    }

    $current = Get-ComboText -ControlName 'cmbRgFilter' -DefaultValue 'All Resource Groups'
    $script:SuppressRgChange = $true
    try {
        $cmb = $script:Controls['cmbRgFilter']
        $cmb.Items.Clear()

        $allItem = New-Object System.Windows.Controls.ComboBoxItem
        $allItem.Content = 'All Resource Groups'
        [void]$cmb.Items.Add($allItem)

        $selectedIdx = 0
        $idx = 1
        foreach ($rg in $rgs) {
            $ci = New-Object System.Windows.Controls.ComboBoxItem
            $ci.Content = $rg
            [void]$cmb.Items.Add($ci)
            if ($rg -eq $current) {
                $selectedIdx = $idx
            }
            $idx++
        }
        $cmb.SelectedIndex = $selectedIdx
    }
    finally {
        $script:SuppressRgChange = $false
    }
}

function Update-BulkStats {
    $queued = 0
    $running = 0
    $succeeded = 0
    $failed = 0

    foreach ($job in $script:JobCollection) {
        switch ($job.Status) {
            'Queued'    { $queued++ }
            'Running'   { $running++ }
            'Succeeded' { $succeeded++ }
            default     { $failed++ }
        }
    }

    $script:Controls['txtBulkQueued'].Text    = [string]$queued
    $script:Controls['txtBulkRunning'].Text   = [string]$running
    $script:Controls['txtBulkSucceeded'].Text = [string]$succeeded
    $script:Controls['txtBulkFailed'].Text    = [string]$failed
    $script:Controls['txtBadgeJobCount'].Text = [string]($queued + $running)
}

function Update-ParameterSummary {
    $count = $script:ParamCollection.Count
    $script:Controls['tabParameters'].Header = "Parameters ($count)"

    $pairs = New-Object 'System.Collections.Generic.List[string]'
    foreach ($p in $script:ParamCollection) {
        if (-not [string]::IsNullOrWhiteSpace($p.Name)) {
            $pairs.Add("$($p.Name)=`"$($p.Value)`"")
        }
    }

    if ($pairs.Count -eq 0) {
        $script:Controls['txtParamPreview'].Text = '--parameters (none)'
    }
    else {
        $script:Controls['txtParamPreview'].Text = '--parameters ' + ($pairs.ToArray() -join ' ')
    }
}

function Update-EditorMeta {
    $text = $script:Controls['txtScriptEditor'].Text
    $lines = if ([string]::IsNullOrEmpty($text)) { 0 } else { ($text -split "`r?`n").Count }
    $script:Controls['txtEditorMeta'].Text = "$lines ln | $($text.Length) ch"
}

function Get-ComboText {
    param([string]$ControlName, [string]$DefaultValue = '')
    $item = $script:Controls[$ControlName].SelectedItem
    if ($null -eq $item) { return $DefaultValue }
    if ($item -is [System.Windows.Controls.ComboBoxItem]) {
        return [string]$item.Content
    }
    return [string]$item
}

function Get-SelectedVms {
    $selected = New-Object 'System.Collections.Generic.List[AzureOps.VmItem]'
    foreach ($vm in $script:VmCollection) {
        if ($vm.IsSelected) {
            $selected.Add($vm)
        }
    }
    return $selected.ToArray()
}

function Get-ParametersHashtable {
    <#
    .SYNOPSIS
        Commits any in-progress DataGrid cell edit and builds a validated hashtable for --parameters.
    #>
    [void]$script:Controls['dgParameters'].CommitEdit([System.Windows.Controls.DataGridEditingUnit]::Cell, $true)
    [void]$script:Controls['dgParameters'].CommitEdit([System.Windows.Controls.DataGridEditingUnit]::Row, $true)

    $result = @{}
    $missing = New-Object 'System.Collections.Generic.List[string]'

    foreach ($row in $script:ParamCollection) {
        $key = $row.Name.Trim()
        if ([string]::IsNullOrWhiteSpace($key)) {
            continue
        }
        $val = if ($null -eq $row.Value) { '' } else { [string]$row.Value }
        if ($row.IsRequired -and [string]::IsNullOrWhiteSpace($val)) {
            $missing.Add($key)
        }
        if (-not [string]::IsNullOrEmpty($val) -or $row.IsRequired) {
            $result[$key] = $val
        }
    }

    if ($missing.Count -gt 0) {
        throw "Required parameter(s) missing values: $($missing.ToArray() -join ', '). Open the Parameters tab to populate them."
    }

    return $result
}

function Populate-ParametersFromAction {
    param(
        [Parameter(Mandatory = $true)]
        [AzureOps.ActionItem]$Action,

        [string]$ScriptContent = ''
    )

    $rows = @()
    if (-not [string]::IsNullOrWhiteSpace($Action.ParametersJson) -and $Action.ParametersJson -ne '[]') {
        try {
            $parsed = $Action.ParametersJson | ConvertFrom-Json
            $defs = New-Object 'System.Collections.Generic.List[hashtable]'
            foreach ($p in @($parsed)) {
                $defs.Add(@{
                    Name         = [string](Get-SafeProperty -InputObject $p -PropertyName 'name' -DefaultValue '')
                    DefaultValue = [string](Get-SafeProperty -InputObject $p -PropertyName 'defaultValue' -DefaultValue '')
                    Value        = [string](Get-SafeProperty -InputObject $p -PropertyName 'defaultValue' -DefaultValue '')
                    Description  = [string](Get-SafeProperty -InputObject $p -PropertyName 'description' -DefaultValue '')
                    IsRequired   = [bool](Get-SafeProperty -InputObject $p -PropertyName 'required' -DefaultValue $false)
                    Source       = 'Catalog'
                })
            }
            $rows = @(ConvertTo-ParameterItems -Definitions $defs.ToArray())
        }
        catch {
            $rows = @()
        }
    }

    # If no catalog parameter metadata is defined and script is PowerShell, run native AST discovery.
    if ($rows.Count -eq 0 -and $Action.ScriptPath.EndsWith('.ps1', [System.StringComparison]::OrdinalIgnoreCase)) {
        $astDefs = @(Get-ScriptParametersFromAst -ScriptContent $ScriptContent)
        if ($astDefs.Count -gt 0) {
            $rows = @(ConvertTo-ParameterItems -Definitions $astDefs)
        }
    }

    $script:ParamCollection.ReplaceAll($rows)
    Update-ParameterSummary
}

function Load-ActionIntoConsole {
    param(
        [Parameter(Mandatory = $true)]
        [AzureOps.ActionItem]$Action,

        [switch]$FocusParametersIfRequired
    )

    if (-not (Test-Path -LiteralPath $Action.ScriptPath)) {
        Write-AppLog -Level 'ERROR' -Source 'Catalog' -Message "Script file missing: $($Action.ScriptPath)"
        return
    }

    $content = [System.IO.File]::ReadAllText($Action.ScriptPath, [System.Text.Encoding]::UTF8)
    $script:CurrentAction = $Action
    $script:Controls['txtScriptEditor'].Text = $content
    $script:Controls['txtActiveActionLabel'].Text = "$($Action.Name) [$($Action.Pillar)]"

    if ($Action.CommandId -eq 'RunShellScript' -or $Action.ScriptPath.EndsWith('.sh', [System.StringComparison]::OrdinalIgnoreCase)) {
        $script:Controls['cmbCommandId'].SelectedIndex = 2
    }
    elseif ($Action.CommandId -eq 'RunPowerShellScript' -or $Action.ScriptPath.EndsWith('.ps1', [System.StringComparison]::OrdinalIgnoreCase)) {
        $script:Controls['cmbCommandId'].SelectedIndex = 1
    }
    else {
        $script:Controls['cmbCommandId'].SelectedIndex = 0
    }

    Populate-ParametersFromAction -Action $Action -ScriptContent $content
    Update-EditorMeta

    $hasReq = $false
    foreach ($p in $script:ParamCollection) {
        if ($p.IsRequired -and [string]::IsNullOrWhiteSpace($p.Value)) { $hasReq = $true; break }
    }

    $script:Controls['navInventory'].IsChecked = $true
    if ($FocusParametersIfRequired -and $hasReq) {
        $script:Controls['tabPayload'].SelectedItem = $script:Controls['tabParameters']
    }
    elseif ($FocusParametersIfRequired) {
        $script:Controls['tabPayload'].SelectedItem = $script:Controls['tabCustomScript']
    }

    Write-AppLog -Level 'INFO' -Source 'Catalog' -Message "Loaded '$($Action.Name)' ($($Action.Pillar), $($script:ParamCollection.Count) parameter(s))."
}

function Refresh-ActionCatalog {
    $actions = @(Get-ActionCatalog -ScriptsDir $script:ScriptsDir)
    $script:ActionCollection.ReplaceAll($actions)
    $script:Controls['txtBadgeActionCount'].Text = [string]$actions.Count
    $script:QuickView.Refresh()
    $script:LibraryView.Refresh()
}

# ==============================================================================
# 6. ONE-OFF SCRIPT IMPORTER DIALOG (Promote Shelved .ps1/.sh to 5-Pillar Catalog)
# ==============================================================================
function Show-ImportScriptDialog {
    $openDlg = New-Object Microsoft.Win32.OpenFileDialog
    $openDlg.Title = 'Select a shelved PowerShell or Bash script to import'
    $openDlg.Filter = 'Scripts (*.ps1;*.sh)|*.ps1;*.sh|PowerShell (*.ps1)|*.ps1|Bash (*.sh)|*.sh'
    if ($openDlg.ShowDialog($script:Window) -ne $true) {
        return
    }

    $srcFile = $openDlg.FileName
    $fileName = [System.IO.Path]::GetFileName($srcFile)
    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($srcFile)
    $isLinux = $srcFile.EndsWith('.sh', [System.StringComparison]::OrdinalIgnoreCase)
    $content = [System.IO.File]::ReadAllText($srcFile, [System.Text.Encoding]::UTF8)
    $astParams = if ($isLinux) { @() } else { @(Get-ScriptParametersFromAst -ScriptContent $content) }

    $dialogXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Import One-Off Script into 5-Pillar Catalog"
        Width="520" Height="450"
        WindowStartupLocation="CenterOwner"
        ResizeMode="NoResize"
        Background="#161B22"
        Foreground="#E6EDF3"
        FontFamily="Segoe UI" FontSize="12.5">
    <Grid Margin="18">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <TextBlock Grid.Row="0" Text="Promote ad-hoc script into reusable Quick Action" FontSize="14" FontWeight="Bold" Margin="0,0,0,12"/>

        <StackPanel Grid.Row="1" Margin="0,0,0,10">
            <TextBlock Text="Display Name" FontSize="11" Foreground="#8B949E" Margin="0,0,0,4"/>
            <TextBox x:Name="impName" Background="#0D1117" Foreground="#E6EDF3" BorderBrush="#2A313D" BorderThickness="1" Padding="8,5" CaretBrush="#E6EDF3"/>
        </StackPanel>

        <Grid Grid.Row="2" Margin="0,0,0,10">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="12"/>
                <ColumnDefinition Width="130"/>
            </Grid.ColumnDefinitions>
            <StackPanel Grid.Column="0">
                <TextBlock Text="Azure Well-Architected Pillar" FontSize="11" Foreground="#8B949E" Margin="0,0,0,4"/>
                <ComboBox x:Name="impPillar" SelectedIndex="0" Height="28">
                    <ComboBoxItem Content="Operational Excellence"/>
                    <ComboBoxItem Content="Reliability"/>
                    <ComboBoxItem Content="Security"/>
                    <ComboBoxItem Content="Cost Optimization"/>
                    <ComboBoxItem Content="Performance Efficiency"/>
                </ComboBox>
            </StackPanel>
            <StackPanel Grid.Column="2">
                <TextBlock Text="Risk Level" FontSize="11" Foreground="#8B949E" Margin="0,0,0,4"/>
                <ComboBox x:Name="impRisk" SelectedIndex="1" Height="28">
                    <ComboBoxItem Content="Low"/>
                    <ComboBoxItem Content="Medium"/>
                    <ComboBoxItem Content="High"/>
                </ComboBox>
            </StackPanel>
        </Grid>

        <StackPanel Grid.Row="3" Margin="0,0,0,10">
            <TextBlock Text="Description" FontSize="11" Foreground="#8B949E" Margin="0,0,0,4"/>
            <TextBox x:Name="impDesc" Background="#0D1117" Foreground="#E6EDF3" BorderBrush="#2A313D" BorderThickness="1" Padding="8,5" Height="56" AcceptsReturn="True" TextWrapping="Wrap" CaretBrush="#E6EDF3"/>
        </StackPanel>

        <TextBlock x:Name="impParamTitle" Grid.Row="4" Text="Auto-discovered parameters (PS 5.1 AST):" FontSize="11" Foreground="#8B949E" Margin="0,0,0,4"/>

        <Border Grid.Row="5" Background="#0D1117" BorderBrush="#2A313D" BorderThickness="1" CornerRadius="4" Padding="8" Margin="0,0,0,14">
            <TextBlock x:Name="impParamList" FontFamily="Cascadia Mono, Consolas, Courier New" FontSize="11.5" Foreground="#7CE0FF" TextWrapping="Wrap"/>
        </Border>

        <StackPanel Grid.Row="6" Orientation="Horizontal" HorizontalAlignment="Right">
            <Button x:Name="impCancel" Content="Cancel" Width="90" Height="30" Margin="0,0,8,0" Background="#1C222D" Foreground="#E6EDF3" BorderBrush="#2A313D"/>
            <Button x:Name="impSave" Content="Import to Catalog" Width="135" Height="30" Background="#2F81F7" Foreground="#FFFFFF" BorderBrush="#388BFD" FontWeight="SemiBold"/>
        </StackPanel>
    </Grid>
</Window>
'@

    [xml]$dlgXml = $dialogXaml
    $dlg = [System.Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader($dlgXml)))
    $dlg.Owner = $script:Window

    $impName      = $dlg.FindName('impName')
    $impPillar    = $dlg.FindName('impPillar')
    $impRisk      = $dlg.FindName('impRisk')
    $impDesc      = $dlg.FindName('impDesc')
    $impParamList = $dlg.FindName('impParamList')
    $impCancel    = $dlg.FindName('impCancel')
    $impSave      = $dlg.FindName('impSave')

    $impName.Text = ($baseName -replace '[-_]+', ' ')
    $impDesc.Text = "Imported one-off script ($fileName)."

    if ($astParams.Count -eq 0) {
        $impParamList.Text = if ($isLinux) { '(Shell script — add runtime parameters manually in the Parameters tab)' } else { '(No param() block detected — script runs directly)' }
    }
    else {
        $lines = foreach ($p in $astParams) {
            $reqMark = if ($p.IsRequired) { ' [REQUIRED]' } else { '' }
            $defMark = if (-not [string]::IsNullOrEmpty($p.DefaultValue)) { " = $($p.DefaultValue)" } else { '' }
            "- $($p.Name)$defMark$reqMark  $($p.Description)"
        }
        $impParamList.Text = ($lines -join [Environment]::NewLine)
    }

    $script:ImportConfirmed = $false
    $impCancel.Add_Click({ $dlg.Close() })
    $impSave.Add_Click({
        if ([string]::IsNullOrWhiteSpace($impName.Text)) {
            [System.Windows.MessageBox]::Show('Please enter a display name.', 'Validation', 'OK', 'Warning') | Out-Null
            return
        }
        $script:ImportConfirmed = $true
        $dlg.Close()
    })

    [void]$dlg.ShowDialog()
    if (-not $script:ImportConfirmed) {
        return
    }

    $customDir = Join-Path $script:ScriptsDir 'Custom'
    if (-not (Test-Path -LiteralPath $customDir)) {
        New-Item -ItemType Directory -Path $customDir -Force | Out-Null
    }

    $destPath = Join-Path $customDir $fileName
    Copy-Item -LiteralPath $srcFile -Destination $destPath -Force

    $selectedPillar = [string]($impPillar.SelectedItem.Content)
    $selectedRisk   = [string]($impRisk.SelectedItem.Content)
    $osType         = if ($isLinux) { 'Linux' } else { 'Windows' }
    $cmdId          = if ($isLinux) { 'RunShellScript' } else { 'RunPowerShellScript' }

    $catalogParams = New-Object 'System.Collections.Generic.List[object]'
    foreach ($p in $astParams) {
        $catalogParams.Add([PSCustomObject]@{
            name         = $p.Name
            defaultValue = $p.DefaultValue
            description  = $p.Description
            required     = [bool]$p.IsRequired
        })
    }

    [void](Save-CatalogEntry `
        -ScriptsDir $script:ScriptsDir `
        -RelativePath "Custom/$fileName" `
        -Name $impName.Text.Trim() `
        -Description $impDesc.Text.Trim() `
        -Pillar $selectedPillar `
        -Category 'Imported' `
        -OsType $osType `
        -CommandId $cmdId `
        -RiskLevel $selectedRisk `
        -Parameters $catalogParams.ToArray())

    Refresh-ActionCatalog
    Write-AppLog -Level 'SUCCESS' -Source 'Import' -Message "Imported '$($impName.Text.Trim())' into $selectedPillar (Custom/$fileName, $($astParams.Count) param(s))."

    foreach ($a in $script:ActionCollection) {
        if ($a.ScriptPath -eq [System.IO.Path]::GetFullPath($destPath)) {
            Load-ActionIntoConsole -Action $a -FocusParametersIfRequired
            break
        }
    }
}

# ==============================================================================
# 7. RUNSPACE EXECUTION ENGINE
# ==============================================================================
function Start-BackgroundTask {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$TaskName,

        [Parameter(Mandatory = $true)]
        [scriptblock]$ScriptBlock,

        [hashtable]$Arguments = @{}
    )

    $cts = New-Object System.Threading.CancellationTokenSource
    $script:ActiveCtsList.Add($cts)

    $ps = [powershell]::Create()
    $ps.RunspacePool = $script:RunspacePool
    [void]$ps.AddScript($ScriptBlock)
    [void]$ps.AddArgument($script:SyncHash)
    [void]$ps.AddArgument($cts.Token)
    [void]$ps.AddArgument($Arguments)

    $handle = $ps.BeginInvoke()
    $script:ActiveTasks.Add(@{
        Name   = $TaskName
        Ps     = $ps
        Handle = $handle
        Cts    = $cts
    })
    Update-ActivityIndicator
}

function Complete-FinishedTasks {
    for ($i = $script:ActiveTasks.Count - 1; $i -ge 0; $i--) {
        $task = $script:ActiveTasks[$i]
        if ($task.Handle.IsCompleted) {
            try {
                [void]$task.Ps.EndInvoke($task.Handle)
                if ($task.Ps.Streams.Error.Count -gt 0) {
                    foreach ($err in $task.Ps.Streams.Error) {
                        Write-AppLog -Level 'ERROR' -Source $task.Name -Message $err.ToString()
                    }
                }
            }
            catch {
                Write-AppLog -Level 'ERROR' -Source $task.Name -Message $_.Exception.Message
            }
            finally {
                $task.Ps.Dispose()
                [void]$script:ActiveCtsList.Remove($task.Cts)
                $task.Cts.Dispose()
                $script:ActiveTasks.RemoveAt($i)
            }
        }
    }
    Update-ActivityIndicator
}

# ==============================================================================
# 8. AZURE ASYNC OPERATIONS (Health/Auth, Subscriptions, Inventory, Bulk)
# ==============================================================================
function Start-LoadSubscriptions {
    Set-ConnectionStatus -State 'Checking' -Text 'Auth check...'
    $script:Controls['txtActiveTenant'].Text = 'Checking...'
    $script:Controls['txtActiveUser'].Text   = 'Verifying az account show...'
    Write-AppLog -Level 'INFO' -Source 'Startup' -Message 'Running background health check (az version & az account show)...'

    $worker = {
        param($Sync, $Token, $ArgsMap)
        Set-StrictMode -Version Latest
        . (Join-Path $Sync.CoreDir 'AzureCliWrapper.ps1')
        Set-AzCliStreamBuffer -LogBuffer $Sync.LogBuffer

        $logCb = { param($lvl, $src, $msg) $Sync.LogBuffer.Enqueue($lvl, $src, $msg) }

        try {
            $health = Get-AzCliHealth -CancellationToken $Token -LogCallback $logCb
            $Sync.UiQueue.Enqueue(@{
                Type      = 'CliHealth'
                Installed = $health.Installed
                Version   = $health.Version
                Path      = $health.Path
            })

            if (-not $health.Installed) {
                $Sync.UiQueue.Enqueue(@{
                    Type    = 'ConnectionError'
                    State   = 'Error'
                    Message = 'az CLI Missing'
                    Detail  = $health.Error
                })
                return
            }

            $acct = Get-AzActiveAccount -CancellationToken $Token -LogCallback $logCb
            $Sync.UiQueue.Enqueue(@{
                Type    = 'AccountContext'
                Account = $acct
            })

            if (-not $acct.LoggedIn) {
                $Sync.UiQueue.Enqueue(@{
                    Type    = 'ConnectionError'
                    State   = 'Warning'
                    Message = 'Not Logged In'
                    Detail  = "Run 'az login' in a terminal and click Refresh. Details: $($acct.Error)"
                })
                return
            }

            $subs = @(Get-AzSubscriptions -CancellationToken $Token -LogCallback $logCb)
            $Sync.UiQueue.Enqueue(@{
                Type          = 'SubscriptionsLoaded'
                Subscriptions = $subs
            })
        }
        catch {
            $Sync.UiQueue.Enqueue(@{
                Type    = 'ConnectionError'
                State   = 'Warning'
                Message = 'Auth / CLI Error'
                Detail  = $_.Exception.Message
            })
        }
    }

    Start-BackgroundTask -TaskName 'HealthAndAuth' -ScriptBlock $worker
}

function Start-LoadVms {
    param([string]$SubscriptionId)

    if ([string]::IsNullOrWhiteSpace($SubscriptionId)) {
        return
    }

    $script:SyncHash.ActiveSubscriptionId = $SubscriptionId
    Set-ConnectionStatus -State 'Checking' -Text 'Loading VMs...'

    $worker = {
        param($Sync, $Token, $ArgsMap)
        Set-StrictMode -Version Latest
        . (Join-Path $Sync.CoreDir 'AzureCliWrapper.ps1')
        Set-AzCliStreamBuffer -LogBuffer $Sync.LogBuffer

        $logCb = { param($lvl, $src, $msg) $Sync.LogBuffer.Enqueue($lvl, $src, $msg) }
        $subId = [string]$ArgsMap['SubscriptionId']

        try {
            if ($ArgsMap['SwitchContext']) {
                [void](Set-AzActiveSubscription -SubscriptionId $subId -CancellationToken $Token -LogCallback $logCb)
                $acct = Get-AzActiveAccount -CancellationToken $Token -LogCallback $logCb
                $Sync.UiQueue.Enqueue(@{
                    Type    = 'AccountContext'
                    Account = $acct
                })
            }

            $vms = @(Get-AzVirtualMachines -SubscriptionId $subId -CancellationToken $Token -LogCallback $logCb)
            $Sync.UiQueue.Enqueue(@{
                Type           = 'VmsLoaded'
                SubscriptionId = $subId
                Vms            = $vms
            })
        }
        catch {
            $Sync.UiQueue.Enqueue(@{
                Type    = 'ConnectionError'
                State   = 'Error'
                Message = 'VM Refresh Failed'
                Detail  = $_.Exception.Message
            })
        }
    }

    Start-BackgroundTask -TaskName 'LoadVms' -ScriptBlock $worker -Arguments @{
        SubscriptionId = $SubscriptionId
        SwitchContext  = $true
    }
}

function Start-BulkOperation {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('RunCommand', 'PowerAction')]
        [string]$Mode,

        [Parameter(Mandatory = $true)]
        [AzureOps.VmItem[]]$TargetVms,

        [string]$ScriptContent = '',
        [string]$CommandId = 'Auto',
        [hashtable]$Parameters = @{},
        [string]$PowerAction = '',
        [int]$Throttle = 4,
        [int]$TimeoutSeconds = 300
    )

    $jobSpecs = New-Object 'System.Collections.Generic.List[hashtable]'
    foreach ($vm in $TargetVms) {
        $script:ActiveJobCounter++
        $jobId = 'JOB-{0:D4}' -f $script:ActiveJobCounter
        $cmdLabel = if ($Mode -eq 'RunCommand') {
            if ($CommandId -eq 'Auto') {
                if ($vm.OsType -match '(?i)linux') { 'RunShellScript' } else { 'RunPowerShellScript' }
            }
            else {
                $CommandId
            }
        }
        else {
            "vm $PowerAction"
        }

        $job = New-Object AzureOps.ExecutionJob
        $job.JobId         = $jobId
        $job.VmName        = $vm.Name
        $job.ResourceGroup = $vm.ResourceGroup
        $job.OsType        = $vm.OsType
        $job.CommandName   = $cmdLabel
        $job.Status        = 'Queued'
        $job.StartedAt     = '-'
        $job.Summary       = 'Waiting for runspace slot...'
        $script:JobCollection.Insert(0, $job)

        $jobSpecs.Add(@{
            JobId          = $jobId
            VmName         = $vm.Name
            ResourceGroup  = $vm.ResourceGroup
            OsType         = $vm.OsType
            SubscriptionId = $vm.SubscriptionId
            CommandId      = $cmdLabel
        })
    }

    Update-BulkStats
    Write-AppLog -Level 'INFO' -Source 'Bulk' -Message "Queued $($jobSpecs.Count) $Mode job(s) (concurrency=$Throttle, timeout=${TimeoutSeconds}s)."

    $coordinator = {
        param($Sync, $Token, $ArgsMap)
        Set-StrictMode -Version Latest

        $specs    = $ArgsMap['JobSpecs']
        $throttle = [int]$ArgsMap['Throttle']
        if ($throttle -lt 1) { $throttle = 1 }
        if ($throttle -gt 5) { $throttle = 5 }

        $batchPool = [runspacefactory]::CreateRunspacePool()
        [void]$batchPool.SetMinRunspaces(1)
        [void]$batchPool.SetMaxRunspaces($throttle)
        $batchPool.Open()

        $running = New-Object 'System.Collections.Generic.List[hashtable]'
        $vmWorker = {
            param($InnerSync, $InnerToken, $Spec, $InnerMode, $InnerScript, $InnerParams, $InnerPowerAction, $InnerTimeout)
            Set-StrictMode -Version Latest
            . (Join-Path $InnerSync.CoreDir 'AzureCliWrapper.ps1')
            Set-AzCliStreamBuffer -LogBuffer $InnerSync.LogBuffer

            $logCb = { param($lvl, $src, $msg) $InnerSync.LogBuffer.Enqueue($lvl, $src, $msg) }
            $started = (Get-Date).ToString('HH:mm:ss')

            $InnerSync.UiQueue.Enqueue(@{
                Type      = 'JobUpdate'
                JobId     = $Spec.JobId
                VmName    = $Spec.VmName
                Status    = 'Running'
                StartedAt = $started
                Summary   = 'Executing via az CLI...'
            })

            try {
                if ($InnerToken.IsCancellationRequested) {
                    $InnerSync.UiQueue.Enqueue(@{
                        Type        = 'JobUpdate'
                        JobId       = $Spec.JobId
                        VmName      = $Spec.VmName
                        Status      = 'Canceled'
                        ExitCode    = '130'
                        CompletedAt = (Get-Date).ToString('HH:mm:ss')
                        Duration    = '0s'
                        Summary     = 'Canceled before execution.'
                        FullOutput  = 'Job was canceled before start.'
                        CommandLine = ''
                    })
                    return
                }

                if ($InnerMode -eq 'RunCommand') {
                    $res = Invoke-AzVmRunCommand `
                        -VmName $Spec.VmName `
                        -ResourceGroup $Spec.ResourceGroup `
                        -OsType $Spec.OsType `
                        -ScriptContent $InnerScript `
                        -CommandId $Spec.CommandId `
                        -Parameters $InnerParams `
                        -SubscriptionId $Spec.SubscriptionId `
                        -TimeoutSeconds $InnerTimeout `
                        -CancellationToken $InnerToken `
                        -LogCallback $logCb
                }
                else {
                    $res = Invoke-AzVmPowerAction `
                        -Action $InnerPowerAction `
                        -VmName $Spec.VmName `
                        -ResourceGroup $Spec.ResourceGroup `
                        -SubscriptionId $Spec.SubscriptionId `
                        -TimeoutSeconds $InnerTimeout `
                        -CancellationToken $InnerToken `
                        -LogCallback $logCb
                }

                $status = if ($res.Success) { 'Succeeded' }
                          elseif ($res.Canceled) { 'Canceled' }
                          elseif ($res.TimedOut) { 'TimedOut' }
                          else { 'Failed' }

                $summary = ($res.ParsedMessage -replace "`r?`n", ' ').Trim()
                if ($summary.Length -gt 120) {
                    $summary = $summary.Substring(0, 120) + '...'
                }

                $fullText = "COMMAND:`n$($res.CommandLine)`n`nEXIT CODE: $($res.ExitCode)`n`nPARSED OUTPUT (value[0].message):`n$($res.ParsedMessage)"
                if (-not [string]::IsNullOrWhiteSpace($res.StdErr)) {
                    $fullText += "`n`nSTDERR:`n$($res.StdErr)"
                }

                $InnerSync.UiQueue.Enqueue(@{
                    Type        = 'JobUpdate'
                    JobId       = $Spec.JobId
                    VmName      = $Spec.VmName
                    Status      = $status
                    ExitCode    = [string]$res.ExitCode
                    CompletedAt = (Get-Date).ToString('HH:mm:ss')
                    Duration    = ('{0:N1}s' -f ($res.DurationMs / 1000.0))
                    Summary     = $summary
                    FullOutput  = $fullText
                    CommandLine = $res.CommandLine
                })
            }
            catch {
                $InnerSync.UiQueue.Enqueue(@{
                    Type        = 'JobUpdate'
                    JobId       = $Spec.JobId
                    VmName      = $Spec.VmName
                    Status      = 'Failed'
                    ExitCode    = '-1'
                    CompletedAt = (Get-Date).ToString('HH:mm:ss')
                    Duration    = '-'
                    Summary     = $_.Exception.Message
                    FullOutput  = $_.Exception.ToString()
                    CommandLine = ''
                })
            }
        }

        try {
            foreach ($spec in $specs) {
                $ps = [powershell]::Create()
                $ps.RunspacePool = $batchPool
                [void]$ps.AddScript($vmWorker)
                [void]$ps.AddArgument($Sync)
                [void]$ps.AddArgument($Token)
                [void]$ps.AddArgument($spec)
                [void]$ps.AddArgument($ArgsMap['Mode'])
                [void]$ps.AddArgument($ArgsMap['ScriptContent'])
                [void]$ps.AddArgument($ArgsMap['Parameters'])
                [void]$ps.AddArgument($ArgsMap['PowerAction'])
                [void]$ps.AddArgument($ArgsMap['TimeoutSeconds'])
                $handle = $ps.BeginInvoke()
                $running.Add(@{ Ps = $ps; Handle = $handle; JobId = $spec.JobId })
            }

            while ($running.Count -gt 0) {
                for ($i = $running.Count - 1; $i -ge 0; $i--) {
                    $entry = $running[$i]
                    if ($entry.Handle.IsCompleted) {
                        try {
                            [void]$entry.Ps.EndInvoke($entry.Handle)
                        }
                        catch {
                            $Sync.LogBuffer.Enqueue('ERROR', $entry.JobId, $_.Exception.Message)
                        }
                        finally {
                            $entry.Ps.Dispose()
                            $running.RemoveAt($i)
                        }
                    }
                }
                if ($running.Count -gt 0) {
                    Start-Sleep -Milliseconds 150
                }
            }

            if ($ArgsMap['Mode'] -eq 'PowerAction' -and (-not $Token.IsCancellationRequested)) {
                $Sync.UiQueue.Enqueue(@{ Type = 'RefreshVmsAfterPower' })
            }
        }
        finally {
            $batchPool.Close()
            $batchPool.Dispose()
            $Sync.LogBuffer.Enqueue('INFO', 'Bulk', "Batch of $($specs.Count) job(s) finished.")
        }
    }

    Start-BackgroundTask -TaskName "Bulk:$Mode" -ScriptBlock $coordinator -Arguments @{
        JobSpecs       = $jobSpecs.ToArray()
        Mode           = $Mode
        ScriptContent  = $ScriptContent
        Parameters     = $Parameters
        PowerAction    = $PowerAction
        Throttle       = $Throttle
        TimeoutSeconds = $TimeoutSeconds
    }
}

# ==============================================================================
# 9. UI QUEUE PROCESSOR (Executed on WPF DispatcherTimer tick)
# ==============================================================================
function Process-UiQueue {
    $msg = $null
    $processed = 0

    while ($processed -lt 200 -and $script:SyncHash.UiQueue.TryDequeue([ref]$msg)) {
        $processed++
        $type = [string]$msg['Type']

        switch ($type) {
            'CliHealth' {
                if ($msg['Installed']) {
                    $ver = [string]$msg['Version']
                    $script:Controls['txtHealthAzVer'].Text = "az v$ver"
                    $script:Controls['txtAzCliVersion'].Text = "az CLI: v$ver"
                }
                else {
                    $script:Controls['txtHealthAzVer'].Text = 'az: missing'
                    $script:Controls['txtAzCliVersion'].Text = 'az CLI: Not Installed'
                }
            }

            'AccountContext' {
                $acct = $msg['Account']
                if ($acct.LoggedIn) {
                    $script:Controls['txtActiveTenant'].Text = $acct.TenantShort
                    $script:Controls['txtActiveUser'].Text   = "$($acct.UserName) ($($acct.EnvironmentName))"
                    $script:Controls['txtHomeAuthHint'].Text = "Signed in as $($acct.UserName) • Tenant: $($acct.TenantShort)"
                }
                else {
                    $script:Controls['txtActiveTenant'].Text = 'Not Signed In'
                    $script:Controls['txtActiveUser'].Text   = 'Run: az login'
                    $script:Controls['txtHomeAuthHint'].Text = 'Not signed in — click Sign in to Azure or Device Code Sign-in to begin.'
                }
            }

            'LoginCompleted' {
                if ($msg['Success']) {
                    $script:Controls['txtHomeAuthHint'].Text = 'Sign-in succeeded! Loading Azure subscriptions and VMs...'
                    Write-AppLog -Level 'SUCCESS' -Source 'Auth' -Message 'Azure CLI sign-in succeeded. Refreshing tenant, subscriptions, and VM inventory...'
                    Start-LoadSubscriptions
                }
                elseif ($msg['Canceled']) {
                    $script:Controls['txtHomeAuthHint'].Text = 'Sign-in canceled.'
                    Set-ConnectionStatus -State 'Warning' -Text 'Sign-in Canceled'
                }
                else {
                    $script:Controls['txtHomeAuthHint'].Text = 'Sign-in failed — check Console Output below for details.'
                    Set-ConnectionStatus -State 'Error' -Text 'Sign-in Failed'
                }
            }

            'ConnectionError' {
                Set-ConnectionStatus -State $msg['State'] -Text $msg['Message']
                $script:Controls['txtHomeAuthHint'].Text = "$($msg['Message']) — click Sign in to Azure or check Console Output."
                if ($msg.ContainsKey('Detail') -and (-not [string]::IsNullOrWhiteSpace($msg['Detail']))) {
                    Write-AppLog -Level 'ERROR' -Source 'Connection' -Message $msg['Detail']
                }
            }

            'SubscriptionsLoaded' {
                $subs = @($msg['Subscriptions'])
                $script:SuppressSubChange = $true
                try {
                    $script:Controls['cmbSubscriptions'].ItemsSource = $subs
                    if ($subs.Count -eq 0) {
                        Set-ConnectionStatus -State 'Warning' -Text 'No Subscriptions'
                        Write-AppLog -Level 'WARN' -Source 'Account' -Message 'No subscriptions returned. Run "az login" and click Refresh.'
                    }
                    else {
                        $defaultIdx = 0
                        for ($i = 0; $i -lt $subs.Count; $i++) {
                            if ($subs[$i].IsDefault) {
                                $defaultIdx = $i
                                break
                            }
                        }
                        $script:Controls['cmbSubscriptions'].SelectedIndex = $defaultIdx
                        $selectedSub = $subs[$defaultIdx]
                        Set-ConnectionStatus -State 'Connected' -Text 'Authenticated'
                        Write-AppLog -Level 'SUCCESS' -Source 'Account' -Message "Loaded $($subs.Count) subscription(s). Active: $($selectedSub.Name)"
                        Start-LoadVms -SubscriptionId $selectedSub.Id
                    }
                }
                finally {
                    $script:SuppressSubChange = $false
                }
            }

            'VmsLoaded' {
                $vms = @($msg['Vms'])
                $script:VmCollection.ReplaceAll($vms)
                Update-ResourceGroupFilterItems
                $script:VmView.Refresh()
                Update-InventoryStats
                Set-ConnectionStatus -State 'Connected' -Text "Ready ($($vms.Count) VMs)"
                Write-AppLog -Level 'SUCCESS' -Source 'Inventory' -Message "Loaded $($vms.Count) Azure VM(s)."
            }

            'JobUpdate' {
                $jobId = [string]$msg['JobId']
                foreach ($job in $script:JobCollection) {
                    if ($job.JobId -eq $jobId) {
                        if ($msg.ContainsKey('Status'))      { $job.Status = [string]$msg['Status'] }
                        if ($msg.ContainsKey('StartedAt'))   { $job.StartedAt = [string]$msg['StartedAt'] }
                        if ($msg.ContainsKey('CompletedAt')) { $job.CompletedAt = [string]$msg['CompletedAt'] }
                        if ($msg.ContainsKey('Duration'))    { $job.DurationText = [string]$msg['Duration'] }
                        if ($msg.ContainsKey('ExitCode'))    { $job.ExitCode = [string]$msg['ExitCode'] }
                        if ($msg.ContainsKey('Summary'))     { $job.Summary = [string]$msg['Summary'] }
                        if ($msg.ContainsKey('FullOutput'))  { $job.FullOutput = [string]$msg['FullOutput'] }
                        if ($msg.ContainsKey('CommandLine')) { $job.CommandLine = [string]$msg['CommandLine'] }

                        if ($msg.ContainsKey('Status') -and $msg.ContainsKey('VmName')) {
                            foreach ($vm in $script:VmCollection) {
                                if ($vm.Name -eq [string]$msg['VmName']) {
                                    $vm.LastRunStatus = $job.Status
                                    $vm.LastRunTime = (Get-Date).ToString('HH:mm:ss')
                                    if ($msg.ContainsKey('FullOutput')) {
                                        $vm.LastRunOutput = $job.FullOutput
                                    }
                                    break
                                }
                            }
                        }

                        $selectedJob = $script:Controls['dgJobs'].SelectedItem
                        if ($null -ne $selectedJob -and $selectedJob.JobId -eq $jobId) {
                            $script:Controls['txtBulkJobOutput'].Text = $job.FullOutput
                        }
                        break
                    }
                }
                Update-BulkStats
            }

            'RefreshVmsAfterPower' {
                $subId = $script:SyncHash.ActiveSubscriptionId
                if (-not [string]::IsNullOrWhiteSpace($subId)) {
                    Start-LoadVms -SubscriptionId $subId
                }
            }
        }
    }
}

# ==============================================================================
# 10. FILTER PREDICATES & EVENT WIRING
# ==============================================================================
$script:VmView.Filter = [Predicate[object]]{
    param($obj)
    if ($null -eq $obj) { return $false }

    $searchText = $script:Controls['txtVmFilter'].Text.Trim()
    $rgFilter   = Get-ComboText -ControlName 'cmbRgFilter' -DefaultValue 'All Resource Groups'
    $osFilter   = Get-ComboText -ControlName 'cmbOsFilter' -DefaultValue 'All OS'
    $stFilter   = Get-ComboText -ControlName 'cmbStateFilter' -DefaultValue 'All States'

    if ($rgFilter -ne 'All Resource Groups' -and $obj.ResourceGroup -ne $rgFilter) {
        return $false
    }
    if ($osFilter -ne 'All OS' -and $obj.OsType -ne $osFilter) {
        return $false
    }
    if ($stFilter -ne 'All States' -and $obj.PowerState -ne $stFilter) {
        return $false
    }
    if (-not [string]::IsNullOrEmpty($searchText)) {
        $needle = $searchText -replace '^(?i)tag:', ''
        $haystack = "$($obj.Name) $($obj.ResourceGroup) $($obj.PrivateIp) $($obj.PublicIp) $($obj.Location) $($obj.TagsSummary)"
        if ($haystack.IndexOf($needle, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
            return $false
        }
    }
    return $true
}

$script:QuickView.Filter = [Predicate[object]]{
    param($obj)
    if ($null -eq $obj) { return $false }

    $pillar = Get-ComboText -ControlName 'cmbQuickPillar' -DefaultValue 'All 5 WAF Pillars'
    $os     = Get-ComboText -ControlName 'cmbQuickOs' -DefaultValue 'All OS'
    $q      = $script:Controls['txtQuickSearch'].Text.Trim()

    if ($pillar -ne 'All 5 WAF Pillars' -and $obj.Pillar -ne $pillar) { return $false }
    if ($os -ne 'All OS' -and $obj.OsType -ne 'Both' -and $obj.OsType -ne $os) { return $false }
    if (-not [string]::IsNullOrEmpty($q)) {
        $hay = "$($obj.Name) $($obj.Description) $($obj.Pillar) $($obj.Category) $($obj.Source)"
        if ($hay.IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { return $false }
    }
    return $true
}

$script:LibraryView.Filter = [Predicate[object]]{
    param($obj)
    if ($null -eq $obj) { return $false }
    $pillar = Get-ComboText -ControlName 'cmbLibraryPillar' -DefaultValue 'All 5 WAF Pillars'
    if ($pillar -ne 'All 5 WAF Pillars' -and $obj.Pillar -ne $pillar) { return $false }
    return $true
}

# Navigation Tabs
$navHandler = {
    $script:Controls['viewHome'].Visibility      = if ($script:Controls['navHome'].IsChecked -eq $true)      { 'Visible' } else { 'Collapsed' }
    $script:Controls['viewInventory'].Visibility = if ($script:Controls['navInventory'].IsChecked -eq $true) { 'Visible' } else { 'Collapsed' }
    $script:Controls['viewBulk'].Visibility      = if ($script:Controls['navBulk'].IsChecked -eq $true)      { 'Visible' } else { 'Collapsed' }
    $script:Controls['viewLibrary'].Visibility   = if ($script:Controls['navLibrary'].IsChecked -eq $true)   { 'Visible' } else { 'Collapsed' }
    $script:Controls['viewLogs'].Visibility      = if ($script:Controls['navLogs'].IsChecked -eq $true)      { 'Visible' } else { 'Collapsed' }

    if ($script:Controls['navLogs'].IsChecked -eq $true) {
        Update-FullLogView
    }
    elseif ($script:Controls['navHome'].IsChecked -eq $true) {
        $script:Controls['txtOmniSearch'].Focus() | Out-Null
    }
}
$script:Controls['navHome'].Add_Checked($navHandler)
$script:Controls['navInventory'].Add_Checked($navHandler)
$script:Controls['navBulk'].Add_Checked($navHandler)
$script:Controls['navLibrary'].Add_Checked($navHandler)
$script:Controls['navLogs'].Add_Checked($navHandler)

# ==============================================================================
# HOME PAGE: AZURE SIGN-IN & GEMINI-STYLE OMNI-SEARCH
# ==============================================================================
function Start-AzureSignIn {
    param([switch]$UseDeviceCode)

    $modeText = if ($UseDeviceCode) { 'Device Code (az login --use-device-code)' } else { 'Browser (az login)' }
    Set-ConnectionStatus -State 'Checking' -Text 'Signing in...'
    $script:Controls['txtHomeAuthHint'].Text = "Starting $modeText — check Console Output below for live progress..."
    Write-AppLog -Level 'INFO' -Source 'Auth' -Message "Starting $modeText asynchronously..."

    if ($UseDeviceCode -and (-not $script:DrawerExpanded)) {
        $script:Controls['rowDrawerContent'].Height = $script:LastDrawerHeight
        $script:Controls['drawerSplitter'].Visibility = [System.Windows.Visibility]::Visible
        $script:Controls['btnToggleDrawer'].Content = 'Hide'
        $script:DrawerExpanded = $true
    }

    $worker = {
        param($Sync, $Token, $ArgsMap)
        Set-StrictMode -Version Latest
        . (Join-Path $Sync.CoreDir 'AzureCliWrapper.ps1')
        Set-AzCliStreamBuffer -LogBuffer $Sync.LogBuffer

        $logCb = { param($lvl, $src, $msg) $Sync.LogBuffer.Enqueue($lvl, $src, $msg) }
        try {
            $res = Invoke-AzLogin -UseDeviceCode:([bool]$ArgsMap['UseDeviceCode']) -CancellationToken $Token -LogCallback $logCb
            $Sync.UiQueue.Enqueue(@{
                Type     = 'LoginCompleted'
                Success  = $res.Success
                Canceled = $res.Canceled
            })
        }
        catch {
            $Sync.LogBuffer.Enqueue('ERROR', 'Auth', $_.Exception.Message)
            $Sync.UiQueue.Enqueue(@{
                Type     = 'LoginCompleted'
                Success  = $false
                Canceled = $false
            })
        }
    }

    Start-BackgroundTask -TaskName 'AzureSignIn' -ScriptBlock $worker -Arguments @{ UseDeviceCode = [bool]$UseDeviceCode }
}

function Set-ComboByContent {
    param(
        [string]$ControlName,
        [string]$ContentValue
    )

    $cmb = $script:Controls[$ControlName]
    for ($i = 0; $i -lt $cmb.Items.Count; $i++) {
        $item = $cmb.Items[$i]
        $txt = if ($item -is [System.Windows.Controls.ComboBoxItem]) { [string]$item.Content } else { [string]$item }
        if ($txt -eq $ContentValue) {
            $cmb.SelectedIndex = $i
            return
        }
    }
}

function Apply-SmartVmFilter {
    param([string]$QueryText)

    $intent = ConvertTo-ParsedVmFilterIntent -Query $QueryText
    Set-ComboByContent -ControlName 'cmbOsFilter' -ContentValue $intent.OsFilter
    Set-ComboByContent -ControlName 'cmbStateFilter' -ContentValue $intent.StateFilter
    $script:Controls['txtVmFilter'].Text = $intent.SearchText
    $script:VmView.Refresh()
    $script:Controls['navInventory'].IsChecked = $true
    Write-AppLog -Level 'INFO' -Source 'Search' -Message "Applied VM filter: OS=$($intent.OsFilter), State=$($intent.StateFilter), Query='$($intent.SearchText)'"
}

function Open-PillarQuickActions {
    param([string]$PillarName)

    Set-ComboByContent -ControlName 'cmbQuickPillar' -ContentValue $PillarName
    $script:QuickView.Refresh()
    $script:Controls['navInventory'].IsChecked = $true
    $script:Controls['tabPayload'].SelectedItem = $script:Controls['tabQuickActions']
    Write-AppLog -Level 'INFO' -Source 'Pillar' -Message "Filtered Quick Actions by WAF Pillar: $PillarName"
}

function Update-OmniSuggestions {
    param([switch]$ShowWhenEmpty)

    $query = $script:Controls['txtOmniSearch'].Text
    $script:Controls['txtOmniPlaceholder'].Visibility = if ([string]::IsNullOrEmpty($query)) { 'Visible' } else { 'Collapsed' }

    $items = @(Get-OmniSearchSuggestions -Query $query -Actions $script:ActionCollection -Vms $script:VmCollection -MaxResults 10)
    $script:SuggestionCollection.ReplaceAll($items)

    $shouldShow = ($items.Count -gt 0) -and ($ShowWhenEmpty -or (-not [string]::IsNullOrWhiteSpace($query)))
    $script:Controls['brdOmniDropdown'].Visibility = if ($shouldShow) { 'Visible' } else { 'Collapsed' }
    if ($items.Count -gt 0) {
        $script:Controls['lstOmniSuggestions'].SelectedIndex = 0
    }
}

function Invoke-OmniSuggestion {
    param([AllowNull()][AzureOps.SearchSuggestion]$Suggestion)

    $rawQuery = $script:Controls['txtOmniSearch'].Text.Trim()
    $script:Controls['brdOmniDropdown'].Visibility = 'Collapsed'

    if ($null -eq $Suggestion) {
        if (-not [string]::IsNullOrWhiteSpace($rawQuery)) {
            Apply-SmartVmFilter -QueryText $rawQuery
        }
        return
    }

    switch ($Suggestion.Kind) {
        'Command' {
            switch ($Suggestion.TargetId) {
                'auth-login'     { Start-AzureSignIn }
                'auth-device'    { Start-AzureSignIn -UseDeviceCode }
                'auth-refresh'   { Start-LoadSubscriptions }
                'nav-console'    { $script:Controls['navInventory'].IsChecked = $true }
                'nav-bulk'       { $script:Controls['navBulk'].IsChecked = $true }
                'nav-library'    { $script:Controls['navLibrary'].IsChecked = $true }
                'nav-logs'       { $script:Controls['navLogs'].IsChecked = $true }
                'action-import'  { Show-ImportScriptDialog }
                'action-editor'  {
                    $script:Controls['navInventory'].IsChecked = $true
                    $script:Controls['tabPayload'].SelectedItem = $script:Controls['tabCustomScript']
                    $script:Controls['txtScriptEditor'].Focus() | Out-Null
                }
                'action-params'  {
                    $script:Controls['navInventory'].IsChecked = $true
                    $script:Controls['tabPayload'].SelectedItem = $script:Controls['tabParameters']
                }
                'action-export'  { $script:Controls['btnExportBulkCsv'].RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))) }
                'power-start'    { & $invokePowerHandler 'start' }
                'power-restart'  { & $invokePowerHandler 'restart' }
                'power-stop'     { & $invokePowerHandler 'deallocate' }
                'filter-win'     { Apply-SmartVmFilter -QueryText 'windows' }
                'filter-linux'   { Apply-SmartVmFilter -QueryText 'linux' }
                'filter-running' { Apply-SmartVmFilter -QueryText 'running' }
                'filter-dealloc' { Apply-SmartVmFilter -QueryText 'deallocated' }
            }
        }
        'Action' {
            foreach ($a in $script:ActionCollection) {
                if ($a.Id -eq $Suggestion.TargetId) {
                    Load-ActionIntoConsole -Action $a -FocusParametersIfRequired
                    break
                }
            }
        }
        'Vm' {
            $script:Controls['txtVmFilter'].Text = $Suggestion.TargetId
            Set-ComboByContent -ControlName 'cmbOsFilter' -ContentValue 'All OS'
            Set-ComboByContent -ControlName 'cmbStateFilter' -ContentValue 'All States'
            foreach ($vm in $script:VmCollection) {
                if ($vm.Name -eq $Suggestion.TargetId) {
                    $vm.IsSelected = $true
                    break
                }
            }
            Update-InventoryStats
            $script:VmView.Refresh()
            $script:Controls['navInventory'].IsChecked = $true
            Write-AppLog -Level 'INFO' -Source 'Search' -Message "Focused and selected VM target: $($Suggestion.TargetId)"
        }
        'SmartFilter' {
            Apply-SmartVmFilter -QueryText $Suggestion.TargetId
        }
    }
}

$script:Controls['txtOmniSearch'].Add_TextChanged({ Update-OmniSuggestions })
$script:Controls['txtOmniSearch'].Add_GotFocus({ Update-OmniSuggestions -ShowWhenEmpty })
$script:Controls['txtOmniSearch'].Add_PreviewKeyDown({
    param($sender, $e)
    $lst = $script:Controls['lstOmniSuggestions']
    if ($e.Key -eq [System.Windows.Input.Key]::Down) {
        if ($script:Controls['brdOmniDropdown'].Visibility -ne 'Visible') {
            Update-OmniSuggestions -ShowWhenEmpty
        }
        elseif ($lst.Items.Count -gt 0 -and $lst.SelectedIndex -lt ($lst.Items.Count - 1)) {
            $lst.SelectedIndex++
            $lst.ScrollIntoView($lst.SelectedItem)
        }
        $e.Handled = $true
    }
    elseif ($e.Key -eq [System.Windows.Input.Key]::Up) {
        if ($lst.Items.Count -gt 0 -and $lst.SelectedIndex -gt 0) {
            $lst.SelectedIndex--
            $lst.ScrollIntoView($lst.SelectedItem)
        }
        $e.Handled = $true
    }
    elseif ($e.Key -eq [System.Windows.Input.Key]::Enter) {
        Invoke-OmniSuggestion -Suggestion $lst.SelectedItem
        $e.Handled = $true
    }
    elseif ($e.Key -eq [System.Windows.Input.Key]::Escape) {
        $script:Controls['brdOmniDropdown'].Visibility = 'Collapsed'
        $e.Handled = $true
    }
})

$script:Controls['btnOmniSubmit'].Add_Click({
    Invoke-OmniSuggestion -Suggestion $script:Controls['lstOmniSuggestions'].SelectedItem
})

$script:Controls['lstOmniSuggestions'].Add_MouseLeftButtonUp({
    $sel = $script:Controls['lstOmniSuggestions'].SelectedItem
    if ($null -ne $sel) {
        Invoke-OmniSuggestion -Suggestion $sel
    }
})

# Global Ctrl+K shortcut to jump to Gemini-style Omni-Search from anywhere
$script:Window.Add_PreviewKeyDown({
    param($sender, $e)
    $ctrlDown = (([System.Windows.Input.Keyboard]::Modifiers -band [System.Windows.Input.ModifierKeys]::Control) -eq [System.Windows.Input.ModifierKeys]::Control)
    if ($ctrlDown -and $e.Key -eq [System.Windows.Input.Key]::K) {
        $script:Controls['navHome'].IsChecked = $true
        $script:Controls['txtOmniSearch'].Focus() | Out-Null
        $script:Controls['txtOmniSearch'].SelectAll()
        Update-OmniSuggestions -ShowWhenEmpty
        $e.Handled = $true
    }
})

# Home Sign-In & Navigation Buttons
$script:Controls['btnHomeLogin'].Add_Click({ Start-AzureSignIn })
$script:Controls['btnHomeDeviceLogin'].Add_Click({ Start-AzureSignIn -UseDeviceCode })
$script:Controls['btnHomeOpenConsole'].Add_Click({ $script:Controls['navInventory'].IsChecked = $true })

# Prompt Suggestion Chips
$script:Controls['btnChipHealth'].Add_Click({
    $script:Controls['txtOmniSearch'].Text = 'System Health Snapshot'
    Update-OmniSuggestions
    Invoke-OmniSuggestion -Suggestion $script:Controls['lstOmniSuggestions'].SelectedItem
})
$script:Controls['btnChipLinux'].Add_Click({ Apply-SmartVmFilter -QueryText 'running linux' })
$script:Controls['btnChipDealloc'].Add_Click({ Apply-SmartVmFilter -QueryText 'deallocated' })
$script:Controls['btnChipDisk'].Add_Click({
    $script:Controls['txtOmniSearch'].Text = 'Check Disk Space Audit'
    Update-OmniSuggestions
    Invoke-OmniSuggestion -Suggestion $script:Controls['lstOmniSuggestions'].SelectedItem
})
$script:Controls['btnChipImport'].Add_Click({ Show-ImportScriptDialog })
$script:Controls['btnChipLogs'].Add_Click({ $script:Controls['navLogs'].IsChecked = $true })

# 5-Pillar WAF Quick Jump Buttons
$script:Controls['btnPillarOps'].Add_Click({ Open-PillarQuickActions -PillarName 'Operational Excellence' })
$script:Controls['btnPillarRel'].Add_Click({ Open-PillarQuickActions -PillarName 'Reliability' })
$script:Controls['btnPillarSec'].Add_Click({ Open-PillarQuickActions -PillarName 'Security' })
$script:Controls['btnPillarCost'].Add_Click({ Open-PillarQuickActions -PillarName 'Cost Optimization' })
$script:Controls['btnPillarPerf'].Add_Click({ Open-PillarQuickActions -PillarName 'Performance Efficiency' })

# Top Context & Auth Bar
$script:Controls['cmbSubscriptions'].Add_SelectionChanged({
    if ($script:SuppressSubChange) { return }
    $sel = $script:Controls['cmbSubscriptions'].SelectedItem
    if ($null -ne $sel) {
        Write-AppLog -Level 'INFO' -Source 'Account' -Message "Switching subscription to: $($sel.Name)"
        Start-LoadVms -SubscriptionId $sel.Id
    }
})

$script:Controls['btnRefresh'].Add_Click({
    Start-LoadSubscriptions
})

$script:Controls['btnCancel'].Add_Click({
    $count = $script:ActiveCtsList.Count
    if ($count -gt 0) {
        Write-AppLog -Level 'WARN' -Source 'Cancel' -Message "Cancellation requested for $count active task group(s)..."
        foreach ($cts in $script:ActiveCtsList.ToArray()) {
            try { $cts.Cancel() } catch {}
        }
    }
})

# Master Pane Filters & Checkboxes
$script:Controls['txtVmFilter'].Add_TextChanged({ $script:VmView.Refresh() })
$script:Controls['cmbRgFilter'].Add_SelectionChanged({ if (-not $script:SuppressRgChange) { $script:VmView.Refresh() } })
$script:Controls['cmbOsFilter'].Add_SelectionChanged({ $script:VmView.Refresh() })
$script:Controls['cmbStateFilter'].Add_SelectionChanged({ $script:VmView.Refresh() })

$routedCheckHandler = [System.Windows.RoutedEventHandler]{
    param($sender, $e)
    Update-InventoryStats
}
$script:Controls['dgVms'].AddHandler([System.Windows.Controls.Primitives.ToggleButton]::CheckedEvent, $routedCheckHandler)
$script:Controls['dgVms'].AddHandler([System.Windows.Controls.Primitives.ToggleButton]::UncheckedEvent, $routedCheckHandler)

$script:Controls['btnSelectVisible'].Add_Click({
    foreach ($vm in $script:VmView) { $vm.IsSelected = $true }
    Update-InventoryStats
})

$script:Controls['btnClearSelection'].Add_Click({
    foreach ($vm in $script:VmCollection) { $vm.IsSelected = $false }
    Update-InventoryStats
})

# Detail Pane: Quick Actions Tab
$script:Controls['cmbQuickPillar'].Add_SelectionChanged({ $script:QuickView.Refresh() })
$script:Controls['cmbQuickOs'].Add_SelectionChanged({ $script:QuickView.Refresh() })
$script:Controls['txtQuickSearch'].Add_TextChanged({ $script:QuickView.Refresh() })

$script:Controls['btnLoadQuickAction'].Add_Click({
    $sel = $script:Controls['dgQuickActions'].SelectedItem
    if ($null -eq $sel) {
        [System.Windows.MessageBox]::Show('Select a Quick Action row first.', 'No Action Selected', 'OK', 'Information') | Out-Null
        return
    }
    Load-ActionIntoConsole -Action $sel -FocusParametersIfRequired
})

$script:Controls['dgQuickActions'].Add_MouseDoubleClick({
    $sel = $script:Controls['dgQuickActions'].SelectedItem
    if ($null -ne $sel) {
        Load-ActionIntoConsole -Action $sel -FocusParametersIfRequired
    }
})

# Import One-Off Script triggers
$importHandler = { Show-ImportScriptDialog }
$script:Controls['btnSidebarImport'].Add_Click($importHandler)
$script:Controls['btnImportOneOff'].Add_Click($importHandler)
$script:Controls['btnImportLibraryScript'].Add_Click($importHandler)

# Detail Pane: Custom Script Editor Tab
$script:Controls['txtScriptEditor'].Add_TextChanged({ Update-EditorMeta })

$script:Controls['btnDetectParams'].Add_Click({
    $astDefs = @(Get-ScriptParametersFromAst -ScriptContent $script:Controls['txtScriptEditor'].Text)
    if ($astDefs.Count -eq 0) {
        Write-AppLog -Level 'INFO' -Source 'AST' -Message 'No param() block parameters detected in current script.'
        [System.Windows.MessageBox]::Show('No PowerShell param(...) parameters found in the editor.', 'AST Discovery', 'OK', 'Information') | Out-Null
        return
    }
    $rows = @(ConvertTo-ParameterItems -Definitions $astDefs)
    $script:ParamCollection.ReplaceAll($rows)
    Update-ParameterSummary
    $script:Controls['tabPayload'].SelectedItem = $script:Controls['tabParameters']
    Write-AppLog -Level 'SUCCESS' -Source 'AST' -Message "Discovered $($rows.Count) parameter(s) and populated Parameters tab."
})

$script:Controls['btnLoadScript'].Add_Click({
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.InitialDirectory = $script:ScriptsDir
    $dlg.Filter = 'Scripts (*.ps1;*.sh)|*.ps1;*.sh|All Files (*.*)|*.*'
    if ($dlg.ShowDialog($script:Window) -eq $true) {
        $text = [System.IO.File]::ReadAllText($dlg.FileName, [System.Text.Encoding]::UTF8)
        $script:Controls['txtScriptEditor'].Text = $text
        $script:Controls['txtActiveActionLabel'].Text = [System.IO.Path]::GetFileName($dlg.FileName)
        if ($dlg.FileName.EndsWith('.sh', [System.StringComparison]::OrdinalIgnoreCase)) {
            $script:Controls['cmbCommandId'].SelectedIndex = 2
            $script:ParamCollection.Clear()
        }
        else {
            $script:Controls['cmbCommandId'].SelectedIndex = 1
            $astDefs = @(Get-ScriptParametersFromAst -ScriptContent $text)
            $script:ParamCollection.ReplaceAll(@(ConvertTo-ParameterItems -Definitions $astDefs))
        }
        Update-ParameterSummary
        Update-EditorMeta
        Write-AppLog -Level 'INFO' -Source 'Editor' -Message "Loaded $($dlg.FileName) ($($script:ParamCollection.Count) parameter(s) detected)."
    }
})

$script:Controls['btnSaveScript'].Add_Click({
    $dlg = New-Object Microsoft.Win32.SaveFileDialog
    $dlg.InitialDirectory = Join-Path $script:ScriptsDir 'Custom'
    $dlg.Filter = 'PowerShell (*.ps1)|*.ps1|Bash Script (*.sh)|*.sh|All Files (*.*)|*.*'
    if ($dlg.ShowDialog($script:Window) -eq $true) {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($dlg.FileName, $script:Controls['txtScriptEditor'].Text, $utf8NoBom)
        Write-AppLog -Level 'SUCCESS' -Source 'Editor' -Message "Saved script: $($dlg.FileName)"
        Refresh-ActionCatalog
    }
})

$script:Controls['btnClearEditor'].Add_Click({
    $script:Controls['txtScriptEditor'].Clear()
    $script:Controls['txtActiveActionLabel'].Text = 'Ad-hoc script'
    $script:CurrentAction = $null
})

# Detail Pane: Parameters DataGrid Tab
$script:Controls['btnAddParam'].Add_Click({
    $row = New-Object AzureOps.ParameterItem
    $row.Name   = 'Param' + ($script:ParamCollection.Count + 1)
    $row.Value  = ''
    $row.Source = 'Manual'
    $script:ParamCollection.Add($row)
    Update-ParameterSummary
})

$script:Controls['btnRemoveParam'].Add_Click({
    $sel = $script:Controls['dgParameters'].SelectedItem
    if ($null -ne $sel) {
        [void]$script:ParamCollection.Remove($sel)
        Update-ParameterSummary
    }
})

$script:Controls['btnResetParams'].Add_Click({
    foreach ($p in $script:ParamCollection) {
        $p.Value = $p.DefaultValue
    }
    Update-ParameterSummary
})

$script:Controls['btnClearParams'].Add_Click({
    $script:ParamCollection.Clear()
    Update-ParameterSummary
})

$script:Controls['dgParameters'].Add_CellEditEnding({
    $script:Window.Dispatcher.BeginInvoke([Action]{ Update-ParameterSummary }) | Out-Null
})

# Execution Controls (Available from ANY Payload Tab)
$script:Controls['btnDryRun'].Add_Click({
    $targets = @(Get-SelectedVms)
    if ($targets.Count -eq 0) {
        [System.Windows.MessageBox]::Show('Select at least one VM checkbox in the target grid.', 'No VMs Selected', 'OK', 'Information') | Out-Null
        return
    }

    try {
        $params = Get-ParametersHashtable
    }
    catch {
        $script:Controls['tabPayload'].SelectedItem = $script:Controls['tabParameters']
        [System.Windows.MessageBox]::Show($_.Exception.Message, 'Parameters Required', 'OK', 'Warning') | Out-Null
        return
    }

    $rawCmdId = Get-ComboText -ControlName 'cmbCommandId' -DefaultValue 'Auto (by OS Type)'
    $paramPreview = if ($params.Count -gt 0) {
        ' --parameters ' + (($params.Keys | ForEach-Object {
            $shown = if ($_ -match '(?i)password|secret|token|apikey|clientsecret') { '***' } else { $params[$_] }
            "$_=`"$shown`""
        }) -join ' ')
    }
    else { '' }

    foreach ($vm in $targets) {
        $cid = if ($rawCmdId -like 'Auto*') {
            if ($vm.OsType -match '(?i)linux') { 'RunShellScript' } else { 'RunPowerShellScript' }
        }
        else { $rawCmdId }
        Write-AppLog -Level 'CMD' -Source 'DryRun' -Message "az vm run-command invoke --resource-group $($vm.ResourceGroup) --name $($vm.Name) --command-id $cid --scripts @<temp-payload>$paramPreview --output json"
    }
})

$script:Controls['btnExecuteRunCmd'].Add_Click({
    $targets = @(Get-SelectedVms)
    if ($targets.Count -eq 0) {
        [System.Windows.MessageBox]::Show('Select at least one VM using the checkboxes in the target grid.', 'No Target VMs', 'OK', 'Information') | Out-Null
        return
    }

    $scriptText = $script:Controls['txtScriptEditor'].Text
    if ([string]::IsNullOrWhiteSpace($scriptText)) {
        $script:Controls['tabPayload'].SelectedItem = $script:Controls['tabCustomScript']
        [System.Windows.MessageBox]::Show('Load a Quick Action or enter a script in the Custom Script tab.', 'Empty Script', 'OK', 'Warning') | Out-Null
        return
    }

    try {
        $params = Get-ParametersHashtable
    }
    catch {
        $script:Controls['tabPayload'].SelectedItem = $script:Controls['tabParameters']
        [System.Windows.MessageBox]::Show($_.Exception.Message, 'Parameters Required', 'OK', 'Warning') | Out-Null
        return
    }

    $timeoutSec = 300
    if (-not [int]::TryParse($script:Controls['txtTimeout'].Text.Trim(), [ref]$timeoutSec) -or $timeoutSec -lt 10) {
        [System.Windows.MessageBox]::Show('Timeout must be an integer >= 10 seconds.', 'Invalid Timeout', 'OK', 'Warning') | Out-Null
        return
    }

    $throttle = [int](Get-ComboText -ControlName 'cmbThrottle' -DefaultValue '4')
    $rawCmdId = Get-ComboText -ControlName 'cmbCommandId' -DefaultValue 'Auto (by OS Type)'
    $cmdId = if ($rawCmdId -like 'Auto*') { 'Auto' } else { $rawCmdId }

    $highRisk = ($null -ne $script:CurrentAction -and $script:CurrentAction.RiskLevel -eq 'High')
    if ($targets.Count -gt 5 -or $highRisk) {
        $riskNote = if ($highRisk) { "`n[HIGH RISK ACTION: $($script:CurrentAction.Name)]" } else { '' }
        $resp = [System.Windows.MessageBox]::Show(
            "Execute this payload on $($targets.Count) selected Azure VM(s) (concurrency: $throttle)?$riskNote",
            'Confirm Execution',
            'YesNo',
            $(if ($highRisk) { 'Warning' } else { 'Question' })
        )
        if ($resp -ne 'Yes') { return }
    }

    Start-BulkOperation -Mode 'RunCommand' -TargetVms $targets -ScriptContent $scriptText -CommandId $cmdId -Parameters $params -Throttle $throttle -TimeoutSeconds $timeoutSec
})

# Quick VM Power Actions
$invokePowerHandler = {
    param([string]$Action)
    $targets = @(Get-SelectedVms)
    if ($targets.Count -eq 0) {
        [System.Windows.MessageBox]::Show('Select at least one VM first.', 'No Target VMs', 'OK', 'Information') | Out-Null
        return
    }

    $msg = "Perform '$Action' on $($targets.Count) selected VM(s)?"
    $icon = if ($Action -eq 'deallocate') { 'Warning' } else { 'Question' }
    $resp = [System.Windows.MessageBox]::Show($msg, "Confirm VM $Action", 'YesNo', $icon)
    if ($resp -ne 'Yes') { return }

    $throttle = [int](Get-ComboText -ControlName 'cmbThrottle' -DefaultValue '4')
    Start-BulkOperation -Mode 'PowerAction' -TargetVms $targets -PowerAction $Action -Throttle $throttle -TimeoutSeconds 300
}
$script:Controls['btnPowerStart'].Add_Click({ & $invokePowerHandler 'start' })
$script:Controls['btnPowerRestart'].Add_Click({ & $invokePowerHandler 'restart' })
$script:Controls['btnPowerDeallocate'].Add_Click({ & $invokePowerHandler 'deallocate' })

# Bulk View Events
$script:Controls['dgJobs'].Add_SelectionChanged({
    $sel = $script:Controls['dgJobs'].SelectedItem
    if ($null -ne $sel) {
        $script:Controls['txtBulkJobOutput'].Text = if ([string]::IsNullOrEmpty($sel.FullOutput)) { $sel.Summary } else { $sel.FullOutput }
    }
})

$script:Controls['btnClearJobs'].Add_Click({
    for ($i = $script:JobCollection.Count - 1; $i -ge 0; $i--) {
        $st = $script:JobCollection[$i].Status
        if ($st -ne 'Queued' -and $st -ne 'Running') {
            $script:JobCollection.RemoveAt($i)
        }
    }
    Update-BulkStats
})

$script:Controls['btnExportBulkCsv'].Add_Click({
    if ($script:JobCollection.Count -eq 0) { return }
    $dlg = New-Object Microsoft.Win32.SaveFileDialog
    $dlg.Filter = 'CSV Files (*.csv)|*.csv'
    $dlg.FileName = "azure-ops-results-$(Get-Date -Format 'yyyyMMdd-HHmmss').csv"
    if ($dlg.ShowDialog($script:Window) -eq $true) {
        $script:JobCollection | Export-Csv -Path $dlg.FileName -NoTypeInformation -Encoding UTF8
        Write-AppLog -Level 'SUCCESS' -Source 'Export' -Message "Exported $($script:JobCollection.Count) job(s) to $($dlg.FileName)"
    }
})

# 5-Pillar Script Library Events
$script:Controls['cmbLibraryPillar'].Add_SelectionChanged({ $script:LibraryView.Refresh() })
$script:Controls['btnRefreshLibrary'].Add_Click({ Refresh-ActionCatalog })

$script:Controls['lstScripts'].Add_SelectionChanged({
    $sel = $script:Controls['lstScripts'].SelectedItem
    if ($null -eq $sel -or (-not (Test-Path -LiteralPath $sel.ScriptPath))) { return }
    $script:CurrentLibPath = $sel.ScriptPath
    $script:Controls['txtLibScriptTitle'].Text = "$($sel.Name)  [$($sel.OsType)]"
    $script:Controls['txtLibScriptMeta'].Text = "$($sel.Pillar) • Risk: $($sel.RiskLevel) • Source: $($sel.Source) • $($sel.ScriptPath)"
    $script:Controls['txtLibraryPreview'].Text = [System.IO.File]::ReadAllText($sel.ScriptPath, [System.Text.Encoding]::UTF8)
})

$script:Controls['btnLibSave'].Add_Click({
    if ([string]::IsNullOrEmpty($script:CurrentLibPath)) { return }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($script:CurrentLibPath, $script:Controls['txtLibraryPreview'].Text, $utf8NoBom)
    Write-AppLog -Level 'SUCCESS' -Source 'Library' -Message "Saved changes to $script:CurrentLibPath"
    Refresh-ActionCatalog
})

$script:Controls['btnLibLoadEditor'].Add_Click({
    $sel = $script:Controls['lstScripts'].SelectedItem
    if ($null -ne $sel) {
        Load-ActionIntoConsole -Action $sel -FocusParametersIfRequired
    }
})

$script:Controls['btnNewLibraryScript'].Add_Click({
    $customDir = Join-Path $script:ScriptsDir 'Custom'
    if (-not (Test-Path -LiteralPath $customDir)) {
        New-Item -ItemType Directory -Path $customDir -Force | Out-Null
    }
    $dlg = New-Object Microsoft.Win32.SaveFileDialog
    $dlg.InitialDirectory = $customDir
    $dlg.Filter = 'PowerShell (*.ps1)|*.ps1|Bash Script (*.sh)|*.sh'
    $dlg.FileName = 'New-Task.ps1'
    if ($dlg.ShowDialog($script:Window) -eq $true) {
        $template = if ($dlg.FileName.EndsWith('.sh', [System.StringComparison]::OrdinalIgnoreCase)) {
            "#!/usr/bin/env bash`nset -euo pipefail`necho `"Host: `$(hostname)`"`n"
        }
        else {
            "#Requires -Version 5.1`nparam(`n    [string]`$Message = 'Hello from Azure Ops Console'`n)`nWrite-Output `"[`$env:COMPUTERNAME] `$Message`"`n"
        }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($dlg.FileName, $template, $utf8NoBom)
        Refresh-ActionCatalog
        Write-AppLog -Level 'SUCCESS' -Source 'Library' -Message "Created script: $($dlg.FileName)"
    }
})

# Execution Logs Tab Events
$logFilterRefresh = { Update-FullLogView }
$script:Controls['chkLogInfo'].Add_Checked($logFilterRefresh)
$script:Controls['chkLogInfo'].Add_Unchecked($logFilterRefresh)
$script:Controls['chkLogCmd'].Add_Checked($logFilterRefresh)
$script:Controls['chkLogCmd'].Add_Unchecked($logFilterRefresh)
$script:Controls['chkLogSuccess'].Add_Checked($logFilterRefresh)
$script:Controls['chkLogSuccess'].Add_Unchecked($logFilterRefresh)
$script:Controls['chkLogWarn'].Add_Checked($logFilterRefresh)
$script:Controls['chkLogWarn'].Add_Unchecked($logFilterRefresh)
$script:Controls['chkLogError'].Add_Checked($logFilterRefresh)
$script:Controls['chkLogError'].Add_Unchecked($logFilterRefresh)
$script:Controls['chkLogOutput'].Add_Checked($logFilterRefresh)
$script:Controls['chkLogOutput'].Add_Unchecked($logFilterRefresh)
$script:Controls['txtLogSearch'].Add_TextChanged($logFilterRefresh)

$script:Controls['btnCopyFullLogs'].Add_Click({
    [System.Windows.Clipboard]::SetText($script:Controls['txtFullLogs'].Text)
})

$script:Controls['btnExportLogs'].Add_Click({
    $dlg = New-Object Microsoft.Win32.SaveFileDialog
    $dlg.Filter = 'Log Files (*.log;*.txt)|*.log;*.txt'
    $dlg.FileName = "azure-ops-console-$(Get-Date -Format 'yyyyMMdd-HHmmss').log"
    if ($dlg.ShowDialog($script:Window) -eq $true) {
        [System.IO.File]::WriteAllText($dlg.FileName, $script:Controls['txtFullLogs'].Text, (New-Object System.Text.UTF8Encoding($false)))
        Write-AppLog -Level 'SUCCESS' -Source 'Logs' -Message "Exported logs to $($dlg.FileName)"
    }
})

$clearAllLogsHandler = {
    $script:AllLogEntries.Clear()
    $script:Controls['consoleDoc'].Blocks.Clear()
    $script:Controls['txtFullLogs'].Clear()
    $script:Controls['txtConsoleMeta'].Text = '0 line(s)'
}
$script:Controls['btnClearConsole'].Add_Click($clearAllLogsHandler)
$script:Controls['btnClearFullLogs'].Add_Click($clearAllLogsHandler)

# Zone 3 Bottom Drawer Collapse/Expand Toggle
$script:Controls['btnToggleDrawer'].Add_Click({
    if ($script:DrawerExpanded) {
        $script:LastDrawerHeight = $script:Controls['rowDrawerContent'].Height
        $script:Controls['rowDrawerContent'].Height = New-Object System.Windows.GridLength(32)
        $script:Controls['drawerSplitter'].Visibility = [System.Windows.Visibility]::Collapsed
        $script:Controls['btnToggleDrawer'].Content = 'Show'
        $script:DrawerExpanded = $false
    }
    else {
        $script:Controls['rowDrawerContent'].Height = $script:LastDrawerHeight
        $script:Controls['drawerSplitter'].Visibility = [System.Windows.Visibility]::Visible
        $script:Controls['btnToggleDrawer'].Content = 'Hide'
        $script:DrawerExpanded = $true
    }
})

# ==============================================================================
# 11. DISPATCHER TIMER & LIFECYCLE CLEANUP
# ==============================================================================
$script:UiTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:UiTimer.Interval = [TimeSpan]::FromMilliseconds(100)
$script:UiTimer.Add_Tick({
    if ($script:SyncHash.IsClosing) { return }

    $entries = $script:SyncHash.LogBuffer.DrainAll(150)
    if ($entries.Length -gt 0) {
        Add-ConsoleEntries -Entries $entries
    }

    Process-UiQueue
    Complete-FinishedTasks
})

$script:Window.Add_ContentRendered({
    Refresh-ActionCatalog
    Update-InventoryStats
    Update-BulkStats
    Update-ParameterSummary
    Update-EditorMeta
    $script:UiTimer.Start()
    $script:Controls['txtOmniSearch'].Focus() | Out-Null
    Start-LoadSubscriptions
})

$script:Window.Add_Closing({
    $script:SyncHash.IsClosing = $true
    foreach ($cts in $script:ActiveCtsList.ToArray()) {
        try { $cts.Cancel() } catch {}
    }
})

$script:Window.Add_Closed({
    try { $script:UiTimer.Stop() } catch {}
    foreach ($task in $script:ActiveTasks.ToArray()) {
        try { $task.Ps.Stop() } catch {}
        try { $task.Ps.Dispose() } catch {}
        try { $task.Cts.Dispose() } catch {}
    }
    $script:ActiveTasks.Clear()
    $script:ActiveCtsList.Clear()

    if ($null -ne $script:RunspacePool) {
        try { $script:RunspacePool.Close() } catch {}
        try { $script:RunspacePool.Dispose() } catch {}
    }
})

[void]$script:Window.Dispatcher.Add_UnhandledException({
    param($sender, $e)
    $e.Handled = $true
    Write-AppLog -Level 'ERROR' -Source 'Dispatcher' -Message $e.Exception.Message
})

# ==============================================================================
# 12. LAUNCH WPF MESSAGE LOOP
# ==============================================================================
[void]$script:Window.ShowDialog()
