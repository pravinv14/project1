#Requires -Version 5.1
<#
.SYNOPSIS
    Resets password for a local Windows administrator/operator account.
.PARAMETER UserName
    Local account name to update.
.PARAMETER NewPassword
    New password meeting host complexity policy.
#>
param(
    [Parameter(Mandatory = $true)]
    [string]$UserName,

    [Parameter(Mandatory = $true)]
    [string]$NewPassword
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$secure = ConvertTo-SecureString -String $NewPassword -AsPlainText -Force
Set-LocalUser -Name $UserName -Password $secure
Enable-LocalUser -Name $UserName -ErrorAction SilentlyContinue
Write-Output ("Local account '{0}' password updated and account enabled on {1}." -f $UserName, $env:COMPUTERNAME)
