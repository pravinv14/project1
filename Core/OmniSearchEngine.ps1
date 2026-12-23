#Requires -Version 5.1
<#
.SYNOPSIS
    Native PowerShell 5.1 omni-search & intent routing engine for the Gemini-style Home bar.
.DESCRIPTION
    Ranks matching results locally across:
      - Auth & session actions (az login, device code, refresh, switch subscription)
      - 5-Pillar WAF Quick Actions & imported one-off scripts
      - Live Azure VM inventory (Name, Resource Group, OS, PowerState, IP, Tags)
      - Natural-language VM filter intents (e.g. "running linux prod", "deallocated vms", "tag:env=prod")
      - Console navigation & diagnostics (Bulk Queue, 5-Pillar Library, Logs, Export CSV, Import Script)
    Zero external APIs, zero PS 7+ syntax, StrictMode Latest compliant.
#>

Set-StrictMode -Version Latest

function Get-OmniSearchBuiltInCommands {
    [CmdletBinding()]
    param()

    return @(
        [PSCustomObject]@{ Id = 'auth-login';      Title = 'Sign in to Azure (Browser)';        Subtitle = 'Launch interactive az login flow via RunspacePool';               Category = 'Auth';        Badge = 'az login';     Keywords = 'sign in login auth browser azure connect account start' }
        [PSCustomObject]@{ Id = 'auth-device';     Title = 'Sign in with Device Code';          Subtitle = 'Use az login --use-device-code for jump boxes & remote servers';  Category = 'Auth';        Badge = 'Device Code';  Keywords = 'device code login sign in remote mfa jumpbox auth' }
        [PSCustomObject]@{ Id = 'auth-refresh';    Title = 'Refresh Auth, Subscriptions & VMs'; Subtitle = 'Re-run az version, az account show, and refresh VM inventory';    Category = 'Auth';        Badge = 'Refresh';      Keywords = 'refresh reload sync health check version whoami tenant account' }
        [PSCustomObject]@{ Id = 'nav-console';     Title = 'Open VM Operations Console';        Subtitle = 'Jump to the 3-Zone Master-Detail console & RunCommand workspace'; Category = 'Workspace';   Badge = 'Console';      Keywords = 'console vms inventory workspace open run command target' }
        [PSCustomObject]@{ Id = 'nav-bulk';        Title = 'Open Bulk Orchestration Queue';     Subtitle = 'Inspect queued, running, succeeded, and failed VM jobs';          Category = 'Workspace';   Badge = 'Bulk';         Keywords = 'bulk queue orchestration jobs parallel throttle status results' }
        [PSCustomObject]@{ Id = 'nav-library';     Title = 'Browse 5-Pillar WAF Library';       Subtitle = 'Explore Reliability, Security, Cost, Ops, and Performance packs'; Category = 'Workspace';   Badge = '5 Pillars';    Keywords = 'library catalog pillars waf scripts browse reliability security cost performance operational' }
        [PSCustomObject]@{ Id = 'nav-logs';        Title = 'Open Live Execution Logs';          Subtitle = 'Filter INFO, CMD, SUCCESS, WARN, ERROR, and OUTPUT streams';      Category = 'Diagnostics'; Badge = 'Logs';         Keywords = 'logs console output errors debug stderr stdout history filter' }
        [PSCustomObject]@{ Id = 'action-import';   Title = 'Import One-Off .ps1 / .sh Script';  Subtitle = 'Promote a shelved script with auto PS 5.1 AST param() discovery'; Category = 'Onboarding';  Badge = 'Import';       Keywords = 'import one-off adhoc shelved script onboard ps1 sh ast custom upload' }
        [PSCustomObject]@{ Id = 'action-editor';   Title = 'Open Custom Script Editor';         Subtitle = 'Write or paste ad-hoc PowerShell/Bash code and detect params';    Category = 'Workspace';   Badge = 'Editor';       Keywords = 'custom script editor adhoc code paste powershell bash detect params' }
        [PSCustomObject]@{ Id = 'action-params';   Title = 'Open Key-Value Parameters Grid';    Subtitle = 'Configure --parameters passed to az vm run-command invoke';       Category = 'Workspace';   Badge = 'Params';       Keywords = 'parameters params key value arguments inputs run-command' }
        [PSCustomObject]@{ Id = 'action-export';   Title = 'Export Bulk Results to CSV';        Subtitle = 'Save orchestration job outcomes and parsed summaries';            Category = 'Diagnostics'; Badge = 'CSV';          Keywords = 'export csv report download results bulk save' }
        [PSCustomObject]@{ Id = 'power-start';     Title = 'Start Selected VMs';                Subtitle = 'Run az vm start asynchronously on checked VM targets';            Category = 'Power';       Badge = 'Start';        Keywords = 'start boot power on vm wake' }
        [PSCustomObject]@{ Id = 'power-restart';   Title = 'Restart Selected VMs';              Subtitle = 'Run az vm restart asynchronously on checked VM targets';          Category = 'Power';       Badge = 'Restart';      Keywords = 'restart reboot power vm' }
        [PSCustomObject]@{ Id = 'power-stop';      Title = 'Deallocate Selected VMs';           Subtitle = 'Stop & deallocate checked VMs (Cost Optimization)';               Category = 'Power';       Badge = 'Deallocate';   Keywords = 'stop deallocate shutdown cost save money power off' }
        [PSCustomObject]@{ Id = 'filter-win';      Title = 'Filter: Windows VMs';               Subtitle = 'Open Ops Console showing only Windows virtual machines';          Category = 'Filter';      Badge = 'Windows';      Keywords = 'windows win server rdp powershell vms' }
        [PSCustomObject]@{ Id = 'filter-linux';    Title = 'Filter: Linux VMs';                 Subtitle = 'Open Ops Console showing only Linux virtual machines';            Category = 'Filter';      Badge = 'Linux';        Keywords = 'linux ubuntu rhel bash ssh vms' }
        [PSCustomObject]@{ Id = 'filter-running';  Title = 'Filter: Running VMs';               Subtitle = 'Open Ops Console showing only running virtual machines';          Category = 'Filter';      Badge = 'running';      Keywords = 'running online active healthy up vms' }
        [PSCustomObject]@{ Id = 'filter-dealloc';  Title = 'Filter: Deallocated VMs';           Subtitle = 'Open Ops Console showing deallocated VMs (cost/audit check)';     Category = 'Filter';      Badge = 'deallocated';  Keywords = 'deallocated stopped offline down idle cost vms' }
    )
}

function ConvertTo-ParsedVmFilterIntent {
    <#
    .SYNOPSIS
        Interprets natural-language search queries (e.g., "running linux prod", "tag:env=prod")
        into structured OS, PowerState, and text filters for the VM Target DataGrid.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyString()]
        [string]$Query
    )

    $osFilter = 'All OS'
    $stateFilter = 'All States'
    $remaining = New-Object 'System.Collections.Generic.List[string]'

    if (-not [string]::IsNullOrWhiteSpace($Query)) {
        $tokens = $Query.Trim() -split '\s+'
        $stopWords = @('vm', 'vms', 'virtual', 'machine', 'machines', 'show', 'find', 'list', 'get', 'all', 'filter', 'me', 'my', 'the', 'in', 'on', 'with', 'for', 'to', 'please')

        foreach ($tok in $tokens) {
            $low = $tok.ToLowerInvariant()
            if ($low -eq 'windows' -or $low -eq 'win') {
                $osFilter = 'Windows'
            }
            elseif ($low -eq 'linux' -or $low -eq 'ubuntu' -or $low -eq 'rhel' -or $low -eq 'centos') {
                $osFilter = 'Linux'
            }
            elseif ($low -eq 'running' -or $low -eq 'online' -or $low -eq 'active') {
                $stateFilter = 'running'
            }
            elseif ($low -eq 'deallocated' -or $low -eq 'offline') {
                $stateFilter = 'deallocated'
            }
            elseif ($low -eq 'stopped') {
                $stateFilter = 'stopped'
            }
            elseif ($stopWords -contains $low) {
                continue
            }
            else {
                $remaining.Add($tok)
            }
        }
    }

    return [PSCustomObject]@{
        OsFilter    = $osFilter
        StateFilter = $stateFilter
        SearchText  = ($remaining.ToArray() -join ' ')
    }
}

function Get-OmniSearchSuggestions {
    <#
    .SYNOPSIS
        Computes ranked [AzureOps.SearchSuggestion[]] matches for the Gemini-style search bar.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyString()]
        [string]$Query = '',

        [AllowNull()]
        $Actions = @(),

        [AllowNull()]
        $Vms = @(),

        [int]$MaxResults = 12
    )

    $q = if ($null -eq $Query) { '' } else { $Query.Trim() }
    $qLower = $q.ToLowerInvariant()
    $terms = if ([string]::IsNullOrEmpty($qLower)) { @() } else { @($qLower -split '\s+') }

    $list = New-Object 'System.Collections.Generic.List[AzureOps.SearchSuggestion]'

    # 1. Built-in commands
    foreach ($cmd in (Get-OmniSearchBuiltInCommands)) {
        $score = 0
        if ([string]::IsNullOrEmpty($qLower)) {
            $score = switch ($cmd.Id) {
                'auth-login'    { 100 }
                'auth-device'   { 95 }
                'action-import' { 90 }
                'nav-console'   { 85 }
                'nav-library'   { 80 }
                'filter-running'{ 70 }
                default         { 40 }
            }
        }
        else {
            $hay = "$($cmd.Title) $($cmd.Subtitle) $($cmd.Category) $($cmd.Keywords)".ToLowerInvariant()
            $titleLow = $cmd.Title.ToLowerInvariant()
            $matchedAll = $true
            foreach ($t in $terms) {
                if ($hay.IndexOf($t, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                    $score += if ($titleLow.IndexOf($t, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { 35 } else { 18 }
                }
                else {
                    $matchedAll = $false
                }
            }
            if (-not $matchedAll -and $score -lt 35) {
                continue
            }
        }

        if ($score -gt 0) {
            $s = New-Object AzureOps.SearchSuggestion
            $s.Title     = $cmd.Title
            $s.Subtitle  = $cmd.Subtitle
            $s.Category  = $cmd.Category
            $s.Badge     = $cmd.Badge
            $s.Kind      = 'Command'
            $s.TargetId  = $cmd.Id
            $s.QueryText = $q
            $s.Score     = $score
            $list.Add($s)
        }
    }

    # 2. 5-Pillar WAF Quick Actions & Imported One-Off Scripts
    if ($null -ne $Actions) {
        foreach ($a in @($Actions)) {
            if ($null -eq $a) { continue }
            $score = 0
            if ([string]::IsNullOrEmpty($qLower)) {
                $score = 50
            }
            else {
                $hay = "$($a.Name) $($a.Description) $($a.Pillar) $($a.Category) $($a.OsType) $($a.Source)".ToLowerInvariant()
                $nameLow = $a.Name.ToLowerInvariant()
                $hits = 0
                foreach ($t in $terms) {
                    if ($hay.IndexOf($t, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                        $hits++
                        $score += if ($nameLow.IndexOf($t, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { 42 } else { 20 }
                    }
                }
                if ($hits -eq 0) {
                    continue
                }
            }

            $s = New-Object AzureOps.SearchSuggestion
            $s.Title     = $a.Name
            $s.Subtitle  = "$($a.Pillar) • $($a.Description)"
            $s.Category  = 'Quick Action'
            $s.Badge     = $a.OsType
            $s.Kind      = 'Action'
            $s.TargetId  = $a.Id
            $s.QueryText = $q
            $s.Score     = $score
            $list.Add($s)
        }
    }

    # 3. Live VM Targets
    if ($null -ne $Vms -and (-not [string]::IsNullOrEmpty($qLower))) {
        foreach ($vm in @($Vms)) {
            if ($null -eq $vm) { continue }
            $hay = "$($vm.Name) $($vm.ResourceGroup) $($vm.OsType) $($vm.PowerState) $($vm.PrivateIp) $($vm.PublicIp) $($vm.TagsSummary)".ToLowerInvariant()
            $score = 0
            foreach ($t in $terms) {
                $cleanTerm = $t -replace '^(?i)tag:', ''
                if ($hay.IndexOf($cleanTerm, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                    $score += if ($vm.Name.ToLowerInvariant().IndexOf($cleanTerm, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { 45 } else { 22 }
                }
            }
            if ($score -gt 0) {
                $s = New-Object AzureOps.SearchSuggestion
                $s.Title     = $vm.Name
                $s.Subtitle  = "$($vm.ResourceGroup) • $($vm.PowerState) • $($vm.PrivateIp)"
                $s.Category  = 'VM Target'
                $s.Badge     = $vm.OsType
                $s.Kind      = 'Vm'
                $s.TargetId  = $vm.Name
                $s.QueryText = $q
                $s.Score     = $score
                $list.Add($s)
            }
        }
    }

    # 4. Always offer smart filter fallback when user typed a free-form query
    if (-not [string]::IsNullOrEmpty($q)) {
        $intent = ConvertTo-ParsedVmFilterIntent -Query $q
        $parts = New-Object 'System.Collections.Generic.List[string]'
        if ($intent.OsFilter -ne 'All OS') { $parts.Add("OS=$($intent.OsFilter)") }
        if ($intent.StateFilter -ne 'All States') { $parts.Add("State=$($intent.StateFilter)") }
        if (-not [string]::IsNullOrEmpty($intent.SearchText)) { $parts.Add("Match='$($intent.SearchText)'") }

        $sFilter = New-Object AzureOps.SearchSuggestion
        $sFilter.Title     = "Filter VMs for `"$q`""
        $sFilter.Subtitle  = if ($parts.Count -gt 0) { "Apply smart filter: $($parts.ToArray() -join ', ')" } else { "Open Ops Console with query filter" }
        $sFilter.Category  = 'Smart Filter'
        $sFilter.Badge     = 'Enter'
        $sFilter.Kind      = 'SmartFilter'
        $sFilter.TargetId  = $q
        $sFilter.QueryText = $q
        $sFilter.Score     = 12
        $list.Add($sFilter)
    }

    $sorted = @($list | Sort-Object -Property @{ Expression = { $_.Score }; Descending = $true }, @{ Expression = { $_.Title }; Descending = $false })
    if ($sorted.Count -gt $MaxResults) {
        return $sorted[0..($MaxResults - 1)]
    }
    return $sorted
}
