$ErrorActionPreference = 'SilentlyContinue'
$scriptPath = Join-Path $PSScriptRoot 'global_hotkeys.ps1'
$procs = @(Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" | Where-Object {
  $_.CommandLine -and $_.CommandLine.IndexOf($scriptPath, [StringComparison]::OrdinalIgnoreCase) -ge 0
})
if ($procs.Count -eq 0) {
  Write-Host '没有发现正在运行的全局热键桥接进程。'
  exit 0
}
$pids = @()
foreach ($p in $procs) {
  $pids += $p.ProcessId
  Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
}
Start-Sleep -Milliseconds 500
Write-Host ('已停止全局热键桥接进程（PID: ' + ($pids -join ', ') + '），全局热键已释放。')
exit 0