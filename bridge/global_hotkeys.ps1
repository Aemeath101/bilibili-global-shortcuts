#requires -Version 5.1
<#
    B站精简快捷键 · 全局热键桥接服务（Windows）

    作用：
      在 Windows 注册系统级全局热键（键盘组合键、鼠标侧键、＋ / -），
      并把按下的动作通过本机 WebSocket（ws://127.0.0.1:52687）转发给
      Edge 扩展「B站精简快捷键」的后台。
      只保留播放/暂停、弹幕、后退/前进 5 秒四类动作。
      支持在 Edge 扩展弹窗中直接录制新热键：立即生效并写回同目录的 global_hotkeys.json。
      即使键盘焦点在别的应用里（Edge 没有激活），也能控制 B 站视频。

    依赖：
      仅使用 Windows 自带的 Windows PowerShell 5.1 与 .NET Framework，无需安装任何第三方软件。
#>

$ErrorActionPreference = 'Stop'

try { $Host.UI.RawUI.WindowTitle = 'B站精简快捷键 - 全局热键桥接（可最小化）' } catch { }

$Port = 52687
$ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$ConfigPath = Join-Path $ScriptDir 'global_hotkeys.json'
$LogPath = Join-Path $ScriptDir 'bridge.log'

function Write-BridgeStartupLog {
  param([string]$Text)
  try {
    Add-Content -LiteralPath $LogPath -Value ('[' + (Get-Date -Format 'HH:mm:ss') + '] ' + $Text) -Encoding UTF8
  } catch { }
}

try {
  if ((Test-Path -LiteralPath $LogPath) -and ((Get-Item -LiteralPath $LogPath).Length -gt 262144)) {
    $oldLog = $LogPath + '.old'
    if (Test-Path -LiteralPath $oldLog) { Remove-Item -LiteralPath $oldLog -Force }
    Move-Item -LiteralPath $LogPath -Destination $oldLog -Force
  }
} catch { }

$defaultHotkeys = [ordered]@{
  'MouseX1' = 'togglePlay'
  'MouseX2' = 'toggleDanmaku'
  '-'       = 'seekBack'
  '+'       = 'seekForward'
}

# ---------------------------------------------------------------------------
# 读取配置
# ---------------------------------------------------------------------------
$specs = New-Object System.Collections.Generic.List[string]

if (Test-Path -LiteralPath $ConfigPath) {
  try {
    $raw = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8
    $cfg = $raw | ConvertFrom-Json
    if ($null -eq $cfg -or $null -eq $cfg.hotkeys) { throw '缺少 hotkeys 字段' }
    $props = @($cfg.hotkeys.PSObject.Properties)
    if ($props.Count -eq 0) { throw 'hotkeys 中没有任何热键' }
    foreach ($p in $props) {
      $specs.Add([string]$p.Name + '|' + [string]$p.Value)
    }
  } catch {
    Write-BridgeStartupLog ('[错误] 读取配置文件失败：' + $ConfigPath + ' | 原因：' + $_.Exception.Message)
    Write-Host ''
    Write-Host '[错误] 读取配置文件失败：' -ForegroundColor Red
    Write-Host ('       ' + $ConfigPath) -ForegroundColor Red
    Write-Host ('       原因：' + $_.Exception.Message) -ForegroundColor Red
    Write-Host '       请检查 JSON 格式（使用英文双引号），或删除该文件后重新运行以生成默认配置。'
    Write-Host ('       详情已写入：' + $LogPath)
    Write-Host ''
    exit 1
  }
} else {
  Write-BridgeStartupLog ('[提示] 未找到配置文件，正在生成默认配置：' + $ConfigPath)
  Write-Host ('[提示] 未找到配置文件，正在生成默认配置：' + $ConfigPath)
  [ordered]@{ hotkeys = $defaultHotkeys } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $ConfigPath -Encoding UTF8
  foreach ($k in $defaultHotkeys.Keys) {
    $specs.Add([string]$k + '|' + [string]$defaultHotkeys[$k])
  }
}

# ---------------------------------------------------------------------------
# 桥接程序（C#，由 Windows PowerShell 自带的编译器即时编译）
# ---------------------------------------------------------------------------
$csharpSource = @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;

public class BiliBridge
{
    // ---------------- Win32 全局热键 / 全局鼠标键盘监听 ----------------
    private const uint MOD_ALT = 0x0001;
    private const uint MOD_CONTROL = 0x0002;
    private const uint MOD_SHIFT = 0x0004;
    private const uint MOD_WIN = 0x0008;
    private const uint MOD_NOREPEAT = 0x4000;
    private const uint WM_HOTKEY = 0x0312;
    private const uint WM_APP_RELOAD_HOTKEYS = 0x8001;
    private const uint WM_APP_WEB_STATUS = 0x8002;
    private const uint PM_NOREMOVE = 0x0000;
    private const uint PM_REMOVE = 0x0001;
    private const int WH_KEYBOARD_LL = 13;
    private const int WH_MOUSE_LL = 14;
    private const int WM_KEYDOWN = 0x0100;
    private const int WM_KEYUP = 0x0101;
    private const int WM_SYSKEYDOWN = 0x0104;
    private const int WM_SYSKEYUP = 0x0105;
    private const int WM_XBUTTONDOWN = 0x020B;
    private const int WM_XBUTTONUP = 0x020C;
    private const int WM_XBUTTONDBLCLK = 0x020D;
    private const int VK_SHIFT = 0x10;
    private const int VK_CONTROL = 0x11;
    private const int VK_MENU = 0x12;
    private const int VK_LWIN = 0x5B;
    private const int VK_RWIN = 0x5C;
    private const int VK_OEM_PLUS = 0xBB;
    private const int VK_OEM_MINUS = 0xBD;
    private const int VK_ADD = 0x6B;
    private const int VK_SUBTRACT = 0x6D;
    private const int GWL_STYLE = -16;
    private const int GWL_EXSTYLE = -20;
    private const long WS_MINIMIZEBOX = 0x00020000L;
    private const long WS_MAXIMIZEBOX = 0x00010000L;
    private const long WS_THICKFRAME = 0x00040000L;
    private const long WS_EX_TOPMOST = 0x00000008L;

    private delegate IntPtr LowLevelMouseProc(int nCode, IntPtr wParam, IntPtr lParam);
    private delegate IntPtr LowLevelKeyboardProc(int nCode, IntPtr wParam, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential)]
    private struct POINT
    {
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MSG
    {
        public IntPtr hwnd;
        public uint message;
        public IntPtr wParam;
        public IntPtr lParam;
        public uint time;
        public POINT pt;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MSLLHOOKSTRUCT
    {
        public POINT pt;
        public uint mouseData;
        public uint flags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct KBDLLHOOKSTRUCT
    {
        public uint vkCode;
        public uint scanCode;
        public uint flags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool UnregisterHotKey(IntPtr hWnd, int id);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr SetWindowsHookEx(int idHook, LowLevelMouseProc lpfn, IntPtr hMod, uint dwThreadId);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr SetWindowsHookEx(int idHook, LowLevelKeyboardProc lpfn, IntPtr hMod, uint dwThreadId);

    [DllImport("user32.dll")]
    private static extern bool UnhookWindowsHookEx(IntPtr hhk);

    [DllImport("user32.dll")]
    private static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr GetModuleHandle(string lpModuleName);

    [DllImport("kernel32.dll")]
    private static extern uint GetCurrentThreadId();

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool PostThreadMessage(uint idThread, uint Msg, IntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern short GetAsyncKeyState(int vKey);

    [DllImport("user32.dll")]
    private static extern bool PeekMessage(out MSG lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax, uint wRemoveMsg);

    [DllImport("user32.dll")]
    private static extern bool TranslateMessage(ref MSG lpMsg);

    [DllImport("user32.dll")]
    private static extern IntPtr DispatchMessage(ref MSG lpMsg);

    [DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowTextLength(IntPtr hWnd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int count);

    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")]
    private static extern IntPtr GetWindowLongPtr(IntPtr hWnd, int nIndex);

    // ---------------- 内部类型 ----------------
    private class HotkeyDef
    {
        public int Id;
        public string Key;
        public string Action;
        public int MouseButton;   // 1 = 鼠标侧键 1（XBUTTON1），2 = 鼠标侧键 2（XBUTTON2）
        public int KeyHookKind;   // 0 = 普通 RegisterHotKey；1 = 全局键盘钩子 ＋；2 = 全局键盘钩子 -
        public uint Mods;
        public uint Vk;
    }

    private class TriggerSpec
    {
        public int MouseButton;
        public int KeyHookKind;
        public uint Mods;
        public uint Vk;
    }

    private class PendingHotkey
    {
        public HotkeyDef Def;
        public bool Suppressed;
        public string SuppressReason;
    }

    private class ReloadRequest
    {
        public List<string> Specs;
        public Dictionary<string, string> Bindings;
        public readonly ManualResetEvent Done = new ManualResetEvent(false);
        public bool Ok;
        public string Error;
    }

    private class ClientConn
    {
        public TcpClient Tcp;
        public NetworkStream Stream;
        public string Remote;
        public readonly object SendLock = new object();
        public volatile bool Alive = true;
        public volatile bool WebAvailable;
    }

    private class LogEntry
    {
        public long T;
        public string Text;
    }

    private readonly int _port;
    private readonly string _configPath;
    private readonly List<string> _specs;
    private readonly List<HotkeyDef> _registered = new List<HotkeyDef>();
    private readonly Dictionary<int, HotkeyDef> _idMap = new Dictionary<int, HotkeyDef>();
    private readonly Dictionary<int, HotkeyDef> _mouseMap = new Dictionary<int, HotkeyDef>();
    private readonly HashSet<int> _consumedButtons = new HashSet<int>();
    private readonly HashSet<int> _ignoredButtons = new HashSet<int>();
    private readonly HashSet<uint> _consumedKeys = new HashSet<uint>();
    private readonly HashSet<uint> _ignoredKeys = new HashSet<uint>();
    private HotkeyDef _plusDef;
    private HotkeyDef _minusDef;
    private IntPtr _mouseHook = IntPtr.Zero;
    private IntPtr _keyboardHook = IntPtr.Zero;
    private LowLevelMouseProc _mouseHookProc;
    private LowLevelKeyboardProc _keyboardHookProc;
    private readonly ConcurrentQueue<PendingHotkey> _actionQueue = new ConcurrentQueue<PendingHotkey>();
    private readonly AutoResetEvent _actionSignal = new AutoResetEvent(false);
    private volatile bool _clientRunning;
    private volatile int _webAvailableClients;
    private volatile int _logicalHotkeyCount;
    private bool _nativeHotkeysActive;
    private uint _hotkeyThreadId;
    private volatile ReloadRequest _pendingReload;
    private readonly object _configLock = new object();
    private readonly object _reloadLock = new object();
    private readonly object _reloadGate = new object();
    private Dictionary<string, string> _activeBindings = new Dictionary<string, string>();
    private readonly object _clientsLock = new object();
    private readonly List<ClientConn> _clients = new List<ClientConn>();
    private readonly ManualResetEvent _hotkeysReady = new ManualResetEvent(false);
    private const int MaxLogEntries = 300;
    private static readonly object _logLock = new object();
    private static readonly List<LogEntry> _logEntries = new List<LogEntry>();
    private static readonly UTF8Encoding Utf8NoBom = new UTF8Encoding(false);
    private static string _logFilePath = "";
    private TcpListener _listener;
    private volatile bool _running;
    private Thread _acceptThread;
    private Thread _heartbeatThread;
    private Thread _messageThread;
    private Thread _actionThread;
    private Thread _monitorThread;

    private static readonly string[] KnownActions = { "togglePlay", "toggleDanmaku", "seekBack", "seekForward" };
    private static readonly Dictionary<string, uint> KeyMap = BuildKeyMap();

    public BiliBridge(int port, string configPath, string[] specs, string logPath)
    {
        _port = port;
        _configPath = configPath ?? "";
        _specs = new List<string>();
        if (specs != null) _specs.AddRange(specs);
        ConfigureLogFile(logPath);
    }

    // ---------------- 日志 ----------------
    private static void ConfigureLogFile(string path)
    {
        lock (_logLock)
        {
            _logFilePath = path ?? "";
            if (_logFilePath.Length == 0) return;
            try
            {
                string dir = Path.GetDirectoryName(_logFilePath);
                if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir)) Directory.CreateDirectory(dir);
                if (File.Exists(_logFilePath) && new FileInfo(_logFilePath).Length > 262144)
                {
                    string old = _logFilePath + ".old";
                    if (File.Exists(old)) File.Delete(old);
                    File.Move(_logFilePath, old);
                }
            }
            catch { }
        }
    }

    private static long CurrentEpochMs()
    {
        return (long)(DateTime.UtcNow - new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc)).TotalMilliseconds;
    }

    private static void Line(string text)
    {
        if (text == null) text = "";
        lock (_logLock)
        {
            try { Console.WriteLine(text); } catch { }
            if (text.Trim().Length == 0) return;

            string entryText = text;
            if (!entryText.StartsWith("[", StringComparison.Ordinal))
            {
                entryText = "[" + DateTime.Now.ToString("HH:mm:ss") + "] " + entryText;
            }
            _logEntries.Add(new LogEntry { T = CurrentEpochMs(), Text = entryText });
            if (_logEntries.Count > MaxLogEntries)
            {
                _logEntries.RemoveRange(0, _logEntries.Count - MaxLogEntries);
            }
            if (_logFilePath.Length > 0)
            {
                try { File.AppendAllText(_logFilePath, entryText + "\r\n", Utf8NoBom); } catch { }
            }
        }
    }

    private static void Event(string text)
    {
        Line("[" + DateTime.Now.ToString("HH:mm:ss") + "] " + text);
    }

    // ---------------- 启动与停止 ----------------
    public bool Start()
    {
        if (_running) return true;
        _running = true;

        try
        {
            _listener = new TcpListener(IPAddress.Loopback, _port);
            try { _listener.Server.ExclusiveAddressUse = true; } catch { }
            _listener.Start();
        }
        catch (Exception ex)
        {
            _running = false;
            Event("无法监听 127.0.0.1:" + _port + "：" + ex.Message + "（端口可能已被其他程序占用，或桥接已在后台运行）");
            try { if (_listener != null) _listener.Stop(); } catch { }
            _listener = null;
            return false;
        }

        _acceptThread = new Thread(AcceptLoop);
        _acceptThread.IsBackground = true;
        _acceptThread.Start();

        _clientRunning = IsBilibiliClientRunning();
        _monitorThread = new Thread(MonitorLoop);
        _monitorThread.IsBackground = true;
        _monitorThread.Start();

        _actionThread = new Thread(ActionLoop);
        _actionThread.IsBackground = true;
        _actionThread.Start();

        _messageThread = new Thread(HotkeyThread);
        _messageThread.IsBackground = true;
        _messageThread.Start();
        _hotkeysReady.WaitOne(4000);

        _heartbeatThread = new Thread(HeartbeatLoop);
        _heartbeatThread.IsBackground = true;
        _heartbeatThread.Start();

        Event("全局热键桥接服务已启动：ws://127.0.0.1:" + _port);
        Event("全局热键仅在检测到 B 站视频网页时接管；未检测到 B 站网页端运行或浏览器未打开时自动放行。");
        Event("可在 Edge 扩展弹窗点击「查看日志」查看桥接与扩展的运行记录。");
        return true;
    }

    public void Stop()
    {
        bool wasRunning = _running;
        _running = false;
        try { if (_listener != null) _listener.Stop(); } catch { }
        lock (_clientsLock)
        {
            foreach (ClientConn c in _clients)
            {
                try { c.Tcp.Close(); } catch { }
            }
            _clients.Clear();
        }
        try { _actionSignal.Set(); } catch { }
        if (_messageThread != null && _messageThread.IsAlive)
        {
            try { _messageThread.Join(1500); } catch { }
        }
        if (_actionThread != null && _actionThread.IsAlive)
        {
            try { _actionThread.Join(1500); } catch { }
        }
        if (_monitorThread != null && _monitorThread.IsAlive)
        {
            try { _monitorThread.Join(1000); } catch { }
        }
        if (wasRunning) Event("服务已停止，全局热键已释放。");
    }

    // ---------------- 后台监控与动作队列 ----------------
    private void MonitorLoop()
    {
        while (_running)
        {
            try { _clientRunning = IsBilibiliClientRunning(); } catch { }
            for (int i = 0; i < 6 && _running; i++)
            {
                Thread.Sleep(50);
            }
        }
    }

    private void ActionLoop()
    {
        while (_running)
        {
            try { _actionSignal.WaitOne(150); } catch { }
            PendingHotkey pending;
            while (_actionQueue.TryDequeue(out pending))
            {
                try
                {
                    if (pending.Suppressed)
                    {
                        LogIgnored(pending.Def, pending.SuppressReason);
                    }
                    else
                    {
                        HandleHotkey(pending.Def);
                    }
                }
                catch (Exception ex)
                {
                    Event("处理热键动作出错：" + ex.Message);
                }
            }
        }
    }

    private void EnqueuePending(HotkeyDef def, bool suppressed, string suppressReason)
    {
        PendingHotkey pending = new PendingHotkey();
        pending.Def = def;
        pending.Suppressed = suppressed;
        pending.SuppressReason = suppressReason;
        _actionQueue.Enqueue(pending);
        try { _actionSignal.Set(); } catch { }
    }

    // ---------------- 全局热键 / 全局鼠标键盘钩子 ----------------
    private void HotkeyThread()
    {
        // 先触碰一次消息队列，确保 RegisterHotKey 和低级钩子绑定的线程消息队列已经建立
        MSG dummy;
        PeekMessage(out dummy, IntPtr.Zero, 0, 0, PM_NOREMOVE);
        _hotkeyThreadId = GetCurrentThreadId();

        IntPtr module = GetModuleHandle(null);
        _mouseHookProc = MouseHookProc;
        _keyboardHookProc = KeyboardHookProc;

        _mouseHook = SetWindowsHookEx(WH_MOUSE_LL, _mouseHookProc, module, 0);
        if (_mouseHook == IntPtr.Zero)
        {
            Event("鼠标侧键全局监听安装失败（错误码 " + Marshal.GetLastWin32Error() + "），鼠标侧键热键不可用");
        }
        _keyboardHook = SetWindowsHookEx(WH_KEYBOARD_LL, _keyboardHookProc, module, 0);
        if (_keyboardHook == IntPtr.Zero)
        {
            Event("全局键盘监听安装失败（错误码 " + Marshal.GetLastWin32Error() + "），＋ / - 热键不可用");
        }

        try
        {
            RegisterHotkeys();
        }
        catch (Exception ex)
        {
            Event("注册全局热键时出错：" + ex.Message);
        }
        finally
        {
            _hotkeysReady.Set();
        }

        MessageLoop();
        UnregisterAll();
        UninstallHooks();
    }

    private void UninstallHooks()
    {
        if (_mouseHook != IntPtr.Zero)
        {
            try { UnhookWindowsHookEx(_mouseHook); } catch { }
            _mouseHook = IntPtr.Zero;
        }
        if (_keyboardHook != IntPtr.Zero)
        {
            try { UnhookWindowsHookEx(_keyboardHook); } catch { }
            _keyboardHook = IntPtr.Zero;
        }
        _mouseHookProc = null;
        _keyboardHookProc = null;
        _consumedButtons.Clear();
        _ignoredButtons.Clear();
        _consumedKeys.Clear();
        _ignoredKeys.Clear();
    }

    private void RegisterHotkeys()
    {
        string error;
        RegisterHotkeysCore(_specs, true, false, out error);
        UpdateActiveBindingsFromRegistered();
    }

    // 通用热键注册：先释放旧的，再按 specs 重新注册。
    // strict=true 时任意一项注册失败都会回滚清空并返回错误，用于扩展弹窗保存新热键。
    private bool RegisterHotkeysCore(List<string> specs, bool verbose, bool strict, out string error)
    {
        error = null;
        UnregisterAll();
        _consumedButtons.Clear();
        _ignoredButtons.Clear();
        _consumedKeys.Clear();
        _ignoredKeys.Clear();

        if (verbose)
        {
            Line("");
            Line("已注册的全局热键：");
        }
        int nextId = 1;
        int okCount = 0;
        int logicalCount = 0;
        bool registeredAnyNative = false;

        foreach (string spec in specs)
        {
            int sep = spec.IndexOf('|');
            if (sep <= 0 || sep >= spec.Length - 1)
            {
                string msg = "忽略格式错误的配置项：" + spec;
                if (strict) { error = msg; UnregisterAll(); return false; }
                Event(msg);
                continue;
            }
            string key = spec.Substring(0, sep).Trim();
            string action = spec.Substring(sep + 1).Trim();

            if (!IsKnownAction(action))
            {
                string msg = "忽略未知动作 \"" + action + "\"（热键 " + key + "）";
                if (strict) { error = msg; UnregisterAll(); return false; }
                Event(msg);
                continue;
            }
            List<TriggerSpec> triggers = ParseTriggers(key);
            if (triggers == null || triggers.Count == 0)
            {
                string msg = "无法解析热键 \"" + key + "\"：支持 MouseX1 / MouseX2、＋ / -，或 Alt+Shift+Space 等组合键";
                if (strict) { error = msg; UnregisterAll(); return false; }
                Event(msg);
                continue;
            }

            bool any = false;
            foreach (TriggerSpec trig in triggers)
            {
                if (trig.MouseButton != 0)
                {
                    if (_mouseMap.ContainsKey(trig.MouseButton))
                    {
                        string msg = "鼠标侧键 " + trig.MouseButton + " 已被其他配置占用";
                        if (strict) { error = msg; UnregisterAll(); return false; }
                        Event(msg + "，忽略热键 " + key);
                        continue;
                    }
                    HotkeyDef mouseDef = new HotkeyDef();
                    mouseDef.Key = key;
                    mouseDef.Action = action;
                    mouseDef.MouseButton = trig.MouseButton;
                    _mouseMap[trig.MouseButton] = mouseDef;
                    _registered.Add(mouseDef);
                    any = true;
                }
                else if (trig.KeyHookKind != 0)
                {
                    if ((trig.KeyHookKind == 1 && _plusDef != null) || (trig.KeyHookKind == 2 && _minusDef != null))
                    {
                        string msg = "按键 " + FormatKeyDisplay(key) + " 已被其他配置占用";
                        if (strict) { error = msg; UnregisterAll(); return false; }
                        Event(msg + "，忽略热键 " + key);
                        continue;
                    }
                    HotkeyDef keyDef = new HotkeyDef();
                    keyDef.Key = key;
                    keyDef.Action = action;
                    keyDef.KeyHookKind = trig.KeyHookKind;
                    if (trig.KeyHookKind == 1) _plusDef = keyDef;
                    else _minusDef = keyDef;
                    _registered.Add(keyDef);
                    any = true;
                }
                else
                {
                    int id = nextId++;
                    if (!RegisterHotKey(IntPtr.Zero, id, trig.Mods | MOD_NOREPEAT, trig.Vk))
                    {
                        int err = Marshal.GetLastWin32Error();
                        if (strict)
                        {
                            error = "「" + FormatKeyDisplay(key) + "」已被其他程序占用，请换一个组合";
                            UnregisterAll();
                            return false;
                        }
                        Event("全局热键 " + FormatKeyDisplay(key) + " 注册失败（可能已被其他程序占用，错误码 " + err + "），可在 global_hotkeys.json 中修改");
                        continue;
                    }
                    HotkeyDef def = new HotkeyDef();
                    def.Id = id;
                    def.Key = key;
                    def.Action = action;
                    def.Mods = trig.Mods;
                    def.Vk = trig.Vk;
                    _registered.Add(def);
                    _idMap[id] = def;
                    registeredAnyNative = true;
                    any = true;
                }
            }
            if (any)
            {
                okCount++;
                logicalCount++;
                if (verbose) Line("  " + FormatKeyDisplay(key) + KeyBindingNote(key) + "  ->  " + ActionLabel(action));
            }
        }

        _logicalHotkeyCount = logicalCount;
        _nativeHotkeysActive = registeredAnyNative;
        SyncNativeHotkeys();
        if (okCount == 0)
        {
            if (strict)
            {
                error = "没有可用的全局热键";
                UnregisterAll();
                return false;
            }
            Event("警告：没有任何全局热键注册成功，请检查 global_hotkeys.json。");
        }
        if (verbose) Line("");
        return true;
    }

    private void UpdateActiveBindingsFromRegistered()
    {
        Dictionary<string, string> map = new Dictionary<string, string>();
        foreach (string action in KnownActions)
        {
            foreach (HotkeyDef def in _registered)
            {
                if (def.Action == action)
                {
                    map[action] = CanonicalKey(def.Key);
                    break;
                }
            }
        }
        lock (_configLock)
        {
            _activeBindings = map;
        }
    }

    private Dictionary<string, string> GetActiveBindingsSnapshot()
    {
        lock (_configLock)
        {
            Dictionary<string, string> copy = new Dictionary<string, string>();
            foreach (string action in KnownActions)
            {
                string key;
                if (_activeBindings.TryGetValue(action, out key)) copy[action] = key;
            }
            return copy;
        }
    }

    private List<string> CaptureRegisteredSpecs()
    {
        List<string> specs = new List<string>();
        foreach (HotkeyDef def in _registered)
        {
            specs.Add(def.Key + "|" + def.Action);
        }
        return specs;
    }

    private static string CanonicalKey(string key)
    {
        string trimmed = key.Trim();
        int mouseButton;
        if (TryGetMouseButton(trimmed, out mouseButton)) return mouseButton == 1 ? "MouseX1" : "MouseX2";
        if (IsPlusLogicalKey(trimmed)) return "+";
        if (IsMinusLogicalKey(trimmed)) return "-";
        return trimmed;
    }

    private static List<string> BuildSpecs(Dictionary<string, string> bindings)
    {
        List<string> specs = new List<string>();
        foreach (string action in KnownActions)
        {
            string key;
            if (bindings.TryGetValue(action, out key)) specs.Add(key + "|" + action);
        }
        return specs;
    }

    // 在热键线程内执行：注册新热键、写回 global_hotkeys.json；失败时回滚到旧热键。
    private void ProcessReloadRequest()
    {
        ReloadRequest req;
        lock (_reloadLock)
        {
            req = _pendingReload;
            _pendingReload = null;
        }
        if (req == null) return;

        List<string> previousSpecs = CaptureRegisteredSpecs();
        try
        {
            string error;
            bool ok = RegisterHotkeysCore(req.Specs, true, true, out error);
            if (!ok)
            {
                string rollbackError;
                RegisterHotkeysCore(previousSpecs, false, false, out rollbackError);
                UpdateActiveBindingsFromRegistered();
                req.Error = string.IsNullOrEmpty(error) ? "应用新热键失败" : error;
                req.Ok = false;
                Event("[全局热键] 修改失败，已恢复原热键：" + req.Error);
                req.Done.Set();
                return;
            }

            try
            {
                SaveConfig(req.Bindings);
            }
            catch (Exception ex)
            {
                string rollbackError;
                RegisterHotkeysCore(previousSpecs, false, false, out rollbackError);
                UpdateActiveBindingsFromRegistered();
                req.Error = "保存配置文件失败：" + ex.Message;
                req.Ok = false;
                Event("[全局热键] 修改失败，已恢复原热键：" + req.Error);
                req.Done.Set();
                return;
            }

            UpdateActiveBindingsFromRegistered();
            Dictionary<string, string> active = GetActiveBindingsSnapshot();

            Line("");
            Line("已从扩展更新全局热键：");
            foreach (string action in KnownActions)
            {
                string key;
                if (active.TryGetValue(action, out key))
                {
                    Line("  " + FormatKeyDisplay(key) + KeyBindingNote(key) + "  ->  " + ActionLabel(action));
                }
            }
            Line("");

            req.Ok = true;
            req.Done.Set();
            Broadcast("{\"type\":\"hotkeys_changed\",\"bindings\":" + SerializeStringMap(active) + "}");
        }
        catch (Exception ex)
        {
            try
            {
                string rollbackError;
                RegisterHotkeysCore(previousSpecs, false, false, out rollbackError);
                UpdateActiveBindingsFromRegistered();
            }
            catch { }
            req.Error = "应用新热键时出错：" + ex.Message;
            req.Ok = false;
            try { req.Done.Set(); } catch { }
        }
    }

    private void SaveConfig(Dictionary<string, string> bindings)
    {
        if (string.IsNullOrEmpty(_configPath)) return;
        List<string> entries = new List<string>();
        foreach (string action in KnownActions)
        {
            string key;
            if (!bindings.TryGetValue(action, out key)) continue;
            entries.Add("    " + JsonEscape(key) + ": " + JsonEscape(action));
        }
        string json = "{\n  \"hotkeys\": {\n" + string.Join(",\n", entries.ToArray()) + "\n  }\n}\n";
        string dir = Path.GetDirectoryName(_configPath);
        if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir)) Directory.CreateDirectory(dir);
        string tmp = _configPath + ".tmp";
        File.WriteAllText(tmp, json, new UTF8Encoding(false));
        try
        {
            if (File.Exists(_configPath)) File.Replace(tmp, _configPath, null);
            else File.Move(tmp, _configPath);
        }
        catch
        {
            try { File.Copy(tmp, _configPath, true); }
            finally { try { File.Delete(tmp); } catch { } }
        }
    }

    private void UnregisterAll()
    {
        foreach (HotkeyDef def in _registered)
        {
            if (def.Id != 0)
            {
                try { UnregisterHotKey(IntPtr.Zero, def.Id); } catch { }
            }
        }
        _registered.Clear();
        _idMap.Clear();
        _mouseMap.Clear();
        _plusDef = null;
        _minusDef = null;
        _logicalHotkeyCount = 0;
        _nativeHotkeysActive = false;
    }

    // 普通组合键使用 RegisterHotKey。没有可操作的 B 站网页时暂时注销，把按键放行给当前应用；
    // 检测到 B 站视频网页后自动重新注册。必须只在热键线程调用。
    private void SyncNativeHotkeys()
    {
        bool active = _webAvailableClients > 0;
        if (active == _nativeHotkeysActive) return;
        if (active)
        {
            foreach (HotkeyDef def in _registered)
            {
                if (def.Id == 0) continue;
                if (!RegisterHotKey(IntPtr.Zero, def.Id, def.Mods | MOD_NOREPEAT, def.Vk))
                {
                    Event("检测到 B 站网页端后重新注册全局热键失败：" + FormatKeyDisplay(def.Key));
                }
            }
            _nativeHotkeysActive = true;
        }
        else
        {
            foreach (HotkeyDef def in _registered)
            {
                if (def.Id != 0)
                {
                    try { UnregisterHotKey(IntPtr.Zero, def.Id); } catch { }
                }
            }
            _nativeHotkeysActive = false;
        }
    }

    private void MessageLoop()
    {
        MSG msg;
        while (_running)
        {
            bool had = false;
            while (_running && PeekMessage(out msg, IntPtr.Zero, 0, 0, PM_REMOVE))
            {
                had = true;
                if (msg.message == WM_HOTKEY)
                {
                    int id = msg.wParam.ToInt32();
                    HotkeyDef def;
                    if (_idMap.TryGetValue(id, out def))
                    {
                        EnqueuePending(def, false, null);
                    }
                }
                else if (msg.message == WM_APP_RELOAD_HOTKEYS)
                {
                    ProcessReloadRequest();
                }
                else if (msg.message == WM_APP_WEB_STATUS)
                {
                    SyncNativeHotkeys();
                }
                else
                {
                    TranslateMessage(ref msg);
                    DispatchMessage(ref msg);
                }
            }
            if (!had) Thread.Sleep(5);
        }
    }

    // 鼠标侧键 1 / 2（XBUTTON1 / XBUTTON2）全局低级鼠标钩子
    private IntPtr MouseHookProc(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode < 0) return CallNextHookEx(_mouseHook, nCode, wParam, lParam);
        try
        {
            int msg = wParam.ToInt32() & 0xFFFF;
            if (msg == WM_XBUTTONDOWN || msg == WM_XBUTTONUP || msg == WM_XBUTTONDBLCLK)
            {
                MSLLHOOKSTRUCT info = (MSLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(MSLLHOOKSTRUCT));
                int button = (int)((info.mouseData >> 16) & 0xFFFF);
                if (button == 1 || button == 2)
                {
                    if (msg == WM_XBUTTONUP)
                    {
                        bool consumed = _consumedButtons.Remove(button);
                        _ignoredButtons.Remove(button);
                        if (consumed) return (IntPtr)1;
                        return CallNextHookEx(_mouseHook, nCode, wParam, lParam);
                    }

                    if (_consumedButtons.Contains(button)) return (IntPtr)1;

                    HotkeyDef def;
                    if (!_mouseMap.TryGetValue(button, out def))
                    {
                        return CallNextHookEx(_mouseHook, nCode, wParam, lParam);
                    }

                    string reason = GetQuickSuppressReason();
                    if (reason == null)
                    {
                        _consumedButtons.Add(button);
                        EnqueuePending(def, false, null);
                        return (IntPtr)1;
                    }

                    if (_ignoredButtons.Add(button))
                    {
                        EnqueuePending(def, true, reason);
                    }
                    return CallNextHookEx(_mouseHook, nCode, wParam, lParam);
                }
            }
        }
        catch
        {
            // 钩子回调绝不能抛异常或阻塞
        }
        return CallNextHookEx(_mouseHook, nCode, wParam, lParam);
    }

    // 主键盘 / 小键盘的 ＋ 和 - 全局低级键盘钩子
    private IntPtr KeyboardHookProc(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode < 0) return CallNextHookEx(_keyboardHook, nCode, wParam, lParam);
        try
        {
            int msg = wParam.ToInt32() & 0xFFFF;
            bool isDown = msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN;
            bool isUp = msg == WM_KEYUP || msg == WM_SYSKEYUP;
            if (!isDown && !isUp) return CallNextHookEx(_keyboardHook, nCode, wParam, lParam);

            KBDLLHOOKSTRUCT info = (KBDLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(KBDLLHOOKSTRUCT));
            uint vk = info.vkCode;

            if (isUp)
            {
                bool consumed = _consumedKeys.Remove(vk);
                _ignoredKeys.Remove(vk);
                if (consumed) return (IntPtr)1;
                return CallNextHookEx(_keyboardHook, nCode, wParam, lParam);
            }

            // 长按自动重复：已被吞掉的按键直接拦截，不再重复触发
            if (_consumedKeys.Contains(vk)) return (IntPtr)1;

            HotkeyDef def = null;
            bool ctrlAltWin = IsKeyPressed(VK_CONTROL) || IsKeyPressed(VK_MENU) || IsKeyPressed(VK_LWIN) || IsKeyPressed(VK_RWIN);

            if (vk == VK_OEM_PLUS)
            {
                // 主键盘 +：Shift + =
                if (_plusDef != null && !ctrlAltWin && IsKeyPressed(VK_SHIFT)) def = _plusDef;
            }
            else if (vk == VK_ADD)
            {
                // 小键盘 +
                if (_plusDef != null && !ctrlAltWin) def = _plusDef;
            }
            else if (vk == VK_OEM_MINUS)
            {
                // 主键盘 -（Shift + - 输入的是下划线 _，不拦截）
                if (_minusDef != null && !ctrlAltWin && !IsKeyPressed(VK_SHIFT)) def = _minusDef;
            }
            else if (vk == VK_SUBTRACT)
            {
                // 小键盘 -
                if (_minusDef != null && !ctrlAltWin) def = _minusDef;
            }

            if (def == null) return CallNextHookEx(_keyboardHook, nCode, wParam, lParam);

            string reason = GetQuickSuppressReason();
            if (reason == null)
            {
                _consumedKeys.Add(vk);
                EnqueuePending(def, false, null);
                return (IntPtr)1;
            }

            if (_ignoredKeys.Add(vk))
            {
                EnqueuePending(def, true, reason);
            }
            return CallNextHookEx(_keyboardHook, nCode, wParam, lParam);
        }
        catch
        {
            // 钩子回调绝不能抛异常或阻塞
        }
        return CallNextHookEx(_keyboardHook, nCode, wParam, lParam);
    }

    private static bool IsKeyPressed(int vk)
    {
        return (GetAsyncKeyState(vk) & 0x8000) != 0;
    }

    // 在低级钩子内快速判断是否应放行（不拦截）：没有可操作的 B 站网页时直接放行，
    // 其余条件使用后台缓存的 B 站客户端状态，避免卡住鼠标键盘。
    private string GetQuickSuppressReason()
    {
        if (_webAvailableClients <= 0) return "未检测到 B 站网页端运行，按键已放行";
        try
        {
            IntPtr foregroundHwnd = GetForegroundWindow();
            string foregroundTitle = GetWindowTitle(foregroundHwnd);
            bool pipWindow = IsPictureInPictureWindow(foregroundHwnd, foregroundTitle);
            return GetHotkeySuppressReason(foregroundTitle, pipWindow, _clientRunning, true);
        }
        catch
        {
            return null;
        }
    }

    private void LogIgnored(HotkeyDef def, string reason)
    {
        Event("[全局热键] " + FormatKeyDisplay(def.Key) + " -> " + ActionLabel(def.Action) + " | 已忽略：" + reason);
    }

    private void HandleHotkey(HotkeyDef def)
    {
        IntPtr foregroundHwnd = GetForegroundWindow();
        string foregroundTitle = GetWindowTitle(foregroundHwnd);
        bool pipWindow = IsPictureInPictureWindow(foregroundHwnd, foregroundTitle);

        // 未检测到 B 站网页端运行、打开 B 站客户端、当前焦点在 B 站网页、或当前焦点在画中画小窗时，
        // 忽略全局热键（不发送动作，按键由当前前台窗口正常接收）。
        string suppressReason = GetHotkeySuppressReason(foregroundTitle, pipWindow, IsBilibiliClientRunning(), _webAvailableClients > 0);
        if (suppressReason != null)
        {
            LogIgnored(def, suppressReason);
            return;
        }

        int count = BroadcastAction(def.Action);
        string suffix;
        if (count > 0)
        {
            suffix = "已发送给扩展（" + count + " 个连接）";
        }
        else
        {
            suffix = "扩展未连接：请确认 Edge 中已启用扩展并打开 B 站视频页";
        }
        Event("[全局热键] " + FormatKeyDisplay(def.Key) + " -> " + ActionLabel(def.Action) + " | " + suffix);
    }

    // 返回放行/忽略原因；返回 null 表示可以执行全局热键
    private static string GetHotkeySuppressReason(string foregroundTitle, bool pipWindow, bool clientRunning, bool webAvailable)
    {
        try
        {
            if (!webAvailable) return "未检测到 B 站网页端运行，按键已放行";
            if (clientRunning) return "检测到 B 站客户端正在运行";
            if (pipWindow) return "当前焦点在画中画小窗";
            if (IsBilibiliWebTitle(foregroundTitle)) return "当前焦点在 B 站网页";
        }
        catch
        {
            // 检测失败时不影响正常使用
        }
        return null;
    }

    private static bool IsBilibiliClientRunning()
    {
        return HasRunningProcess("哔哩哔哩") || HasRunningProcess("bilibili");
    }

    private static bool HasRunningProcess(string name)
    {
        Process[] processes = null;
        try
        {
            processes = Process.GetProcessesByName(name);
            return processes != null && processes.Length > 0;
        }
        catch
        {
            return false;
        }
        finally
        {
            if (processes != null)
            {
                foreach (Process process in processes)
                {
                    try { process.Dispose(); } catch { }
                }
            }
        }
    }

    private static string GetForegroundWindowTitle()
    {
        return GetWindowTitle(GetForegroundWindow());
    }

    private static string GetWindowTitle(IntPtr hwnd)
    {
        try
        {
            if (hwnd == IntPtr.Zero) return string.Empty;
            int length = GetWindowTextLength(hwnd);
            if (length <= 0) return string.Empty;
            StringBuilder builder = new StringBuilder(length + 1);
            GetWindowText(hwnd, builder, builder.Capacity);
            return builder.ToString();
        }
        catch
        {
            return string.Empty;
        }
    }

    private static bool IsBilibiliWebTitle(string title)
    {
        if (string.IsNullOrEmpty(title)) return false;
        return title.IndexOf("哔哩哔哩", StringComparison.OrdinalIgnoreCase) >= 0 ||
               title.IndexOf("bilibili", StringComparison.OrdinalIgnoreCase) >= 0;
    }

    private static bool IsPictureInPictureWindow(IntPtr hwnd, string title)
    {
        if (!string.IsNullOrEmpty(title))
        {
            string normalized = title.Trim().ToLowerInvariant();
            if (normalized == "画中画" ||
                normalized == "picture in picture" ||
                normalized == "picture-in-picture" ||
                normalized == "picture in picture mode" ||
                normalized == "ピクチャー イン ピクチャー")
            {
                return true;
            }
        }

        // B 站新版网页画中画（Document PiP）：小窗的 Win32 标题沿用视频页标题（包含“哔哩哔哩/bilibili”），
        // 不能只靠标题判断；它始终置顶且没有最小化/最大化按钮，而普通 Edge 主窗口带最小化/最大化按钮。
        if (!IsBilibiliWebTitle(title)) return false;
        try
        {
            if (hwnd == IntPtr.Zero) return false;
            long style = GetWindowLongPtr(hwnd, GWL_STYLE).ToInt64();
            long exStyle = GetWindowLongPtr(hwnd, GWL_EXSTYLE).ToInt64();
            bool topmost = (exStyle & WS_EX_TOPMOST) != 0;
            bool hasMinMax = (style & (WS_MINIMIZEBOX | WS_MAXIMIZEBOX)) != 0;
            bool sizable = (style & WS_THICKFRAME) != 0;
            return topmost && !hasMinMax && sizable;
        }
        catch
        {
            return false;
        }
    }

    private int BroadcastAction(string action)
    {
        StringBuilder builder = new StringBuilder();
        builder.Append("{\"type\":\"action\",\"action\":\"").Append(action).Append("\"}");
        return Broadcast(builder.ToString());
    }

    // 根据当前扩展连接上报的网页状态更新“是否有可操作的 B 站视频网页”。
    private void UpdateWebClientAvailability()
    {
        bool before = _webAvailableClients > 0;
        int webCount = 0;
        lock (_clientsLock)
        {
            foreach (ClientConn c in _clients)
            {
                if (c.Alive && c.WebAvailable) webCount++;
            }
            _webAvailableClients = webCount;
        }
        bool after = webCount > 0;
        if (before != after)
        {
            if (after) Event("检测到 B 站网页端运行：全局热键已启用");
            else Event("未检测到 B 站网页端运行：全局热键已放行");
            try
            {
                uint tid = _hotkeyThreadId;
                if (tid != 0) PostThreadMessage(tid, WM_APP_WEB_STATUS, IntPtr.Zero, IntPtr.Zero);
            }
            catch { }
        }
    }

    // ---------------- 热键解析 ----------------
    private static bool IsPlusLogicalKey(string key)
    {
        string trimmed = key.Trim();
        return trimmed == "+" || trimmed == "＋" ||
               string.Equals(trimmed, "Plus", StringComparison.OrdinalIgnoreCase) ||
               string.Equals(trimmed, "PlusKey", StringComparison.OrdinalIgnoreCase);
    }

    private static bool IsMinusLogicalKey(string key)
    {
        string trimmed = key.Trim();
        return trimmed == "-" || trimmed == "－" ||
               string.Equals(trimmed, "Minus", StringComparison.OrdinalIgnoreCase) ||
               string.Equals(trimmed, "MinusKey", StringComparison.OrdinalIgnoreCase);
    }

    private static bool TryGetMouseButton(string key, out int button)
    {
        button = 0;
        string compact = key.Trim().ToLowerInvariant().Replace(" ", "").Replace("_", "");
        if (compact == "mousex1" || compact == "xbutton1" || compact == "mouse4" ||
            compact == "mouseback" || compact == "mouseside1" || compact == "side1")
        {
            button = 1;
            return true;
        }
        if (compact == "mousex2" || compact == "xbutton2" || compact == "mouse5" ||
            compact == "mouseforward" || compact == "mouseside2" || compact == "side2")
        {
            button = 2;
            return true;
        }
        return false;
    }

    private static List<TriggerSpec> ParseTriggers(string text)
    {
        if (string.IsNullOrEmpty(text)) return null;
        string trimmed = text.Trim();
        if (trimmed.Length == 0) return null;

        List<TriggerSpec> triggers = new List<TriggerSpec>();

        if (IsPlusLogicalKey(trimmed))
        {
            TriggerSpec plus = new TriggerSpec();
            plus.KeyHookKind = 1;
            triggers.Add(plus);
            return triggers;
        }
        if (IsMinusLogicalKey(trimmed))
        {
            TriggerSpec minus = new TriggerSpec();
            minus.KeyHookKind = 2;
            triggers.Add(minus);
            return triggers;
        }

        int mouseButton;
        if (TryGetMouseButton(trimmed, out mouseButton))
        {
            TriggerSpec mouse = new TriggerSpec();
            mouse.MouseButton = mouseButton;
            triggers.Add(mouse);
            return triggers;
        }

        uint mods;
        uint vk;
        if (!TryParseHotkey(trimmed, out mods, out vk)) return null;
        TriggerSpec keyboard = new TriggerSpec();
        keyboard.Mods = mods;
        keyboard.Vk = vk;
        triggers.Add(keyboard);
        return triggers;
    }

    private static string TriggerSignature(TriggerSpec trig)
    {
        if (trig.MouseButton != 0) return "mouse:" + trig.MouseButton;
        if (trig.KeyHookKind == 1) return "key:plus";
        if (trig.KeyHookKind == 2) return "key:minus";
        return "kbd:" + trig.Mods + ":" + trig.Vk;
    }

    private static Dictionary<string, uint> BuildKeyMap()
    {
        Dictionary<string, uint> map = new Dictionary<string, uint>(StringComparer.OrdinalIgnoreCase);
        map["Space"] = 0x20;
        map["Enter"] = 0x0D;
        map["Return"] = 0x0D;
        map["Tab"] = 0x09;
        map["Esc"] = 0x1B;
        map["Escape"] = 0x1B;
        map["Backspace"] = 0x08;
        map["Delete"] = 0x2E;
        map["Del"] = 0x2E;
        map["Insert"] = 0x2D;
        map["Ins"] = 0x2D;
        map["Home"] = 0x24;
        map["End"] = 0x23;
        map["PageUp"] = 0x21;
        map["PgUp"] = 0x21;
        map["PageDown"] = 0x22;
        map["PgDn"] = 0x22;
        map["Left"] = 0x25;
        map["ArrowLeft"] = 0x25;
        map["Up"] = 0x26;
        map["ArrowUp"] = 0x26;
        map["Right"] = 0x27;
        map["ArrowRight"] = 0x27;
        map["Down"] = 0x28;
        map["ArrowDown"] = 0x28;
        map["Comma"] = 0xBC;
        map["Period"] = 0xBE;
        map["Slash"] = 0xBF;
        map["Semicolon"] = 0xBA;
        map["Quote"] = 0xDE;
        map["BracketLeft"] = 0xDB;
        map["BracketRight"] = 0xDD;
        map["Backslash"] = 0xDC;
        map["Minus"] = 0xBD;
        map["Equal"] = 0xBB;
        map["Backquote"] = 0xC0;
        map["NumpadMultiply"] = 0x6A;
        map["NumpadAdd"] = 0x6B;
        map["NumpadSubtract"] = 0x6D;
        map["NumpadDecimal"] = 0x6E;
        map["NumpadDivide"] = 0x6F;
        map["MediaPlayPause"] = 0xB3;
        map["MediaNextTrack"] = 0xB0;
        map["MediaPrevTrack"] = 0xB1;
        map["MediaStop"] = 0xB2;
        for (int i = 1; i <= 24; i++)
        {
            map["F" + i] = (uint)(0x70 + i - 1);
        }
        for (int i = 0; i <= 9; i++)
        {
            map["Numpad" + i] = (uint)(0x60 + i);
        }
        return map;
    }

    private static bool TryParseHotkey(string text, out uint mods, out uint vk)
    {
        mods = 0;
        vk = 0;
        if (string.IsNullOrEmpty(text)) return false;

        string[] parts = text.Split('+');
        if (parts.Length == 0) return false;

        for (int i = 0; i < parts.Length - 1; i++)
        {
            string m = parts[i].Trim().ToUpperInvariant();
            if (m == "ALT") mods |= MOD_ALT;
            else if (m == "CTRL" || m == "CONTROL") mods |= MOD_CONTROL;
            else if (m == "SHIFT") mods |= MOD_SHIFT;
            else if (m == "WIN" || m == "WINDOWS" || m == "META" || m == "CMD") mods |= MOD_WIN;
            else return false;
        }

        string keyPart = parts[parts.Length - 1].Trim();
        if (keyPart.Length == 0) return false;

        uint code;
        if (!KeyMap.TryGetValue(keyPart, out code))
        {
            if (keyPart.Length == 1)
            {
                char ch = char.ToUpperInvariant(keyPart[0]);
                if ((ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9'))
                {
                    code = (uint)ch;
                }
                else
                {
                    return false;
                }
            }
            else
            {
                return false;
            }
        }

        // 为防止误劫持普通按键（比如空格、方向键），除 F1-F24 外必须带至少一个修饰键
        bool isFunctionKey = code >= 0x70 && code <= 0x87;
        if (mods == 0 && !isFunctionKey) return false;

        vk = code;
        return true;
    }

    private static string LocalKeyName(string name)
    {
        string u = name.ToUpperInvariant();
        if (u == "SPACE") return "空格";
        if (u == "LEFT" || u == "ARROWLEFT") return "←";
        if (u == "RIGHT" || u == "ARROWRIGHT") return "→";
        if (u == "UP" || u == "ARROWUP") return "↑";
        if (u == "DOWN" || u == "ARROWDOWN") return "↓";
        if (u == "COMMA") return ",";
        if (u == "PERIOD") return ".";
        if (u == "MINUS") return "-";
        if (u == "PLUS") return "＋";
        if (u == "EQUAL") return "=";
        if (u == "ALT") return "Alt";
        if (u == "CTRL" || u == "CONTROL") return "Ctrl";
        if (u == "SHIFT") return "Shift";
        if (u == "WIN" || u == "WINDOWS" || u == "META" || u == "CMD") return "Win";
        if (u == "ENTER" || u == "RETURN") return "回车";
        if (u == "ESC" || u == "ESCAPE") return "Esc";
        if (name.Length == 1) return name.ToUpperInvariant();
        return char.ToUpperInvariant(name[0]) + name.Substring(1).ToLowerInvariant();
    }

    private static string FormatKeyDisplay(string key)
    {
        if (string.IsNullOrEmpty(key)) return string.Empty;
        string trimmed = key.Trim();
        if (IsPlusLogicalKey(trimmed)) return "＋";
        if (IsMinusLogicalKey(trimmed)) return "-";
        int mouseButton;
        if (TryGetMouseButton(trimmed, out mouseButton)) return "鼠标侧键 " + mouseButton;

        string[] parts = trimmed.Split('+');
        for (int i = 0; i < parts.Length; i++)
        {
            parts[i] = LocalKeyName(parts[i].Trim());
        }
        return string.Join(" + ", parts);
    }

    private static string KeyBindingNote(string key)
    {
        string trimmed = key.Trim();
        if (IsPlusLogicalKey(trimmed)) return "（主键盘 Shift+= / 小键盘 +）";
        if (IsMinusLogicalKey(trimmed)) return "（主键盘 - / 小键盘 -）";
        return string.Empty;
    }

    // ---------------- 动作定义 ----------------
    private static bool IsKnownAction(string action)
    {
        switch (action)
        {
            case "togglePlay":
            case "seekBack":
            case "seekForward":
            case "toggleDanmaku":
                return true;
        }
        return false;
    }

    private static string ActionLabel(string action)
    {
        switch (action)
        {
            case "togglePlay": return "播放 / 暂停";
            case "seekBack": return "后退 5 秒";
            case "seekForward": return "前进 5 秒";
            case "toggleDanmaku": return "弹幕 开 / 关";
        }
        return action;
    }

    // ---------------- 扩展消息与 JSON 处理 ----------------
    private static string BuildOkResponse(string requestId, Dictionary<string, string> bindings)
    {
        return "{\"type\":\"response\",\"requestId\":" + JsonEscape(requestId) +
               ",\"ok\":true,\"bindings\":" + SerializeStringMap(bindings) + "}";
    }

    private static string BuildErrorResponse(string requestId, string error)
    {
        return "{\"type\":\"response\",\"requestId\":" + JsonEscape(requestId) +
               ",\"ok\":false,\"error\":" + JsonEscape(error) + "}";
    }

    private static string BuildLogsResponse(string requestId, int limit)
    {
        List<LogEntry> copy = new List<LogEntry>();
        lock (_logLock)
        {
            int take = Math.Max(1, limit);
            int start = Math.Max(0, _logEntries.Count - take);
            for (int i = start; i < _logEntries.Count; i++) copy.Add(_logEntries[i]);
        }
        StringBuilder sb = new StringBuilder();
        sb.Append("{\"type\":\"response\",\"requestId\":").Append(JsonEscape(requestId))
          .Append(",\"ok\":true,\"logs\":[");
        for (int i = 0; i < copy.Count; i++)
        {
            if (i > 0) sb.Append(",");
            sb.Append("{\"t\":").Append(copy[i].T.ToString(CultureInfo.InvariantCulture))
              .Append(",\"text\":").Append(JsonEscape(copy[i].Text)).Append("}");
        }
        sb.Append("]}");
        return sb.ToString();
    }

    private static string SerializeStringMap(Dictionary<string, string> map)
    {
        StringBuilder sb = new StringBuilder();
        sb.Append("{");
        bool first = true;
        foreach (KeyValuePair<string, string> pair in map)
        {
            if (!first) sb.Append(",");
            first = false;
            sb.Append(JsonEscape(pair.Key)).Append(":").Append(JsonEscape(pair.Value));
        }
        sb.Append("}");
        return sb.ToString();
    }

    private static string JsonEscape(string value)
    {
        if (value == null) return "null";
        StringBuilder sb = new StringBuilder("\"");
        foreach (char c in value)
        {
            switch (c)
            {
                case '"': sb.Append("\\\""); break;
                case '\\': sb.Append("\\\\"); break;
                case '\b': sb.Append("\\b"); break;
                case '\f': sb.Append("\\f"); break;
                case '\n': sb.Append("\\n"); break;
                case '\r': sb.Append("\\r"); break;
                case '\t': sb.Append("\\t"); break;
                default:
                    if (c < 0x20) sb.Append("\\u").Append(((int)c).ToString("x4", CultureInfo.InvariantCulture));
                    else sb.Append(c);
                    break;
            }
        }
        sb.Append("\"");
        return sb.ToString();
    }

    private static string GetJsonString(Dictionary<string, object> msg, string key)
    {
        object value;
        if (msg != null && msg.TryGetValue(key, out value) && value is string) return (string)value;
        return "";
    }

    private static bool GetJsonBool(Dictionary<string, object> msg, string key)
    {
        object value;
        if (msg != null && msg.TryGetValue(key, out value) && value is bool) return (bool)value;
        return false;
    }

    private static object JsonParse(string text)
    {
        if (text == null) throw new FormatException("JSON 为空");
        JsonParser parser = new JsonParser(text);
        object value = parser.ParseValue();
        parser.SkipWhitespace();
        if (!parser.End) throw new FormatException("JSON 末尾有多余内容");
        return value;
    }

    private class JsonParser
    {
        private readonly string _s;
        private int _i;

        public JsonParser(string s)
        {
            _s = s;
            _i = 0;
        }

        public bool End
        {
            get { return _i >= _s.Length; }
        }

        public void SkipWhitespace()
        {
            while (_i < _s.Length && char.IsWhiteSpace(_s[_i])) _i++;
        }

        public object ParseValue()
        {
            SkipWhitespace();
            if (_i >= _s.Length) throw new FormatException("JSON 意外结束");
            char c = _s[_i];
            if (c == '{') return ParseObject();
            if (c == '[') return ParseArray();
            if (c == '"') return ParseString();
            if (c == 't') { Expect("true"); return true; }
            if (c == 'f') { Expect("false"); return false; }
            if (c == 'n') { Expect("null"); return null; }
            if (c == '-' || (c >= '0' && c <= '9')) return ParseNumber();
            throw new FormatException("JSON 非法字符");
        }

        private void Expect(string word)
        {
            if (_i + word.Length > _s.Length ||
                string.CompareOrdinal(_s, _i, word, 0, word.Length) != 0)
            {
                throw new FormatException("JSON 无效字面量");
            }
            _i += word.Length;
        }

        private Dictionary<string, object> ParseObject()
        {
            _i++;
            Dictionary<string, object> result = new Dictionary<string, object>();
            SkipWhitespace();
            if (_i < _s.Length && _s[_i] == '}')
            {
                _i++;
                return result;
            }
            while (true)
            {
                SkipWhitespace();
                if (_i >= _s.Length || _s[_i] != '"') throw new FormatException("JSON 键格式错误");
                string key = ParseString();
                SkipWhitespace();
                if (_i >= _s.Length || _s[_i] != ':') throw new FormatException("JSON 缺少冒号");
                _i++;
                result[key] = ParseValue();
                SkipWhitespace();
                if (_i >= _s.Length) throw new FormatException("JSON 对象未结束");
                if (_s[_i] == ',')
                {
                    _i++;
                    continue;
                }
                if (_s[_i] == '}')
                {
                    _i++;
                    return result;
                }
                throw new FormatException("JSON 对象格式错误");
            }
        }

        private List<object> ParseArray()
        {
            _i++;
            List<object> result = new List<object>();
            SkipWhitespace();
            if (_i < _s.Length && _s[_i] == ']')
            {
                _i++;
                return result;
            }
            while (true)
            {
                result.Add(ParseValue());
                SkipWhitespace();
                if (_i >= _s.Length) throw new FormatException("JSON 数组未结束");
                if (_s[_i] == ',')
                {
                    _i++;
                    continue;
                }
                if (_s[_i] == ']')
                {
                    _i++;
                    return result;
                }
                throw new FormatException("JSON 数组格式错误");
            }
        }

        private string ParseString()
        {
            if (_i >= _s.Length || _s[_i] != '"') throw new FormatException("JSON 字符串格式错误");
            _i++;
            StringBuilder sb = new StringBuilder();
            while (_i < _s.Length)
            {
                char c = _s[_i++];
                if (c == '"') return sb.ToString();
                if (c == '\\')
                {
                    if (_i >= _s.Length) throw new FormatException("JSON 转义未结束");
                    char escape = _s[_i++];
                    switch (escape)
                    {
                        case '"': sb.Append('"'); break;
                        case '\\': sb.Append('\\'); break;
                        case '/': sb.Append('/'); break;
                        case 'b': sb.Append('\b'); break;
                        case 'f': sb.Append('\f'); break;
                        case 'n': sb.Append('\n'); break;
                        case 'r': sb.Append('\r'); break;
                        case 't': sb.Append('\t'); break;
                        case 'u':
                            if (_i + 4 > _s.Length) throw new FormatException("JSON Unicode 转义错误");
                            string hex = _s.Substring(_i, 4);
                            _i += 4;
                            int code;
                            if (!int.TryParse(hex, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out code))
                            {
                                throw new FormatException("JSON Unicode 转义错误");
                            }
                            sb.Append((char)code);
                            break;
                        default:
                            throw new FormatException("JSON 转义字符错误");
                    }
                }
                else
                {
                    sb.Append(c);
                }
            }
            throw new FormatException("JSON 字符串未结束");
        }

        private object ParseNumber()
        {
            int start = _i;
            if (_s[_i] == '-') _i++;
            while (_i < _s.Length && _s[_i] >= '0' && _s[_i] <= '9') _i++;
            if (_i < _s.Length && _s[_i] == '.')
            {
                _i++;
                while (_i < _s.Length && _s[_i] >= '0' && _s[_i] <= '9') _i++;
            }
            if (_i < _s.Length && (_s[_i] == 'e' || _s[_i] == 'E'))
            {
                _i++;
                if (_i < _s.Length && (_s[_i] == '+' || _s[_i] == '-')) _i++;
                while (_i < _s.Length && _s[_i] >= '0' && _s[_i] <= '9') _i++;
            }
            double value;
            if (!double.TryParse(_s.Substring(start, _i - start), NumberStyles.Float, CultureInfo.InvariantCulture, out value))
            {
                throw new FormatException("JSON 数字格式错误");
            }
            return value;
        }
    }

    private static bool TryValidateBindings(Dictionary<string, object> raw, out Dictionary<string, string> normalized, out string error)
    {
        normalized = new Dictionary<string, string>();
        error = null;
        if (raw == null)
        {
            error = "缺少 bindings 字段";
            return false;
        }
        foreach (string name in raw.Keys)
        {
            if (!IsKnownAction(name))
            {
                error = "包含未知动作：" + name;
                return false;
            }
        }

        HashSet<string> used = new HashSet<string>();
        foreach (string action in KnownActions)
        {
            if (!raw.ContainsKey(action))
            {
                error = "缺少热键设置：" + ActionLabel(action);
                return false;
            }
            string value = raw[action] as string;
            if (value == null)
            {
                error = "热键格式错误：" + ActionLabel(action);
                return false;
            }
            string key = value.Trim();
            List<TriggerSpec> triggers = ParseTriggers(key);
            if (triggers == null || triggers.Count == 0)
            {
                error = "无法识别热键：" + key;
                return false;
            }
            foreach (TriggerSpec trig in triggers)
            {
                string signature = TriggerSignature(trig);
                if (!used.Add(signature))
                {
                    error = "热键「" + FormatKeyDisplay(key) + "」重复绑定给了多个功能";
                    return false;
                }
            }
            normalized[action] = CanonicalKey(key);
        }
        return true;
    }

    private void HandleSetHotkeysRequest(ClientConn conn, string requestId, Dictionary<string, object> msg)
    {
        object rawObj;
        Dictionary<string, object> raw = msg.TryGetValue("bindings", out rawObj)
            ? rawObj as Dictionary<string, object>
            : null;
        Dictionary<string, string> normalized;
        string error;
        if (!TryValidateBindings(raw, out normalized, out error))
        {
            Event("[全局热键] 修改被拒绝：" + error);
            TrySend(conn, BuildErrorResponse(requestId, error));
            return;
        }

        _hotkeysReady.WaitOne(3000);
        lock (_reloadGate)
        {
            uint threadId = _hotkeyThreadId;
            if (threadId == 0)
            {
                TrySend(conn, BuildErrorResponse(requestId, "热键服务尚未就绪，请稍后重试"));
                return;
            }

            ReloadRequest req = new ReloadRequest();
            req.Specs = BuildSpecs(normalized);
            req.Bindings = normalized;
            lock (_reloadLock)
            {
                _pendingReload = req;
            }

            if (!PostThreadMessage(threadId, WM_APP_RELOAD_HOTKEYS, IntPtr.Zero, IntPtr.Zero))
            {
                lock (_reloadLock)
                {
                    if (object.ReferenceEquals(_pendingReload, req)) _pendingReload = null;
                }
                TrySend(conn, BuildErrorResponse(requestId, "无法通知热键线程，请重启桥接程序"));
                return;
            }

            if (!req.Done.WaitOne(4500))
            {
                TrySend(conn, BuildErrorResponse(requestId, "应用新热键超时，请重试"));
                return;
            }

            if (req.Ok)
            {
                TrySend(conn, BuildOkResponse(requestId, GetActiveBindingsSnapshot()));
            }
            else
            {
                TrySend(conn, BuildErrorResponse(requestId, string.IsNullOrEmpty(req.Error) ? "应用新热键失败" : req.Error));
            }
        }
    }

    private void HandleClientMessage(ClientConn conn, string text)
    {
        Dictionary<string, object> msg = null;
        try
        {
            msg = JsonParse(text) as Dictionary<string, object>;
        }
        catch
        {
            return;
        }
        if (msg == null) return;

        string type = GetJsonString(msg, "type");
        if (type.Length == 0) return;
        if (type == "hello" || type == "ping" || type == "pong") return;

        // 扩展上报当前是否至少有一个可操作的 B 站视频网页；没有时所有热键放行。
        if (type == "browser_status")
        {
            bool available = GetJsonBool(msg, "available");
            if (conn.WebAvailable != available)
            {
                conn.WebAvailable = available;
                UpdateWebClientAvailability();
            }
            return;
        }

        string requestId = GetJsonString(msg, "requestId");
        if (type == "get_hotkeys")
        {
            if (requestId.Length == 0) return;
            TrySend(conn, BuildOkResponse(requestId, GetActiveBindingsSnapshot()));
            return;
        }
        if (type == "set_hotkeys")
        {
            if (requestId.Length == 0) return;
            HandleSetHotkeysRequest(conn, requestId, msg);
            return;
        }
        if (type == "get_logs")
        {
            if (requestId.Length == 0) return;
            TrySend(conn, BuildLogsResponse(requestId, 200));
            return;
        }
        if (requestId.Length > 0)
        {
            TrySend(conn, BuildErrorResponse(requestId, "未知请求：" + type));
        }
    }

    // ---------------- WebSocket 服务端 ----------------
    private void AcceptLoop()
    {
        while (_running)
        {
            TcpClient client = null;
            try
            {
                client = _listener.AcceptTcpClient();
            }
            catch (Exception)
            {
                if (!_running) break;
                Thread.Sleep(50);
                continue;
            }
            TcpClient captured = client;
            Thread t = new Thread(delegate() { HandleClient(captured); });
            t.IsBackground = true;
            t.Start();
        }
    }

    private void HandleClient(TcpClient client)
    {
        ClientConn conn = null;
        try
        {
            client.NoDelay = true;
            client.ReceiveTimeout = 10000;
            client.SendTimeout = 5000;

            NetworkStream stream = client.GetStream();
            string remote = "";
            try { remote = client.Client.RemoteEndPoint.ToString(); } catch { }

            string headerText = ReadHttpHeader(stream);
            if (headerText == null)
            {
                try { client.Close(); } catch { }
                return;
            }

            string key = ExtractHeader(headerText, "Sec-WebSocket-Key");
            string upgrade = ExtractHeader(headerText, "Upgrade");
            if (key == null || upgrade == null || upgrade.ToLowerInvariant() != "websocket")
            {
                SendHttpStatus(stream);
                try { client.Close(); } catch { }
                return;
            }

            // 只接受扩展（chrome-extension://）和本机无 Origin 的调试客户端，
            // 拒绝普通网页发起的 WebSocket 连接
            string origin = ExtractHeader(headerText, "Origin");
            if (origin != null && origin.Length > 0 &&
                !origin.StartsWith("chrome-extension://", StringComparison.OrdinalIgnoreCase))
            {
                SendHttpStatus(stream);
                try { client.Close(); } catch { }
                return;
            }

            string accept = ComputeAccept(key);
            string response = "HTTP/1.1 101 Switching Protocols\r\n" +
                              "Upgrade: websocket\r\n" +
                              "Connection: Upgrade\r\n" +
                              "Sec-WebSocket-Accept: " + accept + "\r\n\r\n";
            byte[] respBytes = Encoding.ASCII.GetBytes(response);
            stream.Write(respBytes, 0, respBytes.Length);
            stream.Flush();

            // 握手完成后取消读取超时：扩展通常只会在连接时发一条 hello，
            // 之后是服务端单向推送动作和心跳；若不取消 10 秒读取超时会把正常连接误判断开。
            client.ReceiveTimeout = 0;

            conn = new ClientConn();
            conn.Tcp = client;
            conn.Stream = stream;
            conn.Remote = remote;
            int count;
            lock (_clientsLock)
            {
                _clients.Add(conn);
                count = _clients.Count;
            }
            Event("Edge 扩展已连接（当前连接数：" + count + "）" +
                  (remote.Length > 0 ? "，来源 " + remote : ""));
            TrySend(conn, "{\"type\":\"hello\",\"server\":\"bilibili-lite-bridge\",\"version\":6,\"bindings\":" +
                          SerializeStringMap(GetActiveBindingsSnapshot()) + "}");

            FrameReader reader = new FrameReader(stream);
            while (_running && conn.Alive)
            {
                int opcode;
                byte[] payload = reader.ReadFrame(out opcode);
                if (payload == null) break;
                if (opcode == 0x8) break;                       // close
                if (opcode == 0x9)                              // ping
                {
                    try { SendFrame(conn, 0xA, payload); } catch { break; }
                }
                else if (opcode == 0x1)
                {
                    // 扩展发来的文本消息：hello、get_hotkeys、set_hotkeys 等
                    try { HandleClientMessage(conn, Encoding.UTF8.GetString(payload)); }
                    catch (Exception ex) { Event("处理扩展消息出错：" + ex.Message); }
                }
                // 0xA pong 无需处理
            }
        }
        catch (Exception)
        {
        }
        finally
        {
            if (conn != null)
            {
                conn.Alive = false;
                conn.WebAvailable = false;
                int count;
                lock (_clientsLock)
                {
                    _clients.Remove(conn);
                    count = _clients.Count;
                }
                UpdateWebClientAvailability();
                try { conn.Tcp.Close(); } catch { }
                Event("Edge 扩展已断开（当前连接数：" + count + "）");
            }
            else
            {
                try { client.Close(); } catch { }
            }
        }
    }

    private static string ReadHttpHeader(NetworkStream stream)
    {
        MemoryStream ms = new MemoryStream();
        byte[] one = new byte[1];
        byte[] end = new byte[] { 13, 10, 13, 10 };
        int matched = 0;
        while (ms.Length < 16384)
        {
            int n;
            try { n = stream.Read(one, 0, 1); } catch { return null; }
            if (n <= 0) return null;
            ms.WriteByte(one[0]);
            if (one[0] == end[matched]) matched++;
            else if (one[0] == 13) matched = 1;
            else matched = 0;
            if (matched == 4)
            {
                byte[] all = ms.ToArray();
                return Encoding.ASCII.GetString(all, 0, all.Length - 4);
            }
        }
        return null;
    }

    private static string ExtractHeader(string text, string name)
    {
        string[] lines = text.Split(new string[] { "\r\n" }, StringSplitOptions.None);
        for (int i = 1; i < lines.Length; i++)
        {
            int colon = lines[i].IndexOf(':');
            if (colon <= 0) continue;
            string key = lines[i].Substring(0, colon).Trim();
            if (string.Equals(key, name, StringComparison.OrdinalIgnoreCase))
            {
                return lines[i].Substring(colon + 1).Trim();
            }
        }
        return null;
    }

    private static string ComputeAccept(string key)
    {
        const string guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
        using (SHA1 sha1 = SHA1.Create())
        {
            byte[] hash = sha1.ComputeHash(Encoding.ASCII.GetBytes(key + guid));
            return Convert.ToBase64String(hash);
        }
    }

    private void SendHttpStatus(NetworkStream stream)
    {
        int count;
        lock (_clientsLock) { count = _clients.Count; }
        string body = "{\"ok\":true,\"name\":\"bilibili-lite-bridge\",\"clients\":" +
                      count + ",\"hotkeys\":" + _logicalHotkeyCount +
                      ",\"webAvailable\":" + (_webAvailableClients > 0 ? "true" : "false") + "}";
        byte[] bodyBytes = Encoding.UTF8.GetBytes(body);
        string head = "HTTP/1.1 200 OK\r\n" +
                      "Content-Type: application/json; charset=utf-8\r\n" +
                      "Content-Length: " + bodyBytes.Length + "\r\n" +
                      "Connection: close\r\n\r\n";
        byte[] headBytes = Encoding.ASCII.GetBytes(head);
        try
        {
            stream.Write(headBytes, 0, headBytes.Length);
            stream.Write(bodyBytes, 0, bodyBytes.Length);
            stream.Flush();
        }
        catch { }
    }

    private void HeartbeatLoop()
    {
        while (_running)
        {
            Thread.Sleep(15000);
            if (!_running) break;
            long ts = (long)(DateTime.UtcNow - new DateTime(1970, 1, 1)).TotalSeconds;
            Broadcast("{\"type\":\"ping\",\"t\":" + ts + "}");
        }
    }

    private int Broadcast(string json)
    {
        byte[] payload = Encoding.UTF8.GetBytes(json);
        List<ClientConn> snapshot;
        lock (_clientsLock)
        {
            snapshot = new List<ClientConn>(_clients);
        }

        int sent = 0;
        List<ClientConn> dead = new List<ClientConn>();
        foreach (ClientConn c in snapshot)
        {
            try
            {
                SendFrame(c, 0x1, payload);
                sent++;
            }
            catch
            {
                c.Alive = false;
                dead.Add(c);
            }
        }
        if (dead.Count > 0)
        {
            lock (_clientsLock)
            {
                foreach (ClientConn d in dead) _clients.Remove(d);
            }
        }
        return sent;
    }

    private bool TrySend(ClientConn conn, string json)
    {
        try
        {
            SendFrame(conn, 0x1, Encoding.UTF8.GetBytes(json));
            return true;
        }
        catch
        {
            conn.Alive = false;
            return false;
        }
    }

    private void SendFrame(ClientConn conn, int opcode, byte[] payload)
    {
        if (payload == null) payload = new byte[0];
        int len = payload.Length;
        byte[] header;
        if (len < 126)
        {
            header = new byte[2];
            header[0] = (byte)(0x80 | opcode);
            header[1] = (byte)len;
        }
        else if (len < 65536)
        {
            header = new byte[4];
            header[0] = (byte)(0x80 | opcode);
            header[1] = 126;
            header[2] = (byte)((len >> 8) & 0xFF);
            header[3] = (byte)(len & 0xFF);
        }
        else
        {
            header = new byte[10];
            header[0] = (byte)(0x80 | opcode);
            header[1] = 127;
            long l = (long)len;
            for (int i = 0; i < 8; i++)
            {
                header[9 - i] = (byte)((l >> (8 * i)) & 0xFF);
            }
        }

        byte[] packet = new byte[header.Length + len];
        Buffer.BlockCopy(header, 0, packet, 0, header.Length);
        if (len > 0) Buffer.BlockCopy(payload, 0, packet, header.Length, len);

        lock (conn.SendLock)
        {
            conn.Stream.Write(packet, 0, packet.Length);
            conn.Stream.Flush();
        }
    }

    private class FrameReader
    {
        private readonly NetworkStream _stream;

        public FrameReader(NetworkStream stream)
        {
            _stream = stream;
        }

        private bool ReadExact(byte[] buf, int count)
        {
            int offset = 0;
            while (offset < count)
            {
                int n;
                try { n = _stream.Read(buf, offset, count - offset); } catch { return false; }
                if (n <= 0) return false;
                offset += n;
            }
            return true;
        }

        public byte[] ReadFrame(out int opcode)
        {
            opcode = 0;
            byte[] head = new byte[2];
            if (!ReadExact(head, 2)) return null;
            opcode = head[0] & 0x0F;
            bool masked = (head[1] & 0x80) != 0;
            long len = head[1] & 0x7F;
            if (len == 126)
            {
                byte[] ext = new byte[2];
                if (!ReadExact(ext, 2)) return null;
                len = ((long)ext[0] << 8) | ext[1];
            }
            else if (len == 127)
            {
                byte[] ext = new byte[8];
                if (!ReadExact(ext, 8)) return null;
                len = 0;
                for (int i = 0; i < 8; i++) len = (len << 8) | ext[i];
            }
            if (len < 0 || len > 65536) return null;
            byte[] mask = new byte[4];
            if (masked && !ReadExact(mask, 4)) return null;
            byte[] payload = new byte[(int)len];
            if (len > 0 && !ReadExact(payload, (int)len)) return null;
            if (masked)
            {
                for (int i = 0; i < payload.Length; i++)
                {
                    payload[i] = (byte)(payload[i] ^ mask[i % 4]);
                }
            }
            return payload;
        }
    }
}
'@

Write-Host ''
Write-Host '正在启动 B站精简快捷键 · 全局热键桥接服务…' -ForegroundColor Cyan

try {
  Add-Type -TypeDefinition $csharpSource -Language CSharp
} catch {
  Write-BridgeStartupLog ('[错误] 桥接程序编译失败：' + $_.Exception.Message)
  Write-Host ''
  Write-Host '[错误] 桥接程序编译失败（需要 Windows PowerShell 5.1 或更高版本）。' -ForegroundColor Red
  Write-Host ('       ' + $_.Exception.Message) -ForegroundColor Red
  Write-Host ('       详情已写入：' + $LogPath)
  Write-Host ''
  exit 1
}

Write-Host ''
Write-Host '============================================================'
Write-Host '  B站精简快捷键 · 全局热键桥接服务'
Write-Host '------------------------------------------------------------'
Write-Host ('  本地 WebSocket：ws://127.0.0.1:' + $Port)
Write-Host '  只保留：播放/暂停、弹幕、后退/前进 5 秒。'
Write-Host '  自动忽略：B站客户端运行中，或当前焦点在 B 站网页 / 画中画小窗时。'
Write-Host '  后台运行：登录 Windows 后自动隐藏启动；手动运行本程序时会显示本窗口。'
Write-Host '  日志：打开 Edge 扩展弹窗点「查看日志」；启动错误记录在 bridge.log。'
Write-Host '  配置：在 Edge 扩展弹窗中点击热键即可直接修改并立即生效；'
Write-Host '        也可编辑同目录的 global_hotkeys.json 后重新运行本程序。'
Write-Host '  退出：在本窗口按 Ctrl+C；后台隐藏运行时请使用 stop_global_hotkeys.bat。'
Write-Host '============================================================'
Write-Host ''

$bridge = $null
try {
  $bridge = [BiliBridge]::new([int]$Port, [string]$ConfigPath, [string[]]$specs.ToArray(), [string]$LogPath)
} catch {
  Write-BridgeStartupLog ('[错误] 无法创建桥接对象：' + $_.Exception.Message)
  Write-Host ('[错误] 无法创建桥接对象：' + $_.Exception.Message) -ForegroundColor Red
  exit 1
}

if (-not $bridge.Start()) {
  Write-BridgeStartupLog '[错误] 桥接服务启动失败（端口被占用，或已有桥接在后台运行）。如需重启：先运行 stop_global_hotkeys.bat。'
  Write-Host ''
  Write-Host '[错误] 桥接服务启动失败。若已在后台隐藏运行，无需重复启动；如需重启，先运行同目录的 stop_global_hotkeys.bat。' -ForegroundColor Red
  exit 1
}

try {
  while ($true) {
    Start-Sleep -Milliseconds 500
  }
} finally {
  Write-Host ''
  Write-Host '正在停止服务…'
  try { $bridge.Stop() } catch { }
}