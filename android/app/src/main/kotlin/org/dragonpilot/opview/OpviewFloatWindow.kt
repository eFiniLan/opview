package org.dragonpilot.opview

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.BlurMaskFilter
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.graphics.RectF
import android.graphics.Typeface
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowManager
import kotlin.math.abs
import kotlin.math.max

/**
 * 懸浮窗（狙擊鏡）— 2026-12-10
 *
 * 離開 opview 畫面（切到導航等其他 App）時，在所有 App 上層顯示一顆可拖曳的狙擊鏡：
 *   ・未鎖定前車：白色狙擊鏡、中心一點，沒有小車
 *   ・已鎖定前車：狙擊鏡改介面主色（顯示設定的介面配色），中間白色小車（刻度畫在車上，會切過車身）
 *     中間的圖示可改豬、羊、雞的卡通大頭（顯示設定 → 開啟或離開 APP → 懸浮窗 → 瞄準鏡圖示）
 *       res/drawable-nodpi/float_pig.png、float_sheep.png、float_chicken.png（自行繪製，去背，256 px）
 *       都不裁圓，疊在狙擊鏡上、可以超出內圈（使用者：圖片不要被內圈限制住），不超過外框
 *       刻度一樣畫在圖上面；沒鎖定前車時不畫圖示（同原本小車）
 *   ・車距 < 20 m（寫死，Dart 端判斷）：狙擊鏡改紅色，車距紅字
 *   ・車距寫在狙擊鏡正下方
 *   ・停等計時、前車起步、綠燈起步：狙擊鏡旁邊同尺寸的圓，畫法與 lib/selfdrive/ui/onroad/stop_go_overlay.dart 相同
 *     （黑色半透明圓 + 外框；起步提醒時外框 / 文字白綠交替閃爍，每秒前 40% 白；停等為琥珀「停等中」+ 白色 m:ss）。
 *     旁邊的圓放在狙擊鏡靠螢幕內側那邊（貼右邊時在左、貼左邊時在右），出現 / 消失時狙擊鏡位置不動。
 *
 * 顯示時機：MainActivity.onStop（opview 不在畫面上）且 Dart 端要求（設定開啟、在 opview 畫面）時顯示；onStart 收起。
 * 資料：Dart 端（lib/services/float_window.dart）約每 100 ms 有變化才送一次 floatState；閃爍動畫在這裡自己跑。
 * 權限：「顯示在其他應用程式上層」（SYSTEM_ALERT_WINDOW），由使用者在系統設定開啟。
 * 操作：拖曳移動、放開自動貼左右邊（位置記住）；點一下回 opview。
 */
class OpviewFloatWindow(private val ctx: Context) {
    companion object {
        private const val PREFS = "opview_float"
        private const val GREEN_RING = 0x4B00FF00
        private const val WHITE_RING = 0x4BFFFFFF
        private const val GREEN_TEXT = 0xBE00FF00.toInt()
        private const val AMBER = 0xF0FFAF03.toInt()
        private const val BALL_FILL = 0xEB10191D.toInt()
        private const val BALL_RING_IDLE = 0xFF2A3940.toInt()
        private const val RED = 0xFFE24B4A.toInt()
        private const val RED_TEXT = 0xFFF09595.toInt()
        private const val RED_BORDER = 0xFFA32D2D.toInt()
        private const val GRAY_TEXT = 0xFF888780.toInt()
        private const val CAR_DARK = 0xFF10191D.toInt()
        private const val PLATE = 0xFFB4B2A9.toInt()

        /**
         * 是否已允許「顯示在其他應用程式上層」。
         * Android 8.0 / 8.1 的已知問題：剛在系統設定開啟後 Settings.canDrawOverlays 仍可能回 false，
         * 再用 AppOps 的實際授權狀態確認一次（2026-12-10，剛開 App 偶爾誤報「尚未允許」）
         */
        fun canDraw(ctx: Context): Boolean {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
            if (Settings.canDrawOverlays(ctx)) return true
            return try {
                val ops = ctx.getSystemService(Context.APP_OPS_SERVICE) as android.app.AppOpsManager
                @Suppress("DEPRECATION")
                val mode = ops.checkOpNoThrow(android.app.AppOpsManager.OPSTR_SYSTEM_ALERT_WINDOW,
                    android.os.Process.myUid(), ctx.packageName)
                mode == android.app.AppOpsManager.MODE_ALLOWED
            } catch (_: Exception) { false }
        }

        /** 開啟系統「顯示在其他應用程式上層」設定頁 */
        fun openPermission(ctx: Context): Boolean = try {
            val i = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M)
                Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:${ctx.packageName}"))
            else Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:${ctx.packageName}"))
            i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            ctx.startActivity(i)
            true
        } catch (_: Exception) { false }
    }

    // ---- 設定（Dart：floatConfig）----
    /** Dart 端要求：設定開啟且在 opview 畫面 */
    var wanted = false
    private var sizeDp = 68f
    private var opacity = 0.9f
    private var accent = 0xFF61E3D4.toInt()
    private var showStopGo = true
    /** 瞄準鏡中間的圖示："car"（原本小車）/ "pig"（豬）/ "sheep"（羊）/ "chicken"（雞） */
    private var icon = "car"
    private var iconBmp: Bitmap? = null
    private var iconBmpFor = ""   // iconBmp 是哪一個圖示

    // ---- 狀態（Dart：floatState）----
    /** 0 = 未鎖定、1 = 已鎖定、2 = 車距 < 20 m */
    private var lead = 0
    private var dist = "-- m"
    /** "green" / "lead" / null */
    private var alert: String? = null
    private var standstill: String? = null

    private val wm = ctx.getSystemService(Context.WINDOW_SERVICE) as WindowManager
    private val prefs = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
    private var view: FloatView? = null
    private var lp: WindowManager.LayoutParams? = null
    private val density = ctx.resources.displayMetrics.density
    private fun dp(v: Float) = v * density

    /** 狙擊鏡左上角（螢幕座標，px）；-1 = 還沒決定（第一次顯示放右上） */
    private var ballX = prefs.getInt("x", -1)
    private var ballY = prefs.getInt("y", -1)

    val showing get() = view != null

    fun configure(m: Map<*, *>) {
        wanted = m["wanted"] as? Boolean ?: false
        sizeDp = (m["size"] as? Number)?.toFloat() ?: 68f
        opacity = ((m["opacity"] as? Number)?.toFloat() ?: 0.9f).coerceIn(0.3f, 1f)
        accent = (m["accent"] as? Number)?.toInt() ?: accent
        showStopGo = m["stopGo"] as? Boolean ?: true
        icon = (m["icon"] as? String)?.takeIf { it == "pig" || it == "sheep" || it == "chicken" } ?: "car"
        if (!wanted) hide()
        view?.let { it.alpha = opacity; relayout() }
    }

    fun update(m: Map<*, *>) {
        lead = (m["lead"] as? Number)?.toInt() ?: 0
        dist = m["dist"] as? String ?: "-- m"
        alert = m["alert"] as? String
        standstill = m["standstill"] as? String
        if (view != null) relayout()
    }

    fun show(): String? {
        if (!wanted || view != null) return null
        if (!canDraw(ctx)) return L.t("沒有「顯示在其他應用程式上層」權限", "display over other apps is not allowed")
        return try {
            val v = FloatView(ctx)
            v.alpha = opacity
            val p = WindowManager.LayoutParams(
                1, 1,
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
                else @Suppress("DEPRECATION") WindowManager.LayoutParams.TYPE_PHONE,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
                PixelFormat.TRANSLUCENT)
            p.gravity = Gravity.TOP or Gravity.START
            lp = p
            view = v
            computeLayout(p)
            wm.addView(v, p)
            null
        } catch (e: Exception) {
            view = null; lp = null
            "${e.javaClass.simpleName}: ${e.message}"
        }
    }

    fun hide() {
        val v = view ?: return
        v.stopPulse()
        try { wm.removeView(v) } catch (_: Exception) {}
        view = null
        lp = null
        // 收起時放掉圖示，下次顯示再讀
        iconBmp = null
        iconBmpFor = ""
    }

    /** 讀圖示（第一次畫到時才讀；讀失敗回 null，退回畫原本小車） */
    private fun iconBitmap(): Bitmap? {
        val id = when (icon) {
            "pig" -> R.drawable.float_pig
            "sheep" -> R.drawable.float_sheep
            "chicken" -> R.drawable.float_chicken
            else -> return null
        }
        if (iconBmpFor != icon) {
            iconBmpFor = icon
            iconBmp = try {
                BitmapFactory.decodeResource(ctx.resources, id, BitmapFactory.Options().apply { inScaled = false })
            } catch (_: Throwable) { null }
        }
        return iconBmp
    }

    // ---- 版面 ----
    private val ball get() = dp(sizeDp)
    private val gap get() = dp(6f)
    private val pillGap get() = dp(4f)
    private val distText get() = ball * .19f
    private val distH get() = distText * 1.45f

    private val sideShown get() = showStopGo && (alert != null || standstill != null)

    private fun screenW() = ctx.resources.displayMetrics.widthPixels
    private fun screenH() = ctx.resources.displayMetrics.heightPixels

    /** 旁邊的圓放左邊？（狙擊鏡在螢幕右半邊 → 放左邊，往螢幕內側） */
    private fun sideLeft() = ballX + ball / 2 > screenW() / 2f

    private fun colHeight() = ball + pillGap + distH

    private fun clampBall() {
        val b = ball.toInt()
        val sw = screenW(); val sh = screenH()
        if (ballX < 0 || ballY < 0) { ballX = sw - b - dp(8f).toInt(); ballY = (sh * .18f).toInt() }
        ballX = ballX.coerceIn(0, max(0, sw - b))
        ballY = ballY.coerceIn(0, max(0, sh - colHeight().toInt()))
    }

    private fun computeLayout(p: WindowManager.LayoutParams) {
        clampBall()
        val side = sideShown
        val b = ball
        p.width = (if (side) 2 * b + gap else b).toInt() + 2
        p.height = colHeight().toInt() + 2
        p.x = if (side && sideLeft()) (ballX - b - gap).toInt() else ballX
        p.y = ballY
    }

    private fun relayout() {
        val v = view ?: return
        val p = lp ?: return
        val w = p.width; val h = p.height; val x = p.x; val y = p.y
        computeLayout(p)
        if (p.width != w || p.height != h || p.x != x || p.y != y) {
            try { wm.updateViewLayout(v, p) } catch (_: Exception) {}
        }
        if (alert != null && showStopGo) v.startPulse() else v.stopPulse()
        v.invalidate()
    }

    private fun savePos() { prefs.edit().putInt("x", ballX).putInt("y", ballY).apply() }

    private fun openApp() {
        try {
            ctx.startActivity(Intent(ctx, MainActivity::class.java).addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT or Intent.FLAG_ACTIVITY_SINGLE_TOP))
        } catch (_: Exception) {}
    }

    // ---- 畫面 ----
    @SuppressLint("ViewConstructor")
    private inner class FloatView(c: Context) : View(c) {
        private val fill = Paint(Paint.ANTI_ALIAS_FLAG)
        private val stroke = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE }
        private val text = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            textAlign = Paint.Align.CENTER
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        }
        private val path = Path()
        private val rect = RectF()
        private val bmpPaint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
        private val ui = Handler(Looper.getMainLooper())
        private var frame = 0
        private var pulsing = false
        private val tick = object : Runnable {
            override fun run() {
                if (!pulsing) return
                frame++
                invalidate()
                ui.postDelayed(this, 100)
            }
        }

        // 拖曳
        private var downRawX = 0f
        private var downRawY = 0f
        private var downBallX = 0
        private var downBallY = 0
        private var dragging = false
        private val slop = ViewConfiguration.get(c).scaledTouchSlop

        init {
            // 綠燈的光暈用 BlurMaskFilter（硬體加速在 Android 9 以前不支援）；區塊很小，軟體繪製即可
            setLayerType(LAYER_TYPE_SOFTWARE, null)
        }

        fun startPulse() {
            if (pulsing) return
            pulsing = true
            frame = 0
            ui.postDelayed(tick, 100)
        }

        fun stopPulse() {
            pulsing = false
            frame = 0
            ui.removeCallbacks(tick)
        }

        override fun onDetachedFromWindow() {
            stopPulse()
            super.onDetachedFromWindow()
        }

        @SuppressLint("ClickableViewAccessibility")
        override fun onTouchEvent(e: MotionEvent): Boolean {
            when (e.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downRawX = e.rawX; downRawY = e.rawY
                    downBallX = ballX; downBallY = ballY
                    dragging = false
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = e.rawX - downRawX; val dy = e.rawY - downRawY
                    if (!dragging && (abs(dx) > slop || abs(dy) > slop)) dragging = true
                    if (dragging) {
                        ballX = (downBallX + dx).toInt()
                        ballY = (downBallY + dy).toInt()
                        relayout()
                    }
                }
                MotionEvent.ACTION_UP -> {
                    if (dragging) {
                        // 放開：貼最近的左右邊
                        val m = dp(8f).toInt()
                        ballX = if (ballX + ball / 2 > screenW() / 2f) screenW() - ball.toInt() - m else m
                        relayout()
                        savePos()
                    } else {
                        openApp()
                    }
                    dragging = false
                }
                MotionEvent.ACTION_CANCEL -> dragging = false
            }
            return true
        }

        override fun onDraw(canvas: Canvas) {
            val b = ball
            val side = sideShown
            val left = side && sideLeft()
            val colX = if (left) b + gap else 0f
            val cx = colX + b / 2
            drawScope(canvas, cx, b / 2, b)
            // 車距：狙擊鏡正下方
            val distColor = when (lead) { 2 -> RED_TEXT; 1 -> accent; else -> GRAY_TEXT }
            drawPill(canvas, dist, cx, b + pillGap, distText, distH, BALL_FILL, if (lead == 2) RED_BORDER else 0, distColor)
            if (side) {
                val sx = if (left) b / 2 else b + gap + b / 2
                drawStopGo(canvas, sx, b / 2, b / 2)
            }
        }

        // ---- 狙擊鏡（座標以 56 為全寬的設計稿，中心 28,28）----
        private fun drawScope(cv: Canvas, cx: Float, cy: Float, b: Float) {
            val ringColor = when (lead) { 2 -> RED; 1 -> accent; else -> BALL_RING_IDLE }
            val color = when (lead) { 2 -> RED; 1 -> accent; else -> Color.WHITE }
            fill.color = BALL_FILL
            cv.drawCircle(cx, cy, b / 2 - dp(0.75f), fill)
            stroke.color = ringColor
            stroke.strokeWidth = dp(1.5f)
            cv.drawCircle(cx, cy, b / 2 - dp(0.75f), stroke)

            val u = b * (64f / 76f) / 56f
            val sw = (if (lead == 2) 2.5f else 2f) * u
            stroke.color = color
            stroke.strokeWidth = sw
            cv.drawCircle(cx, cy, 24 * u, stroke)
            if (lead != 0 && !drawIcon(cv, cx, cy, u)) drawCar(cv, cx, cy, u)
            // 刻度（畫在車子上面，會切過車身）：離中心 12 ～ 28
            stroke.strokeCap = Paint.Cap.BUTT
            cv.drawLine(cx, cy - 28 * u, cx, cy - 12 * u, stroke)
            cv.drawLine(cx, cy + 12 * u, cx, cy + 28 * u, stroke)
            cv.drawLine(cx - 28 * u, cy, cx - 12 * u, cy, stroke)
            cv.drawLine(cx + 12 * u, cy, cx + 28 * u, cy, stroke)
            if (lead == 0) {
                fill.color = Color.WHITE
                cv.drawCircle(cx, cy, 2 * u, fill)
            }
        }

        /**
         * 豬 / 羊 / 雞：不裁圓，畫在狙擊鏡中央，高 48（設計稿單位），耳朵、雞冠可以超出內圈（內圈半徑 24、外框約 33）。
         * 刻度之後畫在上面。選原本小車、或圖讀不到時回 false，改畫小車。
         */
        private fun drawIcon(cv: Canvas, cx: Float, cy: Float, u: Float): Boolean {
            val bmp = iconBitmap() ?: return false
            val h = 48f * u
            val w = h * bmp.width / bmp.height
            rect.set(cx - w / 2, cy - h / 2, cx + w / 2, cy + h / 2)
            cv.drawBitmap(bmp, null, rect, bmpPaint)
            return true
        }

        /** 白色小車（車尾），以狙擊鏡中心為原點、u = 設計稿 1 單位 */
        private fun drawCar(cv: Canvas, cx: Float, cy: Float, u: Float) {
            fun r(x: Float, y: Float, w: Float, h: Float, rr: Float, color: Int) {
                fill.color = color
                rect.set(cx + x * u, cy + y * u, cx + (x + w) * u, cy + (y + h) * u)
                if (rr > 0) cv.drawRoundRect(rect, rr * u, rr * u, fill) else cv.drawRect(rect, fill)
            }
            path.reset()
            path.moveTo(cx - 15 * u, cy + 10 * u)
            path.lineTo(cx - 15 * u, cy)
            path.lineTo(cx - 10 * u, cy - 11 * u)
            path.lineTo(cx + 10 * u, cy - 11 * u)
            path.lineTo(cx + 15 * u, cy)
            path.lineTo(cx + 15 * u, cy + 10 * u)
            path.close()
            fill.color = Color.WHITE
            cv.drawPath(path, fill)
            r(-15f, 10f, 7f, 5f, 1.5f, Color.WHITE)       // 左輪
            r(8f, 10f, 7f, 5f, 1.5f, Color.WHITE)         // 右輪
            r(-8.5f, -8f, 17f, 7f, 1f, CAR_DARK)          // 後擋玻璃
            r(-12.5f, 3f, 6f, 3.5f, 1f, RED)              // 尾燈
            r(6.5f, 3f, 6f, 3.5f, 1f, RED)
            r(-4f, 4f, 8f, 2.5f, 0f, PLATE)               // 車牌
        }

        private fun drawPill(cv: Canvas, s: String, cx: Float, top: Float, size: Float, h: Float,
                             bg: Int, border: Int, color: Int) {
            text.textSize = size
            val tw = text.measureText(s)
            val w = tw + h * .8f
            rect.set(cx - w / 2, top, cx + w / 2, top + h)
            fill.color = bg
            cv.drawRoundRect(rect, h / 2, h / 2, fill)
            if (border != 0) {
                stroke.color = border
                stroke.strokeWidth = dp(1f)
                cv.drawRoundRect(rect, h / 2, h / 2, stroke)
            }
            val fm = text.fontMetrics
            val baseline = top + h / 2 - (fm.ascent + fm.descent) / 2
            text.color = color
            cv.drawText(s, cx, baseline, text)
        }

        // ---- 停等 / 起步（與 stop_go_overlay.dart _circle 相同）----
        private fun drawStopGo(cv: Canvas, cx: Float, cy: Float, r: Float) {
            val a = alert
            val pulseWhite = (frame % 10) < 4
            val ringColor = if (a == null || pulseWhite) WHITE_RING else GREEN_RING
            val textColor = if (a == null || pulseWhite) Color.WHITE else GREEN_TEXT
            val bw = max(dp(3f), r * .06f)
            fill.color = 0xBE000000.toInt()
            cv.drawCircle(cx, cy, r - bw / 2, fill)
            stroke.color = ringColor
            stroke.strokeWidth = bw
            cv.drawCircle(cx, cy, r - bw / 2, stroke)

            if (a != null) {
                val icon = r * .95f
                val total = icon + r * .06f + r * .24f * 1.1f
                val top = cy - total / 2
                rect.set(cx - icon / 2, top, cx + icon / 2, top + icon)
                if (a == "green") drawGreenLight(cv, rect) else drawLeadDepart(cv, rect)
                drawLine(cv, if (a == "green") L.t("綠燈起步", "Green light") else L.t("前車起步", "Lead car left"), cx, top + icon + r * .06f, r * .24f, textColor)
            } else {
                val s = standstill ?: return
                val h1 = r * .26f * 1.1f
                val total = h1 + r * .08f + r * .46f
                val top = cy - total / 2
                drawLine(cv, L.t("停等中", "Stopped"), cx, top, r * .26f, AMBER, 1.1f)
                drawLine(cv, s, cx, top + h1 + r * .08f, r * .46f, Color.WHITE, 1f)
            }
        }

        private fun drawLine(cv: Canvas, s: String, cx: Float, top: Float, size: Float, color: Int, lh: Float = 1.1f) {
            text.textSize = size
            // 英文字比較長：超出圓內寬度就縮小
            val tw = text.measureText(s)
            val maxW = ball * .76f
            if (tw > maxW) text.textSize = size * maxW / tw
            text.color = color
            val fm = text.fontMetrics
            val h = size * lh
            cv.drawText(s, cx, top + h / 2 - (fm.ascent + fm.descent) / 2, text)
        }

        /** 台灣常見的橫式三燈號誌（綠燈亮）— GreenLightIconPainter */
        private fun drawGreenLight(cv: Canvas, box: RectF) {
            val x0 = box.left; val y0 = box.top; val w = box.width(); val h = box.height()
            val body = RectF(x0 + w * .04f, y0 + h * .30f, x0 + w * .96f, y0 + h * .70f)
            fill.color = 0xFF1E2427.toInt()
            cv.drawRoundRect(body, h * .12f, h * .12f, fill)
            stroke.color = 0xFF8A969C.toInt()
            stroke.strokeWidth = max(1f, w * .03f)
            cv.drawRoundRect(body, h * .12f, h * .12f, stroke)
            fill.color = 0xFF8A969C.toInt()
            cv.drawRect(x0 + w * .46f, y0 + h * .14f, x0 + w * .54f, y0 + h * .30f, fill)
            val rLamp = h * .13f
            val ly = y0 + h * .50f
            fill.color = 0xFF5A1E1E.toInt(); cv.drawCircle(x0 + w * .22f, ly, rLamp, fill)
            fill.color = 0xFF5A4A16.toInt(); cv.drawCircle(x0 + w * .50f, ly, rLamp, fill)
            fill.color = 0xFF2EE66B.toInt(); cv.drawCircle(x0 + w * .78f, ly, rLamp, fill)
            fill.color = 0x552EE66B
            fill.maskFilter = BlurMaskFilter(max(0.5f, rLamp * .6f), BlurMaskFilter.Blur.NORMAL)
            cv.drawCircle(x0 + w * .78f, ly, rLamp * 1.7f, fill)
            fill.maskFilter = null
        }

        /** 前車（車尾）＋ 向前的綠色箭頭 — LeadDepartIconPainter */
        private fun drawLeadDepart(cv: Canvas, box: RectF) {
            val x0 = box.left; val y0 = box.top; val w = box.width(); val h = box.height()
            val st = max(1.5f, w * .05f)
            path.reset()
            path.moveTo(x0 + w * .50f, y0 + h * .02f)
            path.lineTo(x0 + w * .72f, y0 + h * .24f)
            path.lineTo(x0 + w * .59f, y0 + h * .24f)
            path.lineTo(x0 + w * .59f, y0 + h * .38f)
            path.lineTo(x0 + w * .41f, y0 + h * .38f)
            path.lineTo(x0 + w * .41f, y0 + h * .24f)
            path.lineTo(x0 + w * .28f, y0 + h * .24f)
            path.close()
            fill.color = 0xFF2EE66B.toInt()
            cv.drawPath(path, fill)
            fun rr(l: Float, t: Float, rw: Float, rh: Float, rad: Float, color: Int) {
                fill.color = color
                val rf = RectF(x0 + w * l, y0 + h * t, x0 + w * (l + rw), y0 + h * (t + rh))
                if (rad > 0) cv.drawRoundRect(rf, rad, rad, fill) else cv.drawRect(rf, fill)
            }
            val light = 0xFFDDE5E8.toInt()
            rr(.26f, .46f, .48f, .18f, h * .06f, light)   // 車頂
            rr(.14f, .58f, .72f, .26f, h * .07f, light)   // 車身
            rr(.31f, .49f, .38f, .11f, h * .03f, 0xFF4A5A62.toInt()) // 後擋玻璃
            rr(.18f, .63f, .12f, .06f, 0f, 0xFFE5393B.toInt())        // 尾燈
            rr(.70f, .63f, .12f, .06f, 0f, 0xFFE5393B.toInt())
            rr(.18f, .84f, .14f, .09f, st, 0xFF2A3136.toInt())        // 輪胎
            rr(.68f, .84f, .14f, .09f, st, 0xFF2A3136.toInt())
        }
    }
}
