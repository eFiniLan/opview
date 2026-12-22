package org.dragonpilot.opview

import android.content.Context

/**
 * 原生端的介面語言（dp1.0）：和 Dart 的 lib/common/i18n.dart 同步。
 * Dart 啟動與切換語言時呼叫 setLanguage；存在 opview_native 偏好，前景服務、通知等沒有 Dart 時也用得到。
 * nativeLog（寫進 log 的內容）固定中文，不經過這裡。
 */
object L {
    private const val KEY = "language_en"

    @Volatile var en = false
        private set

    private fun prefs(ctx: Context) = ctx.getSharedPreferences("opview_native", Context.MODE_PRIVATE)

    fun load(ctx: Context) {
        val p = prefs(ctx)
        en = if (p.contains(KEY)) p.getBoolean(KEY, false) else java.util.Locale.getDefault().language != "zh"
    }

    /** 回傳語言有沒有變 */
    fun set(ctx: Context, english: Boolean): Boolean {
        val changed = en != english
        en = english
        prefs(ctx).edit().putBoolean(KEY, english).apply()
        return changed
    }

    fun t(zh: String, english: String): String = if (en) english else zh
}
