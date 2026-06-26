$ErrorActionPreference = "Continue"

Write-Host "Local server:"
try {
  Invoke-RestMethod http://127.0.0.1:8765/health | ConvertTo-Json -Depth 5
} catch {
  Write-Host "  Not reachable: $($_.Exception.Message)"
}

Write-Host ""
Write-Host "Local port 8765:"
Get-NetTCPConnection -LocalPort 8765 -State Listen -ErrorAction SilentlyContinue |
  Select-Object LocalAddress, LocalPort, OwningProcess |
  Format-Table -AutoSize

Write-Host ""
Write-Host "frpc process:"
Get-CimInstance Win32_Process -Filter "name='frpc.exe'" |
  Where-Object { $_.CommandLine -like '*frpc.toml*' } |
  Select-Object ProcessId, CommandLine |
  Format-List

Write-Host ""
Write-Host "Legacy SSH tunnel process:"
Get-CimInstance Win32_Process -Filter "name='ssh.exe'" |
  Where-Object { $_.CommandLine -like '*127.0.0.1:18080:127.0.0.1:8765*' } |
  Select-Object ProcessId, CommandLine |
  Format-List

Write-Host ""
Write-Host "Autostart tasks:"
Get-ScheduledTask -TaskName "LocalCodexGPTAction-*" -ErrorAction SilentlyContinue |
  Select-Object TaskName, State |
  Format-Table -AutoSize
