#Requires -Version 5.1
<#
.SYNOPSIS
    Queries recent Critical and Error events from Windows System and Application logs.
.PARAMETER Hours
    Lookback window in hours (default: 24).
.PARAMETER MaxEvents
    Maximum events per log (default: 15).
#>
param(
    [int]$Hours = 24,
    [int]$MaxEvents = 15
)

Set-StrictMode -Version Latest
$startTime = (Get-Date).AddHours(-1 * [Math]::Abs($Hours))

Write-Output ("=== EVENT LOG ERRORS (Last {0}h) ===" -f $Hours)
foreach ($logName in @('System', 'Application')) {
    Write-Output ""
    Write-Output ("--- Log: {0} ---" -f $logName)
    $events = @(Get-WinEvent -FilterHashtable @{
        LogName   = $logName
        Level     = 1, 2
        StartTime = $startTime
    } -MaxEvents $MaxEvents -ErrorAction SilentlyContinue)

    if ($events.Count -eq 0) {
        Write-Output "  No Critical/Error events found."
        continue
    }

    foreach ($evt in $events) {
        $msg = ($evt.Message -replace "`r?`n", ' ').Trim()
        if ($msg.Length -gt 160) {
            $msg = $msg.Substring(0, 160) + '...'
        }
        Write-Output ("  [{0:yyyy-MM-dd HH:mm:ss}] ID={1} [{2}] {3}" -f $evt.TimeCreated, $evt.Id, $evt.ProviderName, $msg)
    }
}
