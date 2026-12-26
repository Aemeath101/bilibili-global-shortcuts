/*
 * B站精简快捷键 - 公共配置与工具函数
 * 只保留 4 个全局热键动作：播放 / 暂停、弹幕、后退 5 秒、前进 5 秒。
 * 页面内按键不再由本扩展处理，直接使用 B 站原生快捷键。
 */
(function (root) {
  'use strict';

  // 本机全局热键桥接程序（bridge/global_hotkeys.ps1）的固定 WebSocket 端口
  const BRIDGE_PORT = 52687;

  const ACTIONS = [
    { id: 'togglePlay', label: '播放 / 暂停', icon: '⏯', defaultKey: 'MouseX1' },
    { id: 'toggleDanmaku', label: '弹幕 开 / 关', icon: '💬', defaultKey: 'MouseX2' },
    { id: 'seekBack', label: '后退 5 秒', icon: '⏪', defaultKey: '-' },
    { id: 'seekForward', label: '前进 5 秒', icon: '⏩', defaultKey: '+' }
  ];

  const DEFAULT_BINDINGS = Object.freeze(ACTIONS.reduce(function (acc, action) {
    acc[action.id] = action.defaultKey;
    return acc;
  }, {}));

  const ACTION_BY_ID = Object.create(null);
  for (const action of ACTIONS) {
    ACTION_BY_ID[action.id] = action;
  }

  // 桥接程序支持的非组合键名（用于显示和录制转换）
  const CODE_TO_TOKEN = {
    Space: 'Space',
    Enter: 'Enter',
    NumpadEnter: 'Enter',
    Tab: 'Tab',
    Escape: 'Esc',
    Backspace: 'Backspace',
    Delete: 'Delete',
    Insert: 'Insert',
    Home: 'Home',
    End: 'End',
    PageUp: 'PageUp',
    PageDown: 'PageDown',
    ArrowLeft: 'Left',
    ArrowRight: 'Right',
    ArrowUp: 'Up',
    ArrowDown: 'Down',
    Comma: 'Comma',
    Period: 'Period',
    Slash: 'Slash',
    Semicolon: 'Semicolon',
    Quote: 'Quote',
    BracketLeft: 'BracketLeft',
    BracketRight: 'BracketRight',
    Backslash: 'Backslash',
    Minus: 'Minus',
    Equal: 'Equal',
    Backquote: 'Backquote',
    NumpadMultiply: 'NumpadMultiply',
    NumpadAdd: 'NumpadAdd',
    NumpadSubtract: 'NumpadSubtract',
    NumpadDecimal: 'NumpadDecimal',
    NumpadDivide: 'NumpadDivide',
    MediaPlayPause: 'MediaPlayPause',
    MediaStop: 'MediaStop',
    MediaTrackNext: 'MediaNextTrack',
    MediaTrackPrevious: 'MediaPrevTrack'
  };

  const KEY_LABELS = {
    space: '空格',
    enter: '回车',
    return: '回车',
    tab: 'Tab',
    esc: 'Esc',
    escape: 'Esc',
    backspace: '退格',
    delete: 'Delete',
    del: 'Delete',
    insert: 'Insert',
    ins: 'Insert',
    home: 'Home',
    end: 'End',
    pageup: 'PageUp',
    pgup: 'PageUp',
    pagedown: 'PageDown',
    pgdn: 'PageDown',
    left: '←',
    arrowleft: '←',
    right: '→',
    arrowright: '→',
    up: '↑',
    arrowup: '↑',
    down: '↓',
    arrowdown: '↓',
    comma: ',',
    period: '.',
    slash: '/',
    semicolon: ';',
    quote: "'",
    bracketleft: '[',
    bracketright: ']',
    backslash: '\\',
    minus: '-',
    equal: '=',
    backquote: '`',
    numpadmultiply: '小键盘 *',
    numpadadd: '小键盘 +',
    numpadsubtract: '小键盘 -',
    numpaddecimal: '小键盘 .',
    numpaddivide: '小键盘 /',
    mediaplaypause: '媒体播放/暂停',
    medianexttrack: '媒体下一曲',
    mediaprevtrack: '媒体上一曲',
    mediastop: '媒体停止'
  };

  function trimKey(value) {
    return typeof value === 'string' ? value.trim() : '';
  }

  function compactKey(value) {
    return trimKey(value).toLowerCase().replace(/\s+/g, '').replace(/_/g, '');
  }

  function logicalKeyLabel(key) {
    const trimmed = trimKey(key);
    const compact = compactKey(trimmed);
    if (trimmed === '+' || trimmed === '＋' || compact === 'plus' || compact === 'pluskey') return '＋';
    if (trimmed === '-' || trimmed === '－' || compact === 'minus' || compact === 'minuskey') return '-';
    if (['mousex1', 'xbutton1', 'mouse4', 'mouseback', 'mouseside1', 'side1'].indexOf(compact) >= 0) {
      return '鼠标侧键 1';
    }
    if (['mousex2', 'xbutton2', 'mouse5', 'mouseforward', 'mouseside2', 'side2'].indexOf(compact) >= 0) {
      return '鼠标侧键 2';
    }
    return '';
  }

  function formatKeyName(part) {
    const trimmed = trimKey(part);
    if (!trimmed) return '';
    const lower = trimmed.toLowerCase();
    if (Object.prototype.hasOwnProperty.call(KEY_LABELS, lower)) return KEY_LABELS[lower];
    if (/^f([1-9]|1[0-9]|2[0-4])$/i.test(trimmed)) return trimmed.toUpperCase();
    if (/^numpad[0-9]$/i.test(trimmed)) return '小键盘 ' + trimmed.slice(-1);
    if (/^[a-z0-9]$/i.test(trimmed)) return trimmed.toUpperCase();
    return trimmed;
  }

  function formatModifier(part) {
    const lower = trimKey(part).toLowerCase();
    if (lower === 'ctrl' || lower === 'control') return 'Ctrl';
    if (lower === 'alt') return 'Alt';
    if (lower === 'shift') return 'Shift';
    if (lower === 'win' || lower === 'windows' || lower === 'meta' || lower === 'cmd' || lower === 'command') {
      return 'Win';
    }
    return null;
  }

  function formatCombo(combo) {
    const trimmed = trimKey(combo);
    if (!trimmed) return '';
    const logical = logicalKeyLabel(trimmed);
    if (logical) return logical;

    const parts = trimmed.split('+').map(function (part) { return part.trim(); }).filter(Boolean);
    if (parts.length <= 1) return formatKeyName(parts[0] || trimmed);
    return parts.map(function (part, index) {
      if (index < parts.length - 1) {
        const mod = formatModifier(part);
        if (mod) return mod;
      }
      return formatKeyName(part);
    }).join(' + ');
  }

  function isFunctionToken(token) {
    return /^F([1-9]|1[0-9]|2[0-4])$/.test(token);
  }

  function resolveKeyToken(event) {
    const code = typeof event.code === 'string' ? event.code : '';
    const key = typeof event.key === 'string' ? event.key : '';

    if (Object.prototype.hasOwnProperty.call(CODE_TO_TOKEN, code)) return CODE_TO_TOKEN[code];
    if (/^Key[A-Z]$/.test(code)) return code.slice(3);
    if (/^Digit[0-9]$/.test(code)) return code.slice(5);
    if (/^F([1-9]|1[0-9]|2[0-4])$/.test(code)) return code;
    if (/^Numpad[0-9]$/.test(code)) return code;

    if (/^[a-zA-Z0-9]$/.test(key)) return key.toUpperCase();
    return null;
  }

  function normalizeKeyEvent(event) {
    if (!event || typeof event !== 'object') {
      return { ok: false, message: '无法识别这个按键，请重新按' };
    }

    const key = typeof event.key === 'string' ? event.key : '';
    const code = typeof event.code === 'string' ? event.code : '';
    const ctrl = Boolean(event.ctrlKey);
    const alt = Boolean(event.altKey);
    const shift = Boolean(event.shiftKey);
    const meta = Boolean(event.metaKey);

    if (['Control', 'Shift', 'Alt', 'Meta', 'AltGraph', 'CapsLock', 'NumLock', 'ScrollLock'].indexOf(key) >= 0) {
      return { ok: false, pending: true, message: '' };
    }
    if (key === 'Escape' || code === 'Escape') {
      return { ok: false, cancel: true, message: '' };
    }

    const hasCmdModifier = ctrl || alt || meta;

    // 单独按 - / + 时映射为桥接程序的独立符号热键（与原来保持一致：- 只后退、+ 只前进）
    if (!hasCmdModifier) {
      if (code === 'NumpadAdd') return { ok: true, key: '+' };
      if ((code === 'Equal' && shift) || key === '+') return { ok: true, key: '+' };
      if (code === 'NumpadSubtract') return { ok: true, key: '-' };
      if ((code === 'Minus' && !shift) || (key === '-' && !shift)) return { ok: true, key: '-' };
    }

    const token = resolveKeyToken(event);
    if (!token) {
      return { ok: false, message: '不支持这个按键，请按键盘组合键、F1–F24 或鼠标侧键' };
    }

    const mods = [];
    if (ctrl) mods.push('Ctrl');
    if (alt) mods.push('Alt');
    if (shift) mods.push('Shift');
    if (meta) mods.push('Win');

    if (mods.length === 0 && !isFunctionToken(token)) {
      return { ok: false, message: '普通按键需要搭配 Ctrl / Alt / Shift / Win，请重新按' };
    }
    if (mods.length === 0) return { ok: true, key: token };
    return { ok: true, key: mods.concat(token).join('+') };
  }

  function normalizeMouseButton(button) {
    if (button === 3) return 'MouseX1';
    if (button === 4) return 'MouseX2';
    return null;
  }

  function normalizeBindings(raw) {
    const result = {};
    const source = raw && typeof raw === 'object' ? raw : {};
    for (const action of ACTIONS) {
      const value = trimKey(source[action.id]);
      result[action.id] = value || action.defaultKey;
    }
    return result;
  }

  function sameBindings(a, b) {
    if (!a || !b) return false;
    for (const action of ACTIONS) {
      if (trimKey(a[action.id]) !== trimKey(b[action.id])) return false;
    }
    return true;
  }

  function isSupportedPath(pathname) {
    return /^\/(?:video|bangumi\/play|cheese\/play|medialist\/play|list)(?:\/|$)/.test(pathname || '');
  }

  function resolveSettings(stored) {
    const source = stored && typeof stored === 'object' ? stored : {};
    return { enabled: source.enabled !== false };
  }

  root.BILI_SHORTCUTS = Object.freeze({
    BRIDGE_PORT: BRIDGE_PORT,
    ACTIONS: ACTIONS,
    DEFAULT_BINDINGS: DEFAULT_BINDINGS,
    ACTION_BY_ID: ACTION_BY_ID,
    formatCombo: formatCombo,
    normalizeKeyEvent: normalizeKeyEvent,
    normalizeMouseButton: normalizeMouseButton,
    normalizeBindings: normalizeBindings,
    sameBindings: sameBindings,
    isSupportedPath: isSupportedPath,
    resolveSettings: resolveSettings
  });
})(typeof globalThis !== 'undefined' ? globalThis : self);