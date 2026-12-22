package org.dragonpilot.opview

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.provider.MediaStore
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

// Gemini 語音助理（2026-11-24）的手機端功能：
//   listen      Android 語音辨識（SpeechRecognizer，zh-TW），回傳辨識文字；第一次使用時才要求麥克風權限
//   cancel      取消辨識
//   saveImage   道路截圖（JPEG bytes）存到相簿「Pictures/opview」
//   saveVideo   錄好的 MP4（App 快取裡的暫存檔）搬到相簿「Movies/opview」，成功後刪掉暫存檔，
//               並跳出系統通知「錄影已儲存」顯示存放位置，點通知直接播放（v2.0.16）
//   listCaptures / captureThumb / openCapture / deleteCapture
//               顯示設定「Gemini 語音助理 → 錄影查詢」：列出、縮圖、開啟、刪除 opview 存的錄影（v2.0.16）
//               （kind = "image" 也支援，目前畫面只用 "video"）
//   askNotifyPermission
//               Android 13+ 通知權限（錄影完成通知用）：沒有權限且還沒問過就問一次；回傳 {granted}（v2.0.16）
// Android 9 以下沒有 MediaStore 相對路徑：改存 App 專屬目錄（不需權限，但相簿看不到），回傳完整路徑。
// 不記錄、不保存語音內容；辨識結果只回傳給 Dart。
object VoiceAssistant {
    private const val CHANNEL = "org.dragonpilot.opview/assistant"
    const val REQ_MIC = 7311
    private const val REQ_NOTIFY = 7312
    private const val CAPTURE_CHANNEL_ID = "opview_capture"
    private var captureNotifyId = 7400

    private var activity: Activity? = null
    private var recognizer: SpeechRecognizer? = null
    private var pending: MethodChannel.Result? = null
    /** 等待麥克風權限的辨識請求（權限結果回來後繼續） */
    private var waitingPermission: Pair<String, MethodChannel.Result>? = null

    fun register(engine: FlutterEngine, act: Activity) {
        activity = act
        MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "available" -> result.success(SpeechRecognizer.isRecognitionAvailable(act))
                "listen" -> listen(call.argument<String>("lang") ?: "zh-TW", result)
                "cancel" -> { finish(mapOf("error" to "cancelled")); result.success(null) }
                "saveImage" -> {
                    val bytes = call.argument<ByteArray>("bytes")
                    val name = call.argument<String>("name") ?: "opview_${System.currentTimeMillis()}.jpg"
                    if (bytes == null) { result.success(mapOf("error" to L.t("沒有圖片資料", "No image data"))); return@setMethodCallHandler }
                    Thread {
                        val r = try { saveImage(act, bytes, name) } catch (e: Exception) { mapOf("error" to "${e.javaClass.simpleName} ${e.message}") }
                        act.runOnUiThread { result.success(r) }
                    }.start()
                }
                "saveVideo" -> {
                    val path = call.argument<String>("path")
                    val name = call.argument<String>("name") ?: File(path ?: "x.mp4").name
                    val seconds = call.argument<Int>("seconds") ?: 0
                    if (path == null) { result.success(mapOf("error" to L.t("沒有檔案路徑", "No file path"))); return@setMethodCallHandler }
                    Thread {
                        val r = try { saveVideo(act, File(path), name, seconds) } catch (e: Exception) { mapOf("error" to "${e.javaClass.simpleName} ${e.message}") }
                        act.runOnUiThread { result.success(r) }
                    }.start()
                }
                // 錄影完成通知的權限（v2.0.16）：在設定畫面（開啟語音助理、打開錄影查詢）時才問，
                // 不在「開始錄影」時問 —— 那時多半在開車，不該跳系統對話框。只問一次（使用者拒絕後不再打擾）。
                "askNotifyPermission" -> {
                    if (Build.VERSION.SDK_INT < 33) { result.success(mapOf("granted" to true)); return@setMethodCallHandler }
                    val granted = act.checkSelfPermission("android.permission.POST_NOTIFICATIONS") == PackageManager.PERMISSION_GRANTED
                    if (!granted) {
                        val prefs = act.getSharedPreferences("opview_native", Context.MODE_PRIVATE)
                        if (!prefs.getBoolean("asked_capture_notifications", false)) {
                            prefs.edit().putBoolean("asked_capture_notifications", true).apply()
                            try { act.requestPermissions(arrayOf("android.permission.POST_NOTIFICATIONS"), REQ_NOTIFY) } catch (_: Exception) {}
                        }
                    }
                    result.success(mapOf("granted" to granted))
                }
                // ---- 顯示設定「錄影查詢」（v2.0.16）----
                "listCaptures" -> {
                    val kind = call.argument<String>("kind") ?: "video"
                    Thread {
                        val r: Any = try { listCaptures(act, kind) } catch (e: Exception) { mapOf("error" to "${e.javaClass.simpleName} ${e.message}") }
                        act.runOnUiThread { result.success(r) }
                    }.start()
                }
                "captureThumb" -> {
                    val id = call.argument<String>("id")
                    val kind = call.argument<String>("kind") ?: "video"
                    if (id == null) { result.success(null); return@setMethodCallHandler }
                    thumbExecutor.execute {
                        val b = try { captureThumb(act, id, kind) } catch (e: Exception) { null }
                        act.runOnUiThread { result.success(b) }
                    }
                }
                "openCapture" -> {
                    val id = call.argument<String>("id")
                    val kind = call.argument<String>("kind") ?: "video"
                    result.success(if (id == null) mapOf("error" to L.t("沒有檔案", "No file")) else openCapture(act, id, kind))
                }
                "deleteCapture" -> {
                    val id = call.argument<String>("id")
                    if (id == null) { result.success(mapOf("error" to L.t("沒有檔案", "No file"))); return@setMethodCallHandler }
                    Thread {
                        val r = try { deleteCapture(act, id) } catch (e: Exception) { mapOf("error" to "${e.javaClass.simpleName} ${e.message}") }
                        act.runOnUiThread { result.success(r) }
                    }.start()
                }
                else -> result.notImplemented()
            }
        }
    }

    // ---- 錄影 / 截圖查詢（v2.0.16）----
    // Android 10 以上：查 MediaStore 裡 opview 自己存的 Movies/opview、Pictures/opview（App 自己建立的檔案不需要儲存權限）。
    //   限制：App 解除安裝再重裝後，舊檔不再屬於 opview，這裡列不出來（檔案還在，相簿 / 檔案管理看得到）。一般更新不受影響。
    // Android 9 以下：列出 App 專屬目錄（存檔時的備用位置），用 FileProvider 開啟。
    private val thumbExecutor = java.util.concurrent.Executors.newSingleThreadExecutor()

    private fun isVideo(kind: String) = kind == "video"

    private fun legacyDir(act: Activity, kind: String): File =
        File(act.getExternalFilesDir(if (isVideo(kind)) Environment.DIRECTORY_MOVIES else Environment.DIRECTORY_PICTURES) ?: act.filesDir, "opview")

    private fun listCaptures(act: Activity, kind: String): Map<String, Any> {
        val video = isVideo(kind)
        val items = mutableListOf<Map<String, Any>>()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val coll = if (video) MediaStore.Video.Media.EXTERNAL_CONTENT_URI else MediaStore.Images.Media.EXTERNAL_CONTENT_URI
            val rel = (if (video) Environment.DIRECTORY_MOVIES else Environment.DIRECTORY_PICTURES) + "/opview"
            // DURATION 只查影片：Android 10 的 Images 表不一定接受 duration 欄位（Invalid column → 整頁讀取失敗）
            val proj = if (video) arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.DISPLAY_NAME,
                MediaStore.MediaColumns.SIZE, MediaStore.MediaColumns.DATE_ADDED, MediaStore.MediaColumns.DURATION)
                else arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.DISPLAY_NAME,
                MediaStore.MediaColumns.SIZE, MediaStore.MediaColumns.DATE_ADDED)
            // RELATIVE_PATH 通常是 "Movies/opview/"；有些廠牌不帶結尾斜線，兩種都收
            val sel = "${MediaStore.MediaColumns.RELATIVE_PATH} IN (?, ?) AND ${MediaStore.MediaColumns.IS_PENDING} = 0"
            act.contentResolver.query(coll, proj, sel, arrayOf("$rel/", rel),
                "${MediaStore.MediaColumns.DATE_ADDED} DESC")?.use { c ->
                val iId = c.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
                val iName = c.getColumnIndexOrThrow(MediaStore.MediaColumns.DISPLAY_NAME)
                val iSize = c.getColumnIndexOrThrow(MediaStore.MediaColumns.SIZE)
                val iDate = c.getColumnIndexOrThrow(MediaStore.MediaColumns.DATE_ADDED)
                val iDur = if (video) c.getColumnIndexOrThrow(MediaStore.MediaColumns.DURATION) else -1
                while (c.moveToNext() && items.size < 500) {
                    val uri = android.content.ContentUris.withAppendedId(coll, c.getLong(iId))
                    items.add(mapOf(
                        "id" to uri.toString(),
                        "name" to (c.getString(iName) ?: ""),
                        "bytes" to c.getLong(iSize),
                        "time" to c.getLong(iDate) * 1000L,
                        "durationMs" to (if (iDur < 0 || c.isNull(iDur)) 0L else c.getLong(iDur)),
                    ))
                }
            }
            val where = L.t("內部儲存空間/$rel", "Internal storage/$rel")
            return mapOf("items" to items, "where" to where, "legacy" to false)
        }
        val dir = legacyDir(act, kind)
        val files = (dir.listFiles() ?: emptyArray()).filter { it.isFile && it.length() > 0 }
            .sortedByDescending { it.lastModified() }.take(500)
        for (f in files) {
            var dur = 0L
            if (video) {
                try {
                    val mmr = android.media.MediaMetadataRetriever()
                    mmr.setDataSource(f.absolutePath)
                    dur = mmr.extractMetadata(android.media.MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L
                    mmr.release()
                } catch (_: Exception) {}
            }
            items.add(mapOf("id" to f.absolutePath, "name" to f.name, "bytes" to f.length(),
                "time" to f.lastModified(), "durationMs" to dur))
        }
        return mapOf("items" to items, "where" to dir.absolutePath, "legacy" to true)
    }

    /** 縮圖 JPEG（約 320×180）；失敗回傳 null */
    private fun captureThumb(act: Activity, id: String, kind: String): ByteArray? {
        val bmp: android.graphics.Bitmap? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            act.contentResolver.loadThumbnail(Uri.parse(id), android.util.Size(320, 180), null)
        } else if (isVideo(kind)) {
            @Suppress("DEPRECATION")
            android.media.ThumbnailUtils.createVideoThumbnail(id, MediaStore.Images.Thumbnails.MINI_KIND)
        } else {
            val o = android.graphics.BitmapFactory.Options().apply { inJustDecodeBounds = true }
            android.graphics.BitmapFactory.decodeFile(id, o)
            var s = 1
            while (o.outWidth / (s * 2) >= 320) s *= 2
            android.graphics.BitmapFactory.decodeFile(id, android.graphics.BitmapFactory.Options().apply { inSampleSize = s })
        }
        bmp ?: return null
        val out = java.io.ByteArrayOutputStream()
        bmp.compress(android.graphics.Bitmap.CompressFormat.JPEG, 80, out)
        bmp.recycle()
        return out.toByteArray()
    }

    /** 用相簿 / 影片 App 開啟；Android 9 以下的 App 專屬檔案透過 FileProvider 分享 */
    private fun openCapture(act: Activity, id: String, kind: String): Map<String, Any> {
        return try {
            val uri = if (id.startsWith("content://")) Uri.parse(id)
                else androidx.core.content.FileProvider.getUriForFile(act, "${act.packageName}.updates", File(id))
            val i = Intent(Intent.ACTION_VIEW).setDataAndType(uri, if (isVideo(kind)) "video/mp4" else "image/jpeg")
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            act.startActivity(i)
            mapOf("ok" to true)
        } catch (e: android.content.ActivityNotFoundException) {
            mapOf("error" to L.t("手機上沒有可以開啟這個檔案的 App", "No app on this phone can open this file"))
        } catch (e: Exception) {
            mapOf("error" to "${e.javaClass.simpleName} ${e.message}")
        }
    }

    private fun deleteCapture(act: Activity, id: String): Map<String, Any> {
        val ok = if (id.startsWith("content://")) act.contentResolver.delete(Uri.parse(id), null, null) > 0
            else File(id).delete()
        return if (ok) mapOf("ok" to true) else mapOf("error" to L.t("刪除失敗", "Delete failed"))
    }

    fun dispose() {
        finish(mapOf("error" to "cancelled"))
        activity = null
    }

    // ---- 語音辨識 ----

    private fun listen(lang: String, result: MethodChannel.Result) {
        val act = activity ?: run { result.success(mapOf("error" to "no_activity")); return }
        if (pending != null || waitingPermission != null) { result.success(mapOf("error" to "busy")); return }
        if (!SpeechRecognizer.isRecognitionAvailable(act)) {
            result.success(mapOf("error" to "unavailable")); return
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M &&
            act.checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            waitingPermission = lang to result
            try {
                // 第一次要麥克風時一併要通知權限（Android 13+，錄影完成通知用）；結果只看第一個（麥克風）
                val perms = mutableListOf(android.Manifest.permission.RECORD_AUDIO)
                if (Build.VERSION.SDK_INT >= 33 &&
                    act.checkSelfPermission("android.permission.POST_NOTIFICATIONS") != PackageManager.PERMISSION_GRANTED) {
                    perms.add("android.permission.POST_NOTIFICATIONS")
                }
                act.requestPermissions(perms.toTypedArray(), REQ_MIC)
            } catch (e: Exception) {
                waitingPermission = null
                result.success(mapOf("error" to "permission", "detail" to (e.message ?: "")))
            }
            return
        }
        start(act, lang, result)
    }

    /** MainActivity.onRequestPermissionsResult 轉過來；是麥克風權限就回傳 true */
    fun onPermissionResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != REQ_MIC) return false
        val w = waitingPermission ?: return true
        waitingPermission = null
        val act = activity
        if (act == null || grantResults.isEmpty() || grantResults[0] != PackageManager.PERMISSION_GRANTED) {
            w.second.success(mapOf("error" to "permission"))
        } else {
            start(act, w.first, w.second)
        }
        return true
    }

    private fun start(act: Activity, lang: String, result: MethodChannel.Result) {
        pending = result
        try {
            recognizer?.destroy()
            val r = SpeechRecognizer.createSpeechRecognizer(act)
            recognizer = r
            r.setRecognitionListener(object : RecognitionListener {
                override fun onReadyForSpeech(params: Bundle?) {}
                override fun onBeginningOfSpeech() {}
                override fun onRmsChanged(rmsdB: Float) {}
                override fun onBufferReceived(buffer: ByteArray?) {}
                override fun onEndOfSpeech() {}
                override fun onPartialResults(partialResults: Bundle?) {}
                override fun onEvent(eventType: Int, params: Bundle?) {}
                override fun onError(error: Int) {
                    finish(mapOf("error" to errorName(error), "code" to error))
                }
                override fun onResults(results: Bundle?) {
                    val list = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION) ?: arrayListOf()
                    if (list.isEmpty() || list[0].isNullOrBlank()) finish(mapOf("error" to "no_match"))
                    else finish(mapOf("text" to list[0], "alternatives" to ArrayList(list.take(3))))
                }
            })
            val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                putExtra(RecognizerIntent.EXTRA_LANGUAGE, lang)
                putExtra(RecognizerIntent.EXTRA_LANGUAGE_PREFERENCE, lang)
                putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 3)
                putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, false)
                putExtra(RecognizerIntent.EXTRA_CALLING_PACKAGE, act.packageName)
            }
            r.startListening(intent)
        } catch (e: Exception) {
            finish(mapOf("error" to "start_failed", "detail" to "${e.javaClass.simpleName} ${e.message}"))
        }
    }

    private fun finish(r: Map<String, Any>) {
        val p = pending
        pending = null
        try { recognizer?.destroy() } catch (_: Exception) {}
        recognizer = null
        try { p?.success(r) } catch (_: Exception) {}
    }

    private fun errorName(code: Int): String = when (code) {
        SpeechRecognizer.ERROR_NO_MATCH -> "no_match"
        SpeechRecognizer.ERROR_SPEECH_TIMEOUT -> "timeout"
        SpeechRecognizer.ERROR_NETWORK, SpeechRecognizer.ERROR_NETWORK_TIMEOUT -> "network"
        SpeechRecognizer.ERROR_AUDIO -> "audio"
        SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> "permission"
        SpeechRecognizer.ERROR_RECOGNIZER_BUSY -> "busy"
        SpeechRecognizer.ERROR_CLIENT -> "client"
        SpeechRecognizer.ERROR_SERVER -> "server"
        else -> "error_$code"
    }

    // ---- 存到相簿 ----

    private fun saveImage(act: Activity, bytes: ByteArray, name: String): Map<String, Any> {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                put(MediaStore.MediaColumns.MIME_TYPE, "image/jpeg")
                put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_PICTURES + "/opview")
                // 拍攝時間寫成現在（v2.0.16）：避免部分相簿（如小米）把檔案排到時間軸很後面
                put(MediaStore.MediaColumns.DATE_TAKEN, System.currentTimeMillis())
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val uri = act.contentResolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
                ?: return mapOf("error" to "MediaStore insert failed")
            act.contentResolver.openOutputStream(uri)?.use { it.write(bytes) }
                ?: return mapOf("error" to "open output failed")
            values.clear()
            values.put(MediaStore.MediaColumns.IS_PENDING, 0)
            act.contentResolver.update(uri, values, null, null)
            return mapOf("ok" to L.t("相簿 Pictures/opview/$name", "Gallery Pictures/opview/$name"))
        }
        val dir = File(act.getExternalFilesDir(Environment.DIRECTORY_PICTURES) ?: act.filesDir, "opview")
        dir.mkdirs()
        val f = File(dir, name)
        f.writeBytes(bytes)
        return mapOf("ok" to f.absolutePath)
    }

    private fun saveVideo(act: Activity, src: File, name: String, seconds: Int = 0): Map<String, Any> {
        if (!src.exists() || src.length() == 0L) return mapOf("error" to L.t("錄影檔是空的（可能沒有收到畫面）", "The recording is empty (no video received)"))
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                put(MediaStore.MediaColumns.MIME_TYPE, "video/mp4")
                put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_MOVIES + "/opview")
                // 拍攝時間寫成現在（v2.0.16）：避免部分相簿（如小米）把檔案排到時間軸很後面
                put(MediaStore.MediaColumns.DATE_TAKEN, System.currentTimeMillis())
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val uri = act.contentResolver.insert(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, values)
                ?: return mapOf("error" to "MediaStore insert failed")
            act.contentResolver.openOutputStream(uri)?.use { out -> src.inputStream().use { it.copyTo(out) } }
                ?: return mapOf("error" to "open output failed")
            values.clear()
            values.put(MediaStore.MediaColumns.IS_PENDING, 0)
            act.contentResolver.update(uri, values, null, null)
            val size = src.length()
            src.delete()
            val where = L.t("內部儲存空間/Movies/opview/$name", "Internal storage/Movies/opview/$name")
            notifyVideoSaved(act, where, uri, seconds, size)
            return mapOf("ok" to where, "bytes" to size)
        }
        val dir = File(act.getExternalFilesDir(Environment.DIRECTORY_MOVIES) ?: act.filesDir, "opview")
        dir.mkdirs()
        val f = File(dir, name)
        val size = src.length()
        if (!src.renameTo(f)) { src.copyTo(f, overwrite = true); src.delete() }
        notifyVideoSaved(act, f.absolutePath, null, seconds, size)
        return mapOf("ok" to f.absolutePath, "bytes" to size)
    }

    // ---- 錄影完成通知（v2.0.16）----
    // 不出聲、不震動（語音助理已經念「錄影已存到相簿」），只在通知欄留下存放位置；點一下用相簿 / 影片 App 播放。
    // Android 9 以下存在 App 專屬目錄，其他 App 讀不到，點通知改成打開 opview。
    // 沒有通知權限（Android 13 以上要使用者允許）時不顯示，存檔照常。
    private fun notifyVideoSaved(act: Activity, where: String, uri: Uri?, seconds: Int, bytes: Long) {
        try {
            if (Build.VERSION.SDK_INT >= 33 &&
                act.checkSelfPermission("android.permission.POST_NOTIFICATIONS") != PackageManager.PERMISSION_GRANTED) return
            val nm = act.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                nm.createNotificationChannel(NotificationChannel(CAPTURE_CHANNEL_ID, L.t("錄影完成", "Recordings"),
                    NotificationManager.IMPORTANCE_DEFAULT).apply {
                    description = L.t("語音錄影存檔後顯示存放位置，點一下播放", "Shows where a voice recording was saved, tap to play")
                    setSound(null, null)
                    enableVibration(false)
                })
            }
            val immutable = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0
            val id = captureNotifyId++
            val open = if (uri != null)
                Intent(Intent.ACTION_VIEW).setDataAndType(uri, "video/mp4")
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            else Intent(act, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
            val pi = PendingIntent.getActivity(act, id, open, PendingIntent.FLAG_UPDATE_CURRENT or immutable)
            val mb = bytes / 1024.0 / 1024.0
            val len = if (seconds >= 60) L.t("${seconds / 60} 分 ${seconds % 60} 秒", "${seconds / 60} min ${seconds % 60} s") else L.t("$seconds 秒", "$seconds s")
            val detail = (if (seconds > 0) L.t("$len、", "$len, ") else "") + String.format("%.1f MB", mb)
            val tap = if (uri != null) L.t("點一下播放；也可以在相簿的「opview」相簿找到", "Tap to play. Also in the opview album of your gallery") else L.t("這支手機（Android 9 以下）存在 App 資料夾，相簿看不到", "On Android 9 or older it is kept in the app folder, not in the gallery")
            val b = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) Notification.Builder(act, CAPTURE_CHANNEL_ID)
                    else @Suppress("DEPRECATION") Notification.Builder(act)
            b.setSmallIcon(R.mipmap.ic_launcher)
                .setContentTitle(L.t("錄影已儲存（$detail）", "Recording saved ($detail)"))
                .setContentText(where)
                .setStyle(Notification.BigTextStyle().bigText("$where\n$tap"))
                .setContentIntent(pi)
                .setAutoCancel(true)
                .setWhen(System.currentTimeMillis())
                .setShowWhen(true)
            nm.notify(id, b.build())
        } catch (e: Exception) {
            android.util.Log.w("opview", "錄影完成通知失敗：${e.javaClass.simpleName} ${e.message}")
        }
    }
}
