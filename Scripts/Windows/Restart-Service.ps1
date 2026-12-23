#Requires -Version 5.1
<#
.SYNOPSIS
    Restarts a Windows service safely and verifies it returns to Running state.
.PARAMETER ServiceName
    Target Windows service name (e.g. W3SVC, Spooler, WindowsAzureGuestAgent).
#>
param(
    [Parameter(Mandatory = $true)]
    [string]$ServiceName
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$svc = Get-Service -Name $ServiceName -ErrorAction Stop
Write-Output ("Before : {0} ({1})" -f $svc.Name, $svc.Status)
Restart-Service -Name $ServiceName -Force
$svc.WaitForStatus('Running', [TimeSpan]::FromSeconds(30))
$svc.Refresh()
Write-Output ("After  : {0} ({1})" -f $svc.Name, $svc.Status)
