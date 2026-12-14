/* MatchRoom Service Worker
 *
 * 改版時只要把 CACHE_VERSION 往上加（例如 'v2'），
 * activate 階段就會清掉舊版 cache，讓新版 app shell 生效。
 *
 * 策略：
 * - API / RPC（supabase.co、/rest/、/auth/）：完全不快取，一律走網路。
 * - 導航（HTML）：network-first，離線時退回快取的 index.html。
 * - 同源靜態檔：stale-while-revalidate（先給快取，背景更新）。
 */
'use strict';

const CACHE_VERSION = 'v1';
const CACHE_NAME = 'matchroom-' + CACHE_VERSION;

const APP_SHELL = [
  './',
  './index.html',
  './app.js',
  './auth.js',
  './central.js',
  './style.css',
  './manifest.webmanifest',
  './icons/icon-192.png',
  './icons/icon-512.png',
  './icons/icon-maskable-512.png',
  './icons/apple-touch-icon.png',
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
    event.respondWith(
      fetch(request)
        .then((response) => {
          const copy = response.clone();
          caches.open(CACHE_NAME).then((cache) => cache.put('./index.html', copy));
          return response;
        })
        .catch(() =>
          caches
            .match('./index.html', { ignoreSearch: true })
            .then((cached) => cached || caches.match('./', { ignoreSearch: true }))
        )
    );
    return;
  }

  // 靜態檔：stale-while-revalidate。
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
