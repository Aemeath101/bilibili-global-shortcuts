param([switch]$Pause)

$ErrorActionPreference = 'Stop'
$taskName = 'BilibiliLiteShortcutsBridge'

function Test-IsAdministrator {
  $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
  $principal = New-Object Security.Principal.WindowsPrincipal($identity)
  return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-IsAdministrator)) {
  try {
    $argLine = '-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '"'
    if ($Pause) { $argLine += ' -Pause' }
    $proc = Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argLine -PassThru -Wait
    exit $proc.ExitCode
  } catch {
    Write-Host '已取消管理员授权，未修改管理员自启。'
    if ($Pause) { Read-Host '按 Enter 键关闭窗口' | Out-Null }
    exit 1
  }
}

$exitCode = 0
try {
  $bridgeScript = Join-Path $PSScriptRoot 'global_hotkeys.ps1'
  $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
  if ($task) {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
    Write-Host ('已删除管理员权限登录自启任务：' + $taskName)
  } else {
    Write-Host '未找到管理员权限登录自启任务，无需删除。'
  }

  $running = @(Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" | Where-Object {
    $_.CommandLine -and $_.CommandLine.IndexOf($bridgeScript, [StringComparison]::OrdinalIgnoreCase) -ge 0
  })
  $pids = @()
  foreach ($p in $running) {
    $pids += $p.ProcessId
    try { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue } catch { }
  }
  if ($pids.Count -gt 0) {
    Start-Sleep -Milliseconds 500
    Write-Host ('已停止正在运行的桥接进程（PID: ' + ($pids -join ', ') + '）。')
  }
  Write-Host '已取消管理员自启；仍可手动运行 start_hidden.vbs 或 start_global_hotkeys.bat 启动桥接。'
} catch {
  Write-Host ('取消管理员自启失败：' + $_.Exception.Message)
  $exitCode = 1
}

if ($Pause) { Read-Host '按 Enter 键关闭窗口' | Out-Null }
exit $exitCode