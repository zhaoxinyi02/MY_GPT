param(
  [string]$TaskPrefix = "LocalCodexGPTAction"
)

$ErrorActionPreference = "Stop"

foreach ($name in @("$TaskPrefix-LocalServer", "$TaskPrefix-Tunnel", "$TaskPrefix-Frpc")) {
  $task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
  if ($task) {
    Stop-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $name -Confirm:$false
    Write-Host "Removed $name"
  } else {
    Write-Host "$name was not registered"
  }

  $launcher = Join-Path ([Environment]::GetFolderPath("Startup")) "$name.cmd"
  if (Test-Path $launcher) {
    Remove-Item $launcher -Force
    Write-Host "Removed $launcher"
  }
}

Get-CimInstance Win32_Process -Filter "name='powershell.exe'" |
  Where-Object { $_.CommandLine -like '*start-local.ps1*' -or $_.CommandLine -like '*start-tunnel.ps1*' -or $_.CommandLine -like '*start-frpc.ps1*' } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

Get-CimInstance Win32_Process -Filter "name='ssh.exe'" |
  Where-Object { $_.CommandLine -like '*127.0.0.1:18080:127.0.0.1:8765*' } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

Get-CimInstance Win32_Process -Filter "name='frpc.exe'" |
  Where-Object { $_.CommandLine -like '*frpc.toml*' } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
