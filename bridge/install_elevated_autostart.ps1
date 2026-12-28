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
  $scriptDir = $PSScriptRoot
  $vbsPath = Join-Path $scriptDir 'start_hidden.vbs'
  $bridgeScript = Join-Path $scriptDir 'global_hotkeys.ps1'
  if (-not (Test-Path -LiteralPath $vbsPath)) { throw "找不到 start_hidden.vbs：$vbsPath" }
  if (-not (Test-Path -LiteralPath $bridgeScript)) { throw "找不到 global_hotkeys.ps1：$bridgeScript" }

  # 移除旧的启动文件夹快捷方式，避免和计划任务重复启动
  $startupDir = [Environment]::GetFolderPath('Startup')
  if (Test-Path -LiteralPath $startupDir) {
    $wsh = New-Object -ComObject WScript.Shell
    foreach ($file in @(Get-ChildItem -LiteralPath $startupDir -Filter '*.lnk' -Force -ErrorAction SilentlyContinue)) {
      try {
        $shortcut = $wsh.CreateShortcut($file.FullName)
        if ($shortcut.Arguments -and $shortcut.Arguments.IndexOf($vbsPath, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
          Remove-Item -LiteralPath $file.FullName -Force
          Write-Host ('已移除旧的启动文件夹快捷方式：' + $file.Name)
        }
      } catch { }
    }
  }

  $user = "$env:USERDOMAIN\$env:USERNAME"
  $action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\wscript.exe" -Argument ('"' + $vbsPath + '"') -WorkingDirectory $scriptDir
  $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
  $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
  $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
  Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description 'Start bilibili-global-shortcuts bridge at logon with highest privileges' -Force | Out-Null
  Write-Host ('已创建管理员权限登录自启任务：' + $taskName)

  # 停止当前正在运行的桥接，随后通过计划任务以管理员权限重新启动
  $running = @(Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" | Where-Object {
    $_.CommandLine -and $_.CommandLine.IndexOf($bridgeScript, [StringComparison]::OrdinalIgnoreCase) -ge 0
  })
  foreach ($p in $running) {
    try { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue } catch { }
  }
  if ($running.Count -gt 0) { Start-Sleep -Milliseconds 800 }

  Start-ScheduledTask -TaskName $taskName
  Start-Sleep -Milliseconds 600
  Write-Host '已立即启动管理员权限桥接；下次登录 Windows 会自动在后台运行。'
  Write-Host '如需取消管理员自启，请运行 uninstall_elevated_autostart.bat。'
} catch {
  Write-Host ('安装失败：' + $_.Exception.Message)
  $exitCode = 1
}

if ($Pause) { Read-Host '按 Enter 键关闭窗口' | Out-Null }
exit $exitCode