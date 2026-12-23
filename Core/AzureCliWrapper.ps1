#Requires -Version 5.1
<#
.SYNOPSIS
    Azure CLI (az) wrapper functions strictly compatible with Windows PowerShell 5.1 and StrictMode Latest.
.DESCRIPTION
    Relies on [AzureOps.ProcessExecutor] (from Core/CSharpHelpers.ps1) for deadlock-free async
    stdout/stderr execution, live LogBuffer streaming, timeout enforcement, and cancellation.
    Strictly compatible with Windows PowerShell 5.1 and legacy C# 5.0.
#>

Set-StrictMode -Version Latest

function Get-SafeProperty {
    <#
    .SYNOPSIS
        Safely retrieves a property value from a PSCustomObject/IDictionary under StrictMode Latest.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        $InputObject,

        [Parameter(Mandatory = $true)]
        [string]$PropertyName,

        [AllowNull()]
        $DefaultValue = $null
    )

    if ($null -eq $InputObject) {
        return $DefaultValue
    }

    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($PropertyName)) {
            $val = $InputObject[$PropertyName]
            if ($null -ne $val) {
                return $val
            }
        }
        return $DefaultValue
    }

    $prop = $InputObject.PSObject.Properties[$PropertyName]
    if ($null -ne $prop) {
        if ($null -ne $prop.Value) {
            return $prop.Value
        }
    }

    return $DefaultValue
}

function ConvertFrom-AzJsonText {
    <#
    .SYNOPSIS
        Extracts and parses JSON from Azure CLI stdout, stripping any leading warning/info text.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyString()]
        [string]$RawText
    )

    if ([string]::IsNullOrWhiteSpace($RawText)) {
        return $null
    }

    $trimmed = $RawText.Trim()

    # Fast path when stdout begins directly with JSON object or array.
    if ($trimmed.StartsWith('{') -or $trimmed.StartsWith('[')) {
        return ($trimmed | ConvertFrom-Json)
    }

    # Azure CLI occasionally prints WARNING lines to stdout before JSON payloads.
    $idxObj = $trimmed.IndexOf('{')
    $idxArr = $trimmed.IndexOf('[')
    $startIdx = -1

    if ($idxObj -ge 0 -and $idxArr -ge 0) {
        $startIdx = [Math]::Min($idxObj, $idxArr)
    }
    elseif ($idxObj -ge 0) {
        $startIdx = $idxObj
    }
    elseif ($idxArr -ge 0) {
        $startIdx = $idxArr
    }

    if ($startIdx -ge 0) {
        $candidate = $trimmed.Substring($startIdx)
        return ($candidate | ConvertFrom-Json)
    }

    throw "Output does not contain valid JSON."
}

function Resolve-AzCliExecutable {
    <#
    .SYNOPSIS
        Resolves the full path to az.cmd (or az) and throws a descriptive error if not installed.
    #>
    [CmdletBinding()]
    param()

    $azPath = [AzureOps.ProcessExecutor]::ResolveAzPath()
    if ([string]::IsNullOrEmpty($azPath)) {
        throw "Azure CLI ('az.cmd') was not found in PATH or standard installation folders. Install Azure CLI v2 and restart the console."
    }

    return $azPath
}

$script:DefaultLogBuffer = $null

function Set-AzCliStreamBuffer {
    <#
    .SYNOPSIS
        Binds a thread-safe [AzureOps.LogBuffer] for the current Runspace so ProcessExecutor
        streams live az.cmd stderr/progress lines directly into the WPF console drawer.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AzureOps.LogBuffer]$LogBuffer = $null
    )

    $script:DefaultLogBuffer = $LogBuffer
}

function Test-AzThrottledResponse {
    <#
    .SYNOPSIS
        Returns $true when Azure CLI output indicates HTTP 429 / ARM throttling.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyString()]
        [string]$StdErr,

        [AllowEmptyString()]
        [string]$StdOut
    )

    $combined = "$StdErr`n$StdOut"
    if ([string]::IsNullOrWhiteSpace($combined)) {
        return $false
    }

    # Explicit Azure ARM HTTP 429 / throttling signatures (never retry 403 policy denials or 404s).
    return ($combined -match '(?i)(status\s*(?:code)?\s*[:=]?\s*429|\b429\b.*too\s*many|too\s*many\s*requests|TooManyRequests|RequestLimitReached|RateLimit|RetryAfter|throttl(?:ed|ing))')
}

function Get-AzRetryDelaySeconds {
    <#
    .SYNOPSIS
        Computes exponential backoff delay (with jitter) for HTTP 429 retries,
        honoring explicit Retry-After hints if present in Azure CLI error text.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int]$Attempt,

        [int]$BaseDelaySeconds = 2,

        [int]$MaxDelaySeconds = 60,

        [AllowEmptyString()]
        [string]$ErrorText = ''
    )

    if (-not [string]::IsNullOrWhiteSpace($ErrorText)) {
        $match = [regex]::Match($ErrorText, '(?i)retry[- ]?after["'']?\s*[:=]?\s*(\d+)')
        if ($match.Success) {
            $parsedSec = 0
            if ([int]::TryParse($match.Groups[1].Value, [ref]$parsedSec) -and $parsedSec -gt 0) {
                return [Math]::Min($parsedSec, $MaxDelaySeconds)
            }
        }
    }

    $exp = [double]$BaseDelaySeconds * [Math]::Pow(2.0, ($Attempt - 1))
    $capped = [Math]::Min($exp, [double]$MaxDelaySeconds)
    $jitter = (Get-Random -Minimum 0 -Maximum 1000) / 1000.0
    return [Math]::Round(($capped + $jitter), 2)
}

function Wait-CancelableDelay {
    <#
    .SYNOPSIS
        Sleeps for the requested duration in small slices so CancellationToken stays responsive.
    #>
    [CmdletBinding()]
    param(
        [double]$Seconds,
        [System.Threading.CancellationToken]$CancellationToken = [System.Threading.CancellationToken]::None
    )

    $remainingMs = [int][Math]::Ceiling($Seconds * 1000.0)
    while ($remainingMs -gt 0) {
        if ($CancellationToken.IsCancellationRequested) {
            return $false
        }
        $slice = [Math]::Min($remainingMs, 200)
        Start-Sleep -Milliseconds $slice
        $remainingMs -= $slice
    }
    return (-not $CancellationToken.IsCancellationRequested)
}

function Invoke-AzCli {
    <#
    .SYNOPSIS
        Executes an Azure CLI command via AzureOps.ProcessExecutor with live LogBuffer streaming
        and automatic exponential backoff retries when ARM returns HTTP 429 Too Many Requests.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,

        [int]$TimeoutSeconds = 120,

        [System.Threading.CancellationToken]$CancellationToken = [System.Threading.CancellationToken]::None,

        [scriptblock]$LogCallback = $null,

        [string]$LogSource = 'az',

        [AzureOps.LogBuffer]$StreamBuffer = $null,

        [switch]$StreamStdOut,

        [int]$MaxRetries = 4,

        [int]$BaseRetryDelaySeconds = 2
    )

    $azPath = Resolve-AzCliExecutable
    $argString = [AzureOps.ProcessExecutor]::BuildArgumentString($Arguments)
    $displayCmd = "az $argString" -replace '(?i)((?:password|secret|token|apikey|clientsecret)=)("[^"]*"|\S+)', '$1***'
    $effectiveBuffer = if ($null -ne $StreamBuffer) { $StreamBuffer } else { $script:DefaultLogBuffer }
    $timeoutMs = if ($TimeoutSeconds -gt 0) { $TimeoutSeconds * 1000 } else { 0 }

    $attempt = 0
    $totalDurationMs = [int64]0
    $result = $null

    while ($true) {
        $attempt++
        if ($null -ne $LogCallback) {
            if ($attempt -eq 1) {
                & $LogCallback 'CMD' $LogSource $displayCmd
            }
            else {
                & $LogCallback 'CMD' $LogSource "[Retry $attempt/$($MaxRetries + 1)] $displayCmd"
            }
        }

        $result = [AzureOps.ProcessExecutor]::ExecuteAz(
            $azPath,
            $argString,
            $timeoutMs,
            $CancellationToken,
            $effectiveBuffer,
            $LogSource,
            [bool]$StreamStdOut
        )
        $totalDurationMs += $result.DurationMs

        if ($result.ExitCode -eq 0 -or $result.Canceled -or $result.TimedOut) {
            break
        }

        $isThrottled = Test-AzThrottledResponse -StdErr $result.StdErr -StdOut $result.StdOut
        if (-not $isThrottled -or $attempt -gt $MaxRetries) {
            break
        }

        $delaySec = Get-AzRetryDelaySeconds -Attempt $attempt -BaseDelaySeconds $BaseRetryDelaySeconds -ErrorText "$($result.StdErr)`n$($result.StdOut)"
        if ($null -ne $LogCallback) {
            & $LogCallback 'WARN' $LogSource "HTTP 429 / ARM throttling detected (attempt $attempt/$($MaxRetries + 1)). Backing off ${delaySec}s before retry..."
        }

        $keepGoing = Wait-CancelableDelay -Seconds $delaySec -CancellationToken $CancellationToken
        if (-not $keepGoing) {
            break
        }
    }

    if ($null -ne $LogCallback) {
        $secs = [Math]::Round(($totalDurationMs / 1000.0), 2)
        if ($result.Canceled -or $CancellationToken.IsCancellationRequested) {
            & $LogCallback 'WARN' $LogSource "Command canceled after ${secs}s (exit $($result.ExitCode))."
        }
        elseif ($result.TimedOut) {
            & $LogCallback 'ERROR' $LogSource "Command timed out after ${TimeoutSeconds}s (exit $($result.ExitCode))."
        }
        elseif ($result.ExitCode -eq 0) {
            $retryNote = if ($attempt -gt 1) { " (succeeded on attempt $attempt)" } else { '' }
            & $LogCallback 'SUCCESS' $LogSource "Exit code 0 in ${secs}s$retryNote."
        }
        else {
            $errSnippet = if (-not [string]::IsNullOrWhiteSpace($result.StdErr)) {
                ($result.StdErr -replace "`r?`n", ' ').Trim()
            }
            else {
                'No stderr details.'
            }
            if ($errSnippet.Length -gt 320) {
                $errSnippet = $errSnippet.Substring(0, 320) + '...'
            }
            & $LogCallback 'ERROR' $LogSource "Exit code $($result.ExitCode) in ${secs}s after $attempt attempt(s) | $errSnippet"
        }
    }

    return [PSCustomObject]@{
        CommandLine = $displayCmd
        Executable  = $result.Executable
        Arguments   = $result.Arguments
        ExitCode    = $result.ExitCode
        StdOut      = $result.StdOut
        StdErr      = $result.StdErr
        DurationMs  = $totalDurationMs
        Attempts    = $attempt
        TimedOut    = $result.TimedOut
        Canceled    = ($result.Canceled -or $CancellationToken.IsCancellationRequested)
        Success     = (($result.ExitCode -eq 0) -and (-not $result.TimedOut) -and (-not $result.Canceled) -and (-not $CancellationToken.IsCancellationRequested))
    }
}

function Get-AzCliHealth {
    <#
    .SYNOPSIS
        Checks Azure CLI availability, version, and current login state.
    #>
    [CmdletBinding()]
    param(
        [System.Threading.CancellationToken]$CancellationToken = [System.Threading.CancellationToken]::None,
        [scriptblock]$LogCallback = $null
    )

    $azPath = [AzureOps.ProcessExecutor]::ResolveAzPath()
    if ([string]::IsNullOrEmpty($azPath)) {
        return [PSCustomObject]@{
            Installed = $false
            Path      = ''
            Version   = 'Not Found'
            Error     = 'Azure CLI (az.cmd) not found.'
        }
    }

    $res = Invoke-AzCli -Arguments @('version', '--output', 'json') -TimeoutSeconds 30 -CancellationToken $CancellationToken -LogCallback $LogCallback -LogSource 'Health'
    $cliVersion = 'Unknown'

    if ($res.Success -and (-not [string]::IsNullOrWhiteSpace($res.StdOut))) {
        try {
            $verObj = ConvertFrom-AzJsonText -RawText $res.StdOut
            $cliVersion = [string](Get-SafeProperty -InputObject $verObj -PropertyName 'azure-cli' -DefaultValue 'Unknown')
        }
        catch {
            $cliVersion = 'Detected'
        }
    }

    return [PSCustomObject]@{
        Installed = $true
        Path      = $azPath
        Version   = $cliVersion
        Error     = if ($res.Success) { '' } else { $res.StdErr }
    }
}

function Get-AzActiveAccount {
    <#
    .SYNOPSIS
        Verifies active Azure CLI login session via 'az account show --output json'.
        Returns TenantId, UserName, EnvironmentName, SubscriptionId, SubscriptionName, and LoggedIn flag.
    #>
    [CmdletBinding()]
    param(
        [System.Threading.CancellationToken]$CancellationToken = [System.Threading.CancellationToken]::None,
        [scriptblock]$LogCallback = $null
    )

    $res = Invoke-AzCli -Arguments @('account', 'show', '--output', 'json') -TimeoutSeconds 30 -CancellationToken $CancellationToken -LogCallback $LogCallback -LogSource 'Auth'

    if (-not $res.Success) {
        return [PSCustomObject]@{
            LoggedIn         = $false
            TenantId         = ''
            TenantShort      = 'Not Signed In'
            UserName         = ''
            UserType         = ''
            SubscriptionId   = ''
            SubscriptionName = ''
            EnvironmentName  = ''
            Error            = if (-not [string]::IsNullOrWhiteSpace($res.StdErr)) { $res.StdErr.Trim() } else { "az account show returned exit $($res.ExitCode)." }
        }
    }

    $obj = ConvertFrom-AzJsonText -RawText $res.StdOut
    $tenantId = [string](Get-SafeProperty -InputObject $obj -PropertyName 'tenantId' -DefaultValue '')
    $tenantDomain = [string](Get-SafeProperty -InputObject $obj -PropertyName 'tenantDefaultDomain' -DefaultValue '')
    $userObj = Get-SafeProperty -InputObject $obj -PropertyName 'user'
    $userName = [string](Get-SafeProperty -InputObject $userObj -PropertyName 'name' -DefaultValue '')
    $userType = [string](Get-SafeProperty -InputObject $userObj -PropertyName 'type' -DefaultValue '')
    $subId = [string](Get-SafeProperty -InputObject $obj -PropertyName 'id' -DefaultValue '')
    $subName = [string](Get-SafeProperty -InputObject $obj -PropertyName 'name' -DefaultValue '')
    $envName = [string](Get-SafeProperty -InputObject $obj -PropertyName 'environmentName' -DefaultValue '')

    $tenantShort = if (-not [string]::IsNullOrWhiteSpace($tenantDomain)) {
        $tenantDomain
    }
    elseif ($tenantId.Length -ge 8) {
        "$($tenantId.Substring(0, 8))..."
    }
    else {
        $tenantId
    }

    return [PSCustomObject]@{
        LoggedIn         = $true
        TenantId         = $tenantId
        TenantShort      = $tenantShort
        UserName         = $userName
        UserType         = $userType
        SubscriptionId   = $subId
        SubscriptionName = $subName
        EnvironmentName  = $envName
        Error            = ''
    }
}

function Invoke-AzLogin {
    <#
    .SYNOPSIS
        Runs 'az login' (interactive browser) or 'az login --use-device-code' asynchronously
        inside a Runspace, streaming live sign-in instructions and device codes to LogBuffer.
    #>
    [CmdletBinding()]
    param(
        [switch]$UseDeviceCode,
        [int]$TimeoutSeconds = 300,
        [System.Threading.CancellationToken]$CancellationToken = [System.Threading.CancellationToken]::None,
        [scriptblock]$LogCallback = $null
    )

    $cliArgs = New-Object 'System.Collections.Generic.List[string]'
    $cliArgs.Add('login')
    if ($UseDeviceCode) {
        $cliArgs.Add('--use-device-code')
    }
    $cliArgs.Add('--output')
    $cliArgs.Add('json')

    $res = Invoke-AzCli `
        -Arguments $cliArgs.ToArray() `
        -TimeoutSeconds $TimeoutSeconds `
        -CancellationToken $CancellationToken `
        -LogCallback $LogCallback `
        -LogSource 'Auth' `
        -StreamStdOut `
        -MaxRetries 0

    return [PSCustomObject]@{
        Success   = $res.Success
        Canceled  = $res.Canceled
        TimedOut  = $res.TimedOut
        ExitCode  = $res.ExitCode
        StdOut    = $res.StdOut
        StdErr    = $res.StdErr
        Command   = $res.CommandLine
    }
}

function Get-AzSubscriptions {
    <#
    .SYNOPSIS
        Returns enabled Azure subscriptions via 'az account list --output json'.
    #>
    [CmdletBinding()]
    param(
        [System.Threading.CancellationToken]$CancellationToken = [System.Threading.CancellationToken]::None,
        [scriptblock]$LogCallback = $null
    )

    $res = Invoke-AzCli -Arguments @('account', 'list', '--all', '--output', 'json') -TimeoutSeconds 45 -CancellationToken $CancellationToken -LogCallback $LogCallback -LogSource 'Account'

    if (-not $res.Success) {
        $errMsg = if (-not [string]::IsNullOrWhiteSpace($res.StdErr)) { $res.StdErr.Trim() } else { "az account list failed with exit code $($res.ExitCode)." }
        throw $errMsg
    }

    $parsed = ConvertFrom-AzJsonText -RawText $res.StdOut
    $items = @()
    if ($null -ne $parsed) {
        $items = @($parsed)
    }

    $subs = New-Object 'System.Collections.Generic.List[PSObject]'
    foreach ($s in $items) {
        $id = [string](Get-SafeProperty -InputObject $s -PropertyName 'id' -DefaultValue '')
        $name = [string](Get-SafeProperty -InputObject $s -PropertyName 'name' -DefaultValue $id)
        $state = [string](Get-SafeProperty -InputObject $s -PropertyName 'state' -DefaultValue 'Unknown')
        $isDefault = [bool](Get-SafeProperty -InputObject $s -PropertyName 'isDefault' -DefaultValue $false)
        $tenantId = [string](Get-SafeProperty -InputObject $s -PropertyName 'tenantId' -DefaultValue '')

        if ([string]::IsNullOrEmpty($id)) {
            continue
        }

        $display = if ($state -ne 'Enabled') {
            "$name [$state]"
        }
        else {
            "$name ($($id.Substring(0, [Math]::Min(8, $id.Length)))...)"
        }

        $subs.Add([PSCustomObject]@{
            Id          = $id
            Name        = $name
            State       = $state
            IsDefault   = $isDefault
            TenantId    = $tenantId
            DisplayName = $display
        })
    }

    return $subs.ToArray()
}

function Set-AzActiveSubscription {
    <#
    .SYNOPSIS
        Sets the active Azure CLI subscription context.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$SubscriptionId,

        [System.Threading.CancellationToken]$CancellationToken = [System.Threading.CancellationToken]::None,
        [scriptblock]$LogCallback = $null
    )

    $res = Invoke-AzCli -Arguments @('account', 'set', '--subscription', $SubscriptionId) -TimeoutSeconds 30 -CancellationToken $CancellationToken -LogCallback $LogCallback -LogSource 'Account'
    if (-not $res.Success) {
        $errMsg = if (-not [string]::IsNullOrWhiteSpace($res.StdErr)) { $res.StdErr.Trim() } else { "Failed to set subscription $SubscriptionId." }
        throw $errMsg
    }

    return $true
}

function Get-AzVirtualMachines {
    <#
    .SYNOPSIS
        Lists Azure VMs with power state and IP details, returning [AzureOps.VmItem[]] objects.
    #>
    [CmdletBinding()]
    param(
        [string]$SubscriptionId = '',
        [string]$ResourceGroup = '',
        [System.Threading.CancellationToken]$CancellationToken = [System.Threading.CancellationToken]::None,
        [scriptblock]$LogCallback = $null
    )

    $cliArgs = New-Object 'System.Collections.Generic.List[string]'
    $cliArgs.Add('vm')
    $cliArgs.Add('list')
    $cliArgs.Add('--show-details')
    $cliArgs.Add('--output')
    $cliArgs.Add('json')

    if (-not [string]::IsNullOrWhiteSpace($SubscriptionId)) {
        $cliArgs.Add('--subscription')
        $cliArgs.Add($SubscriptionId)
    }

    if (-not [string]::IsNullOrWhiteSpace($ResourceGroup)) {
        $cliArgs.Add('--resource-group')
        $cliArgs.Add($ResourceGroup)
    }

    $res = Invoke-AzCli -Arguments $cliArgs.ToArray() -TimeoutSeconds 90 -CancellationToken $CancellationToken -LogCallback $LogCallback -LogSource 'Inventory'

    if (-not $res.Success) {
        $errMsg = if (-not [string]::IsNullOrWhiteSpace($res.StdErr)) { $res.StdErr.Trim() } else { "az vm list failed with exit code $($res.ExitCode)." }
        throw $errMsg
    }

    $parsed = ConvertFrom-AzJsonText -RawText $res.StdOut
    $rawVms = @()
    if ($null -ne $parsed) {
        $rawVms = @($parsed)
    }

    $vmList = New-Object 'System.Collections.Generic.List[AzureOps.VmItem]'
    foreach ($vm in $rawVms) {
        $storage = Get-SafeProperty -InputObject $vm -PropertyName 'storageProfile'
        $osDisk = Get-SafeProperty -InputObject $storage -PropertyName 'osDisk'
        $osTypeRaw = [string](Get-SafeProperty -InputObject $osDisk -PropertyName 'osType' -DefaultValue 'Unknown')

        $hw = Get-SafeProperty -InputObject $vm -PropertyName 'hardwareProfile'
        $vmSize = [string](Get-SafeProperty -InputObject $hw -PropertyName 'vmSize' -DefaultValue '-')

        $powerRaw = [string](Get-SafeProperty -InputObject $vm -PropertyName 'powerState' -DefaultValue 'unknown')
        $powerClean = ($powerRaw -replace '^VM\s+', '').Trim()
        if ([string]::IsNullOrWhiteSpace($powerClean)) {
            $powerClean = 'unknown'
        }

        $privIp = [string](Get-SafeProperty -InputObject $vm -PropertyName 'privateIps' -DefaultValue '')
        if ([string]::IsNullOrWhiteSpace($privIp)) { $privIp = '-' }

        $pubIp = [string](Get-SafeProperty -InputObject $vm -PropertyName 'publicIps' -DefaultValue '')
        if ([string]::IsNullOrWhiteSpace($pubIp)) { $pubIp = '-' }

        $tagsObj = Get-SafeProperty -InputObject $vm -PropertyName 'tags'
        $tagsParts = New-Object 'System.Collections.Generic.List[string]'
        if ($null -ne $tagsObj) {
            foreach ($tp in $tagsObj.PSObject.Properties) {
                $tagsParts.Add("$($tp.Name)=$($tp.Value)")
            }
        }

        $item = New-Object AzureOps.VmItem
        $item.Id = [string](Get-SafeProperty -InputObject $vm -PropertyName 'id' -DefaultValue '')
        $item.Name = [string](Get-SafeProperty -InputObject $vm -PropertyName 'name' -DefaultValue '')
        $item.ResourceGroup = [string](Get-SafeProperty -InputObject $vm -PropertyName 'resourceGroup' -DefaultValue '')
        $item.Location = [string](Get-SafeProperty -InputObject $vm -PropertyName 'location' -DefaultValue '')
        $item.VmSize = $vmSize
        $item.OsType = if ([string]::IsNullOrWhiteSpace($osTypeRaw)) { 'Unknown' } else { $osTypeRaw }
        $item.PowerState = $powerClean
        $item.PrivateIp = $privIp
        $item.PublicIp = $pubIp
        $item.ProvisioningState = [string](Get-SafeProperty -InputObject $vm -PropertyName 'provisioningState' -DefaultValue '')
        $item.SubscriptionId = $SubscriptionId
        $item.TagsSummary = ($tagsParts.ToArray() -join ', ')

        $vmList.Add($item)
    }

    return $vmList.ToArray()
}

function ConvertFrom-AzRunCommandOutput {
    <#
    .SYNOPSIS
        Parses value[0].message from 'az vm run-command invoke --output json' output.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyString()]
        [string]$StdOut,

        [AllowEmptyString()]
        [string]$StdErr
    )

    if (-not [string]::IsNullOrWhiteSpace($StdOut)) {
        try {
            $json = ConvertFrom-AzJsonText -RawText $StdOut
            $valueProp = Get-SafeProperty -InputObject $json -PropertyName 'value'
            if ($null -ne $valueProp) {
                $valArray = @($valueProp)
                if ($valArray.Count -gt 0) {
                    $messages = New-Object 'System.Collections.Generic.List[string]'
                    foreach ($entry in $valArray) {
                        $msg = [string](Get-SafeProperty -InputObject $entry -PropertyName 'message' -DefaultValue '')
                        $code = [string](Get-SafeProperty -InputObject $entry -PropertyName 'code' -DefaultValue '')
                        if (-not [string]::IsNullOrEmpty($msg)) {
                            $messages.Add($msg.TrimEnd())
                        }
                        elseif (-not [string]::IsNullOrEmpty($code)) {
                            $messages.Add("[$code]")
                        }
                    }
                    if ($messages.Count -gt 0) {
                        return ($messages.ToArray() -join [Environment]::NewLine)
                    }
                }
            }
            return $StdOut.Trim()
        }
        catch {
            return $StdOut.Trim()
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($StdErr)) {
        return $StdErr.Trim()
    }

    return '(No output returned by Azure Run Command)'
}

function New-TempScriptPayload {
    <#
    .SYNOPSIS
        Writes a script payload to a temp file using proper line endings (LF for Linux, CRLF for Windows)
        so 'az vm run-command invoke --scripts @file' avoids cmd.exe escaping & length limits.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScriptContent,

        [Parameter(Mandatory = $true)]
        [string]$CommandId
    )

    $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) 'AzureOpsRunCmd'
    if (-not (Test-Path -LiteralPath $tempDir)) {
        New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    }

    $isLinux = ($CommandId -eq 'RunShellScript')
    $ext = if ($isLinux) { '.sh' } else { '.ps1' }
    $fileName = "payload_$([Guid]::NewGuid().ToString('N'))$ext"
    $fullPath = Join-Path $tempDir $fileName

    $normalized = if ($isLinux) {
        ($ScriptContent -replace "`r`n", "`n") -replace "`r", "`n"
    }
    else {
        ($ScriptContent -replace "`r?`n", "`r`n")
    }

    # UTF-8 without BOM works cleanly for both bash and PowerShell guest agents.
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($fullPath, $normalized, $utf8NoBom)

    return $fullPath
}

function Invoke-AzVmRunCommand {
    <#
    .SYNOPSIS
        Executes a PowerShell or Shell script payload on an Azure VM using 'az vm run-command invoke'.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$VmName,

        [Parameter(Mandatory = $true)]
        [string]$ResourceGroup,

        [string]$OsType = 'Windows',

        [Parameter(Mandatory = $true)]
        [string]$ScriptContent,

        [string]$CommandId = 'Auto',

        [hashtable]$Parameters = @{},

        [string]$SubscriptionId = '',

        [int]$TimeoutSeconds = 300,

        [System.Threading.CancellationToken]$CancellationToken = [System.Threading.CancellationToken]::None,

        [scriptblock]$LogCallback = $null
    )

    $effectiveCmdId = $CommandId
    if ([string]::IsNullOrWhiteSpace($effectiveCmdId) -or ($effectiveCmdId -eq 'Auto')) {
        if ($OsType -match '(?i)linux') {
            $effectiveCmdId = 'RunShellScript'
        }
        else {
            $effectiveCmdId = 'RunPowerShellScript'
        }
    }

    $tempFile = $null
    try {
        $tempFile = New-TempScriptPayload -ScriptContent $ScriptContent -CommandId $effectiveCmdId

        $cliArgs = New-Object 'System.Collections.Generic.List[string]'
        $cliArgs.Add('vm')
        $cliArgs.Add('run-command')
        $cliArgs.Add('invoke')
        $cliArgs.Add('--resource-group')
        $cliArgs.Add($ResourceGroup)
        $cliArgs.Add('--name')
        $cliArgs.Add($VmName)
        $cliArgs.Add('--command-id')
        $cliArgs.Add($effectiveCmdId)
        $cliArgs.Add('--scripts')
        $cliArgs.Add("@$tempFile")

        if ($null -ne $Parameters -and $Parameters.Count -gt 0) {
            $cliArgs.Add('--parameters')
            foreach ($key in $Parameters.Keys) {
                $val = [string]$Parameters[$key]
                $cliArgs.Add("$key=$val")
            }
        }

        if (-not [string]::IsNullOrWhiteSpace($SubscriptionId)) {
            $cliArgs.Add('--subscription')
            $cliArgs.Add($SubscriptionId)
        }

        $cliArgs.Add('--output')
        $cliArgs.Add('json')

        $res = Invoke-AzCli -Arguments $cliArgs.ToArray() -TimeoutSeconds $TimeoutSeconds -CancellationToken $CancellationToken -LogCallback $LogCallback -LogSource "RunCmd:$VmName"
        $parsedMessage = ConvertFrom-AzRunCommandOutput -StdOut $res.StdOut -StdErr $res.StdErr

        if ($null -ne $LogCallback -and (-not [string]::IsNullOrWhiteSpace($parsedMessage))) {
            $lvl = if ($res.Success) { 'OUTPUT' } else { 'ERROR' }
            & $LogCallback $lvl "RunCmd:$VmName" "value[0].message:`n$parsedMessage"
        }

        return [PSCustomObject]@{
            VmName        = $VmName
            ResourceGroup = $ResourceGroup
            OsType        = $OsType
            CommandId     = $effectiveCmdId
            CommandLine   = $res.CommandLine
            ExitCode      = $res.ExitCode
            DurationMs    = $res.DurationMs
            Success       = $res.Success
            TimedOut      = $res.TimedOut
            Canceled      = $res.Canceled
            ParsedMessage = $parsedMessage
            StdOut        = $res.StdOut
            StdErr        = $res.StdErr
        }
    }
    finally {
        if ($null -ne $tempFile -and (Test-Path -LiteralPath $tempFile)) {
            try {
                Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue
            }
            catch {
                # Ignore temp cleanup errors.
            }
        }
    }
}

function Invoke-AzVmPowerAction {
    <#
    .SYNOPSIS
        Executes a VM lifecycle power action (start, restart, or deallocate).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('start', 'restart', 'deallocate')]
        [string]$Action,

        [Parameter(Mandatory = $true)]
        [string]$VmName,

        [Parameter(Mandatory = $true)]
        [string]$ResourceGroup,

        [string]$SubscriptionId = '',

        [int]$TimeoutSeconds = 300,

        [System.Threading.CancellationToken]$CancellationToken = [System.Threading.CancellationToken]::None,

        [scriptblock]$LogCallback = $null
    )

    $cliArgs = New-Object 'System.Collections.Generic.List[string]'
    $cliArgs.Add('vm')
    $cliArgs.Add($Action)
    $cliArgs.Add('--resource-group')
    $cliArgs.Add($ResourceGroup)
    $cliArgs.Add('--name')
    $cliArgs.Add($VmName)

    if (-not [string]::IsNullOrWhiteSpace($SubscriptionId)) {
        $cliArgs.Add('--subscription')
        $cliArgs.Add($SubscriptionId)
    }

    $cliArgs.Add('--output')
    $cliArgs.Add('json')

    $res = Invoke-AzCli -Arguments $cliArgs.ToArray() -TimeoutSeconds $TimeoutSeconds -CancellationToken $CancellationToken -LogCallback $LogCallback -LogSource "Power:$VmName"
    $summary = if ($res.Success) {
        "Action '$Action' completed successfully on $VmName."
    }
    elseif ($res.Canceled) {
        "Action '$Action' was canceled."
    }
    elseif ($res.TimedOut) {
        "Action '$Action' timed out after ${TimeoutSeconds}s."
    }
    else {
        $res.StdErr.Trim()
    }

    return [PSCustomObject]@{
        VmName        = $VmName
        ResourceGroup = $ResourceGroup
        Action        = $Action
        CommandLine   = $res.CommandLine
        ExitCode      = $res.ExitCode
        DurationMs    = $res.DurationMs
        Success       = $res.Success
        TimedOut      = $res.TimedOut
        Canceled      = $res.Canceled
        ParsedMessage = $summary
        StdOut        = $res.StdOut
        StdErr        = $res.StdErr
    }
}
