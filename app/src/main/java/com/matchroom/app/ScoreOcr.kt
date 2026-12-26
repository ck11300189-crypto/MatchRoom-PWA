package com.matchroom.app

import android.graphics.Bitmap
import com.google.android.gms.tasks.Tasks
import com.google.mlkit.vision.common.InputImage
import com.google.mlkit.vision.text.TextRecognition
import com.google.mlkit.vision.text.chinese.ChineseTextRecognizerOptions
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.TimeUnit
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * Score recognition from game screenshots (QQ Speed / 極速領域 style screens).
 *
 * Two screens are recognised, in the order they appear after a race:
 *  1. FINISH  - own nickname + 完成! top-left, big rank (1ST) and big time
 *               bottom-left, player list on the left. Only the own result
 *               is reliable here; the left list order is NOT final ranking.
 *  2. SETTLEMENT - table with 排名 / 玩家暱稱 / 時間 columns. Every row is
 *               parsed, including 未完成 (DNF) rows -> timeMs = -1.
 *
 * Own-row identification is primarily nickname matching against the room
 * players / configured game nicknames. The yellow frame / lighter row
 * background seen in samples is only a weak tie-breaker: it may only appear
 * for special results (e.g. 一騎絕塵) and must never be required.
 *
 * All geometry is relative (fractions of image size) and column anchors are
 * taken from the OCR'd header text, so phone and tablet aspect ratios both
 * work. When auto-submit is configured (see ScoreWatchConfig), the service
 * submits the own result directly from the background; otherwise results
 * need user confirmation in the app before submitting.
 */

data class PlayerRef(
    val id: String,
    val name: String,
    val team: String?,
    val gameNickname: String?,
    val isSelf: Boolean
)

data class ScoreWatchConfig(
    val selfNicknames: List<String> = emptyList(),
    val players: List<PlayerRef> = emptyList(),
    val intervalMs: Long = 3_000,
    val timeoutMs: Long = 8 * 60_000,
    /** After a FINISH result, keep polling this long for the settlement table. */
    val preferSettlementWaitMs: Long = 15_000,
    /** Ignore results seen this soon after watch start unless a non-result screen was seen first (stale screen guard). */
    val minRaceMs: Long = 30_000,
    val ttsEnabled: Boolean = true,
    val notifyOnResult: Boolean = true,
    /** "adb" (own wireless-debugging pairing), "shizuku", or "auto". */
    val captureSource: String = "adb",
    /**
     * Background auto-submit: when true and the Supabase fields below are
     * all present, the service POSTs submit_match_result itself instead of
     * waiting for the user to confirm in the app. Any failure falls back to
     * the pending-result + confirmation notification flow.
     */
    val autoSubmit: Boolean = true,
    /** e.g. "https://xxxx.supabase.co" (no trailing path). */
    val supabaseUrl: String? = null,
    /** Publishable (anon) key; sent as apikey + Bearer. */
    val supabaseKey: String? = null,
    val roomCode: String? = null,
    val playerToken: String? = null,
    /**
     * Optional adaptive polling: while waiting for the settlement table
     * after a FINISH candidate, poll every fastIntervalMs; otherwise every
     * slowIntervalMs. Null = always intervalMs.
     */
    val fastIntervalMs: Long? = null,
    val slowIntervalMs: Long? = null,
    val strings: Map<String, String> = emptyMap(),
    /** Round identity from JS; duplicate heartbeat starts with same key are ignored while loop alive. */
    val watchKey: String = ""
) {
    val canAutoSubmit: Boolean
        get() = autoSubmit &&
            !supabaseUrl.isNullOrBlank() && !supabaseKey.isNullOrBlank() &&
            !roomCode.isNullOrBlank() && !playerToken.isNullOrBlank()

    fun string(key: String, fallback: String): String = strings[key] ?: fallback

    companion object {
        fun fromJson(json: String?): ScoreWatchConfig {
            if (json.isNullOrBlank()) return ScoreWatchConfig()
            val o = try { JSONObject(json) } catch (_: Exception) { return ScoreWatchConfig() }
            val nicknames = mutableListOf<String>()
            o.optJSONArray("selfNicknames")?.let { arr ->
                for (i in 0 until arr.length()) arr.optString(i).takeIf { it.isNotBlank() }?.let { nicknames += it }
            }
            o.optString("selfNickname").takeIf { it.isNotBlank() }?.let { if (it !in nicknames) nicknames += it }
            val players = mutableListOf<PlayerRef>()
            o.optJSONArray("players")?.let { arr ->
                for (i in 0 until arr.length()) {
                    val p = arr.optJSONObject(i) ?: continue
                    players += PlayerRef(
                        id = p.optString("id"),
                        name = p.optString("name"),
                        team = p.optString("team").takeIf { it.isNotBlank() },
                        gameNickname = p.optString("gameNickname").takeIf { it.isNotBlank() },
                        isSelf = p.optBoolean("isSelf", false)
                    )
                }
            }
            val strings = mutableMapOf<String, String>()
            o.optJSONObject("strings")?.let { s ->
                s.keys().forEach { k -> strings[k] = s.optString(k) }
            }
            return ScoreWatchConfig(
                selfNicknames = nicknames,
                players = players,
                intervalMs = o.optLong("intervalMs", 3_000).coerceIn(1_500, 15_000),
                timeoutMs = o.optLong("timeoutMs", 8 * 60_000).coerceIn(30_000, 30 * 60_000),
                preferSettlementWaitMs = o.optLong("preferSettlementWaitMs", 15_000).coerceIn(0, 60_000),
                minRaceMs = o.optLong("minRaceMs", 30_000).coerceIn(0, 300_000),
                ttsEnabled = o.optBoolean("ttsEnabled", true),
                notifyOnResult = o.optBoolean("notifyOnResult", true),
                captureSource = o.optString("captureSource", "adb")
                    .lowercase().takeIf { it in setOf("adb", "shizuku", "auto") } ?: "adb",
                autoSubmit = o.optBoolean("autoSubmit", true),
                supabaseUrl = o.optString("supabaseUrl").trim().takeIf { it.isNotBlank() },
                supabaseKey = o.optString("supabaseKey").trim().takeIf { it.isNotBlank() },
                roomCode = o.optString("roomCode").trim().takeIf { it.isNotBlank() },
                playerToken = o.optString("playerToken").trim().takeIf { it.isNotBlank() },
                fastIntervalMs = o.optLong("fastIntervalMs", 0)
                    .takeIf { it > 0 }?.coerceIn(800, 15_000),
                slowIntervalMs = o.optLong("slowIntervalMs", 0)
                    .takeIf { it > 0 }?.coerceIn(1_500, 30_000),
                strings = strings,
                watchKey = o.optString("watchKey")
            )
        }
    }
}

/** One OCR line/element with coordinates as fractions of image size. */
data class OcrToken(
    val text: String,
    val left: Float, val top: Float, val right: Float, val bottom: Float,
    val confidence: Float = 0f
) {
    val centerX get() = (left + right) / 2f
    val centerY get() = (top + bottom) / 2f
    val height get() = bottom - top
}

data class ScoreRow(
    val rank: Int?,
    val rankInferred: Boolean,
    val nicknameRaw: String?,
    val matchedPlayerId: String?,
    val matchedName: String?,
    val matchScore: Float,
    val isSelf: Boolean,
    /** Raw game text, e.g. "01:35:04" or "未完成". */
    val timeText: String?,
    /** Milliseconds; -1 = DNF (未完成); null = not recognised. */
    val timeMs: Long?,
    val dnf: Boolean,
    /** 0..1 auxiliary highlight signal (yellow frame / lighter background). */
    val highlightScore: Float,
    val confidence: Float
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("rank", rank ?: JSONObject.NULL)
        put("rankInferred", rankInferred)
        put("nicknameRaw", nicknameRaw ?: JSONObject.NULL)
        put("matchedPlayerId", matchedPlayerId ?: JSONObject.NULL)
        put("matchedName", matchedName ?: JSONObject.NULL)
        put("matchScore", matchScore.toDouble())
        put("isSelf", isSelf)
        put("timeText", timeText ?: JSONObject.NULL)
        put("timeMs", timeMs ?: JSONObject.NULL)
        put("dnf", dnf)
        put("highlightScore", highlightScore.toDouble())
        put("confidence", confidence.toDouble())
        // Ready to paste into the existing input (mm:ss:mmm), DNF stays -1.
        put("fillText", when {
            dnf -> "-1"
            timeMs != null && timeMs >= 0 -> formatFillText(timeMs)
            else -> JSONObject.NULL
        })
    }

    companion object {
        fun formatFillText(ms: Long): String {
            val min = ms / 60_000
            val sec = (ms % 60_000) / 1_000
            val milli = ms % 1_000
            return "%02d:%02d:%03d".format(min, sec, milli)
        }
    }
}

enum class ScoreScreen { FINISH, SETTLEMENT, UNKNOWN }

data class ScoreResult(
    val screen: ScoreScreen,
    val self: ScoreRow?,
    val rows: List<ScoreRow>,
    val capturedAtMs: Long,
    val rawLines: List<String>
) {
    val hasSelfResult: Boolean get() = self?.timeMs != null

    fun toJson(autoSubmitted: Boolean = false): JSONObject = JSONObject().apply {
        put("screen", screen.name.lowercase())
        put("capturedAt", capturedAtMs)
        // JS must not show the confirmation modal (or resubmit) when the
        // native side already submitted in the background.
        put("autoSubmitted", autoSubmitted)
        put("needsConfirmation", !autoSubmitted)
        put("self", self?.toJson() ?: JSONObject.NULL)
        put("rows", JSONArray().also { arr -> rows.forEach { arr.put(it.toJson()) } })
        put("rawLines", JSONArray(rawLines))
    }
}

class ScoreOcr private constructor() {

    private val recognizer by lazy {
        // Bundled Chinese model; also recognises Latin/digits. Fully offline.
        TextRecognition.getClient(ChineseTextRecognizerOptions.Builder().build())
    }

    private var recognizeCalls = 0

    /**
     * Blocking OCR + parse. Call from a background thread.
     *
     * Heat: try a relative-coordinate crop first (left 70% x full height:
     * settlement table and finish rank/time both live on the left).
     * Token coordinates are mapped back to full-image fractions, and the
     * existing header-anchor parsing validates the crop. If anchors are
     * seen but parsing fails / no self row, or every 4th call, fall back
     * to full-image OCR so a bad crop can never lose a result.
     */
    fun recognize(bitmap: Bitmap, config: ScoreWatchConfig): ScoreResult {
        recognizeCalls++
        val cropW = (bitmap.width * 0.70f).toInt().coerceAtLeast(1)
        if (cropW < bitmap.width) {
            val crop = Bitmap.createBitmap(bitmap, 0, 0, cropW, bitmap.height)
            try {
                val cropped = recognizeFull(crop, config, xScale = 0.70f)
                if (cropped.screen != ScoreScreen.UNKNOWN && cropped.hasSelfResult) {
                    return cropped
                }
                val anchorsSeen = cropped.rawLines.any {
                    it.contains("排名") || it.contains("時間") || it.contains("时间") ||
                        it.contains("暱稱") || it.contains("昵称") || it.contains("完成")
                }
                if (!anchorsSeen && recognizeCalls % 2 != 0) return cropped
                // Anchors present but crop parse incomplete, or periodic
                // safety check: fall through to full-image OCR.
            } finally {
                crop.recycle()
            }
        }
        return recognizeFull(bitmap, config, xScale = 1.0f)
    }

    private fun recognizeFull(
        bitmap: Bitmap, config: ScoreWatchConfig, xScale: Float
    ): ScoreResult {
        val scaled = downscale(bitmap, MAX_OCR_WIDTH)
        val image = InputImage.fromBitmap(scaled, 0)
        val text = Tasks.await(recognizer.process(image), 20, TimeUnit.SECONDS)
        val w = scaled.width.toFloat().coerceAtLeast(1f)
        val h = scaled.height.toFloat().coerceAtLeast(1f)
        val lines = mutableListOf<OcrToken>()
        val elements = mutableListOf<OcrToken>()
        for (block in text.textBlocks) {
            for (line in block.lines) {
                line.boundingBox?.let { box ->
                    lines += OcrToken(
                        line.text, box.left / w * xScale, box.top / h,
                        box.right / w * xScale, box.bottom / h,
                        line.confidence
                    )
                }
                for (el in line.elements) {
                    el.boundingBox?.let { box ->
                        elements += OcrToken(
                            el.text, box.left / w * xScale, box.top / h,
                            box.right / w * xScale, box.bottom / h,
                            el.confidence
                        )
                    }
                }
            }
        }
        return parse(lines, elements, scaled, config)
    }

    /**
     * Read the personal-best time shown top-right during a race.
     * Returns best time in ms, 0 when the HUD shows no record
     * (00:00:00 / 最佳 0), or null when nothing plausible was read.
     * Only the top-right region is OCR'd (cheap); callers fall back to
     * conservative full-screen polling when this keeps returning null,
     * so a missed read never loses the settlement detection.
     */
    fun recognizeBestTimeMs(bitmap: Bitmap): Long? {
        val x0 = (bitmap.width * 0.50f).toInt()
        val cropW = bitmap.width - x0
        val cropH = (bitmap.height * 0.40f).toInt().coerceAtLeast(1)
        if (cropW <= 0) return null
        val crop = Bitmap.createBitmap(bitmap, x0, 0, cropW, cropH)
        try {
            val scaled = downscale(crop, 960)
            val text = Tasks.await(
                recognizer.process(InputImage.fromBitmap(scaled, 0)), 20, TimeUnit.SECONDS
            )
            val candidates = mutableListOf<Pair<Float, Long>>() // top fraction -> ms
            var sawZeroBest = false
            for (block in text.textBlocks) {
                for (line in block.lines) {
                    val cleaned = line.text
                        .replace(Regex("""(?<=\d)[Oo](?=\d|:)"""), "0")
                        .replace(Regex("""(?<=:)[Oo](?=\d)"""), "0")
                    val top = (line.boundingBox?.top ?: 0).toFloat() /
                        scaled.height.coerceAtLeast(1)
                    for (m in TIME_REGEX.findAll(cleaned)) {
                        val min = m.groupValues[1].toLongOrNull() ?: continue
                        val sec = m.groupValues[2].toLongOrNull() ?: continue
                        val frac = m.groupValues[3]
                        val fracMs = if (frac.length == 2) frac.toLong() * 10 else frac.toLong()
                        val ms = min * 60_000 + sec * 1_000 + fracMs
                        if (ms == 0L) sawZeroBest = true
                        // Plausible race best: 30s .. 6min.
                        if (ms in 30_000..360_000) candidates += top to ms
                    }
                    if ((cleaned.contains("最佳") || cleaned.contains("纪录") ||
                            cleaned.contains("紀錄")) &&
                        cleaned.contains(Regex("""[:：]\s*0+$|\s0$"""))
                    ) sawZeroBest = true
                }
            }
            if (candidates.isEmpty()) return if (sawZeroBest) 0L else null
            // Personal best sits highest in the HUD; current timer below it.
            return candidates.minByOrNull { it.first }?.second
        } catch (_: Exception) {
            return null
        } finally {
            crop.recycle()
        }
    }

    private fun downscale(bitmap: Bitmap, maxWidth: Int): Bitmap {
        if (bitmap.width <= maxWidth) return bitmap
        val ratio = maxWidth.toFloat() / bitmap.width
        return Bitmap.createScaledBitmap(
            bitmap, maxWidth, max(1, (bitmap.height * ratio).toInt()), true
        )
    }

    companion object {
        private const val MAX_OCR_WIDTH = 1920
        const val DNF_TIME_MS = -1L

        @Volatile private var instance: ScoreOcr? = null
        fun get(): ScoreOcr = instance ?: synchronized(this) {
            instance ?: ScoreOcr().also { instance = it }
        }

        private val TIME_REGEX = Regex("""(\d{1,2})[:：](\d{2})[:：](\d{2,3})""")
        private val RANK_SUFFIX_REGEX = Regex("""([1-8])\s*(ST|ND|RD|TH)\b""", RegexOption.IGNORE_CASE)

        /**
         * Pure parsing step (no ML Kit), separated so it can be unit-tested
         * with recorded OCR tokens. [bitmap] is only used for the auxiliary
         * row-highlight signal and may be null.
         */
        fun parse(
            lines: List<OcrToken>,
            elements: List<OcrToken>,
            bitmap: Bitmap?,
            config: ScoreWatchConfig,
            capturedAtMs: Long = System.currentTimeMillis()
        ): ScoreResult {
            val tokens = if (elements.isNotEmpty()) elements else lines
            val raw = lines.map { it.text }
            parseSettlement(lines, tokens, bitmap, config)?.let { rows ->
                if (rows.isNotEmpty()) {
                    return ScoreResult(
                        ScoreScreen.SETTLEMENT,
                        rows.firstOrNull { it.isSelf },
                        rows, capturedAtMs, raw
                    )
                }
            }
            parseFinish(lines, tokens, config)?.let { self ->
                return ScoreResult(ScoreScreen.FINISH, self, listOf(self), capturedAtMs, raw)
            }
            return ScoreResult(ScoreScreen.UNKNOWN, null, emptyList(), capturedAtMs, raw)
        }

        // ---------------------------------------------------------- settlement

        private fun parseSettlement(
            lines: List<OcrToken>,
            tokens: List<OcrToken>,
            bitmap: Bitmap?,
            config: ScoreWatchConfig
        ): List<ScoreRow>? {
            val headerRank = tokens.firstOrNull { it.text.contains("排名") }
            val headerName = tokens.firstOrNull { it.text.contains("暱稱") || it.text.contains("昵称") }
            val headerTime = tokens.firstOrNull { it.text.contains("時間") || it.text.contains("时间") }
            // Elements give precise column anchors; lines are also scanned for
            // row cells because OCR may split 未完成 / times across elements.
            val allTokens = tokens + lines
            val dnfTokensAll = allTokens.filter { isDnfText(it.text) }
            val headerSeenInLines = lines.any {
                (it.text.contains("排名") && it.text.contains("時間")) ||
                    it.text.contains("玩家暱稱")
            }
            // Settlement needs the table header, or several DNF cells in a column.
            if (headerTime == null && headerName == null && !headerSeenInLines &&
                dnfTokensAll.size < 2
            ) return null

            val headerY = listOfNotNull(headerRank, headerName, headerTime)
                .minOfOrNull { it.centerY } ?: 0.10f
            val rankX = headerRank?.centerX ?: 0.12f
            val nameX = headerName?.centerX ?: 0.26f
            val timeX = headerTime?.centerX ?: 0.40f

            // Row anchors: a time or 未完成 cell in the time column, below header.
            data class Anchor(val y: Float, val timeText: String, val timeMs: Long?, val dnf: Boolean, val conf: Float)
            val anchors = mutableListOf<Anchor>()
            for (t in allTokens) {
                if (t.centerY < headerY + 0.02f) continue
                if (abs(t.centerX - timeX) > 0.11f) continue
                val time = parseGameTime(t.text)
                when {
                    time != null -> anchors += Anchor(t.centerY, time.first, time.second, false, t.confidence)
                    isDnfText(t.text) -> anchors += Anchor(t.centerY, "未完成", DNF_TIME_MS, true, t.confidence)
                }
            }
            // De-duplicate anchors from overlapping line/element tokens.
            val rowsAnchors = anchors.sortedBy { it.y }.fold(mutableListOf<Anchor>()) { acc, a ->
                if (acc.none { abs(it.y - a.y) < 0.03f }) acc += a
                acc
            }
            if (rowsAnchors.isEmpty()) return null

            val spacing = if (rowsAnchors.size > 1) {
                val diffs = rowsAnchors.zipWithNext { a, b -> b.y - a.y }.sorted()
                diffs[diffs.size / 2]
            } else 0.11f

            val highlights = rowsAnchors.map { highlightScore(bitmap, it.y, spacing) }
            val maxHighlight = highlights.maxOrNull() ?: 0f

            val rows = rowsAnchors.mapIndexed { index, anchor ->
                // Nickname: line in the name column, vertically closest to the
                // time cell (club/team name sits on a second line below it).
                val nickname = lines
                    .filter {
                        it.centerY > headerY + 0.02f &&
                            abs(it.centerY - anchor.y) < spacing * 0.42f &&
                            it.centerX > rankX + 0.03f &&
                            it.centerX < timeX - 0.03f &&
                            parseGameTime(it.text) == null && !isDnfText(it.text)
                    }
                    .minByOrNull { abs(it.centerY - anchor.y) + if (it.centerY > anchor.y) 0.008f else 0f }
                    ?.text?.let { cleanNickname(it) }

                val rankToken = allTokens.firstOrNull {
                    abs(it.centerY - anchor.y) < spacing * 0.42f &&
                        it.centerX < nameX - 0.04f &&
                        it.text.trim().matches(Regex("[1-8]"))
                }
                val detectedRank = rankToken?.text?.trim()?.toIntOrNull()
                val match = matchNickname(nickname, config)
                val highlight = highlights[index]
                ScoreRow(
                    rank = detectedRank ?: (index + 1),
                    rankInferred = detectedRank == null,
                    nicknameRaw = nickname,
                    matchedPlayerId = match?.player?.id,
                    matchedName = match?.player?.name,
                    matchScore = match?.score ?: 0f,
                    isSelf = match?.isSelf == true,
                    timeText = anchor.timeText,
                    timeMs = anchor.timeMs,
                    dnf = anchor.dnf,
                    highlightScore = highlight,
                    confidence = rowConfidence(anchor.conf, match?.score ?: 0f)
                )
            }

            // Never guess the self row from highlight alone: nickname
            // match is required, otherwise keep polling / manual input.
            return rows
        }

        /**
         * Auxiliary signal: yellow frame on the row's top/bottom edges and/or
         * a lighter row background than the other rows. 0..1, weak by design.
         */
        private fun highlightScore(bitmap: Bitmap?, centerY: Float, spacing: Float): Float {
            if (bitmap == null || bitmap.width < 8 || bitmap.height < 8) return 0f
            val half = spacing / 2f * 0.94f
            val topY = ((centerY - half) * bitmap.height).toInt().coerceIn(0, bitmap.height - 1)
            val bottomY = ((centerY + half) * bitmap.height).toInt().coerceIn(0, bitmap.height - 1)
            val stepX = max(1, bitmap.width / 240)
            var yellow = 0
            var total = 0
            for (y in intArrayOf(topY, bottomY)) {
                var x = (bitmap.width * 0.02f).toInt()
                while (x < bitmap.width * 0.98f) {
                    val p = bitmap.getPixel(x, y)
                    val r = (p shr 16) and 0xFF
                    val g = (p shr 8) and 0xFF
                    val b = p and 0xFF
                    if (r > 175 && g > 140 && b < 130 && r - b > 70) yellow++
                    total++
                    x += stepX
                }
            }
            if (total == 0) return 0f
            return (yellow.toFloat() / total).coerceIn(0f, 1f)
        }

        // -------------------------------------------------------------- finish

        private fun parseFinish(
            lines: List<OcrToken>,
            tokens: List<OcrToken>,
            config: ScoreWatchConfig
        ): ScoreRow? {
            val allTokens = tokens + lines
            val completeToken = allTokens.firstOrNull {
                it.text.contains("完成") && !isDnfText(it.text) &&
                    it.centerX < 0.45f && it.centerY < 0.30f
            }
            val rankLabel = allTokens.firstOrNull {
                it.text.contains("排名") && it.centerX < 0.45f && it.centerY > 0.30f
            }
            // Big own time: large font, left side, lower half. This excludes
            // 個人記錄 / 賽季記錄 / 單圈 times at the top-right.
            val bigTime = allTokens
                .filter { it.centerX < 0.40f && it.centerY in 0.42f..0.88f }
                .mapNotNull { t -> parseGameTime(t.text)?.let { t to it } }
                .maxByOrNull { it.first.height }
            if (bigTime == null) return null
            if (completeToken == null && rankLabel == null) return null
            if (bigTime.first.height < 0.035f && rankLabel == null) return null

            val rank = allTokens.firstNotNullOfOrNull { t ->
                // "1ST" may be one element, split elements, or part of a line
                // like "1ST 排名"; search inside the text as a fallback.
                if (t.centerX > 0.45f || t.centerY !in 0.30f..0.75f) null
                else RANK_SUFFIX_REGEX.find(t.text.replace(" ", ""))?.groupValues?.get(1)?.toIntOrNull()
            }
            // Own nickname sits top-left, on the same row as 完成! (OCR may
            // merge them into one line, so strip the marker instead of
            // discarding the line).
            val nickname = lines
                .filter { it.centerX < 0.38f && it.centerY < 0.24f }
                .map { it to cleanNickname(it.text.replace("完成", "").replace("!", "").replace("！", "")) }
                .filter { it.second.isNotBlank() }
                .minByOrNull {
                    if (completeToken != null) abs(it.first.centerY - completeToken.centerY)
                    else it.first.centerY
                }
                ?.second
            val match = matchNickname(nickname, config)
            if (!nickname.isNullOrBlank() && (match == null || !match.isSelf)) return null
            return ScoreRow(
                rank = rank,
                rankInferred = false,
                nicknameRaw = nickname,
                matchedPlayerId = match?.player?.id,
                matchedName = match?.player?.name,
                matchScore = match?.score ?: 0f,
                // The big time on the finish screen is always the own result,
                // even if the nickname OCR/match fails.
                isSelf = true,
                timeText = bigTime.second.first,
                timeMs = bigTime.second.second,
                dnf = false,
                highlightScore = 0f,
                confidence = if (match != null && match.score >= 0.80f) 0.9f else 0.7f
            )
        }

        // -------------------------------------------------------------- helpers

        /**
         * Game times are mm:ss:cc (centiseconds), e.g. 01:35:04 = 95.04s.
         * A 3-digit last part is treated as milliseconds. Returns
         * (normalised text, milliseconds).
         */
        fun parseGameTime(raw: String): Pair<String, Long>? {
            val cleaned = raw
                .replace("：", ":").replace("；", ":").replace(";", ":")
                .replace(" ", "")
                .replace(Regex("""(?<=\d)[Oo](?=\d|:)"""), "0")
                .replace(Regex("""(?<=:)[Oo](?=\d)"""), "0")
            val m = TIME_REGEX.find(cleaned) ?: return null
            val minPart = m.groupValues[1].toInt()
            val secPart = m.groupValues[2].toInt()
            val fracPart = m.groupValues[3]
            if (secPart >= 60 || minPart > 15) return null
            val fracMs = if (fracPart.length == 2) fracPart.toInt() * 10 else fracPart.toInt()
            val total = minPart * 60_000L + secPart * 1_000L + fracMs
            if (total <= 0) return null
            return "%02d:%02d:%s".format(minPart, secPart, fracPart) to total
        }

        fun isDnfText(raw: String): Boolean {
            val t = raw.replace(" ", "")
            if (t.equals("DNF", ignoreCase = true)) return true
            // Tolerate common OCR confusions around 未完成, but require the
            // 完成 core so 完成! on the finish screen is not read as DNF:
            // callers additionally constrain DNF cells to the time column.
            return t.contains("未完成") || t.contains("末完成") ||
                t.contains("未完") && t.length <= 4
        }

        private fun cleanNickname(raw: String): String =
            raw.replace(Regex("[♀♂⚥]"), " ").replace(Regex("\\s+"), " ").trim()

        private data class Match(val player: PlayerRef?, val score: Float, val isSelf: Boolean)

        private fun matchNickname(nickname: String?, config: ScoreWatchConfig): Match? {
            if (nickname.isNullOrBlank()) return null
            var best: Match? = null
            fun consider(candidate: String?, player: PlayerRef?, isSelf: Boolean) {
                if (candidate.isNullOrBlank()) return
                val score = similarity(nickname, candidate)
                if (best == null || score > best!!.score) best = Match(player, score, isSelf)
            }
            config.selfNicknames.forEach { consider(it, config.players.firstOrNull { p -> p.isSelf }, true) }
            config.players.forEach { p ->
                consider(p.gameNickname, p, p.isSelf)
                consider(p.name, p, p.isSelf)
            }
            val result = best ?: return null
            return if (result.score >= 0.80f) result else Match(null, result.score, false)
        }

        private fun normalizeName(s: String): String =
            s.lowercase().replace(Regex("[\\s\\p{Punct}♀♂°·・]"), "")

        private fun similarity(a: String, b: String): Float {
            val x = normalizeName(a)
            val y = normalizeName(b)
            if (x.isEmpty() || y.isEmpty()) return 0f
            if (x == y) return 1f
            val ratio = min(x.length, y.length).toFloat() / max(x.length, y.length)
            if ((x.contains(y) || y.contains(x)) && min(x.length, y.length) >= 4 && ratio >= 0.7f) {
                return 0.82f + 0.13f * ratio
            }
            val dist = levenshtein(x, y)
            val maxDist = if (max(x.length, y.length) < 6) 1 else 2
            if (dist > maxDist) return 0f
            return 1f - dist.toFloat() / max(x.length, y.length)
        }

        private fun levenshtein(a: String, b: String): Int {
            var prev = IntArray(b.length + 1) { it }
            for (i in 1..a.length) {
                val cur = IntArray(b.length + 1)
                cur[0] = i
                for (j in 1..b.length) {
                    cur[j] = minOf(
                        prev[j] + 1,
                        cur[j - 1] + 1,
                        prev[j - 1] + if (a[i - 1] == b[j - 1]) 0 else 1
                    )
                }
                prev = cur
            }
            return prev[b.length]
        }

        private fun rowConfidence(ocrConfidence: Float, matchScore: Float): Float {
            val ocr = if (ocrConfidence > 0f) ocrConfidence else 0.75f
            return (0.55f * ocr + 0.45f * max(matchScore, 0.35f)).coerceIn(0f, 1f)
        }
    }
}
