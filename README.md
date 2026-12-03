# MatchRoom Web

這是從 MatchRoom Android 專案抽出的獨立網頁版。

## 內容
- `index.html`：網頁入口
- `app.js`：MatchRoom 前端邏輯與 Supabase RPC 呼叫
- `style.css`：介面樣式
- `manifest.webmanifest` / `sw.js`：PWA 支援
- `supabase/`：Supabase SQL Schema 與 migrations

## 部署
最簡單可直接部署到 GitHub Pages。

1. 將本資料夾內所有檔案放到 GitHub repository 的根目錄。
2. GitHub → Settings → Pages。
3. Source 選 `GitHub Actions` 或 `Deploy from a branch`。
4. 若使用 branch，選 `main` 與 `/ (root)`。
5. 開啟 GitHub Pages 產生的網址即可。

## Supabase
本版本沿用 Android 專案原本的 Supabase RPC/API 設計。
首次建立新 Supabase 專案時，請在 SQL Editor 執行 `supabase/schema.sql`。
若該專案已經執行過 schema，請依版本需求執行對應 migration，不要重複執行不必要的 migration。

## 注意
前端只應使用 Supabase Publishable/anon key，不要放 Service Role/Secret key。
