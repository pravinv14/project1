#Requires -Version 5.1
<#
.SYNOPSIS
    Reports disk space utilization and largest top-level folders to identify cleanup opportunities.
.PARAMETER ThresholdPercent
    Highlight volumes exceeding this used percentage (default: 80).
#>
param(
    [int]$ThresholdPercent = 80
)

Set-StrictMode -Version Latest
Write-Output ("=== DISK SPACE AUDIT (Threshold: {0}%) ===" -f $ThresholdPercent)

Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DriveType=3" | ForEach-Object {
    $totalGb = [Math]::Round($_.Size / 1GB, 2)
    $freeGb  = [Math]::Round($_.FreeSpace / 1GB, 2)
    $usedPct = if ($_.Size -gt 0) { [Math]::Round((($_.Size - $_.FreeSpace) / $_.Size) * 100, 1) } else { 0 }
    $flag    = if ($usedPct -ge $ThresholdPercent) { ' [ALERT]' } else { '' }
    Write-Output ("  {0,-4} {1,5}% used  |  {2,7} GB free / {3,7} GB total{4}" -f $_.DeviceID, $usedPct, $freeGb, $totalGb, $flag)
}
