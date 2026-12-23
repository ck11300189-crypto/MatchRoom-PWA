# MatchRoom 1.4.0 Android 原生模組整合說明

範圍：自動偵測成績（ADB 無線偵錯配對截圖 OCR / Shizuku 截圖 OCR）、系統通知 + TTS。
本文件由 coordinator 整合用：**Manifest / build.gradle / MainActivity 尚未被本子任務修改**，
需要套用的修改全部列在下面。前端 JS/HTML、版本號也未動。

新增檔案（已寫入 repo）：

| 檔案 | 內容 |
|---|---|
| `app/src/main/java/com/matchroom/app/AdbBridge.kt` | App 內 ADB client：無線偵錯配對（mDNS 找配對埠）、autoConnect、screencap |
| `app/src/main/java/com/matchroom/app/ShizukuBridge.kt` | Shizuku 狀態/授權/UserService 截圖 + `ScreenshotCapture` 後端選擇（adb/shizuku/auto） |
| `app/src/main/java/com/matchroom/app/ScreenshotUserService.kt` | 跑在 Shizuku shell 程序裡的截圖服務（只執行寫死的 `screencap -p`） |
| `app/src/main/aidl/com/matchroom/app/IScreenshotService.aidl` | Shizuku UserService AIDL（PNG 分塊傳輸，避開 Binder ~1MB 上限） |
| `app/src/main/java/com/matchroom/app/ScoreOcr.kt` | ML Kit 中文 OCR + 完賽畫面/結算表解析（暱稱比對為主、未完成=DNF -1） |
| `app/src/main/java/com/matchroom/app/NotifyBridge.kt` | 通知頻道、開打通知、成績通知、TTS、配對碼 RemoteInput 通知 + `PairingCodeReceiver` |
| `app/src/main/java/com/matchroom/app/MatchForegroundService.kt` | 前台服務：比賽保活（通知/TTS）+ 輪詢截圖 OCR |
| `app/src/main/java/com/matchroom/app/AndroidBridge.kt` | JS bridge（`window.AndroidBridge`）+ 事件回傳 `window.MRNative.onEvent` |

---

## 1. 路線決策

### 1.1 截圖後端：ADB（libadb-android）與 Shizuku 雙路線，設定可選

| 方案 | 配對 | 結論 |
|---|---|---|
| **libadb-android 3.1.1**（MuntashirAkon，JitPack） | 支援 Android 11+ 無線偵錯配對（SPAKE2 + TLS 1.3，經 Conscrypt）與 TLS connect，`autoConnect()` 用 mDNS `_adb-tls-connect` 自己找連線埠 | **採用（預設路線）**。App Manager 等實際專案在用；雙授權 GPL-3.0-or-later **OR** Apache-2.0，本專案選 Apache-2.0 |
| **Shizuku API 13.1.5**（Maven Central） | 使用者自己先啟動 Shizuku（無線偵錯配對/電腦 ADB/root），App 只請求 Shizuku 授權 | **採用（使用者已有 Shizuku 時）**。`Shizuku.newProcess()` 在 13.1.5 已是 private、預告移除，必須走 UserService + AIDL，本模組已這樣實作 |
| dadb（mobile-dev-inc，Maven Central，Apache-2.0） | **不支援配對**（issue #25 長期未解），只能連已配對/已授權的 adbd | 不採用：第一次設定無法在手機上完成 |
| 內建 adb binary（LADB 做法） | 可行 | 不採用：每個 ABI 數 MB、執行內建 binary 較難稽核、targetSdk 限制下要塞 jniLibs |
| MediaProjection | 每次都要系統同意框 + 錄影指示 | 不採用：使用者已指定 ADB 路線，且比賽中跳同意框干擾 |
| 無障礙服務 | 可截圖（API 30+） | 不採用：權限侵入性高、使用者未要求 |

截圖指令：ADB 路線用 ADB `exec:` service 跑 `screencap -p`（無 PTY、二進位乾淨，
等同 `adb exec-out screencap -p`；`shell:` 會配 PTY 把 LF 轉 CRLF 弄壞 PNG），
失敗時 fallback 成裝置端寫檔 + base64 讀回。Shizuku 路線在 UserService 程序
（shell uid 2000 或 root uid 0）直接 `ProcessBuilder("screencap","-p")`，PNG 分
512KB 塊經 Binder 傳回。兩條路線都只執行寫死的 screencap，**不對 JS 暴露任意 shell**。

### 1.2 OCR：ML Kit Text Recognition（bundled 中文模型）

- `com.google.mlkit:text-recognition-chinese:16.0.1`（Google Maven，模型打包進 APK，
  完全離線；中文模型同時辨識拉丁字母與數字）。API 21+，本專案 minSdk 24 可用。
- 不用 unbundled（Play Services 動態下載）版：平板/手機不保證有 Play 服務且首次要下載。
- 替代方案（未採用）：Tesseract（中文準確率與體積都較差）、PaddleOCR/ONNX
  （要自己打包模型與 runtime，整合成本高）。ML Kit 辨識結果有 block/line/element
  三層 + boundingBox，正好用來做欄位定位。

### 1.3 背景運作：前台服務輪詢，不用懸浮球

使用者在遊戲裡、MatchRoom 在背景時，靠 `MatchForegroundService`：

- **session 模式**：進房間後啟動，保住程序讓 WebView 的 realtime 事件還能觸發
  開打通知/TTS（否則程序被殺、JS 不跑，通知就發不出來）。
- **watch 模式**：開賽時啟動，每 `intervalMs`（預設 3 秒）截圖+OCR，直到辨識到
  完賽/結算畫面、逾時（預設 8 分鐘）或被停止。結果存入 SharedPreferences，
  JS 回到前景用 `getPendingScoreResult()` 取走確認；同時跳通知 + TTS。
- Android 12+ 前台服務不能從背景啟動，所以 JS 必須在 MatchRoom 前景時
  （進房間/開賽、切去遊戲之前）呼叫 `startMatchSession()` / `startScoreWatch()`。
- FGS 類型用 `specialUse`（API 34+），Manifest 需宣告 subtype property（見 §3）。

---

## 2. Gradle 修改（coordinator 套用）

`settings.gradle` 的 `dependencyResolutionManagement.repositories` 加 JitPack
（libadb-android 與其 SPAKE2 依賴只在 JitPack；用 content filter 限定群組）：

```groovy
repositories {
    google()
    mavenCentral()
    maven {
        url = uri("https://jitpack.io")
        content { includeGroupByRegex("com\\.github\\.MuntashirAkon.*") }
    }
}
```

`app/build.gradle` 加依賴與 AIDL 開關：

```groovy
android {
    buildFeatures {
        aidl = true   // Shizuku UserService AIDL，AGP 8 需明確開啟
    }
    // 可選：只打包 arm，APK 小很多；代價是 x86_64 模擬器不能裝
    // defaultConfig { ndk { abiFilters 'arm64-v8a', 'armeabi-v7a' } }
}

dependencies {
    // ADB 無線偵錯配對 + TLS 連線（JitPack；雙授權選 Apache-2.0）
    implementation 'com.github.MuntashirAkon:libadb-android:3.1.1'
    // libadb 配對握手需要公開版 Conscrypt（否則它會反射隱藏的平台 Conscrypt）
    implementation 'org.conscrypt:conscrypt-android:2.5.3'
    // 產生 ADB 身分 RSA 金鑰/自簽憑證（bcprov 由 libadb 傳遞引入 1.81，版本對齊）
    implementation 'org.bouncycastle:bcpkix-jdk15to18:1.81'
    // Shizuku（Maven Central，MIT）
    implementation 'dev.rikka.shizuku:api:13.1.5'
    implementation 'dev.rikka.shizuku:provider:13.1.5'
    // ML Kit OCR bundled 中文模型（Google Maven，離線）
    implementation 'com.google.mlkit:text-recognition-chinese:16.0.1'
}
```

注意：

- 不需要 coroutines / AndroidX 新依賴（原生模組只用 Executor + 平台 API；
  `Tasks.await` 來自 ML Kit 傳遞引入的 play-services-tasks）。
- 若 CI 出現 `TextRecognition` unresolved（中文 artifact 未傳遞帶入 API 類別），
  補一行 `implementation 'com.google.mlkit:text-recognition:16.0.1'` 即可
  （代價是多打包拉丁模型，APK 變大）。
- JitPack 第一次抓取會即時建置，GitHub Actions 需要網路；版本已 pin 3.1.1。
- 體積估計：ML Kit 中文 bundled 模型 + Conscrypt + BouncyCastle + SPAKE2 native，
  universal APK 約增加 20–40MB（四個 ABI 的 native lib 都在）。建議至少
  `abiFilters 'arm64-v8a', 'armeabi-v7a'`；真機幾乎都是 arm。
- 目前 release 沒有開 minify。若之後開 R8，至少加 keep：
  `io.github.muntashirakon.adb.**`、`org.conscrypt.**`（native 方法）、
  `com.matchroom.app.ScreenshotUserService`（Shizuku 以類別名反射載入）、
  ML Kit 官方 consumer rules 已內建。
- 16KB page size 裝置（部分 Android 15+）：Conscrypt 2.5.3 / SPAKE2 / ML Kit
  native lib 的對齊需真機驗證（見 §9）。
- 授權清單：libadb-android（選 Apache-2.0，需附 notice）、spake2-android
  （LGPL-3.0，傳遞依賴、以 AAR 動態連結形式使用）、Conscrypt（Apache-2.0）、
  BouncyCastle（MIT 式）、Shizuku API（MIT）、ML Kit（Google ML Kit 條款，
  bundled 模型隨 App 散布）。libadb-android 官方自述未經獨立安全稽核，
  本模組只連自己的裝置、只跑寫死的 screencap，降低暴露面。

---

## 3. AndroidManifest 修改（coordinator 套用）

在現有 Manifest 基礎上新增（INTERNET、POST_NOTIFICATIONS 已有）：

```xml
<!-- mDNS 找配對/連線埠；部分裝置需要 multicast lock 才收得到 -->
<uses-permission android:name="android.permission.ACCESS_WIFI_STATE" />
<uses-permission android:name="android.permission.CHANGE_WIFI_MULTICAST_STATE" />
<!-- 前台服務（比賽保活 + 輪詢截圖） -->
<uses-permission android:name="android.permission.FOREGROUND_SERVICE" />
<uses-permission android:name="android.permission.FOREGROUND_SERVICE_SPECIAL_USE" />

<!-- TTS 引擎可見性（Android 11+ package visibility）+ 偵測 Shizuku 是否安裝 -->
<queries>
    <intent>
        <action android:name="android.intent.action.TTS_SERVICE" />
    </intent>
    <package android:name="moe.shizuku.privileged.api" />
</queries>

<application ...>
    <!-- 前台服務 -->
    <service
        android:name=".MatchForegroundService"
        android:exported="false"
        android:foregroundServiceType="specialUse">
        <property
            android:name="android.app.PROPERTY_SPECIAL_USE_FGS_SUBTYPE"
            android:value="Keep match session alive for race notifications and poll screenshots for score OCR while the game is in the foreground" />
    </service>

    <!-- 配對碼通知 RemoteInput 回覆 -->
    <receiver
        android:name=".PairingCodeReceiver"
        android:exported="false" />

    <!-- Shizuku binder 投遞（官方要求寫法；不要加 android:process） -->
    <provider
        android:name="rikka.shizuku.ShizukuProvider"
        android:authorities="${applicationId}.shizuku"
        android:multiprocess="false"
        android:enabled="true"
        android:exported="true"
        android:permission="android.permission.INTERACT_ACROSS_USERS_FULL" />
    <!-- 注意：Shizuku UserService 不需要在 Manifest 宣告 <service>，
         Shizuku server 直接以類別名從 APK 載入 ScreenshotUserService -->
</application>
```

另外兩個建議（coordinator 決定）：

- `android:allowBackup="true"` 目前會把 ADB 私鑰（`files/adb_matchroom/`）
  一起備份。建議改 `allowBackup="false"`，或用 `dataExtractionRules` /
  `fullBackupContent` 排除 `adb_matchroom` 與 SharedPreferences
  `matchroom_native`。金鑰外洩等於別人能以已配對身分連這台裝置的 adbd。
- 不需要：`SYSTEM_ALERT_WINDOW`（不用懸浮球）、無障礙服務、MediaProjection、
  儲存權限。截圖只在記憶體處理，不寫檔、不上傳。

MainActivity 整合（coordinator 套用，保留既有兩個 bridge 相容）：

```kotlin
private var androidBridge: AndroidBridge? = null
// onCreate 裡，web 建立後：
androidBridge = AndroidBridge(this, web)
web.addJavascriptInterface(androidBridge, "AndroidBridge")
// onDestroy 裡：
androidBridge?.destroy()
```

**重要**：現有 MainActivity 在 onCreate 直接 `requestPermissions(POST_NOTIFICATIONS)`。
依使用者要求，改成前端先說明用途再主動詢問——coordinator 應移除那段自動請求，
改由前端呼叫 `AndroidBridge.requestNotificationPermission()`（見 §5.1）。

---

## 4. JS Bridge API（`window.AndroidBridge`）

同步方法回傳 JSON 字串；耗時操作非同步，結果經
`window.MRNative.onEvent(type, jsonString)` 回傳（前端需實作 `window.MRNative`）。

| 方法 | 說明 |
|---|---|
| `getCapabilities()` | `{platform, sdkInt, wirelessDebuggingSupported, notificationsEnabled, notificationPermissionGranted, adb:{...}, shizuku:{...}, tts:{...}}` |
| `getNotificationPermissionState()` | `{sdkInt, runtimePermissionRequired, granted, notificationsEnabled, shouldShowRationale}` |
| `requestNotificationPermission()` | 跳 Android 13+ 系統權限框（前端說明用途後才呼叫） |
| `openAppNotificationSettings()` | 開 App 通知設定頁（拒絕後的重新開啟入口） |
| `getAdbState()` | `{supported, sdkInt, state: READY/NEEDS_PAIRING/OFF/UNSUPPORTED/ERROR, connected, wirelessDebuggingOn, pairedBefore, lastError}` |
| `startPairingNotification()` | 發出可輸入配對碼的通知（推薦配對流程，見 §6） |
| `cancelPairingNotification()` | 取消配對通知 |
| `pairWithCode(code)` | 非同步配對（mDNS 自動找配對埠）→ 事件 `adbPairResult {ok, error, adb}` |
| `pairManual(host, port, code)` | 手動 host/port 配對（分屏備援；只允許 loopback/區網位址）→ `adbPairResult` |
| `connectAdb()` | 非同步連線 → `adbConnectResult {ok, adb}` |
| `disconnectAdb()` | 中斷 ADB 連線 |
| `openWirelessDebuggingSettings()` | 開開發人員選項頁（無公開 intent 直達無線偵錯頁，需使用者再點「無線偵錯」） |
| `getShizukuState()` | `{installed, running, permissionGranted, uid, version, shouldShowRationale}` |
| `requestShizukuPermission()` | 跳 Shizuku 授權對話框 → 事件 `shizukuPermissionResult {granted, shizuku}` |
| `openShizukuApp()` | 開 Shizuku App（回傳 boolean，沒裝回 false） |
| `startMatchSession()` / `stopMatchSession()` | 比賽保活前台服務（進房間啟動、離開停止） |
| `startScoreWatch(configJson)` | 開始輪詢截圖 OCR（開賽、切去遊戲前呼叫） |
| `stopScoreWatch()` | 停止輪詢 |
| `getPendingScoreResult()` | 取已存的成績結果 JSON（無則空字串；不清除） |
| `clearPendingScoreResult()` | 清除已存結果（使用者確認/送出後呼叫） |
| `captureAndRecognize(configJson)` | 單次截圖辨識（測試按鈕/分屏用）→ 事件 `scoreResult` 或 `scoreWatchError` |
| `notifyNextRace(payloadJson)` | 開打通知 + TTS，payload `{title, body, speakText, ttsEnabled, notificationId?}`，文字由前端組（地圖+各隊成績+自己成績、跟隨 App 語言） |
| `speak(text)` / `stopSpeaking()` | TTS 直接播報/停止 |

事件（`MRNative.onEvent(type, jsonString)`）：

| type | payload |
|---|---|
| `adbPairResult` | `{ok, error, adb}` |
| `adbConnectResult` | `{ok, adb}` |
| `shizukuPermissionResult` | `{granted, shizuku}` |
| `scoreResult` | 成績結果（見 §4.2），同時已存入 pending |
| `scoreWatchError` | `{error, adb}`（`error="needs_pairing"` 表示要重新配對） |
| `scoreWatchTimeout` | `{adb}` |

### 4.1 startScoreWatch / captureAndRecognize 的 configJson

```json
{
  "captureSource": "adb",
  "selfNickname": "Ym.CTY",
  "selfNicknames": ["Ym.CTY"],
  "players": [
    {"id": "p1", "name": "房間暱稱", "team": "A", "gameNickname": "Ym.CTY", "isSelf": true},
    {"id": "p2", "name": "隊友", "team": "A", "gameNickname": "tmyyy", "isSelf": false}
  ],
  "intervalMs": 3000,
  "timeoutMs": 480000,
  "preferSettlementWaitMs": 15000,
  "minRaceMs": 30000,
  "ttsEnabled": true,
  "notifyOnResult": true,
  "strings": {
    "scoreDetectedTitle": "偵測到成績",
    "scoreDetectedBody": "{rank}{time}，點通知回 MatchRoom 確認後送出",
    "scoreDetectedSpeak": "偵測到成績，{rank}{time}，請回 MatchRoom 確認"
  }
}
```

- `captureSource`：`"adb"`（預設）/ `"shizuku"` / `"auto"`（Shizuku 已授權就用
  Shizuku，否則 ADB；auto 截圖失敗也會 fallback ADB）。
- `selfNickname(s)` / `players[].gameNickname` 是辨識自己那列的主要依據，
  前端設定需提供「遊戲暱稱」欄位（預設帶房間暱稱）。房間暱稱與遊戲暱稱不同時，
  只靠房間暱稱比對會失敗。
- `strings` 供多語言：原生通知文字可由前端覆寫（支援 `{rank}`、`{time}` 佔位）。
- `minRaceMs`：防舊畫面誤判——watch 啟動後若還沒看過非結果畫面，30 秒內的
  結算/完賽畫面視為上一場殘留不接受（中途才啟動 watch 時，第一幀是比賽畫面
  就會解除）。

### 4.2 成績結果 JSON

```json
{
  "screen": "settlement",
  "capturedAt": 1766500000000,
  "needsConfirmation": true,
  "self": {
    "rank": 1, "rankInferred": true, "nicknameRaw": "Ym.CTY",
    "matchedPlayerId": "p1", "matchedName": "房間暱稱", "matchScore": 1.0,
    "isSelf": true, "timeText": "01:35:04", "timeMs": 95040, "dnf": false,
    "fillText": "01:35:040", "highlightScore": 0.9, "confidence": 0.95
  },
  "rows": [
    {"rank": 1, "...": "同上"},
    {"rank": 2, "nicknameRaw": "tmyyy", "timeText": "未完成",
     "timeMs": -1, "dnf": true, "fillText": "-1", "...": "..."}
  ],
  "rawLines": ["排名", "玩家暱稱", "..."]
}
```

- `screen`：`finish`（完賽畫面，只有自己那列）/ `settlement`（結算表，全部列，
  含未完成列）/ `unknown`（單次辨識才會出現）。
- **時間格式陷阱**：遊戲顯示 `01:35:04` 是分:秒:**百分秒**（95.04 秒），
  `timeMs=95040`。現有前端 `parseTime("01:35:04")` 會把 `04` 補成 `004`
  得到 95004（差 36ms）。填入輸入框請用 `fillText`（`01:35:040`）或直接用
  `timeMs` 送出，不要把 `timeText` 原樣塞進現有 parseTime。
- **DNF**：未完成列 `timeMs=-1`、`dnf=true`、`fillText="-1"`。前端與後端
  （`submit_match_result`）需接受 -1 作為 DNF 成績（目前 parseTime 不接受，
  需前端/後端整合者處理）。自己 DNF 時 self 同樣是 -1，不要當成沒成績漏掉。
- `needsConfirmation` 永遠 true：前端必須跳確認/修正 UI（顯示自己那列 +
  結算表全部列讓使用者核對，暱稱對不上時可點選自己那列），確認後才送出，
  送出後呼叫 `clearPendingScoreResult()`。
- `rawLines` 是 OCR 原文（除錯用），只在本機，不要上傳。

---

## 5. 通知權限流程（前端實作）

1. 設定/首次使用自動偵測或開打提醒時，前端先用自己的 UI 說明用途：
   「選圖完成提醒、開打時播報下一張圖與成績，遊戲中也看得到」，
   使用者同意後才呼叫 `requestNotificationPermission()`。
   **不要** App 一開就跳系統框（現有 MainActivity 的自動請求要移除，見 §3）。
2. 狀態查詢：`getNotificationPermissionState()`。Android 12 以下
   `runtimePermissionRequired=false`、視為已授權，但使用者仍可在系統設定關閉
   （看 `notificationsEnabled`）。
3. 拒絕後：設定頁保留「開啟通知」入口，呼叫 `openAppNotificationSettings()`
   開 App 通知設定頁（系統框拒絕兩次後不會再跳，只能走設定頁）。
4. 通知頻道：開打通知沿用既有頻道 `matchroom_map_updates`（使用者既有設定
   繼承）、成績 `matchroom_score`、保活 `matchroom_session`（低重要性）、
   配對 `matchroom_pairing`。頻道重要性建立後由使用者掌控，App 改不了；
   使用者把頻道調低、開勿擾/遊戲模式抑制通知時，heads-up 不會跳，
   但通知仍進通知欄、TTS 仍可播（TTS 設定可關）。
5. 不用 full-screen intent（Android 14+ 限來電/鬧鐘，且會把使用者拉出遊戲）。

TTS：`TextToSpeech`，語言 `Locale.TAIWAN`（zh-TW），失敗 fallback 中文；
裝置沒有中文語音資料時 `tts.languageOk=false`（`getCapabilities()` 可查），
前端應提示使用者去系統 TTS 設定下載。音訊屬性用
`USAGE_ASSISTANCE_NAVIGATION_GUIDANCE`（會 duck 遊戲音量）。播報文字由前端組，
原生只負責唸。設定可關（`ttsEnabled` 隨 payload/config 傳入）。

---

## 6. ADB 無線偵錯配對教學（供前端設定頁引用）

前提：Android 11 以上、手機/平板連著 Wi-Fi（無線偵錯需要 Wi-Fi 網路；
只有行動數據時通常開不起來）。配對只需做一次，之後自動連線；
連線埠每次都會變，App 會自己用 mDNS 找，不用輸入。

使用者步驟（設定頁文案可直接引用）：

1. 開啟開發人員選項：設定 > 關於手機 > 連點「版本號碼」7 次（已開過可跳過）。
2. 回 MatchRoom 設定，點「開始配對」——App 會發一則「MatchRoom 無線偵錯配對」通知。
3. 到 設定 > 系統 > 開發人員選項 > **無線偵錯**，打開開關（可能要確認目前 Wi-Fi）。
4. 點「**使用配對碼配對裝置**」，畫面會顯示 6 位數配對碼。**保持這個對話框開著，
   不要切換 App**（切走對話框會關閉、配對碼作廢）。
5. 拉下通知欄，找到 MatchRoom 配對通知，點「輸入配對碼」，輸入 6 位數配對碼送出。
6. 收到「配對成功」通知即完成。之後每場比賽 App 會自動連線截圖，
   只要無線偵錯保持開啟即可。

備援（通知輸入不可用時）：用分割畫面一邊開配對對話框、一邊開 MatchRoom，
在設定頁輸入配對碼（`pairWithCode`）；或連同對話框顯示的 IP:埠一起輸入
（`pairManual`）。注意配對埠 ≠ 連線埠，連線埠不用輸入。

需要重新配對的情況：清除 App 資料/重裝、使用者在開發人員選項撤銷授權、
換裝置。無線偵錯被關閉（手動關、換 Wi-Fi 網路、重開機、閒置逾時）時
配對還在，重新打開無線偵錯開關即可，不用重新配對；App 偵測不到連線時
會提示（`scoreWatchError: needs_pairing` 或 getAdbState 的
`wirelessDebuggingOn=false`），前端設定頁應顯示目前狀態與教學入口。

安全說明（設定頁建議一併寫）：配對等於授權 MatchRoom 以 ADB shell 身分
操作這台裝置。MatchRoom 只用它截圖辨識成績，不執行其他指令；
隨時可在開發人員選項關閉無線偵錯或撤銷授權。

---

## 7. Shizuku 路線教學（供前端設定頁引用）

適合已經在用 Shizuku 的使用者：不用再跟 MatchRoom 配對一次，
授權給 MatchRoom 即可。設定讓使用者選「ADB 無線偵錯 / Shizuku」
（對應 config `captureSource`；也可提供「自動」）。

使用者步驟：

1. 安裝 Shizuku（Google Play 或官網），依 Shizuku App 內教學啟動服務：
   - Android 11+ 無線偵錯啟動（免電腦，Shizuku 內有配對引導），或
   - 電腦 ADB 指令啟動，或 root 啟動。
   重開機後 Shizuku 服務會停，要重新啟動（無線偵錯啟動不用電腦）。
2. 回 MatchRoom 設定選「Shizuku」，點「請求授權」，
   在 Shizuku 跳出的對話框允許 MatchRoom。
3. 之後截圖經 Shizuku 以 shell 身分執行；Shizuku 服務停掉時
   （重開機、無線偵錯關閉）自動偵測會失敗，設定頁用 `getShizukuState()`
   顯示「未安裝/未運行/未授權」並提供 `openShizukuApp()` 入口。

限制：

- Shizuku 本身啟動仍需要無線偵錯配對（或電腦/root），只是配對對象是
  Shizuku 而非 MatchRoom；沒用過 Shizuku 的使用者，ADB 路線步驟較少。
- 授權是一次性的（Shizuku 記住），但服務每次重開機要重啟。
- Sui（Magisk 模組，root）提供相同 API，本整合自動相容
  （`installed` 判斷包含 Sui binder 存在的情況）。

---

## 8. OCR 設計重點

- **自己那列靠暱稱比對**：結算表每列暱稱與 `selfNicknames` /
  `players[].gameNickname` / 房間暱稱做模糊比對（正規化去符號、包含關係、
  Levenshtein，門檻 0.62）。完賽畫面左上是自己暱稱 +「完成!」，
  大字時間永遠是自己的成績，即使暱稱 OCR 失敗也成立（信心度較低）。
- **黃框/淺色底只是輔助訊號**：樣本中自己那列有黃框+淺色底，但不確定
  是否每場都有（可能「一騎絕塵」才有）。實作只在暱稱比對找不到自己、
  且某列黃框訊號強（上下邊框黃色像素比例 > 0.45）時，把該列標為
  低信心度候選讓使用者確認；**永遠不覆蓋暱稱比對結果，也不是必要條件**。
- **未完成列完整保留**：時間欄「未完成」（容忍 OCR 誤讀「末完成」等）
  → `dnf=true, timeMs=-1`，全部列都回傳，自己 DNF 也一樣。
  完賽畫面沒有「完成!」時不猜 DNF，等結算表確認。
- **相對座標 + 表頭錨點**：欄位 x 位置取自 OCR 到的表頭文字
  （排名/玩家暱稱/時間）中心，找不到才用相對預設值（0.12/0.26/0.40）；
  每列以時間欄的時間/未完成儲存格為錨，暱稱取同列高內最接近錨點 y 的
  名稱欄文字（車隊名在暱稱下一行，距離較遠自然排除）。手機/平板比例
  不同都適用，不寫死像素。OCR 前圖片縮到寬 ≤1920。
- **排名**：取排名欄數字；第一名樣本排名欄是格旗+「一騎絕塵」沒有數字，
  此時以列序推斷（`rankInferred=true`）。完賽畫面取 `1ST/2ND/...`。
- **干擾排除**：完賽畫面右上個人記錄/賽季記錄/單圈時間（x>0.4 排除）、
  左側玩家列表順序不是最終排名（不推斷他人成績）、結算表上方冠軍橫幅
  （表頭以上排除）、百分比欄不是時間。
- **流程**：完賽畫面先出現 → 記為候選，繼續輪詢最多
  `preferSettlementWaitMs`（預設 15 秒）等結算表（有全部列含 DNF）；
  等不到或畫面已離開完賽畫面，就用完賽候選結果。結算表有返回倒數，
  輪詢間隔 3 秒內通常抓得到。
- 時間容錯：全形冒號、空格、O/0 混淆；秒數 ≥60 或分鐘 >15 視為誤讀排除。

---

## 9. 限制與待真機實測

本子任務環境沒有 JDK/Android SDK，**程式碼未實際編譯過**。API 簽名已對照
公開使用範例核對（libadb-android 的 `AbsAdbConnectionManager` /
`AdbMdns` / `pair` / `autoConnect` / `openStream("exec:...")`、
Shizuku 13.1.5 的 `bindUserService` / `UserServiceArgs.processNameSuffix`
必填 / `newProcess` 已 private、ML Kit 中文 recognizer），但第一次
GitHub Actions 建置仍是第一道驗證。依序檢查：

編譯期：
- [ ] JitPack 抓得到 libadb-android 3.1.1 與 spake2-android 2.2.1
- [ ] `text-recognition-chinese` 是否傳遞帶入 `TextRecognition` API
      （不行就補拉丁 artifact，見 §2）
- [ ] AIDL 產生 `IScreenshotService`（`buildFeatures.aidl = true`）
- [ ] BouncyCastle 版本衝突（bcpkix/bcprov/bcutil 對齊 1.81）

真機（手機 + 平板各一台，含使用者的一加裝置）：
- [ ] 配對：通知 RemoteInput 輸入配對碼時，系統配對對話框不被關閉/配對碼不輪替
      （OxygenOS/ColorOS 行為）；分割畫面備援
- [ ] 配對後 autoConnect：重開無線偵錯、換 Wi-Fi、重開機後能否自動連上；
      無線偵錯閒置自動關閉的時機
- [ ] `exec:screencap -p` 回傳 PNG magic 正確；fallback base64 路線
- [ ] Shizuku：未安裝/未運行/未授權/已授權四種狀態顯示正確；
      UserService bind、截圖分塊傳輸、服務停掉後錯誤處理
- [ ] OCR 兩張樣本圖（完賽/結算）結果正確：自己 01:35:04→95040ms、
      其餘五列未完成 -1
- [ ] **沒有黃框的結算表**（非一騎絕塵、自己不是第一名）仍靠暱稱正確辨識
- [ ] 自己 DNF 的結算表：self.timeMs=-1 正確填入
- [ ] 平板比例（4:3 附近）結算表欄位錨點正確；不同人數（2v2/3v3/更多）列數
- [ ] 暱稱含特殊符號/中文/日文時的比對門檻
- [ ] 遊戲全螢幕時 heads-up 通知是否跳出（遊戲模式/勿擾影響）、TTS 是否聽得到
- [ ] 輪詢截圖+OCR 對遊戲幀率/發熱/耗電的影響（3 秒間隔、1920 寬 OCR）；
      必要時調大 intervalMs 或降低 OCR 寬度
- [ ] 前台服務在遊戲期間不被系統/省電策略殺掉（OxygenOS 背景限制，
      可能要引導使用者把 MatchRoom 設為不受電池最佳化限制）
- [ ] Android 10 以下（無無線偵錯）：`supported=false`，前端只給手動/Shizuku
- [ ] 通知權限拒絕後，設定頁入口能開通知設定並重新開啟
- [ ] 16KB page size 裝置 native lib 載入（Conscrypt/SPAKE2/ML Kit）

已知限制（設計上接受）：

- 無線偵錯需要 Wi-Fi；純行動數據環境 ADB/Shizuku（無線啟動）都不可用，
  只能手動輸入。
- 截圖是全螢幕：通知跳出、來電、系統對話框蓋住結算表時該幀辨識失敗，
  靠下一幀重試；結算表返回倒數結束前要抓到。
- OCR 不保證 100%：所以結果一律經使用者確認/修正才送出（已設計）。
- 未實作「App 自己重新打開無線偵錯」（需經 shell 自授
  WRITE_SECURE_SETTINGS 再改 `adb_wifi_enabled`）：技術上配對後做得到，
  但屬於自我提權，應由使用者明確同意後再做，本版不做。
- TTS 語音資料依裝置而定；沒有中文語音時只能通知、不能播報。

---

## 10. 前端整合清單（給前端整合者）

- [ ] 設定：自動偵測成績開關（**預設手動/關**）、截圖來源 ADB/Shizuku/自動、
      遊戲暱稱欄位、TTS 開關、通知開關；配對教學（§6）與 Shizuku 教學（§7）
- [ ] 通知權限：說明用途 → `requestNotificationPermission()`；
      拒絕後設定保留 `openAppNotificationSettings()` 入口（§5）
- [ ] 實作 `window.MRNative.onEvent(type, jsonString)`；
      回到前景（visibilitychange/resume）時 `getPendingScoreResult()` 補取
- [ ] 進房間 `startMatchSession()`、離開 `stopMatchSession()`；
      開賽（切遊戲前）`startScoreWatch(config)`、取消/結束 `stopScoreWatch()`
- [ ] 成績確認 UI：顯示 self + 全部 rows，可改時間、可點選自己那列、
      DNF 顯示「未完成」；確認後以 `timeMs`（含 -1）送出並
      `clearPendingScoreResult()`；後端接受 -1
- [ ] 開打通知：選圖/選車完成時組 `notifyNextRace` payload
      （下一張圖 + 各隊成績 + 自己成績，speakText 同內容口語化）
- [ ] 狀態顯示：`getAdbState()` / `getShizukuState()` 顯示配對/授權狀態，
      `needs_pairing` 時引導重新配對教學
