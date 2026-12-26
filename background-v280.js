/*
 * B站精简快捷键 - 后台 Service Worker
 * 只负责连接本机全局热键桥接程序，把 4 个保留动作（播放暂停、弹幕、后退/前进 5 秒）转发给最近使用的 B 站视频标签页。
 * 同时负责：
 *   - 在弹窗与桥接程序之间转发「读取 / 修改全局热键」请求；
 *   - 记录扩展侧运行日志，并与桥接程序日志合并后提供给弹窗「运行日志」；
 * 页面内直接使用 B 站原生快捷键。
 */
importScripts('shared-v280.js');

const { ACTIONS, ACTION_BY_ID, isSupportedPath, normalizeBindings, BRIDGE_PORT } = self.BILI_SHORTCUTS;
const ACTION_IDS = new Set(ACTIONS.map((action) => action.id));
const BRIDGE_URL = `ws://127.0.0.1:${BRIDGE_PORT || 52687}`;
const BRIDGE_ALARM = 'bili-bridge-reconnect';
const BRIDGE_FAST_RETRY_MS = 2500;
const BRIDGE_MAX_FAST_RETRIES = 2;
const BRIDGE_LOG_PROTOCOL_VERSION = 5;
const MAX_LOCAL_LOGS = 120;
const MAX_COMBINED_LOGS = 220;

let badgeTimer = 0;

// 本机全局热键桥接连接状态
let bridgeSocket = null;
let bridgeRetryTimer = 0;
let bridgeFastRetries = 0;
let bridgeRequestSeq = 0;
let bridgeBindings = null;
let bridgeProtocolVersion = 0;
let bridgeWasOpen = false;
const pendingBridgeRequests = new Map();
const extensionLogs = [];

// 是否检测到至少一个可操作的 B 站视频网页（上报给本机桥接，用于决定是否拦截全局热键）
const WEB_STATUS_POLL_MS = 2000;
let webTargetAvailable = false;
let reportedWebAvailable = null;
let webStatusTimer = 0;
let webStatusPollTimer = 0;
let webStatusRefreshInFlight = false;
let webStatusRefreshQueued = false;

// ---------------------------------------------------------------------------
// 扩展侧日志
// ---------------------------------------------------------------------------

function pad2(value) {
  return String(value).padStart(2, '0');
}

function logExtension(text) {
  const now = new Date();
  const prefix = `[${pad2(now.getHours())}:${pad2(now.getMinutes())}:${pad2(now.getSeconds())}] `;
  extensionLogs.push({ t: now.getTime(), text: prefix + text });
  if (extensionLogs.length > MAX_LOCAL_LOGS) {
    extensionLogs.splice(0, extensionLogs.length - MAX_LOCAL_LOGS);
  }
}

function actionLabel(actionId) {
  const action = ACTION_BY_ID[actionId];
  return action ? action.label : actionId;
}

// ---------------------------------------------------------------------------
// 标签页选择与动作转发
// ---------------------------------------------------------------------------

function isEligibleTab(tab) {
  if (!tab || typeof tab.url !== 'string') return false;
  try {
    const url = new URL(tab.url);
    const isBilibili = /(^|\.)bilibili\.com$/i.test(url.hostname);
    return (url.protocol === 'https:' || url.protocol === 'http:') && isBilibili && isSupportedPath(url.pathname);
  } catch (err) {
    return false;
  }
}

function isBilibiliPage(tab) {
  if (!tab || typeof tab.url !== 'string') return false;
  try {
    const url = new URL(tab.url);
    return (url.protocol === 'https:' || url.protocol === 'http:') && /(^|\.)bilibili\.com$/i.test(url.hostname);
  } catch (err) {
    return false;
  }
}

// 焦点在任意 B 站网页（视频页、番剧页、首页等）时，不执行全局热键动作
async function isBilibiliPageFocused() {
  let activeTabs = [];
  try {
    activeTabs = await chrome.tabs.query({ active: true });
  } catch (err) {
    return false;
  }
  for (const tab of activeTabs) {
    if (!tab || typeof tab.id !== 'number' || !isBilibiliPage(tab)) continue;
    try {
      const response = await chrome.tabs.sendMessage(tab.id, { type: 'BILI_GET_FOCUS' });
      if (response && response.focused) return true;
    } catch (err) {
      // 该标签页没有内容脚本或尚未加载完成，忽略
    }
  }
  return false;
}

function flashBadge(text, color) {
  try {
    chrome.action.setBadgeBackgroundColor({ color });
    chrome.action.setBadgeText({ text });
  } catch (err) {
    return;
  }
  clearTimeout(badgeTimer);
  badgeTimer = setTimeout(() => {
    try {
      chrome.action.setBadgeText({ text: '' });
    } catch (err) {
      // ignore
    }
  }, 1700);
}

async function pickCandidateTabs() {
  const [tabs, activeTabs] = await Promise.all([
    chrome.tabs.query({}),
    chrome.tabs.query({ active: true, lastFocusedWindow: true })
  ]);
  const activeId = activeTabs && activeTabs[0] ? activeTabs[0].id : -1;
  return tabs
    .filter(isEligibleTab)
    .sort((a, b) => {
      if (a.id === activeId && b.id !== activeId) return -1;
      if (b.id === activeId && a.id !== activeId) return 1;
      return (b.lastAccessed || 0) - (a.lastAccessed || 0);
    });
}

// ---------------------------------------------------------------------------
// B 站网页端可用状态检测（决定桥接是否拦截全局热键）
// ---------------------------------------------------------------------------

function scheduleWebStatusRefresh(delay = 120) {
  clearTimeout(webStatusTimer);
  webStatusTimer = setTimeout(() => {
    webStatusTimer = 0;
    refreshWebTargetAvailability().catch(() => {});
  }, delay);
}

async function computeWebTargetAvailable() {
  try {
    const settings = await chrome.storage.sync.get({ enabled: true });
    if (settings && settings.enabled === false) return false;
  } catch (err) {
    // 读取设置失败时按默认开启处理
  }

  let tabs = [];
  try {
    tabs = (await chrome.tabs.query({})).filter(isEligibleTab);
  } catch (err) {
    return false;
  }

  for (const tab of tabs) {
    if (!tab || typeof tab.id !== 'number') continue;
    try {
      const response = await chrome.tabs.sendMessage(tab.id, { type: 'BILI_GET_STATUS' });
      if (response && response.supported && response.hasVideo && response.enabled !== false) {
        return true;
      }
    } catch (err) {
      // 标签页未加载内容脚本或已休眠，跳过
    }
  }
  return false;
}

function sendBrowserStatusNow() {
  if (!isBridgeConnected()) {
    reportedWebAvailable = null;
    return false;
  }
  try {
    bridgeSocket.send(JSON.stringify({ type: 'browser_status', available: webTargetAvailable }));
    reportedWebAvailable = webTargetAvailable;
    return true;
  } catch (err) {
    reportedWebAvailable = null;
    return false;
  }
}

function applyWebTargetAvailability(available) {
  const changed = webTargetAvailable !== available;
  webTargetAvailable = available;
  if (changed) {
    logExtension(available
      ? '检测到可用的 B 站视频页，全局热键已启用'
      : '未检测到 B 站视频页，全局热键已放行给其他应用');
  }
  if (isBridgeConnected() && (changed || reportedWebAvailable !== webTargetAvailable)) {
    sendBrowserStatusNow();
  }
}

async function refreshWebTargetAvailability() {
  if (webStatusRefreshInFlight) {
    webStatusRefreshQueued = true;
    return;
  }
  webStatusRefreshInFlight = true;
  let available = false;
  try {
    available = await computeWebTargetAvailable();
  } catch (err) {
    available = false;
  }
  webStatusRefreshInFlight = false;
  applyWebTargetAvailability(available);
  if (webStatusRefreshQueued) {
    webStatusRefreshQueued = false;
    scheduleWebStatusRefresh(60);
  }
}

function startWebStatusPolling() {
  if (webStatusPollTimer) return;
  webStatusPollTimer = setInterval(() => {
    if (isBridgeConnected()) refreshWebTargetAvailability().catch(() => {});
  }, WEB_STATUS_POLL_MS);
}

function stopWebStatusPolling() {
  if (webStatusPollTimer) {
    clearInterval(webStatusPollTimer);
    webStatusPollTimer = 0;
  }
}

async function runCommand(actionId, source = 'bridge-hotkey') {
  const label = actionLabel(actionId);
  if (!ACTION_IDS.has(actionId)) {
    logExtension(`收到未知动作「${actionId}」，已忽略`);
    return false;
  }

  let settings = null;
  try {
    settings = await chrome.storage.sync.get({ enabled: true });
  } catch (err) {
    settings = null;
  }
  if (settings && settings.enabled === false) {
    logExtension(`扩展总开关已关闭，忽略「${label}」`);
    return false;
  }

  // 用户正看着 / 操作 B 站网页时，全局热键不生效（页面内直接使用 B 站原生快捷键）
  if (await isBilibiliPageFocused()) {
    logExtension(`当前焦点在 B 站网页，忽略「${label}」`);
    return false;
  }

  const tabs = await pickCandidateTabs();
  if (tabs.length === 0) {
    logExtension(`没有找到已打开的 B 站视频页，未执行「${label}」`);
    flashBadge('无B站', '#FB7299');
    return false;
  }

  let sawNoVideo = false;
  let sawNoReceiver = false;

  for (const tab of tabs) {
    try {
      const response = await chrome.tabs.sendMessage(tab.id, {
        type: 'BILI_ACTION',
        action: actionId,
        source: source
      });
      if (response && response.ok) {
        logExtension(`已执行「${label}」`);
        return true;
      }
      if (response && response.reason === 'page-focused') {
        logExtension(`B 站页面当前有焦点，忽略「${label}」`);
        return false;
      }
      if (response && response.reason === 'no-video') sawNoVideo = true;
    } catch (err) {
      sawNoReceiver = true;
    }
  }

  if (sawNoVideo) {
    logExtension(`未执行「${label}」：B 站标签页中暂未找到可用的视频`);
    flashBadge('无视频', '#8A8F98');
  } else if (sawNoReceiver) {
    logExtension(`未执行「${label}」：B 站页面尚未加载扩展脚本，请刷新页面`);
    flashBadge('请刷新', '#FF9F43');
  } else {
    logExtension(`未执行「${label}」：未找到可用的 B 站视频播放器`);
    flashBadge('未处理', '#8A8F98');
  }
  return false;
}

// ---------------------------------------------------------------------------
// 本机全局热键桥接（WebSocket 客户端）
// ---------------------------------------------------------------------------

function isBridgeConnected() {
  return Boolean(bridgeSocket && bridgeSocket.readyState === WebSocket.OPEN);
}

function rejectPendingBridgeRequests(message) {
  for (const pending of pendingBridgeRequests.values()) {
    clearTimeout(pending.timer);
    try { pending.reject(new Error(message)); } catch (err) { /* ignore */ }
  }
  pendingBridgeRequests.clear();
}

function sendBridgeRequest(type, payload, timeoutMs) {
  const socket = bridgeSocket;
  if (!socket || socket.readyState !== WebSocket.OPEN) {
    return Promise.reject(new Error('未连接桥接程序，请先运行 bridge\\start_global_hotkeys.bat'));
  }

  const requestId = `${Date.now()}-${++bridgeRequestSeq}`;
  const message = Object.assign({ type, requestId }, payload && typeof payload === 'object' ? payload : {});

  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      pendingBridgeRequests.delete(requestId);
      reject(new Error('桥接程序响应超时，请确认桥接程序仍在运行'));
    }, timeoutMs || 2500);

    pendingBridgeRequests.set(requestId, { resolve, reject, timer });
    try {
      socket.send(JSON.stringify(message));
    } catch (err) {
      clearTimeout(timer);
      pendingBridgeRequests.delete(requestId);
      reject(new Error('发送请求到桥接程序失败'));
    }
  });
}

function rememberBridgeBindings(raw) {
  if (!raw || typeof raw !== 'object') return null;
  bridgeBindings = normalizeBindings(raw);
  return bridgeBindings;
}

async function getBridgeBindings() {
  if (!isBridgeConnected()) {
    return {
      connected: false,
      ok: false,
      error: '未连接桥接程序，请先运行 bridge\\start_global_hotkeys.bat',
      bindings: bridgeBindings
    };
  }
  try {
    const response = await sendBridgeRequest('get_hotkeys', {}, 2000);
    if (response && response.ok && response.bindings) {
      rememberBridgeBindings(response.bindings);
      return { connected: true, ok: true, bindings: bridgeBindings };
    }
    return {
      connected: true,
      ok: false,
      error: response && response.error ? response.error : '读取当前热键失败',
      bindings: bridgeBindings
    };
  } catch (err) {
    return {
      connected: isBridgeConnected(),
      ok: false,
      error: err && err.message ? err.message : '读取当前热键失败',
      bindings: bridgeBindings
    };
  }
}

async function setBridgeBindings(bindings) {
  if (!isBridgeConnected()) {
    return { connected: false, ok: false, error: '未连接桥接程序，请先运行 bridge\\start_global_hotkeys.bat' };
  }
  try {
    const response = await sendBridgeRequest('set_hotkeys', { bindings: normalizeBindings(bindings) }, 5000);
    if (response && response.ok) {
      rememberBridgeBindings(response.bindings || bindings);
      logExtension('已更新全局热键配置并立即生效');
      return { connected: true, ok: true, bindings: bridgeBindings };
    }
    const error = response && response.error ? response.error : '保存热键失败';
    logExtension(`修改全局热键失败：${error}`);
    return {
      connected: true,
      ok: false,
      error: error
    };
  } catch (err) {
    const error = err && err.message ? err.message : '保存热键失败';
    logExtension(`修改全局热键失败：${error}`);
    return {
      connected: isBridgeConnected(),
      ok: false,
      error: error
    };
  }
}

async function collectLogs() {
  let bridgeLogs = [];
  let bridgeOk = false;
  let bridgeError = '';

  if (!isBridgeConnected()) {
    bridgeError = '未连接桥接程序';
  } else if (bridgeProtocolVersion > 0 && bridgeProtocolVersion < BRIDGE_LOG_PROTOCOL_VERSION) {
    bridgeError = '桥接程序版本过旧，请重启新版桥接程序后查看桥接日志';
  } else {
    try {
      const response = await sendBridgeRequest('get_logs', {}, 2000);
      if (response && response.ok && Array.isArray(response.logs)) {
        bridgeOk = true;
        bridgeLogs = response.logs
          .filter((item) => item && typeof item.t === 'number' && Number.isFinite(item.t) && typeof item.text === 'string')
          .map((item) => ({ t: item.t, text: item.text, source: 'bridge' }));
      } else {
        bridgeError = response && response.error ? response.error : '读取桥接日志失败';
      }
    } catch (err) {
      bridgeError = err && err.message ? err.message : '读取桥接日志失败';
    }
  }

  const localLogs = extensionLogs.map((item) => ({ t: item.t, text: item.text, source: 'extension' }));
  const logs = localLogs.concat(bridgeLogs)
    .sort((a, b) => a.t - b.t)
    .slice(-MAX_COMBINED_LOGS);

  return {
    connected: isBridgeConnected(),
    bridgeOk,
    bridgeError,
    logs
  };
}

function ensureBridge() {
  if (bridgeSocket && (bridgeSocket.readyState === WebSocket.OPEN || bridgeSocket.readyState === WebSocket.CONNECTING)) {
    return;
  }

  let socket = null;
  try {
    socket = new WebSocket(BRIDGE_URL);
  } catch (err) {
    scheduleBridgeReconnect();
    return;
  }
  bridgeSocket = socket;

  socket.addEventListener('open', () => {
    if (bridgeSocket !== socket) return;
    bridgeFastRetries = 0;
    bridgeProtocolVersion = 0;
    bridgeWasOpen = true;
    reportedWebAvailable = null;
    logExtension('已连接本机全局热键桥接程序');
    clearTimeout(bridgeRetryTimer);
    bridgeRetryTimer = 0;
    // 保留周期重连闹钟：即使 Service Worker 被挂起或桥接重启，也能在 30 秒内自动重连
    ensureBridgeAlarm();
    try {
      socket.send(JSON.stringify({
        type: 'hello',
        client: 'bilibili-lite-shortcuts',
        version: chrome.runtime.getManifest().version
      }));
    } catch (err) {
      // ignore
    }
    scheduleWebStatusRefresh(0);
    startWebStatusPolling();
  });

  socket.addEventListener('message', (event) => {
    if (typeof event.data !== 'string') return;
    let data = null;
    try {
      data = JSON.parse(event.data);
    } catch (err) {
      return;
    }
    if (!data || typeof data !== 'object') return;

    if (data.type === 'action' && typeof data.action === 'string') {
      runCommand(data.action, 'bridge-hotkey').catch((err) => {
        logExtension(`处理全局热键动作失败：${err && err.message ? err.message : String(err)}`);
      });
      return;
    }

    if (data.type === 'hello' || data.type === 'hotkeys_changed') {
      if (data.type === 'hello' && typeof data.version === 'number') {
        bridgeProtocolVersion = data.version;
      }
      if (data.bindings) rememberBridgeBindings(data.bindings);
      return;
    }

    if (data.type === 'response' && typeof data.requestId === 'string') {
      const pending = pendingBridgeRequests.get(data.requestId);
      if (!pending) return;
      pendingBridgeRequests.delete(data.requestId);
      clearTimeout(pending.timer);
      pending.resolve(data);
    }
  });

  socket.addEventListener('close', () => {
    if (bridgeSocket === socket) bridgeSocket = null;
    if (bridgeWasOpen) {
      bridgeWasOpen = false;
      logExtension('与全局热键桥接程序的连接已断开，正在自动重连');
    }
    bridgeProtocolVersion = 0;
    reportedWebAvailable = null;
    stopWebStatusPolling();
    rejectPendingBridgeRequests('与桥接程序的连接已断开');
    scheduleBridgeReconnect();
  });

  socket.addEventListener('error', () => {
    try {
      socket.close();
    } catch (err) {
      // ignore
    }
  });
}

function scheduleBridgeReconnect() {
  ensureBridgeAlarm();
  if (bridgeFastRetries >= BRIDGE_MAX_FAST_RETRIES) return;
  bridgeFastRetries += 1;
  if (bridgeRetryTimer) return;
  bridgeRetryTimer = setTimeout(() => {
    bridgeRetryTimer = 0;
    ensureBridge();
  }, BRIDGE_FAST_RETRY_MS);
}

function ensureBridgeAlarm() {
  if (!chrome.alarms) return;
  try {
    // 直接 create（同名覆盖）比 get→create 更稳：避免 Service Worker 刚启动时
    // 异步 get 未完成导致闹钟没有被创建。
    chrome.alarms.create(BRIDGE_ALARM, { periodInMinutes: 0.5 });
  } catch (err) {
    // ignore
  }
}

// ---------------------------------------------------------------------------
// 事件监听
// ---------------------------------------------------------------------------

chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
  if (!message || typeof message !== 'object') return;

  if (message.type === 'BILI_WAKE_BRIDGE') {
    ensureBridge();
    scheduleWebStatusRefresh(0);
    sendResponse({ connected: isBridgeConnected() });
    return;
  }

  if (message.type === 'BILI_STATUS_CHANGED') {
    scheduleWebStatusRefresh(80);
    sendResponse({ ok: true });
    return;
  }

  if (message.type === 'BILI_GET_BRIDGE_STATUS') {
    sendResponse({
      connected: isBridgeConnected(),
      connecting: Boolean(bridgeSocket && bridgeSocket.readyState === WebSocket.CONNECTING),
      url: BRIDGE_URL,
      protocol: bridgeProtocolVersion,
      webAvailable: webTargetAvailable
    });
  }

  if (message.type === 'BILI_GET_HOTKEYS') {
    getBridgeBindings()
      .then((result) => sendResponse(result))
      .catch((err) => sendResponse({ connected: false, ok: false, error: err && err.message ? err.message : '读取当前热键失败', bindings: bridgeBindings }));
    return true;
  }

  if (message.type === 'BILI_SET_HOTKEYS') {
    setBridgeBindings(message.bindings)
      .then((result) => sendResponse(result))
      .catch((err) => sendResponse({ connected: isBridgeConnected(), ok: false, error: err && err.message ? err.message : '保存热键失败' }));
    return true;
  }

  if (message.type === 'BILI_GET_LOGS') {
    collectLogs()
      .then((result) => sendResponse(result))
      .catch((err) => sendResponse({
        connected: isBridgeConnected(),
        bridgeOk: false,
        bridgeError: err && err.message ? err.message : '读取日志失败',
        logs: extensionLogs.map((item) => ({ t: item.t, text: item.text, source: 'extension' }))
      }));
    return true;
  }
});

if (chrome.alarms && chrome.alarms.onAlarm) {
  chrome.alarms.onAlarm.addListener((alarm) => {
    if (alarm && alarm.name === BRIDGE_ALARM) {
      bridgeFastRetries = 0;
      ensureBridge();
      scheduleWebStatusRefresh(0);
    }
  });
}

if (chrome.tabs) {
  if (chrome.tabs.onUpdated) {
    chrome.tabs.onUpdated.addListener((tabId, changeInfo) => {
      if (changeInfo && (changeInfo.url || changeInfo.status === 'complete')) {
        scheduleWebStatusRefresh(120);
      }
    });
  }
  if (chrome.tabs.onRemoved) {
    chrome.tabs.onRemoved.addListener(() => scheduleWebStatusRefresh(120));
  }
  if (chrome.tabs.onActivated) {
    chrome.tabs.onActivated.addListener(() => scheduleWebStatusRefresh(120));
  }
}

if (chrome.storage && chrome.storage.onChanged) {
  chrome.storage.onChanged.addListener((changes, areaName) => {
    if (areaName === 'sync' && changes && changes.enabled) {
      scheduleWebStatusRefresh(0);
    }
  });
}

if (chrome.runtime.onStartup) {
  chrome.runtime.onStartup.addListener(() => {
    ensureBridge();
    scheduleWebStatusRefresh(0);
  });
}

if (chrome.runtime.onInstalled) {
  chrome.runtime.onInstalled.addListener(() => {
    ensureBridge();
    scheduleWebStatusRefresh(0);
  });
}

// Service Worker 每次启动时都尝试连接本机桥接程序（未运行时会自动重试）
ensureBridgeAlarm();
ensureBridge();