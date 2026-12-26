/*
 * B站精简快捷键 - 视频控制（仅响应全局热键转发的动作）
 * 页面内按键完全不监听、不拦截、不 preventDefault，直接使用 B 站原生快捷键。
 */
(function () {
  'use strict';

  const API = globalThis.BILI_SHORTCUTS;
  if (!API) return;

  const { ACTION_BY_ID, resolveSettings, isSupportedPath } = API;

  const SEEK_STEP = 5;

  let settings = resolveSettings(null);
  let lastStatusKey = '';

  // 提示浮层
  let toastHost = null;
  let toastBox = null;
  let toastDoc = null;
  let toastTimer = 0;

  loadSettings();
  notifyStatusChanged(true);
  setInterval(() => notifyStatusChanged(false), 1000);
  window.addEventListener('pagehide', notifyPageUnloaded);
  window.addEventListener('pageshow', () => notifyStatusChanged(true));

  chrome.storage.onChanged.addListener((changes, areaName) => {
    if (areaName === 'sync' && changes.enabled) loadSettings();
  });

  chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
    if (!message || typeof message !== 'object') return;

    if (message.type === 'BILI_ACTION') {
      sendResponse(handleExternalAction(message.action));
      return;
    }

    if (message.type === 'BILI_GET_STATUS') {
      sendResponse(getStatus());
      return;
    }

    if (message.type === 'BILI_GET_FOCUS') {
      sendResponse({ focused: typeof document.hasFocus === 'function' ? document.hasFocus() : false });
    }
  });

  // 打开 B 站页面时顺带唤醒后台，确保已启动的本机全局热键桥接能尽快连上
  try {
    const wakePromise = chrome.runtime.sendMessage({ type: 'BILI_WAKE_BRIDGE' });
    if (wakePromise && typeof wakePromise.catch === 'function') wakePromise.catch(() => {});
  } catch (err) {
    // 后台暂不可用时忽略
  }

  // ---------------------------------------------------------------------------
  // 设置
  // ---------------------------------------------------------------------------

  async function loadSettings() {
    try {
      const stored = await chrome.storage.sync.get({ enabled: true });
      settings = resolveSettings(stored);
    } catch (err) {
      // 扩展上下文失效或读取失败时，保持当前设置不变
    }
    notifyStatusChanged(false);
  }

  // 通知后台当前标签页是否有可操作的视频；后台汇总后上报给桥接，决定是否拦截全局热键。
  function notifyStatusChanged(force) {
    const status = getStatus();
    const key = (status.supported ? '1' : '0') + ':' + (status.hasVideo ? '1' : '0') + ':' +
      (status.enabled === false ? '0' : '1');
    if (!force && key === lastStatusKey) return;
    lastStatusKey = key;
    sendStatusMessage(Boolean(status.supported && status.hasVideo));
  }

  function sendStatusMessage(hasVideo) {
    try {
      const promise = chrome.runtime.sendMessage({
        type: 'BILI_STATUS_CHANGED',
        hasVideo: hasVideo,
        enabled: settings.enabled !== false
      });
      if (promise && typeof promise.catch === 'function') promise.catch(() => {});
    } catch (err) {
      // 后台暂不可用时忽略
    }
  }

  function notifyPageUnloaded() {
    lastStatusKey = 'unloaded';
    sendStatusMessage(false);
  }

  // ---------------------------------------------------------------------------
  // 页面与播放器识别
  // ---------------------------------------------------------------------------

  function isSupportedPage() {
    return /(^|\.)bilibili\.com$/i.test(location.hostname || '') && isSupportedPath(location.pathname);
  }

  // B 站新版网页画中画（Document PiP / rich pip）：视频被移入独立小窗 document，
  // 主页面可通过 window.documentPictureInPicture.window.document 访问该小窗。
  function getDocumentPipDocument() {
    try {
      const dpip = window.documentPictureInPicture;
      const win = dpip && dpip.window;
      if (win && !win.closed && win.document) return win.document;
    } catch (err) {
      // 跨文档访问失败时忽略，退回主页面
    }
    return null;
  }

  function getUiDocument() {
    const pipDoc = getDocumentPipDocument();
    if (pipDoc && pipDoc.documentElement) return pipDoc;
    return document;
  }

  function getVideo() {
    // 浏览器原生画中画：直接控制正在画中画播放的视频元素
    const nativePipVideo = document.pictureInPictureElement;
    if (nativePipVideo && nativePipVideo.tagName === 'VIDEO') {
      return nativePipVideo;
    }

    // B 站新版网页画中画（Document PiP）：从画中画小窗 document 里找视频
    const pipDoc = getDocumentPipDocument();
    if (pipDoc) {
      const pipVideo = pipDoc.querySelector('.bpx-player-video-wrap video') || pipDoc.querySelector('video');
      if (pipVideo) return pipVideo;
    }

    const primary = document.querySelector('.bpx-player-video-wrap video');
    if (primary) return primary;

    const secondary = document.querySelector('#bilibili-player video, .bpx-player-container video, .bilibili-player video');
    if (secondary) return secondary;

    const videos = Array.from(document.querySelectorAll('video'));
    let best = null;
    let bestArea = 0;
    for (const video of videos) {
      const rect = video.getBoundingClientRect();
      const area = rect.width * rect.height;
      if (area > bestArea) {
        bestArea = area;
        best = video;
      }
    }
    return best || videos[0] || null;
  }

  function getStatus() {
    if (!isSupportedPage()) {
      return { supported: false, hasVideo: false };
    }
    const video = getVideo();
    if (!video) {
      return { supported: true, hasVideo: false };
    }
    return {
      supported: true,
      hasVideo: true,
      paused: video.paused,
      ended: video.ended,
      currentTime: Number.isFinite(video.currentTime) ? video.currentTime : 0,
      duration: Number.isFinite(video.duration) ? video.duration : 0,
      playbackRate: video.playbackRate,
      pictureInPicture: Boolean(document.pictureInPictureElement) || Boolean(getDocumentPipDocument()),
      enabled: settings.enabled
    };
  }

  function handleExternalAction(actionId) {
    if (!settings.enabled) {
      return { ok: false, reason: 'disabled' };
    }
    if (!actionId || !ACTION_BY_ID[actionId]) {
      return { ok: false, reason: 'unknown-action' };
    }
    // 焦点在 B 站网页上时忽略全局热键（防止与 B 站原生页面快捷键同时触发）。
    if (typeof document.hasFocus === 'function' && document.hasFocus()) {
      return { ok: false, reason: 'page-focused' };
    }
    if (!isSupportedPage()) {
      return { ok: false, reason: 'unsupported-page' };
    }
    const video = getVideo();
    if (!video) {
      return { ok: false, reason: 'no-video' };
    }
    const handled = performAction(actionId, video);
    return handled ? { ok: true } : { ok: false, reason: 'not-handled' };
  }

  // ---------------------------------------------------------------------------
  // 动作分发（仅 4 个保留动作，由全局热键触发）
  // ---------------------------------------------------------------------------

  function performAction(actionId, video) {
    switch (actionId) {
      case 'togglePlay':
        return togglePlay(video);
      case 'seekBack':
        return seekBy(video, -SEEK_STEP);
      case 'seekForward':
        return seekBy(video, SEEK_STEP);

      case 'toggleDanmaku':
        return toggleDanmaku();
      default:
        return false;
    }
  }

  function togglePlay(video) {
    if (video.paused || video.ended) {
      let promise;
      try {
        promise = video.play();
      } catch (err) {
        toast('无法播放视频');
        return true;
      }
      if (promise && typeof promise.catch === 'function') {
        promise.catch(() => {
          toast('浏览器阻止了播放，请先点击一次视频');
        });
      }
      toast('▶ 播放');
    } else {
      video.pause();
      toast('⏸ 已暂停');
    }
    return true;
  }

  function seekBy(video, delta) {
    const duration = video.duration;
    if (!Number.isFinite(duration) || duration <= 0) {
      toast('视频尚未准备好');
      return true;
    }
    const target = Math.min(Math.max(0, video.currentTime + delta), Math.max(0, duration - 0.05));
    video.currentTime = target;
    const icon = delta > 0 ? '⏩' : '⏪';
    const signed = (delta > 0 ? '+' : '−') + Math.abs(delta) + 's';
    toast(`${icon} ${signed}  ${formatTime(target)} / ${formatTime(duration)}`);
    return true;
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


  function toggleDanmaku() {
    const docs = [];
    const pipDoc = getDocumentPipDocument();
    if (pipDoc) docs.push(pipDoc);
    docs.push(document);

    for (const doc of docs) {
      const input = doc.querySelector('.bpx-player-dm-switch input[type="checkbox"]');
      if (input) {
        input.click();
        const enabled = typeof input.checked === 'boolean' ? input.checked : true;
        toast(enabled ? '💬 弹幕：开' : '💬 弹幕：关');
        return true;
      }
    }

    for (const doc of docs) {
      const switcher = doc.querySelector('.bpx-player-dm-switch');
      if (switcher) {
        switcher.click();
        toast('💬 已切换弹幕');
        return true;
      }
    }

    toast('当前页面不支持弹幕开关');
    return false;
  }

  // ---------------------------------------------------------------------------
  // 页面内提示浮层
  // ---------------------------------------------------------------------------

  function ensureToastHost() {
    const doc = getUiDocument();
    if (!doc || !doc.documentElement) return null;

    if (toastDoc !== doc || !toastHost || !toastHost.isConnected) {
      toastDoc = doc;
      toastHost = doc.createElement('div');
      toastHost.id = 'bili-lite-shortcuts-toast-host';
      toastHost.setAttribute('aria-live', 'polite');
      const hostStyle = toastHost.style;
      hostStyle.position = 'fixed';
      hostStyle.top = '72px';
      hostStyle.left = '50%';
      hostStyle.transform = 'translateX(-50%)';
      hostStyle.zIndex = '2147483647';
      hostStyle.pointerEvents = 'none';
      hostStyle.opacity = '0';
      hostStyle.transition = 'opacity 0.16s ease';
      hostStyle.maxWidth = 'calc(100vw - 32px)';

      toastBox = doc.createElement('div');
      const boxStyle = toastBox.style;
      boxStyle.background = 'rgba(18, 20, 24, 0.88)';
      boxStyle.color = '#ffffff';
      boxStyle.font = '600 15px/1.4 "Segoe UI", "Microsoft YaHei", system-ui, sans-serif';
      boxStyle.padding = '8px 16px';
      boxStyle.borderRadius = '10px';
      boxStyle.boxShadow = '0 8px 28px rgba(0, 0, 0, 0.28)';
      boxStyle.border = '1px solid rgba(255, 255, 255, 0.14)';
      boxStyle.backdropFilter = 'blur(8px)';
      boxStyle.whiteSpace = 'nowrap';
      boxStyle.overflow = 'hidden';
      boxStyle.textOverflow = 'ellipsis';
      boxStyle.letterSpacing = '0.01em';

      toastHost.appendChild(toastBox);
    }

    const activeFullscreen = doc.fullscreenElement;
    const container = activeFullscreen && activeFullscreen.tagName !== 'VIDEO'
      ? activeFullscreen
      : (doc.body || doc.documentElement);
    if (container && toastHost.parentElement !== container) {
      container.appendChild(toastHost);
    }
    return toastHost;
  }

  function toast(text) {
    try {
      const host = ensureToastHost();
      if (!host || !toastBox) return;
      toastBox.textContent = text;
      host.style.opacity = '1';
      clearTimeout(toastTimer);
      toastTimer = setTimeout(() => {
        if (host) host.style.opacity = '0';
      }, 1300);
    } catch (err) {
      // 提示浮层失败不应影响快捷键本身
    }
  }
})();