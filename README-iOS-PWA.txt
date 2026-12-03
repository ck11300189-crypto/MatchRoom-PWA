MatchRoom iOS 主畫面網頁 App（PWA）0.9.1
========================================

這個資料夾是從 MatchRoom Android 0.9.1 專案的 Web 前端移出的 iOS/PWA 版本。
房間、隊伍、隊長、選圖/Ban、成績、計分及聊天室邏輯沿用原本 app.js；Supabase 後端不需因為 PWA 本身而重建。

重要：這不是 IPA，也不是 App Store 原生 App。iPhone 透過 Safari 開啟 HTTPS 網址後，可加入主畫面，以獨立視窗方式使用。

一、Windows 上發布（GitHub Pages 範例）
1. 解壓縮 ZIP。
2. 登入 GitHub，建立一個新的 Public repository，例如 MatchRoom-PWA。
3. 將本資料夾內的所有檔案與 icons 資料夾上傳到 repository 根目錄。
   根目錄必須直接看得到 index.html、app.js、style.css、manifest.webmanifest、sw.js。
4. 在 GitHub repository 進入 Settings → Pages。
5. 在 Build and deployment 選 Deploy from a branch；Branch 選 main、資料夾選 /(root)，按 Save。
6. 等待 GitHub Pages 發布，取得 HTTPS 網址（通常是 https://你的帳號.github.io/MatchRoom-PWA/）。

二、iPhone 安裝到主畫面
1. 用 iPhone 的 Safari 開啟上述 HTTPS 網址（不要用 LINE/Discord 內建瀏覽器）。
2. 點 Safari 的「分享」按鈕。
3. 選「加入主畫面」。
4. 名稱保留 MatchRoom，按「加入」。
5. 從主畫面點擊 MatchRoom 圖示即可使用。

三、注意事項
- 必須透過 HTTPS 網站提供，不能直接點開本機 index.html；Service Worker 需要安全來源。
- iOS 主畫面網頁 App 仍需網路連線才能連 Supabase 進行多人同步。Service Worker 只快取前端檔案，不會快取房間資料或 API 回應。
- iOS Safari 與主畫面 App 的網站資料儲存空間可能受系統管理；不要清除 Safari 網站資料，否則可能遺失本機保存的房間登入 Token，需要重新加入房間。
- Android APK 與 iPhone PWA 使用相同 Supabase 專案，因此可互相加入同一房間。
- 這次沒有修改 Supabase schema，也不需要重新執行 SQL。
- 上線前請用 iPhone 實機測試：建立房間、另一台裝置加入、隊伍/隊長、六步驟選圖、開場兩張王圖、成績輸入與提交、聊天、退出及重新加入。
- 目前未能替你直接發布到 GitHub Pages；需要你登入自己的 GitHub 帳號完成上傳與發布。

版本：MatchRoom 0.9.1 PWA
