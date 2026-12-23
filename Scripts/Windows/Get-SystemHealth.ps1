#Requires -Version 5.1
<#
.SYNOPSIS
    Guest OS health diagnostic script for Windows Azure VMs (RunPowerShellScript).
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'SilentlyContinue'

$os = Get-CimInstance -ClassName Win32_OperatingSystem
$cs = Get-CimInstance -ClassName Win32_ComputerSystem
$uptime = (Get-Date) - $os.LastBootUpTime
$freeMemPct = [Math]::Round(($os.FreePhysicalMemory / $os.TotalVisibleMemorySize) * 100, 1)

Write-Output "=== WINDOWS HEALTH SUMMARY ==="
Write-Output ("Host          : {0}" -f $env:COMPUTERNAME)
Write-Output ("OS            : {0} ({1})" -f $os.Caption, $os.Version)
Write-Output ("Uptime        : {0}d {1}h {2}m" -f $uptime.Days, $uptime.Hours, $uptime.Minutes)
Write-Output ("CPU Cores     : {0}" -f $cs.NumberOfLogicalProcessors)
Write-Output ("Memory Free   : {0}% ({1} GB total)" -f $freeMemPct, [Math]::Round($cs.TotalPhysicalMemory / 1GB, 1))

Write-Output ""
Write-Output "=== DISK UTILIZATION ==="
Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DriveType=3" | ForEach-Object {
    $totalGb = [Math]::Round($_.Size / 1GB, 1)
    $freeGb = [Math]::Round($_.FreeSpace / 1GB, 1)
    $usedPct = if ($_.Size -gt 0) { [Math]::Round((($_.Size - $_.FreeSpace) / $_.Size) * 100, 1) } else { 0 }
    Write-Output ("  {0}  {1}% used  ({2} GB free / {3} GB total)" -f $_.DeviceID, $usedPct, $freeGb, $totalGb)
}

Write-Output ""
Write-Output "=== PENDING REBOOT ==="
$cbs = Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
$wu = Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
Write-Output ("  Pending Reboot : {0}" -f ($cbs -or $wu))

Write-Output ""
Write-Output "=== KEY AZURE AGENT SERVICES ==="
Get-Service -Name 'WindowsAzureGuestAgent', 'RdAgent', 'WinRM' -ErrorAction SilentlyContinue | ForEach-Object {
    Write-Output ("  {0,-26} : {1}" -f $_.Name, $_.Status)
}
