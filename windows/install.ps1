# ============================================================
# Installs the usage logger and the connection monitor as
# scheduled tasks that start when you sign in to Windows and
# run hidden in the background, from this folder.
#
# Usage (in PowerShell, from the repo folder):
#   powershell -ExecutionPolicy Bypass -File windows\install.ps1
#   ... -File windows\install.ps1 usage       usage logger only
#   ... -File windows\install.ps1 monitor     connection monitor only
#   ... -File windows\install.ps1 uninstall   remove both tasks
# ============================================================

param([ValidateSet('all', 'usage', 'monitor', 'uninstall')][string]$What = 'all')

$ErrorActionPreference = 'Stop'
$dir = $PSScriptRoot
$confDir = Join-Path $HOME '.config\internet-usage'
$tasks = @{ usage = 'WE Internet Usage'; monitor = 'WE Internet Monitor' }

if ($What -eq 'uninstall') {
    foreach ($name in $tasks.Values) {
        Stop-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue
        Write-Output "Removed $name"
    }
    Write-Output "Logs and settings are kept: ~\internet-usage.log, ~\internet-monitor.log, $confDir"
    exit 0
}

if (-not (Get-Command curl.exe -ErrorAction SilentlyContinue)) {
    Write-Error 'curl.exe not found. It ships with Windows 10 (version 1803) and later; update Windows or install curl.'
}

# Files downloaded from the internet are blocked from running until unblocked
Get-ChildItem -LiteralPath $dir -Filter *.ps1 | Unblock-File

function Install-Task([string]$name, [string]$script) {
    $shell = (Get-Process -Id $PID).Path
    $action = New-ScheduledTaskAction -Execute $shell `
        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$(Join-Path $dir $script)`""
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
        -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName $name -Action $action -Trigger $trigger -Settings $settings `
        -Description 'we-internet-tools' -Force | Out-Null
    Start-ScheduledTask -TaskName $name
    Write-Output "Started $name"
}

if ($What -in 'all', 'usage') {
    if (-not (Test-Path -LiteralPath (Join-Path $confDir 'router.conf'))) {
        & (Join-Path $dir 'set-router-login.ps1')
    }
    $quota = Join-Path $confDir 'quota.conf'
    if (-not (Test-Path -LiteralPath $quota)) {
        Copy-Item -LiteralPath (Join-Path $dir '..\config\quota.conf.example') -Destination $quota
        Write-Output "Created $quota - edit it to match your WE package (notepad `"$quota`")"
    }
    Install-Task $tasks.usage 'internet-usage.ps1'
}

if ($What -in 'all', 'monitor') {
    Install-Task $tasks.monitor 'internet-monitor.ps1'
}

Write-Output ''
Write-Output 'Dashboard:   start ~\internet-usage-dashboard\index.html  (appears within a few minutes)'
Write-Output 'Monitor log: Get-Content ~\internet-monitor.log -Wait -Tail 20'
