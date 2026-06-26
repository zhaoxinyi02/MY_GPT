param(
  [string]$TaskPrefix = "LocalCodexGPTAction",
  [ValidateSet("Auto", "Task", "StartupFolder")]
  [string]$Method = "Auto"
)

$ErrorActionPreference = "Stop"

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$logsDir = Join-Path $repoRoot "tmp"
New-Item -ItemType Directory -Force $logsDir | Out-Null

$localScript = Join-Path $PSScriptRoot "start-local.ps1"
$frpcScript = Join-Path $PSScriptRoot "start-frpc.ps1"
$startupDir = [Environment]::GetFolderPath("Startup")

function Stop-ExistingActionProcesses {
  Get-CimInstance Win32_Process -Filter "name='powershell.exe'" |
    Where-Object {
      $_.CommandLine -like '*start-tunnel.ps1*' -or
      $_.CommandLine -like '*autostart-tunnel.log*' -or
      $_.CommandLine -like '*start-frpc.ps1*' -or
      $_.CommandLine -like '*autostart-frpc.log*'
    } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

  Get-CimInstance Win32_Process -Filter "name='ssh.exe'" |
    Where-Object { $_.CommandLine -like '*127.0.0.1:18080:127.0.0.1:8765*' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

  Get-CimInstance Win32_Process -Filter "name='frpc.exe'" |
    Where-Object { $_.CommandLine -like '*frpc.toml*' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

  Get-NetTCPConnection -LocalPort 8765 -State Listen -ErrorAction SilentlyContinue |
    ForEach-Object { Stop-Process -Id $_.OwningProcess -Force -ErrorAction SilentlyContinue }

  Start-Sleep -Seconds 2
}

function New-TaskActionArgument {
  param(
    [string]$ScriptPath,
    [string]$LogName
  )

  $logPath = Join-Path $logsDir $LogName
  return "-NoProfile -ExecutionPolicy Bypass -Command `"Set-Location '$repoRoot'; & '$ScriptPath' *> '$logPath'`""
}

function Start-ActionProcess {
  param(
    [string]$ScriptPath,
    [string]$LogName
  )

  Start-Process -FilePath "powershell.exe" `
    -ArgumentList (New-TaskActionArgument -ScriptPath $ScriptPath -LogName $LogName) `
    -WindowStyle Hidden `
    -WorkingDirectory $repoRoot | Out-Null
}

function Register-ActionTask {
  param(
    [string]$Name,
    [string]$ScriptPath,
    [string]$LogName
  )

  $action = New-ScheduledTaskAction `
    -Execute "powershell.exe" `
    -Argument (New-TaskActionArgument -ScriptPath $ScriptPath -LogName $LogName) `
    -WorkingDirectory $repoRoot
  $trigger = New-ScheduledTaskTrigger -AtLogOn
  $settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -RestartCount 999 `
    -RestartInterval (New-TimeSpan -Minutes 1)
  $principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Limited

  Register-ScheduledTask `
    -TaskName $Name `
    -Action $action `
    -Trigger $trigger `
    -Settings $settings `
    -Principal $principal `
    -Force `
    -ErrorAction Stop | Out-Null
  Start-ScheduledTask -TaskName $Name -ErrorAction Stop
  Write-Host "Registered and started scheduled task $Name"
}

function New-StartupLauncher {
  param(
    [string]$Name,
    [string]$ScriptPath,
    [string]$LogName
  )

  $launcherPath = Join-Path $startupDir "$Name.cmd"
  $argument = New-TaskActionArgument -ScriptPath $ScriptPath -LogName $LogName
  @"
@echo off
cd /d "$repoRoot"
start "" powershell.exe -WindowStyle Hidden $argument
"@ | Set-Content -Encoding ASCII $launcherPath

  Start-ActionProcess -ScriptPath $ScriptPath -LogName $LogName
  Write-Host "Created startup launcher $launcherPath"
}

function Install-TaskMethod {
  Register-ActionTask -Name "$TaskPrefix-LocalServer" -ScriptPath $localScript -LogName "autostart-local.log"
  Start-Sleep -Seconds 3
  Register-ActionTask -Name "$TaskPrefix-Frpc" -ScriptPath $frpcScript -LogName "autostart-frpc.log"
}

function Install-StartupFolderMethod {
  New-StartupLauncher -Name "$TaskPrefix-LocalServer" -ScriptPath $localScript -LogName "autostart-local.log"
  Start-Sleep -Seconds 3
  New-StartupLauncher -Name "$TaskPrefix-Frpc" -ScriptPath $frpcScript -LogName "autostart-frpc.log"
}

Stop-ExistingActionProcesses

if ($Method -eq "Task") {
  Install-TaskMethod
} elseif ($Method -eq "StartupFolder") {
  Install-StartupFolderMethod
} else {
  try {
    Install-TaskMethod
  } catch {
    Write-Host "Scheduled task installation failed: $($_.Exception.Message)"
    Write-Host "Falling back to Startup folder launchers."
    Install-StartupFolderMethod
  }
}

Write-Host ""
Write-Host "Autostart is installed. Logs:"
Write-Host "  $logsDir\autostart-local.log"
Write-Host "  $logsDir\autostart-frpc.log"
