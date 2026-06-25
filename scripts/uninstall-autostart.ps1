param(
  [string]$TaskPrefix = "LocalCodexGPTAction"
)

$ErrorActionPreference = "Stop"

foreach ($name in @("$TaskPrefix-LocalServer", "$TaskPrefix-Tunnel")) {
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
