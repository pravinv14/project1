#Requires -Version 5.1
<#
.SYNOPSIS
    Tests outbound TCP port reachability and latency from the guest VM.
.PARAMETER TargetHost
    Destination FQDN or IP address.
.PARAMETER Port
    TCP port number to test (default: 443).
#>
param(
    [Parameter(Mandatory = $true)]
    [string]$TargetHost,

    [int]$Port = 443
)

Set-StrictMode -Version Latest
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$result = Test-NetConnection -ComputerName $TargetHost -Port $Port -WarningAction SilentlyContinue
$sw.Stop()

Write-Output ("Host={0} Port={1} TcpTestSucceeded={2} RemoteAddress={3} ElapsedMs={4}" -f `
    $TargetHost, $Port, $result.TcpTestSucceeded, $result.RemoteAddress, $sw.ElapsedMilliseconds)
