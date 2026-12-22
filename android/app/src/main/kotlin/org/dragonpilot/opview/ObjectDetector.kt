package org.dragonpilot.opview

// 車種辨識（2026-11-19，v2.0.9）：移植自 sunnypilot-carrot-wip 的網頁版相機物件辨識
//
// carrot 的作法：瀏覽器端（viewer 裝置）跑 EfficientDet-Lite0（MediaPipe ObjectDetector），
// 從 webrtc 影像擷取一張圖 → 辨識 person / bicycle / car / motorcycle / bus / truck → 投影到地面 → 與雷達前車融合。
// opview 沒有 MediaPipe Web，改在 Android 端用 LiteRT（TensorFlow Lite）Interpreter 直接跑同一個模型檔：
//   ・模型：MediaPipe efficientdet_lite0 int8（Apache-2.0，sha256 0720bf24…c723bb），輸入 uint8 [1,320,320,3]
//   ・模型沒有內建後處理：輸出 StatefulPartitionedCall:0 = 原始框 [1,19206,4]（ty,tx,th,tw）、
//     StatefulPartitionedCall:1 = 分數 [1,19206,90]（已是機率）；anchors 從模型 metadata 取出存成 anchors.f32（yc,xc,h,w）
//   ・解碼：yc = ty*ah + ay、xc = tx*aw + ax、h = exp(th)*ah、w = exp(tw)*aw；同類別 NMS（IoU 0.5）
//   ・前處理：切正方形（感光元件座標，高 × 高）再縮放成模型輸入大小，見 [detect]（2026-11-20 起；原本整張直接縮放）；
//     畫面最下方 [HOOD_FRACTION] 的車頭蓋塗黑（2026-11-24）
//
// 推論硬體（設定「辨識硬體」；v2.0.9 加入 GPU，v2.0.11 加入 NPU 與自動最佳化）：
//   ・auto（預設）：第一張真實畫面進來時，把可用的配置都試跑一遍（暖機 2 次＋計時 7 次取中位數），選最佳配置：
//       候選：CPU 2 執行緒、CPU 4 執行緒（6 核以上）、GPU（GpuDelegate）、NPU（NNAPI delegate，Android 8.1 以上）
//       選法：先找最快的；NPU / GPU 只要不慢於最快的 10% 就優先（依序 NPU → GPU，減輕 CPU 負擔，CPU 留給影像解碼）
//       NPU 另外必須比最快的 CPU 快 10% 以上——NNAPI 找不到加速器時運算會留在 CPU，速度跟 CPU 差不多，不能當成 NPU
//       NPU / GPU 的輸出先和 CPU 比對（同一張真實畫面、6 個車道類別），高分框（任一方 ≥ 0.3）要 90% 以上
//       分數差 < 0.15、全部平均差 < 0.02，否則視為驅動算錯不用
//       結果存在 SharedPreferences（opview_detector），App 或系統更新（versionCode / Build.FINGERPRINT 改變）才重測；
//       設定從其他選項切回「自動」也會重測（連同清除失敗紀錄）。快取的配置建立失敗 → 當場重測
//   ・執行中失敗（v2.0.11）：NPU / GPU 推論丟出例外 → 記下失敗（同版本不再試）、改用下一個（自動：NPU → GPU → CPU；
//       指定 NPU / GPU：CPU），這一塊立刻用新硬體重跑，不算辨識錯誤。驅動直接讓 App 閃退（native crash）抓不到，
//       這種情況切到其他選項即可
//   ・npu：NNAPI delegate（交給廠商驅動：Qualcomm Hexagon、MediaTek APU、Samsung NPU、Unisoc 等）；
//       不允許 NNAPI 的 CPU 參考實作（很慢）、允許 FP16、持續速度優先。不支援或建立失敗 → CPU
//   ・gpu：LiteRT GPU delegate（OpenCL / OpenGL ES）；建立失敗自動退回 CPU
//   ・cpu：CPU 2 執行緒
//   int8 模型在 GPU 上由 delegate 反量化成 float 運算；NPU 直接跑 int8。delegate 不支援的運算自動留在 CPU（分割執行）。
//   GPU / NNAPI delegate 必須在建立它的執行緒上使用 → 全部在單一背景執行緒 worker 上
//   不用 LiteRT 2.x 的 CompiledModel NPU：要 minSdk 31、廠商 runtime 要透過 Google Play AI Pack 發佈，側載 APK 與舊車機不能用
//   NNAPI 在 Android 15 起標示為 deprecated，但仍可使用；之後若失效，自動模式會比速淘汰它
//   ・（2026-11-22，v2.0.13）NPU 指定加速器：實測 Redmi Note 17（Snapdragon 6s 4G Gen 2）NPU 96 ms = CPU 96 ms，
//       NNAPI 不指定裝置時由驅動自己分配，運算全留在 CPU（等於沒加速）。改成先探測 NNAPI 裝置名稱
//       （setAcceleratorName：Qualcomm qti-dsp / qti-hta / qti-npu、MediaTek、Samsung、Google 等常見名稱；不存在時建立會失敗），
//       每個專用加速器各當一個候選（名稱 NPU(qti-dsp) 等）和「NPU（不指定）」一起比速，選最快且結果一致的。
//       探測結果、SoC 型號（Build.SOC_MODEL，Android 12+）寫進比速說明 → log「3D 道路畫面的辨識硬體」那行看得到。
//       指定「NPU」時用自動比速選過的那個加速器（存在 opview_detector 的 npuName），沒有就用不指定。
//       不加 Qualcomm QNN delegate：它走 HTP（Hexagon Tensor Processor），Snapdragon 6s 4G Gen 2 這類入門晶片沒有 HTP，
//       而且 runtime 函式庫很大
//   ・（2026-11-22，v2.0.13）辨識模型可選：EfficientDet-Lite0（預設，原本的 MediaPipe 模型）/ Lite1
//       Lite1 來源：google-coral/test_data 的 efficientdet_lite1_384_ptq.tflite
//       （Lite2 曾一併加入，同日依使用者決定取消：這支手機推估每次約 280 ms，太慢；舊設定值 lite2 會退回 lite0）
//       （Apache-2.0，int8 PTQ，COCO 90 類，與 Lite0 同一套 AutoML EfficientDet 匯出）。原檔帶 TFLite_Detection_PostProcess
//       （只輸出 25 個框、每框只留最高分類別）→ 移除該運算，輸出改成和 MediaPipe Lite0 相同的原始框 [1,N,4] 與分數 [1,N,90]
//       （已是 Sigmoid 後的機率），anchors 直接取自原後處理的 anchors 常數（Lite0 取出來和原本 anchors.f32 完全相同），
//       解碼參數 x/y/h/w_scale 都是 1（與這裡的解碼公式一致）。12 張內建實車畫面驗證：解碼結果與原後處理 100% 一致
//       輸入大小依模型（320 / 384），由輸入張量讀取；比速快取、失敗紀錄依模型分開記
//   ・（v2.0.13 實測 Redmi Note 17：SoC QTI SM6225，NNAPI 加速器全部找不到；Lite0 96–99 ms、Lite1 208–214 ms／次，
//       Lite1 約慢 2.1 倍，不是官方 Pixel 4 的 1.3 倍；CPU×4 與 CPU 2 執行緒一樣快）
//       → CPU 4 執行緒要快 10% 以上才選；指定「NPU」但手機沒有加速器時改用 CPU 並說明，不再顯示成 NPU
//
// Flutter 端（lib/services/object_detection.dart）用 MediaStreamTrack.captureFrame() 取得 JPEG，
// 透過 MethodChannel org.dragonpilot.opview/detector 的 detect 傳進來；推論在背景執行緒，不卡畫面。

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.BatteryManager
import android.os.PowerManager
import android.os.Build
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.tensorflow.lite.DataType
import org.tensorflow.lite.Interpreter
import org.tensorflow.lite.gpu.CompatibilityList
import org.tensorflow.lite.gpu.GpuDelegate
import org.tensorflow.lite.nnapi.NnApiDelegate
import java.io.FileInputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.MappedByteBuffer
import java.nio.channels.FileChannel
import java.util.concurrent.Executors
import kotlin.math.abs
import kotlin.math.exp
import kotlin.math.max
import kotlin.math.min

class ObjectDetector private constructor(private val context: Context) {

    companion object {
        const val CHANNEL = "org.dragonpilot.opview/detector"
        private const val TAG = "opview-detector"
        /// 辨識模型（v2.0.13）：設定值 → 模型檔、anchors 檔。lite0 = 原本的 MediaPipe 模型（預設）
        private val MODELS = mapOf(
            "lite0" to ("detector/efficientdet_lite0.tflite" to "detector/anchors.f32"),
            "lite1" to ("detector/efficientdet_lite1.tflite" to "detector/anchors_lite1.f32"))
        private const val DEFAULT_MODEL = "lite0"
        private const val NUM_CLASSES = 90
        private const val IOU = 0.5f
        /// 車頭蓋遮罩（2026-11-24）：畫面最下方這個比例的高度塗黑再送進模型。
        /// 重播檔（os04c10、1280×720）量到車頭蓋上緣約在 y = 600（下方 16.7%）；取 15% 留一點餘量，
        /// 避免切到緊貼車頭的前車車尾。夜間車頭蓋上的路燈 / 號誌反光常被認成很近的車或紅綠燈
        private const val HOOD_FRACTION = 0.15f
        private const val MAX_RESULTS = 24
        private const val MAX_CANDIDATES = 100
        /// 只取車道上會遇到的類別（COCO 標籤索引：0 person、1 bicycle、2 car、3 motorcycle、5 bus、7 truck、
        /// 9 traffic light（號誌框：判斷前方路口；燈色判讀 2026-12-17 已移除））
        private val WANTED = intArrayOf(0, 1, 2, 3, 5, 7, 9)
        private val NAMES = mapOf(0 to "person", 1 to "bicycle", 2 to "car", 3 to "motorcycle", 5 to "bus", 7 to "truck",
            9 to "traffic light")
        private const val TRAFFIC_LIGHT = 9
        /// 每張最多回傳幾個號誌框（分數高的先；同 cockpit）
        private const val MAX_SIGNALS = 6
        /// 背景號誌偵測兩塊重疊比例（接縫上的號誌由完整涵蓋的那塊負責）
        /// 行人分數權重（v2.0.11 依使用者需求：機車太容易被認成行人 → 行人分數打五折再和其他類別比、再過門檻）。
        /// 同一框機車 0.35、行人 0.5 → 行人算 0.25，改判機車；真正的行人原始分數要到門檻的 2 倍才顯示
        private const val PERSON_WEIGHT = 0.5f
        /// NNAPI 專用加速器的常見裝置名稱（v2.0.13）。Java 沒有列舉 NNAPI 裝置的 API → 逐一指定，建立失敗就是沒有。
        /// 不含 GPU 類（qti-gpu、mali 等：GPU 已有 GpuDelegate）和 nnapi-reference（CPU 參考實作，很慢）
        private val NPU_NAMES = listOf(
            "qti-dsp", "qti-hta", "qti-npu", "qti-default",          // Qualcomm Hexagon
            "mtk-neuron", "mtk-mdla", "mtk-apu", "neuron-ann",       // MediaTek APU
            "eden-drv", "samsung-npu",                               // Samsung Exynos
            "google-edgetpu", "paintbox",                            // Google Tensor / Pixel
            "unisoc-npu", "armnn")                                   // Unisoc、Arm NN

        private var instance: ObjectDetector? = null

        fun register(engine: FlutterEngine, context: Context) {
            val detector = instance ?: ObjectDetector(context.applicationContext).also { instance = it }
            MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
                when (call.method) {
                    "detect" -> {
                        val bytes = call.argument<ByteArray>("jpeg")
                        val minScore = (call.argument<Double>("minScore") ?: 0.35).toFloat()
                        val accel = call.argument<String>("accel") ?: "auto"
                        val model = call.argument<String>("model")?.takeIf { it in MODELS } ?: DEFAULT_MODEL
                        // 辨識性能：ultra 最高 / high 高 = 左右兩塊；mid 中 / low 低 = 正中央一塊（中心對準消失點 centerX）
                        val high = call.argument<String>("mode").let { it == "high" || it == "ultra" }
                        val centerX = (call.argument<Double>("centerX") ?: 0.5).toFloat()
                        // 相機感光元件寬 / 高（1928 / 1208）：串流常是 1280×720，切塊要在「感光元件座標」是正方形
                        val sensorAspect = (call.argument<Double>("sensorAspect") ?: 0.0).toFloat()
                        if (bytes == null) { result.error("args", "jpeg missing", null); return@setMethodCallHandler }
                        detector.detectAsync(bytes, minScore, accel, model, high, centerX, sensorAspect) { map, err ->
                            when {
                                err == null -> result.success(map)
                                // 模型無法載入 / 建立（記憶體不足、不支援的指令集等）→ Flutter 端切回道路畫面
                                err.startsWith("load:") -> result.error("load", err.removePrefix("load:"), null)
                                else -> result.error("detect", err, null)
                            }
                        }
                    }
                    "release" -> { detector.releaseAsync(); result.success(true) }
                    // 效能測試（v2.0.11）：手機溫度狀態。thermal = PowerManager 熱狀態（0 正常 … 6 關機，-1 = Android 10 以前不支援）、
                    // battery = 電池溫度 °C（取不到為 null）、cpus = CPU 核心數
                    "thermal" -> result.success(thermalInfo(context.applicationContext))
                    else -> result.notImplemented()
                }
            }
        }

        fun dispose() { instance?.releaseAsync() }

        private fun thermalInfo(ctx: Context): Map<String, Any?> {
            val status = if (Build.VERSION.SDK_INT >= 29) try {
                (ctx.getSystemService(Context.POWER_SERVICE) as PowerManager).currentThermalStatus
            } catch (_: Throwable) { -1 } else -1
            val battery = try {
                ctx.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
                    ?.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, Int.MIN_VALUE)
                    ?.takeIf { it != Int.MIN_VALUE }?.let { it / 10.0 }
            } catch (_: Throwable) { null }
            return mapOf("thermal" to status, "battery" to battery, "cpus" to Runtime.getRuntime().availableProcessors(),
                "model" to "${Build.MANUFACTURER} ${Build.MODEL}", "sdk" to Build.VERSION.SDK_INT)
        }
    }

    private val worker = Executors.newSingleThreadExecutor { r -> Thread(r, "opview-detector").apply { priority = Thread.NORM_PRIORITY - 1 } }
    private val main = Handler(Looper.getMainLooper())

    private var interpreter: Interpreter? = null
    private var gpuDelegate: GpuDelegate? = null
    private var npuDelegate: NnApiDelegate? = null
    /// 目前載入時要求的硬體（auto / npu / gpu / cpu）；設定改了就重新載入
    private var loadedAccel: String? = null
    /// 目前載入的辨識模型（lite0 / lite1）；設定改了就重新載入
    private var loadedModel: String? = null
    /// 模型輸入邊長（320 / 384，由輸入張量讀取）
    private var inSize = 320
    /// 實際使用：NPU / GPU / CPU / CPU×4；gpuNote = 加速器沒用上的原因（不支援、建立失敗、比較慢、結果不一致）
    private var backend = "CPU"
    private var gpuNote: String? = null
    private var benchMs: String? = null
    private var anchors: FloatArray? = null
    private var input: ByteBuffer? = null
    private var floatInput = false
    private var boxIndex = 0
    private var scoreIndex = 1
    private var boxOut: ByteBuffer? = null
    private var scoreOut: ByteBuffer? = null
    private var pixels = IntArray(inSize * inSize)
    private var loadError: String? = null
    /// 模型檔（mmap）：自動比速、執行中降級時要用它建立其他配置
    private var modelBuf: MappedByteBuffer? = null
    /// 自動模式還沒比速：等第一張真實畫面（[pendingCpu] = 先用來跑的 CPU 配置，也是比對基準）
    private var pendingCpu: Candidate? = null

    /// 一種推論配置（自動比速的候選）
    private class Candidate(val name: String, val itp: Interpreter, val gpu: GpuDelegate? = null, val npu: NnApiDelegate? = null) {
        var ms = Double.MAX_VALUE
        fun close() { itp.close(); gpu?.close(); npu?.close() }
    }

    private val prefs by lazy { context.getSharedPreferences("opview_detector", Context.MODE_PRIVATE) }

    /// 自動比速結果的快取鍵：App 版本 + 系統版本（任一改變就重測）
    private val baseKey: String by lazy {
        val ver = try {
            val pi = context.packageManager.getPackageInfo(context.packageName, 0)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) pi.longVersionCode else @Suppress("DEPRECATION") pi.versionCode.toLong()
        } catch (_: Throwable) { 0L }
        // npu3：v2.0.13 改了 NPU 候選（指定加速器）與 CPU×4 選法；npu4：GPU 要比 CPU 快 10%，舊的比速結果作廢；
        // npu5（2026-12-10）：GPU 要比 CPU 快 20%。App 版本號沒變（2.0.17），不換這個標記就會一直用舊的「已記住」結果
        //   （實車 12-10 SM6115 仍顯示 GPU 235／CPU 262「已記住」→ 仍用 GPU、背景偵測時畫面卡）
        "$ver|${Build.FINGERPRINT}|npu5"
    }
    /// 比速 / 失敗紀錄的快取鍵：App 版本 + 系統版本 + 辨識模型（v2.0.13：不同模型速度不同，分開記）
    private val cacheKey: String get() = "$baseKey|${loadedModel ?: DEFAULT_MODEL}"

    private fun ensureLoaded(accel: String, modelName: String): Boolean {
        if (interpreter != null && loadedAccel == accel && loadedModel == modelName) return true
        // 從其他選項切回「自動」：清掉比速快取，重新測一次
        if (accel == "auto" && loadedAccel != null && loadedAccel != "auto") prefs.edit().remove("auto").remove("failed").apply()
        if (interpreter != null) closeInterpreter() // 設定改了：重新載入
        if (loadError != null && loadedAccel == accel && loadedModel == modelName) return false
        loadedAccel = accel
        loadedModel = modelName
        loadError = null
        try {
            val (modelFile, anchorFile) = MODELS[modelName] ?: MODELS.getValue(DEFAULT_MODEL)
            val model = mapAsset(modelFile)
            modelBuf = model
            pendingCpu = null
            // 先用 CPU 建一個，確定輸入輸出格式（加速器失敗時也用它，也是比對結果的基準）
            val cpu = Candidate("CPU", Interpreter(model, Interpreter.Options().apply { setNumThreads(2) }))
            val inT = cpu.itp.getInputTensor(0)
            floatInput = inT.dataType() == DataType.FLOAT32
            inSize = inT.shape()[1] // [1, inSize, inSize, 3]
            if (pixels.size != inSize * inSize) pixels = IntArray(inSize * inSize)
            // 兩個輸出：最後一維 4 = 框、90 = 分數（不依賴輸出順序）
            for (i in 0 until cpu.itp.outputTensorCount) {
                val shape = cpu.itp.getOutputTensor(i).shape()
                if (shape.last() == 4) boxIndex = i else if (shape.last() == NUM_CLASSES) scoreIndex = i
            }
            val n = cpu.itp.getOutputTensor(boxIndex).shape()[1]
            val a = readAnchors(anchorFile)
            if (a.size != n * 4) throw IllegalStateException("anchors ${a.size / 4} != model $n")
            anchors = a
            input = ByteBuffer.allocateDirect(inSize * inSize * 3 * (if (floatInput) 4 else 1)).order(ByteOrder.nativeOrder())
            boxOut = ByteBuffer.allocateDirect(n * 4 * 4).order(ByteOrder.nativeOrder())
            scoreOut = ByteBuffer.allocateDirect(n * NUM_CLASSES * 4).order(ByteOrder.nativeOrder())

            gpuNote = null
            benchMs = null
            val chosen = when (accel) {
                "cpu" -> cpu
                "gpu" -> createGpu(model)?.also { cpu.close() } ?: cpu
                "npu" -> explicitNpu(model)?.also { cpu.close() } ?: cpu
                else -> cachedAuto(model, cpu) ?: cpu.also { pendingCpu = it } // 沒快取：第一張畫面再比速
            }
            interpreter = chosen.itp; gpuDelegate = chosen.gpu; npuDelegate = chosen.npu
            backend = chosen.name
            Log.i(TAG, "model loaded: $modelName ${inSize}px anchors=$n floatInput=$floatInput accel=$accel backend=$backend " +
                (if (pendingCpu != null) "(auto: benchmark on first frame) " else "") +
                "${benchMs ?: ""} ${gpuNote ?: ""}")
            return true
        } catch (t: Throwable) {
            loadError = t.toString()
            Log.e(TAG, "model load failed", t)
            return false
        }
    }

    /// 失敗過的硬體（同 App / 系統版本內不再試）
    private fun failedSet(): MutableSet<String> =
        prefs.getString("failed", null)?.split('\t')?.takeIf { it.size == 2 && it[0] == cacheKey }
            ?.get(1)?.split(',')?.filter { it.isNotEmpty() }?.toMutableSet() ?: mutableSetOf()

    private fun markFailed(name: String) {
        val f = failedSet().apply { add(name) }
        prefs.edit().putString("failed", "$cacheKey\t${f.joinToString(",")}").remove("auto").apply()
    }

    /// 自動：有快取（同版本、沒失敗過）就直接建立那個配置；沒有回傳 null
    private fun cachedAuto(model: MappedByteBuffer, cpu: Candidate): Candidate? {
        val (_, name, text) = prefs.getString("auto", null)?.split('\t')
            ?.takeIf { it.size == 3 && it[0] == cacheKey } ?: return null
        if (name in failedSet()) return null
        val c = when (name) {
            "CPU" -> cpu
            "CPU×4" -> createCpu(model, 4)
            "GPU" -> createGpu(model)
            else -> npuAccel(name)?.let { createNpu(model, it.ifEmpty { null }) }
        }
        if (c == null) { Log.w(TAG, "cached backend $name failed to create, re-benchmarking"); return null }
        if (c !== cpu) cpu.close()
        benchMs = L.t("$text（已記住，切到其他選項再切回自動可重測）", "$text (saved; switch to another option and back to Auto to test again)")
        gpuNote = null
        return c
    }

    /// 第一張真實畫面：[pixels] 已是這一塊的影像。比速選最佳配置，換上去並存起來
    private fun finishAuto() {
        val cpu = pendingCpu ?: return
        pendingCpu = null
        val chosen = chooseAuto(modelBuf!!, cpu)
        interpreter = chosen.itp; gpuDelegate = chosen.gpu; npuDelegate = chosen.npu
        backend = chosen.name
        Log.i(TAG, "auto selected $backend ${benchMs ?: ""} ${gpuNote ?: ""}")
    }

    /// 全部候選比速（用 [pixels] 目前的真實畫面），選最佳配置並存起來
    private fun chooseAuto(model: MappedByteBuffer, cpu: Candidate): Candidate {
        val failed = failedSet()
        val ref = referenceScores(cpu.itp)
        val notes = ArrayList<String>()
        val cands = ArrayList<Candidate>().apply { add(cpu) }
        if (Runtime.getRuntime().availableProcessors() >= 6) createCpu(model, 4)?.let { cands.add(it) }
        val g = if ("GPU" in failed) null.also { notes.add(L.t("GPU 先前執行失敗", "GPU failed before")) } else createGpu(model)
        if (g == null) { if ("GPU" !in failed) gpuNote?.let { notes.add(it) } }
        else if (agrees(g, ref)) cands.add(g) else { notes.add(L.t("GPU 結果與 CPU 不一致", "GPU results differ from the CPU")); g.close() }
        gpuNote = null
        // NPU（v2.0.13）：「不指定」＋探測到的每個專用加速器各一個候選
        val probe = probeNpuNames(model)
        val probeText = socText() + L.t("NNAPI 加速器：", "NNAPI accelerators: ") +
            (if (probe.isEmpty()) L.t("找不到（NPU 只能退回 CPU）", "none (NPU falls back to CPU)") else probe.joinToString("、"))
        for (accName in listOf<String?>(null) + probe) {
            val label = npuLabel(accName)
            if (label in failed) { notes.add(L.t("$label 先前執行失敗", "$label failed before")); continue }
            val p = createNpu(model, accName)
            if (p == null) { gpuNote?.let { notes.add(it) }; gpuNote = null; continue }
            if (agrees(p, ref)) cands.add(p) else { notes.add(L.t("$label 結果與 CPU 不一致", "$label results differ from the CPU")); p.close() }
        }
        gpuNote = null

        for (c in cands) c.ms = try { bench(c) } catch (t: Throwable) {
            Log.w(TAG, "bench ${c.name} failed", t)
            if (c.npu != null || c.gpu != null) markFailed(c.name)
            Double.MAX_VALUE
        }
        val fastest = cands.minOf { it.ms }
        val bestCpu = cands.filter { it.npu == null && it.gpu == null }.minOf { it.ms }
        // 依序 NPU → GPU：不慢於最快 10% 而且比 CPU 快 10% 以上才用；都不符合就用 CPU。
        // v2.0.13 修正：原本 GPU 只要不慢於最快 10% 就用（想把 CPU 讓給影像解碼），但 GPU 也要畫 3D 畫面——
        // SM6115（Adreno 610）實測 GPU 146 / CPU 135 ms 選了 GPU，3D 畫面光柵化每格 50–120 ms，最後被判定性能不足關閉。
        // 現在 GPU 要確實比 CPU 快（例：同一支手機 Lite1 GPU 246 / CPU 310 ms 仍用 GPU）
        val npu = cands.filter { it.npu != null }.minByOrNull { it.ms } // 多個 NPU 候選：取最快的
        val gpu = cands.firstOrNull { it.gpu != null }
        val chosen = when {
            npu != null && npu.ms <= fastest * 1.1 && npu.ms < bestCpu * 0.9 -> npu
            // 2026-12-09：GPU 要比 CPU 快 20% 以上才用（SM6115 Lite1 GPU 235 / CPU 262 ms 只快 10%，
            // 背景號誌偵測佔用 GPU 時畫面每 2 秒就有 4–9 格超過 80 ms（光柵化 90–100 ms）；用 CPU 慢一點但畫面順）
            gpu != null && gpu.ms <= fastest * 1.1 && gpu.ms < bestCpu * 0.8 -> gpu
            // CPU：4 執行緒要比 2 執行緒快 10% 以上才用（v2.0.13：Redmi Note 17 實測 208 / 208 ms 一樣快，
            // 多開 2 執行緒只會搶 webrtc 影像解碼的 CPU）
            else -> {
                val c2 = cands.first { it.name == "CPU" }
                val c4 = cands.firstOrNull { it.name == "CPU×4" }
                if (c4 != null && c4.ms < c2.ms * 0.9) c4 else c2
            }
        }
        if (npu != null && chosen !== npu) notes.add(if (npu.ms >= bestCpu * 0.9) L.t("NPU 沒有比 CPU 快", "NPU is not faster than the CPU") else L.t("NPU 比 GPU 慢", "NPU is slower than the GPU"))
        if (gpu != null && chosen !== gpu && chosen !== npu) {
            notes.add(if (gpu.ms < bestCpu) L.t("GPU 沒有比 CPU 快 20%（GPU 要畫畫面，用 CPU）", "GPU is not 20% faster than the CPU (it also draws the screen)") else L.t("GPU 比 CPU 慢", "GPU is slower than the CPU"))
        }
        for (c in cands) if (c !== chosen) c.close()

        val text = L.t("比速（中位數）：", "Speed (median): ") + cands.filter { it.ms < Double.MAX_VALUE }
            .joinToString("／") { "${it.name} %.0f".format(it.ms) } + L.t(" 毫秒｜", " ms | ") + probeText
        benchMs = text
        gpuNote = notes.distinct().joinToString("，").ifEmpty { null }
        prefs.edit().putString("auto", "$cacheKey\t${chosen.name}\t$text")
            // 指定「NPU」時用的加速器：最快的 NPU 候選（"" = 不指定）
            .apply { if (npu != null) putString("npuName", "$cacheKey\t${npuAccel(npu.name) ?: ""}") }
            .apply()
        return chosen
    }

    private fun createCpu(model: MappedByteBuffer, threads: Int): Candidate? = try {
        Candidate(if (threads == 2) "CPU" else "CPU×$threads", Interpreter(model, Interpreter.Options().apply { setNumThreads(threads) }))
    } catch (t: Throwable) { Log.w(TAG, "CPU×$threads failed", t); null }

    /// GPU delegate 版；裝置不支援或建立失敗回傳 null（原因記在 gpuNote）
    private fun createGpu(model: MappedByteBuffer): Candidate? {
        var delegate: GpuDelegate? = null
        return try {
            val compat = CompatibilityList()
            if (!compat.isDelegateSupportedOnThisDevice) {
                gpuNote = L.t("此裝置 GPU 不支援", "GPU not supported on this device")
                compat.close()
                return null
            }
            val opts = compat.bestOptionsForThisDevice
                .setQuantizedModelsAllowed(true)
                .setPrecisionLossAllowed(true) // FP16：快、精度損失對 2D 框可忽略
            compat.close()
            val d = GpuDelegate(opts)
            delegate = d
            Candidate("GPU", Interpreter(model, Interpreter.Options().apply { addDelegate(d) }), gpu = d)
        } catch (t: Throwable) {
            Log.w(TAG, "GPU delegate failed, falling back to CPU", t)
            delegate?.close()
            gpuNote = L.t("GPU 建立失敗", "GPU setup failed")
            null
        }
    }

    /// NNAPI delegate 版（NPU / DSP）；Android 8.1 以前、建立失敗或 NNAPI 回報錯誤回傳 null（原因記在 gpuNote）。
    /// [accelName] = 指定 NNAPI 裝置（v2.0.13，例如 qti-dsp）；null = 不指定，由驅動分配
    private fun createNpu(model: MappedByteBuffer, accelName: String? = null): Candidate? {
        val label = npuLabel(accelName)
        if (Build.VERSION.SDK_INT < 27) { gpuNote = L.t("NPU 需要 Android 8.1 以上", "NPU needs Android 8.1 or newer"); return null }
        var delegate: NnApiDelegate? = null
        return try {
            val d = NnApiDelegate(npuOptions(accelName))
            delegate = d
            val itp = Interpreter(model, Interpreter.Options().apply { addDelegate(d); setNumThreads(2) })
            if (d.hasErrors()) {
                val errno = d.nnapiErrno
                itp.close(); d.close()
                gpuNote = L.t("$label 驅動錯誤（errno $errno）", "$label driver error (errno $errno)")
                null
            } else Candidate(label, itp, npu = d)
        } catch (t: Throwable) {
            Log.w(TAG, "NNAPI delegate $label failed", t)
            delegate?.close()
            gpuNote = L.t("$label 建立失敗", "$label setup failed")
            null
        }
    }

    private fun npuOptions(accelName: String?): NnApiDelegate.Options = NnApiDelegate.Options()
        .setAllowFp16(true)
        .setUseNnapiCpu(false) // NNAPI 的 CPU 參考實作很慢；不支援的運算留給 LiteRT CPU
        .setExecutionPreference(NnApiDelegate.Options.EXECUTION_PREFERENCE_SUSTAINED_SPEED)
        .apply { if (accelName != null) setAcceleratorName(accelName) }

    /// 候選名稱：NPU（不指定）、NPU(qti-dsp) …；也是失敗紀錄、比速快取用的名稱
    private fun npuLabel(accelName: String?) = if (accelName == null) "NPU" else "NPU($accelName)"

    /// 候選名稱 → 指定的加速器："NPU" → ""（不指定）、"NPU(qti-dsp)" → "qti-dsp"、不是 NPU → null
    private fun npuAccel(label: String): String? = when {
        label == "NPU" -> ""
        label.startsWith("NPU(") && label.endsWith(")") -> label.substring(4, label.length - 1)
        else -> null
    }

    /// 設定指定「NPU」（v2.0.13）：用自動比速選過的加速器；沒比速過就先探測，手機沒有任何 NNAPI 加速器 → 回傳 null
    /// 改用 CPU（不再顯示成「NPU」但其實在 CPU 上跑），原因寫在 gpuNote
    private fun explicitNpu(model: MappedByteBuffer): Candidate? {
        val name = preferredNpuName()
        if (name == null && probeNpuNames(model).isEmpty()) {
            gpuNote = socText() + L.t("沒有 NNAPI 加速器，NPU 改用 CPU", "no NNAPI accelerator, NPU uses the CPU")
            return null
        }
        return createNpu(model, name)
    }

    /// 指定「NPU」時用的加速器：自動比速選過的（同 App / 系統版本）；沒有 = 不指定
    private fun preferredNpuName(): String? =
        prefs.getString("npuName", null)?.split('\t')?.takeIf { it.size == 2 && it[0] == cacheKey }
            ?.get(1)?.ifEmpty { null }

    /// 探測這支手機有哪些 NNAPI 專用加速器（v2.0.13）：逐一指定名稱建立，NNAPI 找不到該裝置時建立會失敗。
    /// 只建立、不推論；每個名稱建完立刻關閉
    private fun probeNpuNames(model: MappedByteBuffer): List<String> {
        if (Build.VERSION.SDK_INT < 29) return emptyList() // 指定裝置要 NNAPI 1.2（Android 10）
        val found = ArrayList<String>()
        for (name in NPU_NAMES) {
            var d: NnApiDelegate? = null
            try {
                d = NnApiDelegate(npuOptions(name))
                Interpreter(model, Interpreter.Options().apply { addDelegate(d); setNumThreads(1) }).close()
                if (!d.hasErrors()) found.add(name)
            } catch (_: Throwable) {
                // 沒有這個裝置（或驅動拒絕）→ 不列入
            } finally {
                d?.close()
            }
        }
        Log.i(TAG, "NNAPI accelerators found: $found")
        return found
    }

    /// SoC 型號（Android 12+ 才有；例如 "QTI SM6225 · "），比速說明開頭用
    private fun socText(): String = if (Build.VERSION.SDK_INT >= 31) {
        val s = listOf(Build.SOC_MANUFACTURER, Build.SOC_MODEL).filter { it.isNotBlank() && it != Build.UNKNOWN }
        if (s.isEmpty()) "" else s.joinToString(" ") + " · "
    } else ""

    /// CPU 跑目前畫面（[pixels]），取 6 個車道類別的分數當基準
    private fun referenceScores(itp: Interpreter): FloatArray {
        fillInput()
        invoke(itp)
        return wantedScores()
    }

    private fun wantedScores(): FloatArray {
        val sc = scoreOut!!.asFloatBuffer()
        val n = sc.limit() / NUM_CLASSES
        val out = FloatArray(n * WANTED.size)
        for (i in 0 until n) for ((k, c) in WANTED.withIndex()) out[i * WANTED.size + k] = sc.get(i * NUM_CLASSES + c)
        return out
    }

    /// 加速器輸出和 CPU 基準比對（同一張真實畫面）：
    ///   ・高分框（任一方 ≥ 0.3）至少 90% 分數差 < 0.15——看的是真正會變成辨識結果的框
    ///   ・全部分數平均差 < 0.02——畫面沒車時也抓得到整體算錯
    ///   int8 / FP16 的正常誤差遠小於此
    private fun agrees(c: Candidate, ref: FloatArray): Boolean = try {
        fillInput()
        invoke(c.itp)
        val got = wantedScores()
        var sum = 0.0; var strong = 0; var strongOk = 0
        for (i in ref.indices) {
            val d = abs(ref[i] - got[i]); sum += d
            if (ref[i] >= 0.3f || got[i] >= 0.3f) { strong++; if (d < 0.15f) strongOk++ }
        }
        val mean = sum / ref.size
        val okRatio = if (strong == 0) 1.0 else strongOk.toDouble() / strong
        Log.i(TAG, "${c.name} vs CPU: mean %.4f strong %d ok %.0f%%".format(mean, strong, okRatio * 100))
        mean < 0.02 && okRatio >= 0.9
    } catch (t: Throwable) { Log.w(TAG, "${c.name} check failed", t); false }

    /// 目前畫面跑暖機 2 次（第一次含編譯 / 配置，單獨記錄）＋計時 7 次，回傳中位數毫秒
    private fun bench(c: Candidate): Double {
        fillInput()
        val t0 = SystemClock.elapsedRealtimeNanos()
        invoke(c.itp)
        val firstMs = (SystemClock.elapsedRealtimeNanos() - t0) / 1e6
        invoke(c.itp)
        val runs = DoubleArray(7) {
            val t = SystemClock.elapsedRealtimeNanos()
            invoke(c.itp)
            (SystemClock.elapsedRealtimeNanos() - t) / 1e6
        }
        runs.sort()
        Log.i(TAG, "bench ${c.name}: first %.0f ms, median %.1f, min %.1f, max %.1f".format(firstMs, runs[3], runs[0], runs[6]))
        return runs[3]
    }

    /// 執行中失敗：記下失敗，換下一個硬體（自動：NPU → GPU → CPU；指定 NPU / GPU：CPU）。回傳是否換成功
    private fun fallback(t: Throwable): Boolean {
        val from = backend
        if (from.startsWith("CPU")) return false
        Log.w(TAG, "$from inference failed, falling back", t)
        markFailed(from)
        closeInterpreter()
        val model = modelBuf ?: return false
        val next = (if (loadedAccel == "auto" && from.startsWith("NPU") && "GPU" !in failedSet()) createGpu(model) else null)
            ?: createCpu(model, 2) ?: return false
        interpreter = next.itp; gpuDelegate = next.gpu; npuDelegate = next.npu
        backend = next.name
        gpuNote = L.t("$from 執行失敗，改用 ${next.name}", "$from failed, now using ${next.name}")
        benchMs = null
        return true
    }

    private fun closeInterpreter() {
        interpreter?.close()
        interpreter = null
        gpuDelegate?.close()
        gpuDelegate = null
        npuDelegate?.close()
        npuDelegate = null
        pendingCpu = null // 它就是 interpreter，上面已關閉
    }

    /// 需要 build.gradle 的 noCompress "tflite"（壓縮過的 asset 無法 openFd）
    private fun mapAsset(name: String): MappedByteBuffer =
        context.assets.openFd(name).use { fd ->
            FileInputStream(fd.fileDescriptor).use { s ->
                s.channel.map(FileChannel.MapMode.READ_ONLY, fd.startOffset, fd.declaredLength)
            }
        }

    private fun readAnchors(name: String): FloatArray {
        val bytes = context.assets.open(name).use { it.readBytes() }
        val fb = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN).asFloatBuffer()
        return FloatArray(fb.remaining()).also { fb.get(it) }
    }

    fun detectAsync(jpeg: ByteArray, minScore: Float, accel: String, model: String, high: Boolean, centerX: Float,
                    sensorAspect: Float,
                    done: (Map<String, Any>?, String?) -> Unit) {
        worker.execute {
            val out = try {
                detect(jpeg, minScore, accel, model, high, centerX, sensorAspect)
            } catch (t: Throwable) {
                Log.w(TAG, "detect failed", t); null
            }
            main.post {
                if (out == null) done(null, loadError?.let { "load:$it" } ?: "detect failed") else done(out, null)
            }
        }
    }

    fun releaseAsync() {
        worker.execute {
            closeInterpreter()
            loadedAccel = null
            loadedModel = null
            input = null; boxOut = null; scoreOut = null; anchors = null; modelBuf = null
            loadError = null
        }
    }

    // 2026-11-20 準確度修正（車型常認錯）：
    //   1. 不再把整張 16:10 畫面直接拉伸成 320×320——車子被橫向壓扁 1.6 倍，看起來又高又窄，小車常被認成貨車 / 大客車。
    //      改成切兩塊「正方形」（高 × 高，左右各一塊，中間重疊），比例不變、物體也放大約 1.6 倍，各推論一次再合併。
    //      畫面接近正方形（寬 / 高 ≤ 1.15）時只切中間一塊。與 MediaPipe（整張拉伸）刻意不同。
    //      辨識性能「中」（high = false）只切正中央一塊（中心對準消失點 [centerX]），推論 1 次；
    //      兩側近距離（相鄰車道約 16 m 內）看不到。「高」切左右兩塊，推論 2 次。
    //   2. 車輛類（小車 / 貨車 / 大客車）跨類別合併：同一台車同時被認成小車和貨車時只留分數高的；機車 / 單車同理
    //   3. 機車 / 單車上的騎士（行人框大半疊在機車框上）不另外當行人
    private fun detect(jpeg: ByteArray, minScore: Float, accel: String, model: String, high: Boolean, centerX: Float,
                       sensorAspect: Float): Map<String, Any>? {
        if (!ensureLoaded(accel, model)) return null
        val t0 = SystemClock.elapsedRealtime()

        // 解碼：先讀尺寸，再用 inSampleSize 降到 ≥ 640 寬（carrot 擷取上限 640），省記憶體
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
        var sample = 1
        while (bounds.outWidth / (sample * 2) >= 640) sample *= 2
        val decoded = BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size,
            BitmapFactory.Options().apply { inSampleSize = sample; inPreferredConfig = Bitmap.Config.ARGB_8888 }) ?: return null
        val fw = decoded.width; val fh = decoded.height
        // 切塊：在相機感光元件座標是正方形（實際視野寬 = 高）。串流若是 1280×720（16:9）而感光元件是 16:10，
        // 影像寬被拉長 1.11 倍，所以切塊寬 = 影像寬 / 感光元件寬高比（720 高 → 802 寬），縮成 320×320 時比例才正確。
        // 同 groundPoint：影像視為感光元件整個視野縮放而成。沒給 sensorAspect 時用正方形像素
        //   感光元件正方形（高 × 高）佔影像寬的 1 / 寬高比 → 切塊寬 = 影像寬 / sensorAspect、高 = 整個影像高
        val tw: Int; val th: Int
        if (sensorAspect > 0.3f) {
            tw = Math.round(fw / sensorAspect).coerceIn(1, fw); th = fh
        } else {
            tw = min(fw, fh); th = tw
        }
        // 切塊左上角（影像像素）
        val tiles: List<Pair<Int, Int>> = when {
            // 中：一塊，橫向中心對準消失點（超出畫面就靠邊）
            !high -> listOf((centerX.coerceIn(0f, 1f) * fw - tw / 2f).toInt().coerceIn(0, fw - tw) to (fh - th) / 2)
            // 高：左右兩塊（畫面寬度明顯大於一塊時）
            fw - tw > fw * 0.05f -> listOf(0 to 0, (fw - tw) to 0)
            else -> listOf((fw - tw) / 2 to (fh - th) / 2)
        }

        val cand = ArrayList<FloatArray>() // [cls, score, x0, y0, x1, y1]（整張畫面 0–1 正規化）
        var inferMs = 0L
        for ((tx, ty) in tiles) {
            val m = Matrix().apply { setScale(inSize.toFloat() / tw, inSize.toFloat() / th) }
            val tile = Bitmap.createBitmap(decoded, tx, ty, tw, th, m, true)
            // createBitmap 在「整張、不縮放」時會直接回傳原圖，不能回收（下一塊還要用）
            val sq = if (tile.width == inSize && tile.height == inSize) tile
                     else Bitmap.createScaledBitmap(tile, inSize, inSize, true).also { if (it !== tile && tile !== decoded) tile.recycle() }
            sq.getPixels(pixels, 0, inSize, 0, 0, inSize, inSize)
            if (sq !== decoded) sq.recycle()
            // 車頭蓋：塗黑（不裁掉——裁掉高度會讓切塊不再是正方形，物體比例跑掉；「高」兩塊也會蓋不滿中間）
            val hoodRow = ((fh * (1 - HOOD_FRACTION) - ty) * inSize / th).toInt().coerceIn(0, inSize)
            if (hoodRow < inSize) java.util.Arrays.fill(pixels, hoodRow * inSize, inSize * inSize, 0xFF000000.toInt())
            if (pendingCpu != null) finishAuto() // 自動模式：用這一塊真實畫面比速（不算進這張的推論時間）
            val ti = SystemClock.elapsedRealtime()
            try { runModel() } catch (t: Throwable) {
                if (!fallback(t)) throw t
                runModel() // 換硬體後這一塊重跑
            }
            inferMs += SystemClock.elapsedRealtime() - ti
            decodeTile(minScore, tx, ty, tw, th, fw, fh, tiles.size > 1, cand)
        }
        cand.sortByDescending { it[1] }
        // 門檻低（0.2）時候選框可能上千個：只取分數最高的 100 個再合併，避免合併計算量暴增
        if (cand.size > MAX_CANDIDATES) cand.subList(MAX_CANDIDATES, cand.size).clear()

        // 合併：同一組類別（車輛 / 二輪 / 行人）IoU > 0.5，或小框有 70% 以上在大框裡（切塊邊緣被截半的同一台車）
        val kept = ArrayList<FloatArray>()
        for (c in cand) {
            val g = group(c[0].toInt())
            if (kept.any { group(it[0].toInt()) == g && (iou(it, c) > IOU || ioMin(it, c) > 0.7f) }) continue
            kept.add(c)
        }
        // 騎士：行人框有 50% 以上疊在機車 / 單車框上 → 不另外當行人
        val riders = kept.filter { it[0] == 1f || it[0] == 3f }
        // 紅綠燈另外算（最多 [MAX_SIGNALS] 個），不佔用人車的 [MAX_RESULTS] 個名額
        val result = kept.filter { p -> p[0].toInt() != TRAFFIC_LIGHT && (p[0] != 0f || riders.none { r -> overlapOf(p, r) > 0.5f }) }
            .take(MAX_RESULTS) + kept.filter { it[0].toInt() == TRAFFIC_LIGHT }.take(MAX_SIGNALS)
        decoded.recycle()
        val t2 = SystemClock.elapsedRealtime()

        return mapOf(
            "width" to bounds.outWidth,
            "height" to bounds.outHeight,
            "inferMs" to inferMs.toInt(),
            "totalMs" to (t2 - t0).toInt(),
            "tiles" to tiles.size,
            "backend" to backend,
            "model" to (loadedModel ?: DEFAULT_MODEL),
            "gpuNote" to (gpuNote ?: ""),
            "bench" to (benchMs ?: ""),
            "objects" to result.map {
                hashMapOf<String, Any>("cls" to (NAMES[it[0].toInt()] ?: "car"), "score" to it[1].toDouble(),
                    "x0" to it[2].toDouble(), "y0" to it[3].toDouble(), "x1" to it[4].toDouble(), "y1" to it[5].toDouble())
            },
        )
    }

    /// pixels → 輸入張量 → 推論
    private fun runModel() {
        fillInput()
        invoke(interpreter!!)
    }

    /// pixels（ARGB）→ 模型輸入 buffer
    private fun fillInput() {
        val inBuf = input!!
        inBuf.rewind()
        for (p in pixels) {
            val r = (p shr 16) and 0xFF; val g = (p shr 8) and 0xFF; val b = p and 0xFF
            if (floatInput) {
                inBuf.putFloat((r - 127.5f) / 127.5f); inBuf.putFloat((g - 127.5f) / 127.5f); inBuf.putFloat((b - 127.5f) / 127.5f)
            } else {
                inBuf.put(r.toByte()); inBuf.put(g.toByte()); inBuf.put(b.toByte())
            }
        }
        inBuf.rewind()
    }

    private fun invoke(itp: Interpreter) {
        val inBuf = input!!; inBuf.rewind()
        val bo = boxOut!!; val so = scoreOut!!
        bo.rewind(); so.rewind()
        itp.runForMultipleInputsOutputs(arrayOf<Any>(inBuf), mapOf<Int, Any>(boxIndex to bo, scoreIndex to so))
        bo.rewind(); so.rewind()
    }

    /// 解一塊的輸出，換成整張畫面座標加進 [out]。
    /// 多塊時：框貼著切塊「內側」邊緣（被截斷）而且另一塊看得到完整的 → 丟掉，交給另一塊
    private fun decodeTile(minScore: Float, tx: Int, ty: Int, tw: Int, th: Int, fw: Int, fh: Int, multi: Boolean,
                           out: ArrayList<FloatArray>) {
        val boxes = boxOut!!.asFloatBuffer()
        val scores = scoreOut!!.asFloatBuffer()
        val anc = anchors!!
        val n = anc.size / 4
        val edge = 0.01f
        for (i in 0 until n) {
            var best = -1; var bestScore = minScore
            val base = i * NUM_CLASSES
            for (c in WANTED) {
                val s = scores.get(base + c) * (if (c == 0) PERSON_WEIGHT else 1f)
                if (s >= bestScore) { bestScore = s; best = c }
            }
            if (best < 0) continue
            val tyv = boxes.get(i * 4); val txv = boxes.get(i * 4 + 1)
            val rh = boxes.get(i * 4 + 2); val rw = boxes.get(i * 4 + 3) // 高 / 寬的回歸值
            val ay = anc[i * 4]; val ax = anc[i * 4 + 1]; val ah = anc[i * 4 + 2]; val aw = anc[i * 4 + 3]
            val yc = tyv * ah + ay; val xc = txv * aw + ax
            val h = exp(rh) * ah; val w = exp(rw) * aw
            val bx0 = (xc - w / 2).coerceIn(0f, 1f); val bx1 = (xc + w / 2).coerceIn(0f, 1f)
            val by0 = (yc - h / 2).coerceIn(0f, 1f); val by1 = (yc + h / 2).coerceIn(0f, 1f)
            if (bx1 - bx0 < 0.004f || by1 - by0 < 0.004f) continue
            // 整張畫面座標
            val x0 = (tx + bx0 * tw) / fw; val x1 = (tx + bx1 * tw) / fw
            val y0 = (ty + by0 * th) / fh; val y1 = (ty + by1 * th) / fh
            if (!multi && (tx > 0 && bx0 < edge || tx + tw < fw && bx1 > 1 - edge)) {
                // 只有正中央一塊（辨識性能：中）：框被切塊左右邊緣截斷 → 橫向位置會偏，不用
                continue
            }
            if (multi) {
                // 左塊（tx = 0）的右緣、右塊的左緣是內側邊緣
                val innerRight = tx == 0 && tw < fw && bx1 > 1 - edge
                val innerLeft = tx > 0 && bx0 < edge
                val otherX0 = (fw - tw).toFloat() / fw; val otherX1 = tw.toFloat() / fw
                // 另一塊完整涵蓋這個框（框整個在重疊區內）→ 丟掉截斷版
                if (innerRight && x0 >= otherX0 + edge) continue
                if (innerLeft && x1 <= otherX1 - edge) continue
            }
            out.add(floatArrayOf(best.toFloat(), bestScore, x0, y0, x1, y1))
        }
    }

    /// 合併用的類別組：0 行人、1 二輪（單車 / 機車）、2 車輛（小車 / 大客車 / 貨車）、3 紅綠燈
    private fun group(cls: Int): Int = when (cls) { 0 -> 0; 1, 3 -> 1; TRAFFIC_LIGHT -> 3; else -> 2 }

    /// 交集 / 較小框面積
    private fun ioMin(a: FloatArray, b: FloatArray): Float {
        val inter = inter(a, b)
        val m = min((a[4] - a[2]) * (a[5] - a[3]), (b[4] - b[2]) * (b[5] - b[3]))
        return if (m <= 0f) 0f else inter / m
    }

    /// 交集 / [a] 的面積
    private fun overlapOf(a: FloatArray, b: FloatArray): Float {
        val area = (a[4] - a[2]) * (a[5] - a[3])
        return if (area <= 0f) 0f else inter(a, b) / area
    }

    private fun inter(a: FloatArray, b: FloatArray): Float {
        val ix = max(0f, min(a[4], b[4]) - max(a[2], b[2]))
        val iy = max(0f, min(a[5], b[5]) - max(a[3], b[3]))
        return ix * iy
    }

    private fun iou(a: FloatArray, b: FloatArray): Float {
        val ix = max(0f, min(a[4], b[4]) - max(a[2], b[2]))
        val iy = max(0f, min(a[5], b[5]) - max(a[3], b[3]))
        val inter = ix * iy
        val ua = (a[4] - a[2]) * (a[5] - a[3]) + (b[4] - b[2]) * (b[5] - b[3]) - inter
        return if (ua <= 0f) 0f else inter / ua
    }
}
