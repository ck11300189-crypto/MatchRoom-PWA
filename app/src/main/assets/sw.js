/* MatchRoom Service Worker
 *
 * ⚠️ 改版必做：每次發布新版，必須同步把 CACHE_VERSION 改成新版號
 *    （與 app/build.gradle versionName、central.js APP_VERSION 一致）。
 *    忘了改的話，舊 cache 不會被清，使用者網頁版會一直停在舊版。
 *    activate 階段會清掉舊版 cache，讓新版 app shell 生效。
 *
 * 策略：
 * - API / RPC（supabase.co、/rest/、/auth/）：完全不快取，一律走網路。
 * - App shell（index.html、app.js、auth.js、central.js、style.css）
 *   與導航：network-first——有網路一定拿最新版並更新快取，
 *   離線才退回快取。避免 stale-while-revalidate 先給舊版、
 *   使用者老是收不到更新。
 * - 圖示 / manifest：stale-while-revalidate（不常變，先給快取背景更新）。
 */
'use strict';

const CACHE_VERSION = '1.6.4-beta';
const CACHE_NAME = 'matchroom-' + CACHE_VERSION;

const APP_SHELL = [
  './',
  './index.html',
  './app.js',
  './auth.js',
  './central.js',
  './i18n.js',
  './features.js',
  './style.css',
  './manifest.webmanifest',
  './icons/icon-192.png',
  './icons/icon-512.png',
  './icons/icon-maskable-512.png',
  './icons/apple-touch-icon.png',
];

// 這些檔案一有新版就要立刻生效，走 network-first。
const NETWORK_FIRST_FILES = [
  'index.html',
  'app.js',
  'auth.js',
  'central.js',
  'i18n.js',
  'features.js',
  'style.css',
];

self.addEventListener('install', (event) => {
  event.waitUntil(
    caches
      .open(CACHE_NAME)
      // 逐檔快取：單一檔案失敗（例如圖示缺失）不要讓整個安裝失敗。
      .then((cache) =>
        Promise.allSettled(APP_SHELL.map((url) => cache.add(url)))
      )
      .then(() => self.skipWaiting())
  );
});

self.addEventListener('activate', (event) => {
  event.waitUntil(
    caches
      .keys()
      .then((keys) =>
        Promise.all(
          keys
            .filter((key) => key.startsWith('matchroom-') && key !== CACHE_NAME)
            .map((key) => caches.delete(key))
        )
      )
      .then(() => self.clients.claim())
  );
});

function isApiRequest(url) {
  return (
    url.hostname === 'supabase.co' ||
    url.hostname.endsWith('.supabase.co') ||
    url.pathname.includes('/rest/') ||
    url.pathname.includes('/auth/')
  );
}

function isNetworkFirst(url) {
  const file = url.pathname.split('/').pop();
  return NETWORK_FIRST_FILES.includes(file);
}

// network-first：先抓網路最新版並更新快取，失敗（離線）才退回快取。
function networkFirst(event, cacheKey) {
  const { request } = event;
  return fetch(request)
    .then((response) => {
      if (response && response.ok) {
        const copy = response.clone();
        caches
          .open(CACHE_NAME)
          .then((cache) => cache.put(cacheKey || request, copy));
      }
      return response;
    })
    .catch(() =>
      caches
        .match(cacheKey || request, { ignoreSearch: true })
        .then(
          (cached) =>
            cached || caches.match('./index.html', { ignoreSearch: true })
        )
    );
}

self.addEventListener('fetch', (event) => {
  const { request } = event;

  // 只處理 GET；POST 等一律交給瀏覽器直接送出。
  if (request.method !== 'GET') return;

  let url;
  try {
    url = new URL(request.url);
  } catch (_) {
    return;
  }

  // 非 http(s)（例如 chrome-extension:）不攔截。
  if (url.protocol !== 'http:' && url.protocol !== 'https:') return;

  // API / RPC 不快取：房間狀態、登入都必須是最新資料。
  if (isApiRequest(url)) return;

  // 跨源請求（例如外部封面圖）不攔截，避免快取到不透明回應。
  if (url.origin !== self.location.origin) return;

  // 導航：network-first，離線時用快取的 index.html 當 app shell。
  if (request.mode === 'navigate') {
    event.respondWith(networkFirst(event, './index.html'));
    return;
  }

  // App shell 核心檔案：network-first，有網路一定拿最新版。
  if (isNetworkFirst(url)) {
    event.respondWith(networkFirst(event));
    return;
  }

  // 圖示 / manifest 等不常變的靜態檔：stale-while-revalidate。
  event.respondWith(
    caches.open(CACHE_NAME).then(async (cache) => {
      const cached = await cache.match(request, { ignoreSearch: true });
      const network = fetch(request)
        .then((response) => {
          if (response && response.ok) {
            cache.put(request, response.clone());
          }
          return response;
        })
        .catch(() => cached);
      return cached || network;
    })
  );
});
