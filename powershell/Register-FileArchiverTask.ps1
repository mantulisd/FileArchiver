#Requires -Version 5.1
<#
.SYNOPSIS
    Registers Invoke-FileArchiver.ps1 as an automated background task in Windows Task Scheduler.

.DESCRIPTION
    Creates or updates a Windows Scheduled Task that runs Invoke-FileArchiver.ps1 on a daily
    schedule in the background (hidden window, non-interactive). Automatically prefers PowerShell 7+
    (pwsh.exe) when installed, falling back to Windows PowerShell 5.1 (powershell.exe).

.PARAMETER TaskName
    Name of the scheduled task. Defaults to 'FileArchiver-TwoStageWorkflow'.

.PARAMETER ScriptPath
    Full path to Invoke-FileArchiver.ps1. Defaults to the script in the same folder.

.PARAMETER ConfigPath
    Full path to config.json. Defaults to config.json in the same folder.

.PARAMETER RunAt
    Daily start time (e.g. '02:00'). Defaults to '02:00'.

.PARAMETER RunAsSystem
    If specified, registers the task to run as NT AUTHORITY\SYSTEM with Highest privileges
    (requires an elevated Administrator PowerShell session). Otherwise runs as the current user.

.EXAMPLE
    .\Register-FileArchiverTask.ps1 -RunAt '02:00' -RunAsSystem
#>

[CmdletBinding()]
param(
    [string]$TaskName   = 'FileArchiver-TwoStageWorkflow',
    [string]$ScriptPath = (Join-Path -Path $PSScriptRoot -ChildPath 'Invoke-FileArchiver.ps1'),
    [string]$ConfigPath = (Join-Path -Path $PSScriptRoot -ChildPath 'config.json'),
    [string]$RunAt      = '02:00',
    [switch]$RunAsSystem
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $ScriptPath)) {
    throw "Script not found at '$ScriptPath'."
}

# Prefer PowerShell 7+ (pwsh.exe) if available; otherwise use Windows PowerShell 5.1 (powershell.exe)
$pwshCmd = Get-Command -Name 'pwsh.exe' -ErrorAction SilentlyContinue
if ($null -ne $pwshCmd) {
    $exePath = $pwshCmd.Source
}
else {
    $exePath = Join-Path -Path $env:SystemRoot -ChildPath 'System32\WindowsPowerShell\v1.0\powershell.exe'
}

$arguments = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -ConfigPath "{1}"' -f `
    $ScriptPath, $ConfigPath

$action = New-ScheduledTaskAction `
    -Execute $exePath `
    -Argument $arguments `
    -WorkingDirectory (Split-Path -Path $ScriptPath -Parent)

$trigger = New-ScheduledTaskTrigger -Daily -At $RunAt

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Hours 4)

if ($RunAsSystem) {
    $principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -LogonType ServiceAccount -RunLevel Highest
}
else {
    $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType S4U -RunLevel Highest
}

Register-ScheduledTask `
    -TaskName $TaskName `
    -Action $action `
    -Trigger $trigger `
    -Settings $settings `
    -Principal $principal `
    -Description 'Two-stage file compression, verification, archival, and expiration cleanup workflow.' `
    -Force

Write-Host "Scheduled task '$TaskName' registered successfully using '$exePath'." -ForegroundColor Green
