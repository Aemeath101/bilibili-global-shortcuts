/*
 * B站精简快捷键 - 扩展弹窗
 */
(function () {
  'use strict';

  const API = globalThis.BILI_SHORTCUTS;
  if (!API) return;

  const {
    ACTIONS,
    ACTION_BY_ID,
    DEFAULT_BINDINGS,
    formatCombo,
    normalizeBindings,
    normalizeKeyEvent,
    normalizeMouseButton,
    sameBindings,
    resolveSettings
  } = API;

  const enabledToggle = document.getElementById('enabledToggle');
  const statusCard = document.getElementById('statusCard');
  const statusTitle = document.getElementById('statusTitle');
  const statusDetail = document.getElementById('statusDetail');
  const bridgeCard = document.getElementById('bridgeCard');
  const bridgeTitle = document.getElementById('bridgeTitle');
  const bridgeDetail = document.getElementById('bridgeDetail');
  const shortcutList = document.getElementById('shortcutList');
  const resetHotkeys = document.getElementById('resetHotkeys');
  const hotkeyFeedback = document.getElementById('hotkeyFeedback');
  const versionEl = document.getElementById('versionText');
  const logBody = document.getElementById('logBody');
  const toggleLogs = document.getElementById('toggleLogs');
  const logMeta = document.getElementById('logMeta');
  const refreshLogsBtn = document.getElementById('refreshLogs');
  const copyLogsBtn = document.getElementById('copyLogs');
  const logList = document.getElementById('logList');

  let settings = resolveSettings(null);
  let statusSeq = 0;
  let bridgeTimer = 0;
  let bridgeChecked = false;

  let bindings = normalizeBindings(DEFAULT_BINDINGS);
  let bridgeConnected = false;
  let hotkeysLoaded = false;
  let captureActionId = null;
  let saving = false;
  let feedback = { text: '', kind: 'muted' };
  const sideButtonGuard = new Set();

  let logOpen = false;
  let logsLoading = false;
  let logsRequestSeq = 0;
  let lastLogs = [];
  let copyResetTimer = 0;

  init();

  async function init() {
    enabledToggle.addEventListener('change', onToggleEnabled);
    resetHotkeys.addEventListener('click', onResetHotkeys);
    toggleLogs.addEventListener('click', onToggleLogs);
    refreshLogsBtn.addEventListener('click', () => refreshLogs(true));
    copyLogsBtn.addEventListener('click', onCopyLogs);
    window.addEventListener('pagehide', () => {
      clearInterval(bridgeTimer);
      clearTimeout(copyResetTimer);
    });

    window.addEventListener('keydown', onCaptureKeyDown, true);
    window.addEventListener('keyup', onCaptureKeyUp, true);
    window.addEventListener('mousedown', onCaptureMouseDown, true);
    window.addEventListener('mouseup', onCaptureMouseUp, true);
    window.addEventListener('auxclick', onCaptureAuxClick, true);
    window.addEventListener('contextmenu', onCaptureContextMenu, true);
    window.addEventListener('blur', () => {
      if (!captureActionId || saving) return;
      captureActionId = null;
      showFeedback('已取消修改', 'muted');
      renderShortcutList();
    });

    try {
      versionEl.textContent = chrome.runtime.getManifest().version;
    } catch (err) {
      // ignore
    }

    try {
      const stored = await chrome.storage.sync.get({ enabled: true });
      settings = resolveSettings(stored);
    } catch (err) {
      // 使用默认设置
    }

    enabledToggle.checked = settings.enabled;
    applyEnabledState();
    updateDefaultFeedback();
    renderShortcutList();

    wakeBridge();
    await Promise.all([refreshStatus(), refreshBridge(true)]);
    clearInterval(bridgeTimer);
    bridgeTimer = setInterval(() => {
      refreshBridge(false);
      if (logOpen) refreshLogs(false);
    }, 2000);
  }

  async function onToggleEnabled() {
    const enabled = enabledToggle.checked;
    settings.enabled = enabled;
    applyEnabledState();
    try {
      await chrome.storage.sync.set({ enabled });
    } catch (err) {
      settings.enabled = !enabled;
      enabledToggle.checked = settings.enabled;
      applyEnabledState();
    }
    await Promise.all([refreshStatus(), refreshBridge(false)]);
  }

  function applyEnabledState() {
    document.body.classList.toggle('is-disabled', !settings.enabled);
  }

  function canEditHotkeys() {
    return bridgeConnected && hotkeysLoaded && !saving;
  }

  function renderShortcutList() {
    const editable = canEditHotkeys();
    const fragment = document.createDocumentFragment();

    for (const action of ACTIONS) {
      const capturing = captureActionId === action.id;
      const row = document.createElement('div');
      row.className = 'shortcut-row' + (capturing ? ' is-capturing' : '');
      row.dataset.action = action.id;

      const name = document.createElement('span');
      name.className = 'shortcut-name';
      const icon = document.createElement('span');
      icon.className = 'shortcut-icon';
      icon.setAttribute('aria-hidden', 'true');
      icon.textContent = action.icon;
      const label = document.createElement('span');
      label.className = 'shortcut-label';
      label.textContent = action.label;
      name.append(icon, label);

      const key = bindings[action.id] || action.defaultKey;
      const button = document.createElement('button');
      button.type = 'button';
      button.className = 'keycap shortcut-key';
      button.textContent = capturing ? '请按键…' : formatCombo(key);
      button.disabled = !editable;
      button.dataset.action = action.id;

      if (capturing) {
        button.classList.add('is-capturing');
        button.title = '按键盘组合键、F1–F24 或鼠标侧键；按 Esc 取消';
        button.setAttribute('aria-label', `正在修改「${action.label}」的全局热键，请按键，Esc 取消`);
      } else if (editable) {
        button.title = `点击修改「${action.label}」的全局热键`;
        button.setAttribute('aria-label', `${action.label}：${formatCombo(key)}，点击修改`);
      } else {
        button.title = bridgeConnected ? '正在读取当前热键…' : '启动桥接程序后可点击修改';
        button.setAttribute('aria-label', `${action.label}：${formatCombo(key)}`);
      }
      button.addEventListener('click', () => onShortcutClick(action.id));

      row.append(name, button);
      fragment.appendChild(row);
    }

    shortcutList.replaceChildren(fragment);
    renderHotkeyActions();
  }

  function renderHotkeyActions() {
    const editable = canEditHotkeys();
    resetHotkeys.disabled = !editable || sameBindings(bindings, DEFAULT_BINDINGS);
    resetHotkeys.title = editable ? '恢复为默认的 4 个全局热键' : '连接桥接程序后可恢复默认';
  }

  function showFeedback(text, kind) {
    feedback = { text: text || '', kind: kind || 'muted' };
    hotkeyFeedback.textContent = feedback.text;
    hotkeyFeedback.className = 'hotkey-feedback' + (feedback.kind !== 'muted' ? ` is-${feedback.kind}` : '');
  }

  function updateDefaultFeedback() {
    if (saving || captureActionId) return;
    if (!bridgeConnected) {
      showFeedback('启动桥接程序后可点击右侧修改', 'muted');
    } else if (!hotkeysLoaded) {
      showFeedback('正在读取当前热键…', 'muted');
    } else {
      showFeedback('点击右侧热键即可修改，按 Esc 取消', 'muted');
    }
  }

  function onShortcutClick(actionId) {
    if (!canEditHotkeys()) return;
    const action = ACTION_BY_ID[actionId];
    if (!action) return;

    if (captureActionId === actionId) {
      captureActionId = null;
      showFeedback('已取消修改', 'muted');
      renderShortcutList();
      return;
    }

    captureActionId = actionId;
    showFeedback(`正在修改「${action.label}」：请按新热键，Esc 取消`, 'capture');
    renderShortcutList();
  }

  function stopCapture() {
    captureActionId = null;
  }

  function onCaptureKeyDown(event) {
    if (!captureActionId) return;
    event.preventDefault();
    event.stopPropagation();
    if (event.repeat) return;

    const result = normalizeKeyEvent(event);
    if (result.cancel) {
      captureActionId = null;
      showFeedback('已取消修改', 'muted');
      renderShortcutList();
      return;
    }
    if (result.pending) return;
    if (!result.ok) {
      showFeedback(result.message || '不支持这个按键，请重新按', 'error');
      return;
    }
    handleCapturedKey(result.key);
  }

  function onCaptureKeyUp(event) {
    if (!captureActionId) return;
    event.preventDefault();
    event.stopPropagation();
  }

  function guardSideButton(button) {
    if (button !== 3 && button !== 4) return;
    sideButtonGuard.add(button);
    setTimeout(() => sideButtonGuard.delete(button), 700);
  }

  function onCaptureMouseDown(event) {
    if (event.button !== 3 && event.button !== 4) return;
    if (!captureActionId && !sideButtonGuard.has(event.button)) return;
    event.preventDefault();
    event.stopPropagation();
    if (!captureActionId) return;
    guardSideButton(event.button);
    const key = normalizeMouseButton(event.button);
    if (key) handleCapturedKey(key);
  }

  function onCaptureMouseUp(event) {
    if (event.button !== 3 && event.button !== 4) return;
    if (!captureActionId && !sideButtonGuard.has(event.button)) return;
    if (captureActionId) guardSideButton(event.button);
    event.preventDefault();
    event.stopPropagation();
  }

  function onCaptureAuxClick(event) {
    if (event.button !== 3 && event.button !== 4) return;
    if (!captureActionId && !sideButtonGuard.has(event.button)) return;
    if (captureActionId) guardSideButton(event.button);
    event.preventDefault();
    event.stopPropagation();
  }

  function onCaptureContextMenu(event) {
    if (!captureActionId) return;
    event.preventDefault();
    event.stopPropagation();
  }

  function handleCapturedKey(key) {
    const actionId = captureActionId;
    const action = actionId ? ACTION_BY_ID[actionId] : null;
    if (!action) return;

    if (bindings[action.id] === key) {
      captureActionId = null;
      showFeedback(`「${formatCombo(key)}」已经是「${action.label}」的当前热键`, 'muted');
      renderShortcutList();
      return;
    }

    const conflict = ACTIONS.find((item) => item.id !== action.id && bindings[item.id] === key);
    if (conflict) {
      showFeedback(`「${formatCombo(key)}」已用于「${conflict.label}」，请换一个`, 'error');
      return;
    }

    const next = Object.assign({}, bindings);
    next[action.id] = key;
    captureActionId = null;
    saveBindings(next, `「${action.label}」已改为 ${formatCombo(key)}，立即生效`);
  }

  async function saveBindings(nextBindings, successMessage) {
    if (saving) return;
    saving = true;
    captureActionId = null;
    showFeedback('正在保存并应用…', 'muted');
    renderShortcutList();

    let response = null;
    try {
      response = await chrome.runtime.sendMessage({ type: 'BILI_SET_HOTKEYS', bindings: nextBindings });
    } catch (err) {
      response = null;
    }
    saving = false;

    if (response && response.ok) {
      bridgeConnected = true;
      hotkeysLoaded = true;
      bindings = normalizeBindings(response.bindings || nextBindings);
      showFeedback(successMessage || '已保存并立即生效', 'ok');
    } else {
      if (response && response.connected === false) {
        bridgeConnected = false;
        hotkeysLoaded = false;
      }
      showFeedback(response && response.error ? response.error : '保存失败，请确认桥接程序正在运行', 'error');
    }
    renderShortcutList();
    if (response && response.ok && logOpen) refreshLogs(false);
  }

  async function onResetHotkeys() {
    if (!canEditHotkeys()) return;
    if (sameBindings(bindings, DEFAULT_BINDINGS)) return;
    captureActionId = null;
    await saveBindings(Object.assign({}, DEFAULT_BINDINGS), '已恢复默认热键并立即生效');
  }

  function setStatus(kind, title, detail) {
    statusCard.dataset.status = kind;
    statusTitle.textContent = title;
    statusDetail.textContent = detail;
  }

  function setBridge(kind, title, detail) {
    bridgeCard.dataset.status = kind;
    bridgeTitle.textContent = title;
    bridgeDetail.textContent = detail;
  }

  function formatTime(seconds) {
    if (!Number.isFinite(seconds) || seconds < 0) return '--:--';
    const total = Math.floor(seconds);
    const h = Math.floor(total / 3600);
    const m = Math.floor((total % 3600) / 60);
    const s = total % 60;
    const pad = (value) => String(value).padStart(2, '0');
    if (h > 0) return `${h}:${pad(m)}:${pad(s)}`;
    return `${m}:${pad(s)}`;
  }

  function isBilibiliUrl(url) {
    return typeof url === 'string' && /^https?:\/\/([^/]+\.)?bilibili\.com(?::\d+)?\//i.test(url);
  }

  async function refreshStatus() {
    const seq = ++statusSeq;

    if (!settings.enabled) {
      setStatus('off', '扩展已暂停', '打开右上角开关即可重新启用');
      return;
    }

    setStatus('idle', '正在检测当前标签页…', '请稍候');

    let tab = null;
    try {
      const tabs = await chrome.tabs.query({ active: true, currentWindow: true });
      tab = tabs && tabs[0] ? tabs[0] : null;
    } catch (err) {
      tab = null;
    }

    if (seq !== statusSeq) return;

    if (!tab || typeof tab.id !== 'number') {
      setStatus('idle', '无法读取当前标签页', '请切换到 B 站视频页后再试');
      return;
    }

    let response = null;
    try {
      response = await chrome.tabs.sendMessage(tab.id, { type: 'BILI_GET_STATUS' });
    } catch (err) {
      response = null;
    }

    if (seq !== statusSeq) return;

    if (!response) {
      if (isBilibiliUrl(tab.url)) {
        setStatus('warn', '已打开 B 站页面，但扩展尚未连接', '请刷新该页面后再试');
      } else {
        setStatus('idle', '当前标签页不是 B 站页面', '打开 B 站视频或番剧页面即可使用');
      }
      return;
    }

    if (!response.supported) {
      setStatus('idle', '当前 B 站页面不含视频', '请打开视频、番剧或课程播放页');
      return;
    }

    if (!response.hasVideo) {
      setStatus('warn', '已检测到 B 站视频页', '播放器尚未加载，请稍等或刷新页面');
      return;
    }

    const stateText = response.ended ? '已播完' : (response.paused ? '已暂停' : '播放中');
    const pipText = response.pictureInPicture ? ' · 画中画' : '';
    const timeText = response.duration > 0
      ? `${formatTime(response.currentTime)} / ${formatTime(response.duration)}`
      : '快捷键已就绪';
    setStatus('ok', `已连接 B 站视频 · ${stateText}${pipText}`, timeText);
  }

  function wakeBridge() {
    try {
      const promise = chrome.runtime.sendMessage({ type: 'BILI_WAKE_BRIDGE' });
      if (promise && typeof promise.catch === 'function') promise.catch(() => {});
    } catch (err) {
      // ignore
    }
  }

  async function refreshHotkeys() {
    let response = null;
    try {
      response = await chrome.runtime.sendMessage({ type: 'BILI_GET_HOTKEYS' });
    } catch (err) {
      response = null;
    }
    if (saving) return;

    if (response && response.connected && response.ok && response.bindings) {
      bridgeConnected = true;
      hotkeysLoaded = true;
      bindings = normalizeBindings(response.bindings);
      updateDefaultFeedback();
      renderShortcutList();
      return;
    }

    if (response && response.connected && response.error) {
      hotkeysLoaded = false;
      showFeedback(`读取当前热键失败：${response.error}`, 'error');
      renderShortcutList();
      return;
    }

    const wasEditable = bridgeConnected || hotkeysLoaded;
    bridgeConnected = false;
    hotkeysLoaded = false;
    if (captureActionId) captureActionId = null;
    if (wasEditable || !bridgeChecked) {
      updateDefaultFeedback();
      renderShortcutList();
    }
  }

  async function refreshBridge(forceHotkeys) {
    let response = null;
    try {
      response = await chrome.runtime.sendMessage({ type: 'BILI_GET_BRIDGE_STATUS' });
    } catch (err) {
      response = null;
    }

    const connected = Boolean(response && response.connected);
    const connecting = Boolean(response && response.connecting);

    if (!settings.enabled) {
      setBridge('off', '全局热键：扩展已暂停', '打开右上角开关后才会执行动作');
    } else if (connected) {
      setBridge('ok', '全局热键：已连接', '切到其他应用也能控制 B 站视频');
    } else if (connecting) {
      setBridge('idle', '全局热键：正在连接…', '请稍候');
    } else {
      setBridge('warn', '全局热键：未连接', '如需在任意应用中使用，请运行 bridge\\start_global_hotkeys.bat');
    }

    if (connected) {
      const stateChanged = connected !== bridgeConnected || !bridgeChecked;
      bridgeChecked = true;
      if (stateChanged || forceHotkeys || !hotkeysLoaded) {
        await refreshHotkeys();
      }
      return;
    }

    const stateChanged = connected !== bridgeConnected || !bridgeChecked;
    bridgeChecked = true;
    bridgeConnected = false;
    if (stateChanged || hotkeysLoaded) {
      hotkeysLoaded = false;
      if (captureActionId && !saving) captureActionId = null;
      updateDefaultFeedback();
      renderShortcutList();
    }
  }

  function onToggleLogs() {
    logOpen = !logOpen;
    logBody.hidden = !logOpen;
    toggleLogs.textContent = logOpen ? '收起日志' : '查看日志';
    toggleLogs.setAttribute('aria-expanded', logOpen ? 'true' : 'false');
    if (logOpen) refreshLogs(true);
  }

  async function refreshLogs(manual) {
    if (!logOpen) return;
    if (logsLoading) return;
    logsLoading = true;
    const seq = ++logsRequestSeq;
    if (manual) {
      refreshLogsBtn.disabled = true;
      refreshLogsBtn.textContent = '刷新中';
    }
    let response = null;
    try {
      response = await chrome.runtime.sendMessage({ type: 'BILI_GET_LOGS' });
    } catch (err) {
      response = null;
    }
    logsLoading = false;
    if (manual) {
      refreshLogsBtn.disabled = false;
      refreshLogsBtn.textContent = '刷新';
    }
    if (seq !== logsRequestSeq || !logOpen) return;
    if (!response || !Array.isArray(response.logs)) {
      logMeta.textContent = '读取日志失败，请点击刷新重试';
      logMeta.title = '';
      return;
    }
    lastLogs = response.logs;
    renderLogs(response);
  }

  function renderLogs(response) {
    const nearBottom = !logList.dataset.rendered ||
      (logList.scrollHeight - logList.scrollTop - logList.clientHeight < 28);
    const fragment = document.createDocumentFragment();

    for (const entry of lastLogs) {
      const item = document.createElement('div');
      item.className = 'log-entry';
      const source = document.createElement('span');
      source.className = 'log-source ' + (entry.source === 'bridge' ? 'is-bridge' : 'is-extension');
      source.textContent = entry.source === 'bridge' ? '桥接' : '扩展';
      const text = document.createElement('span');
      text.className = 'log-text';
      text.textContent = typeof entry.text === 'string' ? entry.text : String(entry.text || '');
      item.append(source, text);
      fragment.appendChild(item);
    }

    if (lastLogs.length === 0) {
      const empty = document.createElement('div');
      empty.className = 'log-empty';
      empty.textContent = response.connected ? '暂无运行日志' : '暂无扩展侧日志；桥接程序尚未连接';
      fragment.appendChild(empty);
    }

    logList.replaceChildren(fragment);
    logList.dataset.rendered = '1';
    const count = lastLogs.length;
    let meta;
    if (response.connected && response.bridgeOk) {
      meta = `桥接已连接 · 显示最近 ${count} 条日志`;
    } else if (response.connected) {
      meta = `已连接，但桥接日志读取失败${response.bridgeError ? '：' + response.bridgeError : ''}`;
    } else {
      meta = `桥接未连接 · 仅显示最近 ${count} 条扩展日志`;
    }
    logMeta.textContent = meta;
    logMeta.title = meta;
    if (nearBottom) logList.scrollTop = logList.scrollHeight;
  }

  async function onCopyLogs() {
    if (lastLogs.length === 0) {
      copyLogsBtn.textContent = '暂无日志';
    } else {
      const text = lastLogs.map((entry) => `${entry.source === 'bridge' ? '[桥接]' : '[扩展]'} ${entry.text}`).join('\n');
      let copied = false;
      try {
        if (navigator.clipboard && navigator.clipboard.writeText) {
          await navigator.clipboard.writeText(text);
          copied = true;
        }
      } catch (err) {
        copied = false;
      }
      if (!copied) {
        try {
          const helper = document.createElement('textarea');
          helper.value = text;
          helper.style.position = 'fixed';
          helper.style.opacity = '0';
          document.body.appendChild(helper);
          helper.select();
          copied = document.execCommand('copy');
          helper.remove();
        } catch (err) {
          copied = false;
        }
      }
      copyLogsBtn.textContent = copied ? '已复制' : '复制失败';
    }
    clearTimeout(copyResetTimer);
    copyResetTimer = setTimeout(() => { copyLogsBtn.textContent = '复制'; }, 1500);
  }
})();