package org.dragonpilot.opview

import android.app.AppOpsManager
import android.content.ContentValues
import android.content.Intent
import android.os.Environment
import android.provider.MediaStore
import java.io.File
import android.os.Process
import android.app.PictureInPictureParams
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.os.Build
import android.os.Bundle
import android.util.Rational
import android.view.WindowManager
import androidx.annotation.RequiresApi
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/** Gemini 語音助理回答的 utterance ID（2026-11-24；播完放掉音訊焦點，失敗只記 log、不改播嗶嗶聲） */
private const val ASSISTANT_UTTERANCE = "opview-assistant"
private const val SPEECH_RATE_DEFAULT = 1.25f
private const val SPEECH_RATE_KEY = "speech_rate"

class MainActivity: FlutterActivity() {
    private val CHANNEL = "org.dragonpilot.opview/wake_lock"

    // Viewer-only brightness and picture-in-picture
    private val SYSTEM_CHANNEL = "org.dragonpilot.opview/system"
    private var systemChannel: MethodChannel? = null

    // shrink to a picture-in-picture window on Home; Dart turns this on while connected
    private var pipEnabled = false

    private fun pipSupported(): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE) &&
            (getSystemService(APP_OPS_SERVICE) as AppOpsManager).checkOpNoThrow(
                AppOpsManager.OPSTR_PICTURE_IN_PICTURE, Process.myUid(), packageName
            ) == AppOpsManager.MODE_ALLOWED

    @RequiresApi(Build.VERSION_CODES.O)
    private fun pipParams(): PictureInPictureParams {
        val b = PictureInPictureParams.Builder().setAspectRatio(Rational(16, 9))
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            // Android 12+: the system shrinks the app itself, with a smooth animation
            b.setAutoEnterEnabled(pipEnabled)
            b.setSeamlessResizeEnabled(true)
        }
        return b.build()
    }

    // Android 8-11: going Home calls this, and we ask for the window ourselves
    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        if (pipEnabled && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            Build.VERSION.SDK_INT < Build.VERSION_CODES.S && pipSupported()) {
            try {
                enterPictureInPictureMode(pipParams())
            } catch (e: Exception) {
                // the head unit refused (PiP turned off for this app): stay as we are
            }
        }
    }

    override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean, newConfig: Configuration) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        systemChannel?.invokeMethod("pipChanged", isInPictureInPictureMode)
    }

    private val LOG_CHANNEL = "org.dragonpilot.opview/log"

    // Android 10+：存到「下載/opview/」（MediaStore，不需權限），再用該 content:// URI 分享
    // Android 9 以下：分享最後 100 KB 文字
    private fun shareLog(f: File): String {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            deleteOldSharedLogs()
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, f.name)
                put(MediaStore.MediaColumns.MIME_TYPE, "text/plain")
                put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/opview")
            }
            val uri = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                ?: return "error: MediaStore insert failed"
            contentResolver.openOutputStream(uri)?.use { out -> f.inputStream().use { it.copyTo(out) } }
                ?: return "error: open output failed"
            val send = Intent(Intent.ACTION_SEND).apply {
                type = "text/plain"
                putExtra(Intent.EXTRA_STREAM, uri)
                putExtra(Intent.EXTRA_SUBJECT, f.name)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            startActivity(Intent.createChooser(send, L.t("分享 opview log", "Share opview log")))
            return "ok:${L.t("下載", "Download")}/opview/${f.name}"
        }
        val text = f.readText().takeLast(100_000)
        val send = Intent(Intent.ACTION_SEND).apply {
            type = "text/plain"
            putExtra(Intent.EXTRA_SUBJECT, f.name)
            putExtra(Intent.EXTRA_TEXT, text)
        }
        startActivity(Intent.createChooser(send, L.t("分享 opview log", "Share opview log")))
        return "text"
    }

    /** 「下載/opview/」裡 opview 自己存的舊檔只留 3 天內的（App 刪自己建立的 MediaStore 檔不需權限） */
    @RequiresApi(Build.VERSION_CODES.Q)
    private fun deleteOldSharedLogs() {
        try {
            val cutoffSec = System.currentTimeMillis() / 1000 - 3L * 24 * 3600
            contentResolver.delete(
                MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                "${MediaStore.MediaColumns.RELATIVE_PATH} LIKE ? AND " +
                    "${MediaStore.MediaColumns.DISPLAY_NAME} LIKE ? AND " +
                    "${MediaStore.MediaColumns.DATE_ADDED} < ?",
                arrayOf(Environment.DIRECTORY_DOWNLOADS + "/opview%", "opview-log-%", cutoffSec.toString()))
        } catch (_: Exception) {
            // 其他 App 建立的同名檔或系統不允許：略過
        }
    }

    // ---- 起步提醒聲音 ----
    // 語音：TextToSpeech，優先使用 Google 文字轉語音引擎（com.google.android.tts），語言 zh-TW；
    // 使用 Google 台灣中文的預設聲音（男聲或女聲依系統「文字轉語音」設定）。
    // 音訊用途：媒體（v2.0.5 起；原本是導航語音，部分機型（OPPO ColorOS 實測）會播放成功卻聽不到）。播放時要求短暫焦點，音樂會壓低。
    private var tts: android.speech.tts.TextToSpeech? = null
    private var ttsReady = false
    private var pendingSpeech: String? = null

    // Android 11 以上（targetSdk 30+）：AndroidManifest 必須在 <queries> 宣告 TTS_SERVICE，
    // 否則看不到任何文字轉語音引擎 → TextToSpeech 初始化失敗、完全沒有語音（v30 以前的問題）。
    private var ttsNoVoice = false
    private var ttsEngine = "-"

    /** 回傳目前狀態（給 Dart 寫入 log、顯示在試聽按鈕下方） */
    private fun speakAlert(text: String): String {
        if (text.isEmpty() && tts != null) return L.t("沒有文字", "No text")
        val t = tts
        if (t == null) {
            pendingSpeech = text.ifEmpty { null } // 空字串：只初始化引擎（alertSoundPrepare）
            val listener = android.speech.tts.TextToSpeech.OnInitListener { status ->
                if (status == android.speech.tts.TextToSpeech.SUCCESS) {
                    tts?.let { e ->
                        val lang = applyTtsLanguage(e)
                        // 語速：顯示設定「說話速度」（預設 1.25 倍，原本固定 1.4；只改速度，不改字數、音高）
                        e.setSpeechRate(alertSpeechRate)
                        e.setAudioAttributes(android.media.AudioAttributes.Builder()
                            .setUsage(android.media.AudioAttributes.USAGE_MEDIA)
                            .setContentType(android.media.AudioAttributes.CONTENT_TYPE_SPEECH).build())
                        e.setOnUtteranceProgressListener(object : android.speech.tts.UtteranceProgressListener() {
                            override fun onStart(utteranceId: String?) {}
                            override fun onDone(utteranceId: String?) {
                                if (utteranceId?.startsWith("cache:") == true) runOnUiThread { onVoiceCached(utteranceId) }
                                else if (utteranceId == ASSISTANT_UTTERANCE) runOnUiThread {
                                    abandonAlertFocus()
                                    // 念完通知 Dart（回答是問句時自動接著聆聽）
                                    try { systemChannel?.invokeMethod("assistantSpeakDone", null) } catch (_: Exception) {}
                                }
                                else if (utteranceId == "opview-stopgo") runOnUiThread { abandonAlertFocus() }
                            }
                            // 被 QUEUE_FLUSH（起步提醒的即時語音）清掉的預先合成：之後重排（API 23+ 才會呼叫）
                            override fun onStop(utteranceId: String?, interrupted: Boolean) {
                                if (utteranceId?.startsWith("cache:") == true) runOnUiThread { onVoiceCacheFailed(utteranceId, -2) }
                            }
                            @Deprecated("Deprecated in Java")
                            override fun onError(utteranceId: String?) {
                                if (utteranceId?.startsWith("cache:") == true) runOnUiThread { onVoiceCacheFailed(utteranceId, -1) }
                                else if (utteranceId == ASSISTANT_UTTERANCE) onAssistantSpeechError("onError")
                                else onSpeechError("onError")
                            }
                            override fun onError(utteranceId: String?, errorCode: Int) {
                                if (utteranceId?.startsWith("cache:") == true) runOnUiThread { onVoiceCacheFailed(utteranceId, errorCode) }
                                else if (utteranceId == ASSISTANT_UTTERANCE) onAssistantSpeechError("錯誤碼 $errorCode")
                                else onSpeechError("錯誤碼 $errorCode")
                            }
                        })
                        ttsReady = true
                        nativeLog("提醒聲音：文字轉語音就緒（引擎 $ttsEngine，語言 $lang）")
                        if (ttsNoVoice) {
                            nativeLog("提醒聲音：手機沒有這個語言的語音資料，改播嗶嗶聲")
                            pendingSpeech = null
                            beepFallback()
                        } else {
                            pendingSpeech?.let { p -> speakNow(e, p) }
                            pendingSpeech = null
                            cacheVoices()
                        }
                    }
                } else {
                    // 沒有可用的語音引擎：改用嗶嗶聲，下次再重新初始化
                    nativeLog("提醒聲音：文字轉語音初始化失敗（status=$status，引擎 $ttsEngine），改播嗶嗶聲")
                    pendingSpeech = null
                    try { tts?.shutdown() } catch (_: Exception) {}
                    tts = null
                    ttsReady = false
                    beepFallback()
                }
            }
            val google = "com.google.android.tts"
            val hasGoogle = try { packageManager.getPackageInfo(google, 0); true } catch (e: Exception) { false }
            ttsEngine = if (hasGoogle) google else L.t("系統預設", "system default")
            tts = if (hasGoogle) android.speech.tts.TextToSpeech(this, listener, google)
                  else android.speech.tts.TextToSpeech(this, listener)
            return L.t("語音引擎初始化中（$ttsEngine），完成後播放", "Starting the voice engine ($ttsEngine), will play when ready")
        }
        if (!ttsReady) {
            pendingSpeech = text
            return L.t("語音引擎初始化中（$ttsEngine），完成後播放", "Starting the voice engine ($ttsEngine), will play when ready")
        }
        if (ttsNoVoice) {
            val err = beepFallback()
            return noVoiceText() + L.t("，改播嗶嗶聲", "; playing a beep") + (err?.let { " ($it)" } ?: "")
        }
        val r = speakNow(t, text)
        return if (r == android.speech.tts.TextToSpeech.SUCCESS) L.t("語音播放中（$ttsEngine）", "Speaking ($ttsEngine)")
               else { beepFallback(); L.t("語音播放失敗（speak=$r），改播嗶嗶聲", "Voice failed (speak=$r); playing a beep") }
    }

    private val nativePrefs by lazy { getSharedPreferences("opview_native", MODE_PRIVATE) }

    /** 語音引擎的語言跟 App 介面（dp1.0）：中文 = zh-TW（沒有就一般中文），英文 = en-US。回傳 log 用的說明 */
    private fun applyTtsLanguage(e: android.speech.tts.TextToSpeech): String {
        val ok = android.speech.tts.TextToSpeech.LANG_AVAILABLE
        val first = if (L.en) java.util.Locale.US else java.util.Locale.TAIWAN
        val second = if (L.en) java.util.Locale.ENGLISH else java.util.Locale.CHINESE
        val a = e.setLanguage(first)
        if (a >= ok) { ttsNoVoice = false; return first.toLanguageTag() }
        val b = e.setLanguage(second)
        ttsNoVoice = b < ok
        return if (b >= ok) second.toLanguageTag() else "沒有語音資料（${first.toLanguageTag()}=$a, ${second.toLanguageTag()}=$b）"
    }

    /** 丟掉預先合成的語音（改語速、改語言時） */
    private fun dropCachedVoices() {
        voiceCacheTexts.clear()
        try { tts?.stop() } catch (_: Exception) {}
        voiceClips.values.forEach { it.track.release() }
        voiceClips.clear()
        cacheDir.listFiles()?.forEach { if (it.name.startsWith("opview_voice_")) it.delete() }
    }

    /** Dart 切換介面語言：語音引擎換語言，舊語言的預先合成丟掉（Dart 接著會用新語言的文字重新準備） */
    private fun applyLanguage(english: Boolean) {
        if (!L.set(applicationContext, english)) return
        nativeLog("介面語言：${if (english) "English" else "繁體中文"}")
        dropCachedVoices()
        wantedVoices = emptyList()
        val t = tts ?: return
        if (ttsReady) nativeLog("提醒聲音：語音改用 ${applyTtsLanguage(t)}")
    }

    private fun noVoiceText(): String = L.t("手機沒有中文語音資料（請到系統「文字轉語音」下載中文（台灣）語音）",
        "The phone has no English voice (download one in the system text-to-speech settings)")

    // ---- Gemini 語音助理的回答（2026-11-24）----
    // 用同一個 Google 文字轉語音引擎；QUEUE_FLUSH（使用者剛問，立刻回答，蓋掉正在念的內容）。
    // 之後的起步提醒 / 警示語音也是 QUEUE_FLUSH，會蓋掉助理的回答（警示優先）。
    // 語速和起步提醒相同（alertSpeechRate，顯示設定「說話速度」）
    private fun speakAssistant(text: String): String {
        if (text.isEmpty()) return L.t("沒有文字", "No text")
        val t = tts ?: return speakAlert(text) // 引擎還沒建立：建立後播這一則
        if (!ttsReady) { pendingSpeech = text; return L.t("語音引擎初始化中，完成後播放", "Starting the voice engine, will play when ready") }
        if (ttsNoVoice) return noVoiceText()
        requestAlertFocus(20000)
        val r = t.speak(text, android.speech.tts.TextToSpeech.QUEUE_FLUSH, null, ASSISTANT_UTTERANCE)
        return if (r == android.speech.tts.TextToSpeech.SUCCESS) L.t("語音播放中（$ttsEngine）；${mediaVolumeNote()}", "Speaking ($ttsEngine); ${mediaVolumeNote()}")
               else { abandonAlertFocus(); L.t("播放失敗（speak 回傳 $r）", "Playback failed (speak returned $r)") }
    }

    /** 改語速：套用到語音引擎，並丟掉舊語速預先合成的語音（起步提醒的 WAV），用新語速重新合成 */
    private fun applySpeechRate(r: Float): String {
        val rate = (Math.round(r.coerceIn(0.6f, 2.0f) * 100) / 100f)
        if (rate == alertSpeechRate) return "語速 $rate 倍（沒有變）"
        val old = alertSpeechRate
        alertSpeechRate = rate
        nativePrefs.edit().putFloat(SPEECH_RATE_KEY, rate).apply()
        dropCachedVoices()
        val t = tts
        t?.setSpeechRate(rate)
        nativeLog("語速：$old → $rate 倍（語音助理、起步提醒），重新預先合成語音")
        if (t != null && ttsReady && !ttsNoVoice) cacheVoices()
        return "語速 $rate 倍"
    }

    private fun onAssistantSpeechError(why: String) {
        runOnUiThread {
            abandonAlertFocus()
            nativeLog("Gemini 語音助理：回答播放失敗（$why）")
        }
    }

    private fun onSpeechError(why: String) {
        runOnUiThread {
            abandonAlertFocus()
            nativeLog("提醒聲音：語音播放失敗（$why），改播嗶嗶聲")
            beepFallback()
        }
    }

    // ---- 嗶嗶聲 WAV ----
    // 嗶嗶聲播放 App 內建的 assets/sounds/beep.wav（Flutter asset），失敗時改用程式產生的短音（beepAlert）。
    // Google 語音不使用音檔（speakAlert）。
    private var wavPlayer: android.media.MediaPlayer? = null

    /** 播放 Flutter asset 的 WAV；成功回傳 null，失敗回傳原因 */
    private fun playAssetWav(asset: String): String? {
        val key = try {
            io.flutter.FlutterInjector.instance().flutterLoader().getLookupKeyForAsset(asset)
        } catch (e: Exception) { return L.t("找不到 Flutter asset 路徑：${e.message}", "Flutter asset path not found: ${e.message}") }
        val mp = android.media.MediaPlayer()
        return try {
            mp.setAudioAttributes(android.media.AudioAttributes.Builder()
                .setUsage(android.media.AudioAttributes.USAGE_MEDIA)
                .setContentType(android.media.AudioAttributes.CONTENT_TYPE_SPEECH).build())
            try {
                assets.openFd(key).use { afd -> mp.setDataSource(afd.fileDescriptor, afd.startOffset, afd.length) }
            } catch (e: java.io.FileNotFoundException) {
                mp.release()
                return L.t("沒有 $asset", "missing $asset")
            } catch (e: java.io.IOException) {
                // APK 裡被壓縮（一般 wav 不會）：複製到快取再播
                val f = File(cacheDir, asset.substringAfterLast('/'))
                assets.open(key).use { input -> f.outputStream().use { input.copyTo(it) } }
                mp.setDataSource(f.absolutePath)
            }
            mp.setOnCompletionListener { p -> p.release(); if (wavPlayer === p) wavPlayer = null; abandonAlertFocus() }
            mp.setOnErrorListener { p, what, extra ->
                nativeLog("提醒聲音：$asset 播放錯誤（$what/$extra）")
                p.release(); if (wavPlayer === p) wavPlayer = null
                abandonAlertFocus()
                true
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) speakerDevice()?.let { mp.setPreferredDevice(it) }
            mp.prepare()
            wavPlayer?.let { try { it.stop() } catch (_: Exception) {}; it.release() }
            wavPlayer = mp
            requestAlertFocus()
            mp.start()
            mainHandler.postDelayed({
                try {
                    if (wavPlayer === mp) {
                        val dev = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) deviceName(mp.routedDevice?.type) else L.t("未知", "unknown")
                        nativeLog("提醒聲音：MediaPlayer 播放位置 ${mp.currentPosition} ms，實際輸出 $dev")
                    }
                } catch (_: Exception) {}
            }, 300)
            null
        } catch (e: Exception) {
            try { mp.release() } catch (_: Exception) {}
            "${e.javaClass.simpleName}: ${e.message}"
        }
    }

    /** 語音失敗時的嗶嗶聲：先播 beep.wav，失敗再用程式產生的短音；成功回傳 null */
    private fun beepFallback(): String? = playAssetWav("assets/sounds/beep.wav")?.let { beepAlert() }

    // ---- 提醒聲音：低延遲播放（v2.0.3）----
    // v2.0.2 的「藍牙先送 0.8 秒靜音」已取消（聲音會晚 0.8 秒）。改為把延遲降到最低：
    //   - 嗶嗶聲：App 啟動時把 beep.wav 預先載入 SoundPool，觸發時直接播放（不再每次建立 MediaPlayer＋prepare，
    //     實測 log 從觸發到開始播放 110～630 ms）。
    //   - Google 語音：文字轉語音就緒後，先把兩句提醒（綠燈／前車）合成成 WAV 存在手機，也載入 SoundPool；
    //     觸發時直接播放，不必每次即時合成（即時合成要 0.3～1 秒，網路語音更久）。還沒合成好時改用即時語音。
    //   - 播放期間要求短暫音訊焦點（音樂壓低），3 秒後放掉。
    // 無法避免的延遲：偵測條件需持續 0.3 秒（sunnypilot 設定）、comma → 手機的資料傳輸、藍牙輸出本身約 0.15～0.3 秒。
    private var focusRequest: Any? = null // android.media.AudioFocusRequest（API 26+）
    // 語速（2026-11-24 依使用者：語音助理、起步提醒共用同一個語速，在顯示設定「語音助理 → 說話速度」設定）。
    // 原本固定 1.4 倍；預設改 1.25。存在 opview_native 偏好，App 啟動時（configureFlutterEngine）就讀回來，
    // 語音引擎初始化與預先合成一開始就用設定的語速。改語速時重新合成起步提醒（見 applySpeechRate）
    private var alertSpeechRate = SPEECH_RATE_DEFAULT
    // v2.0.5：SoundPool 改成預先載入的 AudioTrack（MODE_STATIC）。
    //   OPPO CPH2641（Android 14）實測：設定裡試聽聽得到，開車時 SoundPool.play() 回傳成功、log 寫「播放中」，但整趟沒有聲音。
    //   AudioTrack 可以讀回「實際播出的位置」與「實際輸出裝置」，播放 0.4 秒後檢查：
    //   位置沒有前進 → 判定系統沒有播出，立刻改用 MediaPlayer（嗶嗶聲）或即時語音，並寫入 log。
    private class Clip(val track: android.media.AudioTrack, val frames: Int, val rate: Int)
    private var beepClip: Clip? = null
    private var beepClipError: String? = null
    private val voiceClips = mutableMapOf<String, Clip>()       // 文字 → 預先合成的語音
    private val voiceCacheTexts = mutableMapOf<String, String>() // cache:N → 文字
    private var wantedVoices = listOf<String>()
    private val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())

    /** 16-bit PCM WAV → (聲道, 取樣率, PCM)；格式不符回傳 null */
    private fun wavPcm(b: ByteArray): Triple<Int, Int, ByteArray>? {
        if (b.size < 44 || String(b, 0, 4, Charsets.US_ASCII) != "RIFF" || String(b, 8, 4, Charsets.US_ASCII) != "WAVE") return null
        fun le16(i: Int) = (b[i].toInt() and 0xff) or ((b[i + 1].toInt() and 0xff) shl 8)
        fun le32(i: Int) = le16(i) or (le16(i + 2) shl 16)
        var pos = 12
        var channels = 1; var rate = 0; var bits = 0
        while (pos + 8 <= b.size) {
            val id = String(b, pos, 4, Charsets.US_ASCII); val len = le32(pos + 4)
            if (len < 0) return null
            if (id == "fmt ") { channels = le16(pos + 10); rate = le32(pos + 12); bits = le16(pos + 22) }
            if (id == "data") {
                if (bits != 16 || rate <= 0 || channels !in 1..2) return null
                val frame = 2 * channels
                val n = (minOf(len, b.size - pos - 8) / frame) * frame
                return Triple(channels, rate, b.copyOfRange(pos + 8, pos + 8 + n))
            }
            pos += 8 + len + (len and 1)
        }
        return null
    }

    /** WAV → 預先載入的 AudioTrack；失敗回傳 null（原因寫入 log） */
    private fun makeClip(wav: ByteArray, label: String): Clip? {
        val (channels, rate, pcm) = wavPcm(wav) ?: run { nativeLog("提醒聲音：$label 不是 16-bit PCM WAV"); return null }
        return makeClipPcm(channels, rate, pcm, label)
    }

    /** 16-bit PCM → 預先載入的 AudioTrack（MODE_STATIC）；失敗回傳 null（原因寫入 log） */
    private fun makeClipPcm(channels: Int, rate: Int, pcm: ByteArray, label: String): Clip? {
        if (pcm.isEmpty()) return null
        return try {
            val format = android.media.AudioFormat.Builder()
                .setSampleRate(rate)
                .setEncoding(android.media.AudioFormat.ENCODING_PCM_16BIT)
                .setChannelMask(if (channels == 2) android.media.AudioFormat.CHANNEL_OUT_STEREO else android.media.AudioFormat.CHANNEL_OUT_MONO)
                .build()
            val track = android.media.AudioTrack(alertAttrs(), format, pcm.size,
                android.media.AudioTrack.MODE_STATIC, android.media.AudioManager.AUDIO_SESSION_ID_GENERATE)
            val written = track.write(pcm, 0, pcm.size)
            if (written != pcm.size || track.state != android.media.AudioTrack.STATE_INITIALIZED) {
                track.release()
                nativeLog("提醒聲音：$label 預先載入失敗（write=$written, state=${track.state}）")
                return null
            }
            forceSpeaker(track)
            Clip(track, pcm.size / (2 * channels), rate)
        } catch (e: Exception) {
            nativeLog("提醒聲音：$label 預先載入失敗 ${e.javaClass.simpleName}: ${e.message}")
            null
        }
    }

    /** App 啟動 / 設定變更時預先載入嗶嗶聲 */
    private fun ensureBeepClip(): Clip? {
        beepClip?.let { return it }
        if (beepClipError != null) return null
        return try {
            val key = io.flutter.FlutterInjector.instance().flutterLoader().getLookupKeyForAsset("assets/sounds/beep.wav")
            val bytes = assets.open(key).use { it.readBytes() }
            makeClip(bytes, "beep.wav").also { beepClip = it; if (it == null) beepClipError = "載入失敗" }
        } catch (e: Exception) {
            beepClipError = "${e.javaClass.simpleName}: ${e.message}"
            nativeLog("提醒聲音：beep.wav 預先載入失敗 $beepClipError")
            null
        }
    }

    // 近距離警示：單聲嗶（1.6 kHz、180 ms），與起步提醒的雙聲嗶（beep.wav）區隔；第一次使用時產生並預先載入
    private var proximityClip: Clip? = null

    private fun ensureProximityClip(): Clip? {
        proximityClip?.let { return it }
        return makeClip(toneWav(1600.0, 180), "近距離警示").also { proximityClip = it }
    }

    /** 巡航解除：滴滴兩聲（2.0 kHz、80 ms ×2，間隔 70 ms），類似豐田解除定速的提示音；
     *  音高比起步提醒（beep.wav 約 1 kHz 雙聲）、近距離警示（1.6 kHz 單聲）都高，聽得出差別 */
    private var disengageClip: Clip? = null
    private fun ensureDisengageClip(): Clip? {
        disengageClip?.let { return it }
        return makeClip(toneWav(2000.0, 80, count = 2, gapMs = 70), "巡航解除").also { disengageClip = it }
    }

    /** 正弦波 WAV（16-bit mono 44.1 kHz，每聲頭尾 6 ms 淡入淡出）；[count] 聲、每聲之間靜音 [gapMs] */
    private fun toneWav(freq: Double, ms: Int, count: Int = 1, gapMs: Int = 0): ByteArray {
        val rate = 44100
        val tone = rate * ms / 1000
        val gap = rate * gapMs / 1000
        val n = tone * count + gap * (count - 1)
        val fade = rate * 6 / 1000.0
        val data = java.nio.ByteBuffer.allocate(44 + n * 2).order(java.nio.ByteOrder.LITTLE_ENDIAN)
        data.put("RIFF".toByteArray(Charsets.US_ASCII)).putInt(36 + n * 2).put("WAVE".toByteArray(Charsets.US_ASCII))
        data.put("fmt ".toByteArray(Charsets.US_ASCII)).putInt(16).putShort(1).putShort(1).putInt(rate)
            .putInt(rate * 2).putShort(2).putShort(16)
        data.put("data".toByteArray(Charsets.US_ASCII)).putInt(n * 2)
        for (i in 0 until n) {
            val k = i % (tone + gap) // 這一聲裡的第幾個取樣；>= tone 是兩聲之間的靜音
            val env = if (k >= tone) 0.0 else minOf(1.0, k / fade, (tone - 1 - k) / fade)
            data.putShort((Math.sin(2.0 * Math.PI * freq * k / rate) * env * 0.85 * Short.MAX_VALUE).toInt().toShort())
        }
        return data.array()
    }

    /** 輸出裝置類型 → 中文 */
    private fun deviceName(type: Int?): String = when (type) {
        null -> L.t("未知", "unknown")
        android.media.AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> L.t("手機喇叭", "phone speaker")
        android.media.AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> L.t("聽筒（講電話的小喇叭，音量很小）", "earpiece (very quiet)")
        android.media.AudioDeviceInfo.TYPE_BLUETOOTH_A2DP -> L.t("藍牙", "Bluetooth")
        android.media.AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> L.t("藍牙通話（SCO）", "Bluetooth call (SCO)")
        android.media.AudioDeviceInfo.TYPE_WIRED_HEADPHONES, android.media.AudioDeviceInfo.TYPE_WIRED_HEADSET -> L.t("有線耳機", "wired headphones")
        android.media.AudioDeviceInfo.TYPE_USB_DEVICE, android.media.AudioDeviceInfo.TYPE_USB_HEADSET, android.media.AudioDeviceInfo.TYPE_USB_ACCESSORY -> "USB"
        26, 27 -> L.t("藍牙（LE）", "Bluetooth (LE)") // TYPE_BLE_HEADSET / TYPE_BLE_SPEAKER
        else -> L.t("裝置類型 $type", "device type $type")
    }

    // v2.0.6：提醒聲音固定從手機喇叭播出（不走藍牙、不走聽筒）。
    //   開車時試聽聽得到、實際提醒聽不到；固定喇叭可避開車機藍牙喚醒吃掉開頭、或系統把聲音導到聽筒／其他裝置。
    //   Google 即時語音（預先合成還沒好時才用）無法指定裝置，仍由系統決定。
    private fun speakerDevice(): android.media.AudioDeviceInfo? = try {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val am = getSystemService(AUDIO_SERVICE) as android.media.AudioManager
            am.getDevices(android.media.AudioManager.GET_DEVICES_OUTPUTS)
                .firstOrNull { it.type == android.media.AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
        } else null
    } catch (_: Exception) { null }

    private fun forceSpeaker(t: android.media.AudioTrack) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) speakerDevice()?.let { t.setPreferredDevice(it) }
    }

    /**
     * 播放預先載入的聲音；0.4 秒後檢查有沒有真的播出。
     * 沒有播出（位置沒前進）時呼叫 fallback，並寫入 log。回傳 false 表示這次無法開始播放。
     */
    private fun playClip(clip: Clip, label: String, focusMs: Long = 3000, fallback: () -> Unit): Boolean {
        val t = clip.track
        return try {
            if (t.playState != android.media.AudioTrack.PLAYSTATE_STOPPED) t.stop()
            t.reloadStaticData() // 從頭播放
            forceSpeaker(t)
            requestAlertFocus(focusMs)
            t.play()
            mainHandler.postDelayed({
                try {
                    val pos = t.playbackHeadPosition
                    val dev = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) deviceName(t.routedDevice?.type) else L.t("未知", "unknown")
                    if (pos <= 0) {
                        nativeLog("提醒聲音：$label 系統沒有播出（播放位置 0，輸出 $dev）→ 改用備用方式")
                        fallback()
                    } else {
                        nativeLog("提醒聲音：$label 已播出 ${minOf(pos, clip.frames) * 1000L / clip.rate} ms，實際輸出 $dev")
                    }
                } catch (e: Exception) {
                    nativeLog("提醒聲音：$label 播放檢查失敗 ${e.javaClass.simpleName}")
                }
            }, 400)
            true
        } catch (e: Exception) {
            nativeLog("提醒聲音：$label 播放失敗 ${e.javaClass.simpleName}: ${e.message}")
            false
        }
    }

    /** 把提醒語音合成成 WAV（文字轉語音就緒後、或設定改成語音時呼叫） */
    private fun cacheVoices() {
        val t = tts ?: return
        if (!ttsReady || ttsNoVoice) return
        for ((i, text) in wantedVoices.distinct().withIndex()) {
            if (voiceClips.containsKey(text) || voiceCacheTexts.containsValue(text)) continue
            val f = File(cacheDir, "opview_voice_${text.hashCode().toUInt()}.wav")
            val uid = "cache:$i:${text.hashCode()}"
            voiceCacheTexts[uid] = text
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
                t.synthesizeToFile(text, null, f, uid)
            }
        }
    }

    private fun onVoiceCached(uid: String) {
        val text = voiceCacheTexts.remove(uid) ?: return
        val f = File(cacheDir, "opview_voice_${text.hashCode().toUInt()}.wav")
        if (!f.exists() || f.length() < 1000) return
        trimWavSilence(f) // 去掉合成語音開頭／結尾的靜音，聲音一觸發就出來
        makeClip(f.readBytes(), "語音「$text」")?.let { c ->
            voiceClips.remove(text)?.track?.release()
            voiceClips[text] = c
            nativeLog("提醒聲音：已預先合成「$text」，之後直接播放")
        }
    }

    /**
     * 去掉 16-bit PCM WAV 開頭與結尾的靜音（各保留 30 ms），就地覆寫。
     * Google 合成的語音開頭常有 0.1～0.3 秒靜音，會讓提醒聽起來慢半拍。格式不符就不動。
     */
    private fun trimWavSilence(f: File) {
        try {
            val b = f.readBytes()
            if (b.size < 44 || String(b, 0, 4, Charsets.US_ASCII) != "RIFF" || String(b, 8, 4, Charsets.US_ASCII) != "WAVE") return
            fun le16(i: Int) = (b[i].toInt() and 0xff) or ((b[i + 1].toInt() and 0xff) shl 8)
            fun le32(i: Int) = le16(i) or (le16(i + 2) shl 16)
            var pos = 12
            var channels = 1; var rate = 0; var bits = 0; var dataPos = -1; var dataLen = 0
            while (pos + 8 <= b.size) {
                val id = String(b, pos, 4, Charsets.US_ASCII); val len = le32(pos + 4)
                if (len < 0) return
                if (id == "fmt ") { channels = le16(pos + 10); rate = le32(pos + 12); bits = le16(pos + 22) }
                if (id == "data") { dataPos = pos + 8; dataLen = minOf(len, b.size - dataPos); break }
                pos += 8 + len + (len and 1)
            }
            if (dataPos < 0 || bits != 16 || rate <= 0 || channels < 1) return
            val frame = 2 * channels
            val frames = dataLen / frame
            fun amp(fi: Int): Int { var m = 0; for (c in 0 until channels) { val o = dataPos + fi * frame + 2 * c
                val v = (le16(o) shl 16) shr 16; if (kotlin.math.abs(v) > m) m = kotlin.math.abs(v) }; return m }
            val threshold = 600 // 約 -35 dBFS
            var first = 0; while (first < frames && amp(first) < threshold) first++
            var last = frames - 1; while (last > first && amp(last) < threshold) last--
            if (first >= last) return
            val pad = rate * 30 / 1000
            val s0 = maxOf(0, first - pad); val s1 = minOf(frames, last + pad)
            val pcm = b.copyOfRange(dataPos + s0 * frame, dataPos + s1 * frame)
            // 重新寫成標準 44 bytes 標頭的 WAV
            val out = java.io.ByteArrayOutputStream()
            fun w32(v: Int) { out.write(v and 0xff); out.write((v shr 8) and 0xff); out.write((v shr 16) and 0xff); out.write((v shr 24) and 0xff) }
            fun w16(v: Int) { out.write(v and 0xff); out.write((v shr 8) and 0xff) }
            out.write("RIFF".toByteArray()); w32(36 + pcm.size); out.write("WAVE".toByteArray())
            out.write("fmt ".toByteArray()); w32(16); w16(1); w16(channels); w32(rate); w32(rate * frame); w16(frame); w16(16)
            out.write("data".toByteArray()); w32(pcm.size); out.write(pcm)
            f.writeBytes(out.toByteArray())
        } catch (_: Exception) {}
    }

    private fun onVoiceCacheFailed(uid: String, code: Int) {
        val text = voiceCacheTexts.remove(uid) ?: return
        nativeLog("提醒聲音：預先合成「$text」失敗（$code），改用即時語音")
    }

    private fun alertAttrs(): android.media.AudioAttributes = android.media.AudioAttributes.Builder()
        .setUsage(android.media.AudioAttributes.USAGE_MEDIA)
        .setContentType(android.media.AudioAttributes.CONTENT_TYPE_SPEECH).build()

    /** 目前的聲音輸出：藍牙 / 有線耳機 / USB / 手機喇叭 */
    private fun outputRoute(): String = try {
        val am = getSystemService(AUDIO_SERVICE) as android.media.AudioManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val types = am.getDevices(android.media.AudioManager.GET_DEVICES_OUTPUTS).map { it.type }.toSet()
            when {
                android.media.AudioDeviceInfo.TYPE_BLUETOOTH_A2DP in types -> L.t("藍牙", "Bluetooth")
                Build.VERSION.SDK_INT >= 31 && (26 in types || 27 in types) -> L.t("藍牙（LE）", "Bluetooth (LE)") // TYPE_BLE_HEADSET / TYPE_BLE_SPEAKER
                android.media.AudioDeviceInfo.TYPE_WIRED_HEADPHONES in types ||
                    android.media.AudioDeviceInfo.TYPE_WIRED_HEADSET in types -> L.t("有線耳機", "wired headphones")
                android.media.AudioDeviceInfo.TYPE_USB_DEVICE in types ||
                    android.media.AudioDeviceInfo.TYPE_USB_HEADSET in types -> "USB"
                else -> L.t("手機喇叭", "phone speaker")
            }
        } else {
            @Suppress("DEPRECATION")
            if (am.isBluetoothA2dpOn) L.t("藍牙", "Bluetooth") else L.t("手機喇叭", "phone speaker")
        }
    } catch (_: Exception) { L.t("未知", "unknown") }

    /** 播放期間要求短暫音訊焦點（可壓低音樂）；播完放掉 */
    private fun requestAlertFocus(holdMs: Long = 3000) {
        try {
            val am = getSystemService(AUDIO_SERVICE) as android.media.AudioManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val req = android.media.AudioFocusRequest.Builder(android.media.AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
                    .setAudioAttributes(alertAttrs()).build()
                am.requestAudioFocus(req)
                focusRequest = req
            } else {
                @Suppress("DEPRECATION")
                am.requestAudioFocus(null, android.media.AudioManager.STREAM_MUSIC,
                    android.media.AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
            }
            // 提醒最長約 2 秒：3 秒後放掉（預先載入的 AudioTrack 沒有播完回呼）
            android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({ abandonAlertFocus() }, holdMs)
        } catch (_: Exception) {}
    }

    private fun abandonAlertFocus() {
        try {
            val am = getSystemService(AUDIO_SERVICE) as android.media.AudioManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                (focusRequest as? android.media.AudioFocusRequest)?.let { am.abandonAudioFocusRequest(it) }
                focusRequest = null
            } else {
                @Suppress("DEPRECATION")
                am.abandonAudioFocus(null)
            }
        } catch (_: Exception) {}
    }

    /** TTS 即時語音（預先合成的 WAV 還沒好時才用）；回傳 speak() 的結果 */
    private fun speakNow(e: android.speech.tts.TextToSpeech, text: String): Int {
        requestAlertFocus()
        return e.speak(text, android.speech.tts.TextToSpeech.QUEUE_FLUSH, null, "opview-stopgo")
    }

    /** 媒體音量（語音、嗶嗶聲都用媒體用途，跟著媒體音量） */
    private fun mediaVolumeNote(): String = try {
        val am = getSystemService(AUDIO_SERVICE) as android.media.AudioManager
        val v = am.getStreamVolume(android.media.AudioManager.STREAM_MUSIC)
        val m = am.getStreamMaxVolume(android.media.AudioManager.STREAM_MUSIC)
        val route = outputRoute()
        val muted = Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && am.isStreamMute(android.media.AudioManager.STREAM_MUSIC)
        val vol = if (v == 0 || muted) L.t("媒體音量 $v/$m（靜音，聽不到，請調高媒體音量）", "media volume $v/$m (muted, please turn it up)") else L.t("媒體音量 $v/$m", "media volume $v/$m")
        val mode = when (am.mode) {
            android.media.AudioManager.MODE_NORMAL -> ""
            android.media.AudioManager.MODE_IN_CALL -> L.t("；通話中（聲音可能被系統壓掉）", "; in a call (sound may be suppressed)")
            android.media.AudioManager.MODE_IN_COMMUNICATION -> L.t("；網路通話模式（聲音可能改走聽筒）", "; internet call mode (sound may use the earpiece)")
            android.media.AudioManager.MODE_RINGTONE -> L.t("；來電響鈴中", "; ringing")
            else -> L.t("；音訊模式 ${am.mode}", "; audio mode ${am.mode}")
        }
        val speaker = L.t("手機喇叭", "phone speaker")
        val out = if (route == speaker) speaker else L.t("手機喇叭（固定，不走$route）", "phone speaker (fixed, not $route)")
        L.t("$vol；輸出：$out$mode", "$vol; output: $out$mode")
    } catch (_: Exception) { L.t("媒體音量未知", "media volume unknown") }

    // 嗶嗶聲：程式產生兩聲 1 kHz 短音（各 130 ms，間隔 90 ms），用 AudioTrack 播放。
    // 音訊用途與語音相同（媒體），音量跟著「媒體音量」，聽得到語音就聽得到嗶聲。
    // （原本用 ToneGenerator＋通知音量：通知音量為 0、勿擾模式、部分機型會完全沒有聲音。）
    private var beepTrack: android.media.AudioTrack? = null

    /** 成功回傳 null，失敗回傳原因（交給 Dart 寫入 log） */
    private fun beepAlert(): String? {
        return try {
            val rate = 44100
            val beepN = rate * 130 / 1000
            val gapN = rate * 90 / 1000
            val total = beepN * 2 + gapN
            val fade = rate * 5 / 1000.0 // 前後 5 ms 淡入淡出，避免爆音
            val pcm = ShortArray(total)
            for (b in 0 until 2) {
                val off = b * (beepN + gapN)
                for (i in 0 until beepN) {
                    val env = minOf(1.0, i / fade, (beepN - 1 - i) / fade)
                    pcm[off + i] = (Math.sin(2.0 * Math.PI * 1000.0 * i / rate) * env * 0.8 * Short.MAX_VALUE)
                        .toInt().toShort()
                }
            }
            beepTrack?.release()
            beepTrack = null
            val attrs = android.media.AudioAttributes.Builder()
                .setUsage(android.media.AudioAttributes.USAGE_MEDIA)
                .setContentType(android.media.AudioAttributes.CONTENT_TYPE_SONIFICATION).build()
            val format = android.media.AudioFormat.Builder()
                .setSampleRate(rate)
                .setEncoding(android.media.AudioFormat.ENCODING_PCM_16BIT)
                .setChannelMask(android.media.AudioFormat.CHANNEL_OUT_MONO).build()
            val track = android.media.AudioTrack(attrs, format, total * 2,
                android.media.AudioTrack.MODE_STATIC, android.media.AudioManager.AUDIO_SESSION_ID_GENERATE)
            val written = track.write(pcm, 0, total)
            if (written != total || track.state != android.media.AudioTrack.STATE_INITIALIZED) {
                track.release()
                return L.t("AudioTrack 初始化失敗（write=$written, state=${track.state}）", "AudioTrack failed (write=$written, state=${track.state})")
            }
            forceSpeaker(track)
            track.play()
            beepTrack = track
            android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({
                if (beepTrack === track) beepTrack = null
                track.release()
            }, total * 1000L / rate + 300)
            null
        } catch (e: Exception) {
            L.t("嗶嗶聲播放失敗：${e.javaClass.simpleName} ${e.message}", "Beep failed: ${e.javaClass.simpleName} ${e.message}")
        }
    }

    // ---- 背景執行（保留起步語音）----
    // Dart 端（app.dart）在 opview 畫面、背景執行開啟、起步提醒有開且聲音不是靜音時設為 true。
    // 離開 App（onPause，此時 Activity 仍可見，Android 12+ 允許啟動前景服務）啟動 OpviewKeepAliveService，
    // 回到 App（onResume）就停止。
    private var keepAliveWanted = false

    private fun nativeLog(msg: String) {
        try { systemChannel?.invokeMethod("nativeLog", msg) } catch (_: Exception) {}
    }

    override fun onPause() {
        super.onPause()
        if (keepAliveWanted && !isFinishing) {
            val err = OpviewKeepAliveService.start(this)
            nativeLog(if (err == null) "背景執行：啟動前景服務（通知列顯示 opview 背景執行中）"
                      else "背景執行：前景服務啟動失敗 $err")
            if (err == null) {
                // startForeground 在服務內執行，結果稍後確認
                android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({
                    OpviewKeepAliveService.lastError?.let { nativeLog("背景執行：$it") }
                }, 1500)
            }
        }
    }

    override fun onResume() {
        super.onResume()
        if (OpviewKeepAliveService.running) nativeLog("背景執行：回到 App，停止前景服務")
        OpviewKeepAliveService.stop(this)
    }

    // ---- 懸浮窗（狙擊鏡，2026-12-10）----
    // opview 不在畫面上（onStop）且 Dart 端要求時顯示，回到畫面（onStart）收起。見 OpviewFloatWindow.kt
    private val floatWin by lazy { OpviewFloatWindow(applicationContext) }

    override fun onStop() {
        super.onStop()
        if (floatWin.wanted && !isFinishing && !floatWin.showing) {
            val err = floatWin.show()
            nativeLog(if (err == null) "懸浮窗：顯示" else "懸浮窗：無法顯示（$err）")
        }
    }

    override fun onStart() {
        super.onStart()
        if (floatWin.showing) {
            floatWin.hide()
            nativeLog("懸浮窗：回到 App，收起")
        }
    }

    // Android 13+：前景服務的通知需要通知權限（沒有權限服務照樣運作，只是通知列看不到）。只詢問一次。
    private fun askNotificationPermissionOnce() {
        if (Build.VERSION.SDK_INT < 33) return
        if (checkSelfPermission("android.permission.POST_NOTIFICATIONS") == PackageManager.PERMISSION_GRANTED) return
        val prefs = getSharedPreferences("opview_native", MODE_PRIVATE)
        if (prefs.getBoolean("asked_post_notifications", false)) return
        prefs.edit().putBoolean("asked_post_notifications", true).apply()
        try { requestPermissions(arrayOf("android.permission.POST_NOTIFICATIONS"), 7301) } catch (_: Exception) {}
    }

    // 麥克風權限（Gemini 語音助理第一次按語音按鈕時才要求）：結果轉給 VoiceAssistant
    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        VoiceAssistant.onPermissionResult(requestCode, grantResults)
    }

    override fun onDestroy() {
        VoiceAssistant.dispose()
        floatWin.hide()
        OpviewKeepAliveService.stop(this)
        ObjectDetector.dispose()
        beepClip?.track?.release()
        beepClip = null
        voiceClips.values.forEach { it.track.release() }
        voiceClips.clear()
        wavPlayer?.release()
        wavPlayer = null
        beepTrack?.release()
        beepTrack = null
        tts?.shutdown()
        tts = null
        ttsReady = false
        super.onDestroy()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        installCrashRecorder()
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }

    // ---- 閃退診斷 ----
    // Java / Kotlin 例外（例如外掛在主執行緒丟出的 IllegalArgumentException）：寫到 last_crash.txt 再交給系統處理。
    // 原生崩潰（SIGSEGV 等）與 ANR 由系統記錄，下次啟動用 ApplicationExitInfo 讀出（Android 11+）。
    // 兩者都在下次啟動時由 Dart 的 AppLog 寫進 opview.log（"prev exit" 行），分享 log 就看得到。
    private fun installCrashRecorder() {
        val prev = Thread.getDefaultUncaughtExceptionHandler()
        if (prev is CrashRecorder) return
        Thread.setDefaultUncaughtExceptionHandler(CrashRecorder(File(filesDir, "last_crash.txt"), prev))
    }

    private class CrashRecorder(val file: File, val prev: Thread.UncaughtExceptionHandler?) :
        Thread.UncaughtExceptionHandler {
        override fun uncaughtException(t: Thread, e: Throwable) {
            try {
                val sw = java.io.StringWriter()
                e.printStackTrace(java.io.PrintWriter(sw))
                file.writeText("time=${System.currentTimeMillis()} thread=${t.name}\n" + sw.toString().take(20_000))
            } catch (_: Throwable) {}
            prev?.uncaughtException(t, e)
        }
    }

    private fun exitReasonName(r: Int): String = when (r) {
        1 -> "EXIT_SELF"; 2 -> "SIGNALED"; 3 -> "LOW_MEMORY"; 4 -> "CRASH(Java)"; 5 -> "CRASH_NATIVE"
        6 -> "ANR"; 7 -> "INITIALIZATION_FAILURE"; 8 -> "PERMISSION_CHANGE"; 9 -> "EXCESSIVE_RESOURCE_USAGE"
        10 -> "USER_REQUESTED"; 11 -> "USER_STOPPED"; 12 -> "DEPENDENCY_DIED"; 13 -> "OTHER"
        14 -> "FREEZER"; 15 -> "PACKAGE_STATE_CHANGE"; 16 -> "PACKAGE_UPDATED"
        else -> "UNKNOWN($r)"
    }

    /** 上次（以及之前尚未回報過的）程式結束原因；每筆只回報一次 */
    private fun lastExitReport(): List<String> {
        val out = ArrayList<String>()
        val marker = File(filesDir, "last_exit_reported.txt")
        val reported = try { marker.readText().trim().toLong() } catch (_: Exception) { 0L }
        var newest = reported
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            try {
                val am = getSystemService(ACTIVITY_SERVICE) as android.app.ActivityManager
                val infos = am.getHistoricalProcessExitReasons(packageName, 0, 5)
                for (info in infos.sortedBy { it.timestamp }) {
                    if (info.timestamp <= reported) continue
                    if (info.timestamp > newest) newest = info.timestamp
                    val ts = java.text.SimpleDateFormat("yyyy-MM-dd HH:mm:ss.SSS", java.util.Locale.US)
                        .format(java.util.Date(info.timestamp))
                    out.add("prev exit $ts ${exitReasonName(info.reason)} status=${info.status} " +
                        "importance=${info.importance} desc=${info.description ?: ""}")
                    if (info.reason == 5 || info.reason == 6) { // CRASH_NATIVE / ANR
                        try {
                            info.traceInputStream?.use { ins ->
                                val bytes = ins.readBytes()
                                val lines = if (info.reason == 6) {
                                    // ANR：文字 trace，只取主執行緒那段
                                    val text = String(bytes)
                                    val i = text.indexOf("\"main\"")
                                    (if (i >= 0) text.substring(i) else text).lineSequence().take(60).toList()
                                } else {
                                    // 原生崩潰：tombstone（protobuf），抽出可讀字串（signal、abort 訊息、.so 與函式名稱）
                                    Regex("[\\x20-\\x7e]{6,}").findAll(String(bytes, Charsets.ISO_8859_1))
                                        .map { it.value }
                                        .filter { it.contains(".so") || it.contains("SIG") || it.contains("Abort") ||
                                            it.contains("abort") || it.contains("fault") || it.contains("Java_") ||
                                            it.contains("::") || it.contains("cause") }
                                        .distinct().take(80).toList()
                                }
                                for (l in lines) out.add("prev exit trace: $l")
                            }
                        } catch (e: Exception) { out.add("prev exit trace 讀取失敗：${e.message}") }
                    }
                }
            } catch (e: Exception) { out.add("prev exit 查詢失敗：${e.message}") }
        }
        val crash = File(filesDir, "last_crash.txt")
        if (crash.exists()) {
            try {
                crash.readText().lineSequence().take(80).forEach { out.add("prev crash: $it") }
            } catch (_: Exception) {}
            crash.delete()
        }
        if (newest > reported) try { marker.writeText(newest.toString()) } catch (_: Exception) {}
        return out
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        L.load(applicationContext)
        ObjectDetector.register(flutterEngine, this) // 吉米 HUD 車種辨識（EfficientDet-Lite0）
        VoiceAssistant.register(flutterEngine, this) // Gemini 語音助理：語音辨識、道路截圖 / 錄影存相簿
        alertSpeechRate = nativePrefs.getFloat(SPEECH_RATE_KEY, SPEECH_RATE_DEFAULT) // 語速（顯示設定「說話速度」）
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
            if (call.method == "setKeepScreenOn") {
                val enabled = call.arguments as? Boolean ?: true
                if (enabled) {
                    window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                } else {
                    window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                }
                result.success(null)
            } else {
                result.notImplemented()
            }
        }

        // opview log：私有目錄、裝置資訊、分享
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, LOG_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "dir" -> result.success(filesDir.absolutePath)
                "lastExit" -> Thread { val r = lastExitReport(); runOnUiThread { result.success(r) } }.start()
                "info" -> {
                    val m = HashMap<String, Any>()
                    m["manufacturer"] = Build.MANUFACTURER
                    m["model"] = Build.MODEL
                    m["release"] = Build.VERSION.RELEASE
                    m["sdk"] = Build.VERSION.SDK_INT
                    try {
                        val pi = packageManager.getPackageInfo(packageName, 0)
                        m["version"] = pi.versionName ?: "?"
                        @Suppress("DEPRECATION")
                        m["build"] = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) pi.longVersionCode else pi.versionCode.toLong()
                    } catch (e: Exception) { }
                    result.success(m)
                }
                // 手機 H.264 解碼器能力（判斷硬體解碼器能不能吃 comma 的 1928×1208 串流）
                "codecs" -> {
                    val w = (call.argument<Int>("width")) ?: 1928
                    val h = (call.argument<Int>("height")) ?: 1208
                    val out = ArrayList<String>()
                    try {
                        for (ci in MediaCodecList(MediaCodecList.ALL_CODECS).codecInfos) {
                            if (ci.isEncoder || !ci.supportedTypes.any { it.equals("video/avc", true) }) continue
                            val vc = ci.getCapabilitiesForType("video/avc").videoCapabilities
                            val hw = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q)
                                (if (ci.isHardwareAccelerated) "hw" else "sw") else "?"
                            out.add("${ci.name} [$hw] 寬 ${vc.supportedWidths} 高 ${vc.supportedHeights} " +
                                "對齊 ${vc.widthAlignment}x${vc.heightAlignment} " +
                                "${w}x${h}=${vc.isSizeSupported(w, h)} " +
                                "${w}x${h}@20fps=${vc.areSizeAndRateSupported(w, h, 20.0)}")
                        }
                    } catch (e: Exception) { out.add("查詢失敗：${e.message}") }
                    // 註：之前在這裡用 MediaCodec + detached SurfaceTexture 實測 configure（configureProbe），
                    // 該 SurfaceTexture 被 GC finalize 時在 Android 16（Xiaomi）會 SIGSEGV 閃退
                    // （tombstone：SurfaceTexture_finalize → SurfaceTexture::setSurfaceTextureListener），已移除。
                    // 硬體解碼器寬度上限 1920 已確認，comma 端以 max_frame_width = 1440 處理。
                    result.success(out)
                }
                "share" -> {
                    val path = call.arguments as? String
                    if (path == null) { result.success("error"); return@setMethodCallHandler }
                    try { result.success(shareLog(File(path))) }
                    catch (e: Exception) { result.success("error: ${e.message}") }
                }
                else -> result.notImplemented()
            }
        }

        val system = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SYSTEM_CHANNEL)
        systemChannel = system
        system.setMethodCallHandler { call, result ->
            when (call.method) {
                // App 更新（2026-11-19）：開啟系統安裝畫面安裝下載好的 APK（cache/updates/，經 FileProvider 分享）
                //   回傳 "started"；Android 8+ 尚未允許「安裝未知應用程式」→ 開啟該設定頁並回傳 "needPermission"
                "installApk" -> {
                    val path = call.argument<String>("path")
                    if (path == null) { result.error("installApk", "missing path", null); return@setMethodCallHandler }
                    try {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !packageManager.canRequestPackageInstalls()) {
                            startActivity(Intent(android.provider.Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                android.net.Uri.parse("package:$packageName")))
                            result.success("needPermission"); return@setMethodCallHandler
                        }
                        val uri = androidx.core.content.FileProvider.getUriForFile(
                            this, "$packageName.updates", java.io.File(path))
                        val intent = Intent(Intent.ACTION_VIEW).apply {
                            setDataAndType(uri, "application/vnd.android.package-archive")
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(intent)
                        nativeLog("App 更新：開啟安裝畫面 ${java.io.File(path).name}")
                        result.success("started")
                    } catch (e: Exception) {
                        result.error("installApk", "${e.javaClass.simpleName}: ${e.message}", null)
                    }
                }
                // App 更新下載（v2.0.12）：交給系統 DownloadManager。原本 Dart 自己用 HTTP 下載，App 一離開前景，
                // 系統（尤其 HyperOS / MIUI）會凍結 App 或切斷它的網路 → 下載中斷失敗（使用者回報）。DownloadManager 在
                // 系統行程下載，App 在背景、被凍結都繼續，通知列顯示進度；斷線會自己等網路恢復續傳。
                // 存在 App 的外部檔案目錄 files/updates/（DownloadManager 不能寫 App 內部儲存；不需要儲存權限）
                "updateDownloadStart" -> {
                    val url = call.argument<String>("url")
                    val name = call.argument<String>("name")
                    if (url == null || name == null || name.contains('/')) {
                        result.error("updateDownload", "missing url / name", null); return@setMethodCallHandler
                    }
                    try {
                        val dm = getSystemService(DOWNLOAD_SERVICE) as android.app.DownloadManager
                        val dir = getExternalFilesDir("updates") ?: throw IllegalStateException(L.t("沒有可用的外部檔案目錄", "No external files directory"))
                        val old = getSharedPreferences("opview_native", MODE_PRIVATE).getLong("update_download_id", -1L)
                        if (old >= 0) try { dm.remove(old) } catch (_: Exception) {}
                        dir.listFiles()?.forEach { it.delete() } // 清掉舊的下載
                        val req = android.app.DownloadManager.Request(android.net.Uri.parse(url))
                            .setTitle(call.argument<String>("title") ?: L.t("opview 更新", "opview update"))
                            .setDescription(L.t("下載 opview 更新", "Downloading the opview update"))
                            .setMimeType("application/vnd.android.package-archive")
                            .setNotificationVisibility(android.app.DownloadManager.Request.VISIBILITY_VISIBLE)
                            .setDestinationInExternalFilesDir(this, "updates", name)
                            .setAllowedOverMetered(true)
                            .setAllowedOverRoaming(true)
                        val id = dm.enqueue(req)
                        getSharedPreferences("opview_native", MODE_PRIVATE).edit().putLong("update_download_id", id).apply()
                        nativeLog("App 更新：系統下載開始 $name（id $id）")
                        result.success(mapOf("id" to id, "path" to File(dir, name).absolutePath))
                    } catch (e: Exception) {
                        result.error("updateDownload", "${e.javaClass.simpleName}: ${e.message}", null)
                    }
                }
                "updateDownloadQuery" -> {
                    val id = (call.argument<Number>("id") ?: -1L).toLong()
                    try {
                        val dm = getSystemService(DOWNLOAD_SERVICE) as android.app.DownloadManager
                        dm.query(android.app.DownloadManager.Query().setFilterById(id)).use { c ->
                            if (c == null || !c.moveToFirst()) { result.success(mapOf("status" to "missing")); return@use }
                            fun long(col: String) = c.getLong(c.getColumnIndexOrThrow(col))
                            val st = c.getInt(c.getColumnIndexOrThrow(android.app.DownloadManager.COLUMN_STATUS))
                            val status = when (st) {
                                android.app.DownloadManager.STATUS_PENDING -> "pending"
                                android.app.DownloadManager.STATUS_RUNNING -> "running"
                                android.app.DownloadManager.STATUS_PAUSED -> "paused"
                                android.app.DownloadManager.STATUS_SUCCESSFUL -> "successful"
                                android.app.DownloadManager.STATUS_FAILED -> "failed"
                                else -> "unknown"
                            }
                            result.success(mapOf("status" to status,
                                "got" to long(android.app.DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR),
                                "total" to long(android.app.DownloadManager.COLUMN_TOTAL_SIZE_BYTES),
                                "reason" to c.getInt(c.getColumnIndexOrThrow(android.app.DownloadManager.COLUMN_REASON))))
                        }
                    } catch (e: Exception) {
                        result.error("updateDownload", "${e.javaClass.simpleName}: ${e.message}", null)
                    }
                }
                "updateDownloadCancel" -> {
                    val id = (call.argument<Number>("id") ?: -1L).toLong()
                    try { (getSystemService(DOWNLOAD_SERVICE) as android.app.DownloadManager).remove(id) } catch (_: Exception) {}
                    getSharedPreferences("opview_native", MODE_PRIVATE).edit().remove("update_download_id").apply()
                    result.success(true)
                }
                // whether going Home shrinks the app to a floating window
                "setPipEnabled" -> {
                    pipEnabled = call.arguments as? Boolean ?: false
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && pipSupported()) {
                        try {
                            setPictureInPictureParams(pipParams())
                        } catch (e: Exception) {
                            // not allowed on this head unit
                        }
                    }
                    result.success(pipSupported())
                }
                // 0..1 for this app's window only; below 0 hands brightness back to the system
                "setBrightness" -> {
                    val value = (call.arguments as? Number)?.toFloat() ?: -1f
                    val attrs = window.attributes
                    attrs.screenBrightness = if (value < 0f) {
                        WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
                    } else {
                        value.coerceIn(0.01f, 1f)
                    }
                    window.attributes = attrs
                    result.success(null)
                }
                // 以系統瀏覽器開啟網址（OP 設定網頁 http://<comma IP>:5088）
                "openUrl" -> {
                    val url = call.arguments as? String
                    if (url == null) { result.success(false) } else {
                        try {
                            val i = Intent(Intent.ACTION_VIEW, android.net.Uri.parse(url))
                            i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(i)
                            result.success(true)
                        } catch (e: Exception) { result.success(false) }
                    }
                }
                // 前車起步 / 綠燈起步提醒聲音：{mode: voice|beep, text}
                "setBackgroundKeepAlive" -> {
                    keepAliveWanted = call.arguments as? Boolean ?: false
                    if (keepAliveWanted) askNotificationPermissionOnce()
                    result.success(true)
                }
                // 懸浮窗（2026-12-10）：設定 {wanted, size, opacity, accent, stopGo, icon}
                "floatConfig" -> {
                    (call.arguments as? Map<*, *>)?.let { floatWin.configure(it) }
                    result.success(true)
                }
                // 懸浮窗狀態 {lead, dist, alert, standstill}（Dart 有變化才送）
                "floatState" -> {
                    (call.arguments as? Map<*, *>)?.let { floatWin.update(it) }
                    result.success(true)
                }
                // 是否已允許「顯示在其他應用程式上層」
                "floatCanDraw" -> result.success(OpviewFloatWindow.canDraw(this))
                // 開啟「顯示在其他應用程式上層」設定頁
                "floatOpenPermission" -> result.success(OpviewFloatWindow.openPermission(this))
                // 預先準備提醒聲音（Dart 在設定變更、App 啟動時呼叫）：{mode, texts}
                "alertSoundPrepare" -> {
                    val mode = call.argument<String>("mode") ?: "mute"
                    wantedVoices = call.argument<List<String>>("texts") ?: emptyList()
                    if (mode != "mute") ensureBeepClip()
                    if (mode == "voice") {
                        if (tts == null) speakAlert("")   // 只初始化引擎（空字串不會發聲）
                        cacheVoices()
                    }
                    result.success(true)
                }
                // Gemini 語音助理的回答（2026-11-24）
                "assistantSpeak" -> {
                    val a = call.arguments
                    result.success(speakAssistant((a as? String) ?: call.argument<String>("text") ?: ""))
                }
                // 語速（顯示設定「語音助理 → 說話速度」）：語音助理、起步提醒共用
                // 介面語言（dp1.0，lib/common/i18n.dart）："zh" / "en"
                "setLanguage" -> { applyLanguage(call.arguments == "en"); result.success(null) }
                "setSpeechRate" -> result.success(applySpeechRate((call.arguments as? Number)?.toFloat() ?: SPEECH_RATE_DEFAULT))
                "assistantStopSpeak" -> {
                    try { tts?.stop() } catch (_: Exception) {}
                    abandonAlertFocus()
                    result.success(null)
                }
                "alertSound" -> {
                    val mode = call.argument<String>("mode") ?: "beep"
                    val text = call.argument<String>("text") ?: ""
                    val vol = mediaVolumeNote()
                    if (mode == "voice") {
                        val clip = voiceClips[text]
                        if (clip != null && playClip(clip, "語音「$text」") { tts?.let { speakNow(it, text) } ?: beepFallback() }) {
                            result.success(L.t("Google 語音（預先合成）播放中；$vol", "Google voice (prepared) playing; $vol"))
                        } else {
                            result.success(L.t("Google 語音：${speakAlert(text)}（即時合成）；$vol", "Google voice: ${speakAlert(text)} (live); $vol"))
                        }
                    } else {
                        val bc = ensureBeepClip()
                        if (bc != null && playClip(bc, "嗶嗶聲") { playAssetWav("assets/sounds/beep.wav")?.let { e -> nativeLog("提醒聲音：備用 MediaPlayer 失敗 $e"); beepAlert() } }) {
                            result.success(L.t("嗶嗶聲（預先載入）播放中；$vol", "Beep (preloaded) playing; $vol")); return@setMethodCallHandler
                        }
                        val asset = call.argument<String>("asset") ?: "assets/sounds/beep.wav"
                        val wavErr = playAssetWav(asset)
                        if (wavErr == null) { result.success(L.t("嗶嗶聲（beep.wav）播放中；$vol", "Beep (beep.wav) playing; $vol")); return@setMethodCallHandler }
                        val err = beepAlert()
                        if (err == null) result.success(L.t("$wavErr → 程式產生的嗶嗶聲已播放；$vol", "$wavErr → generated beep played; $vol"))
                        else result.error("beep", "$wavErr；$err；$vol", null)
                    }
                }
                // 近距離警示：單聲嗶（不受起步提醒的聲音設定影響）
                "proximityBeep" -> {
                    val clip = ensureProximityClip()
                    if (clip != null && playClip(clip, "近距離警示") { beepAlert() }) {
                        result.success(L.t("單聲嗶播放中；${mediaVolumeNote()}", "Beep playing; ${mediaVolumeNote()}"))
                    } else {
                        val err = beepAlert()
                        if (err == null) result.success(L.t("改用程式產生的嗶嗶聲；${mediaVolumeNote()}", "Generated beep; ${mediaVolumeNote()}"))
                        else result.error("beep", err, null)
                    }
                }
                "disengageBeep" -> {
                    val clip = ensureDisengageClip()
                    if (clip != null && playClip(clip, "巡航解除") { beepAlert() }) {
                        result.success(L.t("滴滴兩聲播放中；${mediaVolumeNote()}", "Two beeps playing; ${mediaVolumeNote()}"))
                    } else {
                        val err = beepAlert()
                        if (err == null) result.success(L.t("改用程式產生的嗶嗶聲；${mediaVolumeNote()}", "Generated beep; ${mediaVolumeNote()}"))
                        else result.error("beep", err, null)
                    }
                }
                "isInPip" -> result.success(
                    Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && isInPictureInPictureMode)
                "enterPip" -> {
                    if (pipEnabled && pipSupported() && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        try { result.success(enterPictureInPictureMode(pipParams())) }
                        catch (e: Exception) { result.success(false) }
                    } else { result.success(false) }
                }
                else -> result.notImplemented()
            }
        }
    }
}
