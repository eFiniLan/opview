// 手機顯示設定（2026-11-14 重新整理；2026-12-10 依使用者改版：主頁＋子頁）
//
// 全螢幕。主頁：6 個分類（名稱 19、副標題 14，副標題只寫目前狀態；2026-12-11 拿掉快速開關）。
// 分類（照用途，不照程式模組）：
//   畫面 → 行車提醒（含停等與起步、說話速度）→ 相機辨識
//   → 開啟或離開 APP（上層：打開時自動進入；下層：離開時背景執行、懸浮窗）→ 語音助理 → 語言、帳號與工具（金鑰、更新、紀錄、關於）
// 子頁在同一個畫面切換；系統返回鍵在子頁回主頁。
//
// 排版規則：
//   ・每個選項一行：圖示｜名稱（＋一行即時狀態）｜開關或「目前的值 ›」（點了跳出清單；取代下拉選單）
//   ・沒有 ⓘ：長按該列看說明；子頁右上角「？」列出本頁每一項的說明（help_text.dart 格式不變）
//   ・附屬選項（只在上一項開啟時有意義）縮排＋左側主色細線，緊接在上一項後面
//   ・較寬的控制（多個按鈕、輸入框、滑桿）放名稱下一行（_Opt.below）
//   ・顏色跟隨「介面配色」
//   ・試聽結果、最近一次播報用 _resultLine，對齊上一列的名稱

import 'package:flutter/material.dart';
import 'package:opview/services/viewer_settings.dart';
import 'package:opview/services/object_detection.dart' show ObjectDetectionService;
import 'package:opview/services/viewer_system.dart' as system;
import 'package:opview/services/app_log.dart';
import 'op_settings_link.dart';
import 'gemini_settings_dialog.dart';
import 'package:opview/services/assistant/gemini_config.dart';
import 'package:opview/services/assistant/voice_assistant.dart';
import 'package:opview/services/stop_go_alerts.dart';
import 'package:opview/services/float_window.dart';
import 'package:opview/services/alert_sound.dart';
import 'package:opview/services/app_update.dart';
import '../onroad/stop_go_overlay.dart' show stopGoSettingIcon;
import 'package:opview/selfdrive/ui/settings/help_text.dart';
import 'package:opview/selfdrive/ui/ui_palette.dart';
import 'package:opview/selfdrive/ui/op_look.dart';
import 'package:opview/selfdrive/ui/home/captures_page.dart' show CapturesPage, CaptureKind, askCaptureNotifyPermission;
import 'about.dart';
import 'language_picker.dart';
import 'offline_perf_test_page.dart';
import 'replay_test_page.dart';
import 'package:opview/common/i18n.dart';
import 'package:opview/selfdrive/ui/fit_text.dart';

// 分享 / 清除 log 的結果文字（顯示在對話框底部）
final _logResult = ValueNotifier<String?>(null);

const _muted = TextStyle(fontSize: 12, color: Colors.white54);
/// 「試聽」按鈕粗體，讓按鈕更明顯（2026-12-11 依使用者；結果列與說明不加粗）
const _bold = TextStyle(fontWeight: FontWeight.bold);
const _warnColor = Colors.orangeAccent;

// ---- 說明文字（ⓘ）----
// 格式見 help_text.dart（第一段一句話；其餘【小標】＋・條列；【注意】放最後）
String get _helpLayout => tr('選擇行車畫面的版面。\n\n'
    '【選項】\n'
    '・儀表介面：opview 的版面，儀表卡片、提示都整理在畫面上\n'
    '・原版介面：與 comma 螢幕相同的 openpilot 畫面\n'
    '・儀表介面＋資訊框：儀表介面再加上右上角的資訊框（方向盤角度、加速度）\n\n'
    '【注意】\n'
    '・直向、橫向都套用\n'
    '・橫向另外選了「橫向 HUD」時，橫向改用 HUD 畫面', 'Choose the layout of the driving view.\n\n'
        '【Options】\n'
        '・Dashboard: opview\'s own layout, with the dashboard card and alerts arranged on screen\n'
        '・Stock: the same openpilot screen as on comma\n'
        '・Dashboard + info box: adds an info box at the top right (steering angle, acceleration)\n\n'
        '【Notes】\n'
        '・Applies to portrait and landscape\n'
        '・If a "Landscape HUD" is selected, landscape uses the HUD instead');
String get _helpLandscapeHud => tr('橫向時改用車用儀表風格的畫面，中央為相機影像（「3D 道路畫面」開啟時改為 3D 模型；樣式3 裁成寶石形）。\n\n'
    '【樣式】\n'
    '・吉米：左 SPEED、右 GEAR 兩塊斜切面板；上方巡航、前車距離、方向盤角度、跟車個性、GPU\n'
    '・樣式1：雙圓錶；左車速與加速度小錶，右力道錶、溫度小錶與擋位；上方巡航 / 前車 / 跟車時距，下方狀態列\n'
    '・樣式2：六角錶框；左車速刻度與 G 力，右加速 / 回收力道與 OP 裝置狀態卡；下角溫度與 CPU 小錶\n'
    '・樣式3：中央寶石形道路畫面（兩側尖角，長條螢幕拉長），外圈 0–10 刻度顯示力道；左車速與擋位；右 G 力錶，中間是雷達點（前方目標相對位置，含 leadsV3）\n\n'
    '【顯示位置】\n'
    '・相機畫面：車輛用投影方式標記（地面足跡＋車身框＋距離）\n'
    '・前車 L1 一律標記；第二前車 L2 與純視覺目標，視覺信心度 40% 以上才標記\n'
    '・碰撞注意、巡航解除、comma 警示、起步提醒顯示在中央畫面上\n\n'
    '【雷達點（樣式3 右錶）】\n'
    '・本車在下方三角形，前方 80 公尺到頂；橫向放大 4 倍，虛線是車道\n'
    '・實心圓：雷達前車 L1（主色，20 公尺內紅）、L2（琥珀）\n'
    '・藍色空心圈：leadsV3 三個時間點，越淡信心度越低\n'
    '・白點：雷達點雲（comma 端 webrtcd 更新後才有）；彩色小方塊：3D 道路畫面的相機目標\n\n'
    '【注意】\n'
    '・只在橫向套用，直向不受影響\n'
    '・橫向側欄「HUD」按鈕或雙擊 HUD 畫面可直接切換樣式\n'
    '・中央改成 3D 模型：畫面 →「3D 道路畫面」\n'
    '・長條螢幕會自動拉開，左右錶框維持比例\n'
    '・沒有引擎轉速，轉速錶位置改顯示加速 / 減速力道\n'
    '・橫向 G 由模型預測路徑推算，不是實測值\n'
    '・不顯示車輛資訊框與近距離警示箭頭\n'
    '・MEM / CPU / 溫度、跟車個性、eGPU 需要 comma 端 webrtcd 更新，舊版顯示「--」', 'A car-cluster style screen for landscape, with the camera view in the center (a 3D model when "3D road view" is on; gem-shaped in Style 3).\n\n'
        '【Styles】\n'
        '・Jimmy: slanted SPEED and GEAR panels; cruise, lead distance, steering angle, following personality and GPU on top\n'
        '・Style 1: two round dials; speed and acceleration on the left, power, temperature and gear on the right; cruise / lead / headway on top, status bar below\n'
        '・Style 2: hexagonal frames; speed scale and G-force on the left, acceleration / regen and OP device card on the right; small temperature and CPU gauges in the corners\n'
        '・Style 3: gem-shaped road view (stretched on long screens) with a 0–10 ring for power; speed and gear on the left; G-force dial on the right with radar points inside (target positions, including leadsV3)\n\n'
        '【On screen】\n'
        '・Camera view: cars are marked by projection (ground footprint, body box and distance)\n'
        '・Lead L1 is always marked; second lead L2 and vision-only targets need at least 40% confidence\n'
        '・Collision warnings, disengage alerts, comma alerts and stop-and-go alerts appear in the center view\n\n'
        '【Radar points (Style 3 right dial)】\n'
        '・Your car is the triangle at the bottom, 80 m ahead is the top; lateral distance is magnified 4×, dashed lines are lanes\n'
        '・Filled circles: radar lead L1 (main color, red within 20 m), L2 (amber)\n'
        '・Blue rings: three leadsV3 time points, fainter means lower confidence\n'
        '・White dots: radar points (needs an updated webrtcd on comma); small colored squares: camera targets of the 3D road view\n\n'
        '【Notes】\n'
        '・Landscape only, portrait is not affected\n'
        '・Tap "HUD" on the side rail or double-tap the HUD to change styles\n'
        '・For a 3D center view, turn on Driving view → "3D road view"\n'
        '・Long screens are stretched, the dials keep their shape\n'
        '・There is no engine speed, so the tachometer shows acceleration / braking power\n'
        '・Lateral G is estimated from the model path, not measured\n'
        '・The vehicle info box and proximity arrows are not shown\n'
        '・MEM / CPU / temperature, personality and eGPU need an updated webrtcd on comma; older versions show "--"');
String get _helpDetectorMode => tr('選擇 3D 道路畫面的辨識範圍與更新速度。\n\n'
    '【選項】\n'
    '・最高：左右兩塊涵蓋整個畫面，每張推論 2 次，最快每 0.45 秒更新一次，適合高階手機\n'
    '・高：左右兩塊涵蓋整個畫面，每張推論 2 次，最慢每 0.9 秒更新一次\n'
    '・中（預設）：只辨識畫面正中央一塊，中心自動對準道路正前方，每張推論 1 次，最慢每 0.9 秒更新一次\n'
    '・低：同中的範圍，最慢每 1.5 秒更新一次，給較慢的車機使用\n\n'
    '【差別】\n'
    '・車型準確度：四種一樣，都保持影像比例，車子不會被壓扁\n'
    '・本車道和遠處的車：四種一樣\n'
    '・相鄰車道的近車：最高、高約 10 公尺以外就看得到；中、低約 16 公尺以外才看得到，並排、正在超車的車看不到\n'
    '・畫面延遲：車輛位置大約落後最高 0.5 秒、高與中 1 秒、低 1.5 秒\n'
    '・耗時：最高、高約為中、低的兩倍\n\n'
    '【注意】\n'
    '・每張辨識超過門檻（最近 5 張的中位數；最高 0.45 秒、高與中 0.9 秒、低 1.5 秒）時自動降一級並提示：最高 → 高 → 中 → 低\n'
    '・低仍超過 1.5 秒才關閉 3D 道路畫面\n'
    '・中、低：車子被方塊左右邊緣切到一半時不顯示，整台進到方塊內才出現\n'
    '・車輛漏抓一次不會馬上消失，保留時間約為更新間隔的 2.5 倍\n'
    '・車機較慢（例如 UIS7862、全志 A537）建議用中或低\n'
    '・「3D 道路畫面」狀態的每張毫秒數是這張影像全部推論的總和\n'
    '・切換後下一張辨識生效', 'Choose the detection area and update speed of the 3D road view.\n\n'
        '【Options】\n'
        '・Highest: two tiles cover the whole image, 2 inferences per frame, updates every 0.45 s at best. For fast phones\n'
        '・High: two tiles cover the whole image, 2 inferences per frame, updates every 0.9 s at the slowest\n'
        '・Medium (default): one tile in the center, aimed at the road ahead, 1 inference per frame, updates every 0.9 s at the slowest\n'
        '・Low: same area as Medium, updates every 1.5 s at the slowest. For slower head units\n\n'
        '【Differences】\n'
        '・Vehicle type accuracy: the same for all, images are never squashed\n'
        '・Cars in your lane and far away: the same for all\n'
        '・Close cars in the next lanes: Highest and High see them from about 10 m; Medium and Low only from about 16 m, so cars beside you or overtaking are missed\n'
        '・Delay: about 0.5 s for Highest, 1 s for High and Medium, 1.5 s for Low\n'
        '・Cost: Highest and High take about twice as long as Medium and Low\n\n'
        '【Notes】\n'
        '・If a frame takes longer than the limit (median of the last 5; Highest 0.45 s, High and Medium 0.9 s, Low 1.5 s), it steps down one level and tells you: Highest → High → Medium → Low\n'
        '・The 3D road view is only turned off if Low still takes over 1.5 s\n'
        '・Medium and Low: a car cut by the tile edge is hidden until it is fully inside\n'
        '・A car missed once does not vanish at once; it is kept for about 2.5 update intervals\n'
        '・For slow head units (such as UIS7862 or Allwinner A537) use Medium or Low\n'
        '・The milliseconds shown for "3D road view" are the total of all inferences for one frame\n'
        '・Changes apply from the next frame');
String get _helpReplay => tr('把行車紀錄（rlog / qlog）和道路鏡頭影像轉成重播檔，在手機上照原本的時間重播：'
    '車道、轉彎動畫、路口、前車、雷達點、手機影像辨識都和實車連線時走同一條路，不必每次開車出去測。\n\n'
    '【產生重播檔】\n'
    '・在電腦（Windows，要裝 Python）或 comma 上執行 opview 原始碼的 scripts/export_opview_replay.py（說明在重播測試畫面）\n'
    '・給路線名稱就會把整條路線（一分鐘一段）接成一個檔\n'
    '・預設取 fcamera（1928×1208）縮成 1280×720，每秒 10 張；只有 qlog 時加 --camera q 用 qcamera\n\n'
    '【操作】\n'
    '・播放 / 暫停、前後 5 秒、拖曳時間軸；右上角小畫面是同一時間的鏡頭影像\n'
    '・手機影像辨識用目前的辨識硬體與性能設定\n\n'
    '【注意】\n'
    '・轉彎動畫的本車位置用手機的實際時間推算，請在播放中看（暫停時仍會依當下車速前進）\n'
    '・重播期間道路畫面的辨識暫停，離開重播畫面就恢復', 'Turns drive logs (rlog / qlog) and road camera video into a replay file and plays it on the phone in real time. Lanes, turn animation, junctions, lead cars, radar points and phone detection run exactly as with a live connection, so you don\'t have to drive to test.\n\n'
        '【Create a replay file】\n'
        '・On a computer (Windows with Python) or on comma, run scripts/export_opview_replay.py from the opview source (steps are on the replay screen)\n'
        '・Give a route name to join the whole route (one segment per minute) into one file\n'
        '・By default fcamera (1928×1208) is scaled to 1280×720 at 10 images per second; with only a qlog, add --camera q to use qcamera\n\n'
        '【Controls】\n'
        '・Play / pause, 5 s back or forward, drag the timeline; the small picture at the top right is the camera image at that moment\n'
        '・Phone detection uses the current hardware and quality settings\n\n'
        '【Notes】\n'
        '・The turn animation uses the phone\'s real clock, so watch it while playing (when paused the car still moves at the current speed)\n'
        '・Detection in the driving view pauses during replay and resumes when you leave');
String get _helpDetectorModel => tr('選擇 3D 道路畫面用的辨識模型：越大越準、看得越遠，但每張越慢。\n\n'
    '【選項】\n'
    '・Lite0（預設）：輸入 320×320，最快；原本的模型\n'
    '・Lite1：輸入 384×384，約慢 2 倍；遠處小車比較認得出來\n\n'
    '【準確度（官方 COCO 資料集，越高越準）】\n'
    '・Lite0 25.7%、Lite1 30.6%\n'
    '・慢的倍數是入門手機（Snapdragon 6s 4G Gen 2）的實測；官方 Pixel 4 只慢 1.3 倍，各手機不同，實際請用「效能測試」量\n\n'
    '【怎麼選】\n'
    '・換模型後先跑一次「效能測試」，看哪個辨識性能還能用\n'
    '・模型越大，同一個辨識性能每秒更新次數越少；太慢時會自動降低辨識性能\n'
    '・入門手機：Lite0＋「最高」（左右兩塊、每秒約 2 次）或 Lite1＋「中」（正中央一塊、看得較遠、每秒約 1.5 次）二選一\n'
    '・Lite1＋「高」每秒不到 1 次，車子移動快時框會跟不上，不建議\n\n'
    '【注意】\n'
    '・換模型後第一張會重新載入模型並重新比較辨識硬體速度（幾秒）；比速結果依模型分開記住\n'
    '・三個模型都辨識同樣的車種，只差準確度與速度\n'
    '・Lite1 來自 Google Coral 公開的 EfficientDet-Lite 模型（Apache-2.0），已改成與 Lite0 相同的輸出格式', 'Choose the detection model for the 3D road view. Larger models are more accurate and see further, but each frame is slower.\n\n'
        '【Options】\n'
        '・Lite0 (default): 320×320 input, fastest, the original model\n'
        '・Lite1: 384×384 input, about 2× slower, better with small distant cars\n\n'
        '【Accuracy (official COCO, higher is better)】\n'
        '・Lite0 25.7%, Lite1 30.6%\n'
        '・The slowdown was measured on an entry-level phone (Snapdragon 6s 4G Gen 2); on a Pixel 4 it is only 1.3×. Phones differ, so use the "Performance test"\n\n'
        '【How to choose】\n'
        '・After changing the model, run the "Performance test" to see which quality settings still work\n'
        '・A larger model means fewer updates per second at the same quality; it steps down automatically when too slow\n'
        '・Entry-level phones: either Lite0 + "Highest" (two tiles, about 2 per second) or Lite1 + "Medium" (center tile, sees further, about 1.5 per second)\n'
        '・Lite1 + "High" gives less than 1 update per second and boxes lag behind moving cars, so it is not recommended\n\n'
        '【Notes】\n'
        '・The first frame after a change reloads the model and compares hardware speed again (a few seconds). Results are saved per model\n'
        '・All models detect the same vehicle types; only accuracy and speed differ\n'
        '・Lite1 comes from the public Google Coral EfficientDet-Lite model (Apache-2.0), converted to the same output format as Lite0');
String get _helpDetectorAccel => tr('選擇 3D 道路畫面的辨識模型用手機的 NPU、GPU 還是 CPU 執行。\n\n'
    '【選項】\n'
    '・自動（預設）：第一次辨識時用當下的畫面把可用的硬體都試跑一遍，選最佳配置並記住\n'
    '・NPU：一律用 NPU（經 Android NNAPI 交給晶片廠的 AI 加速器）；不支援或建立失敗時改用 CPU\n'
    '・GPU：一律用 GPU；裝置不支援或建立失敗時改用 CPU\n'
    '・CPU：一律用 CPU（2 個執行緒）\n\n'
    '【顯示位置】\n'
    '・「3D 道路畫面」狀態顯示目前使用的硬體與每張毫秒數\n'
    '・這裡顯示比速結果；NPU 或 GPU 沒用上時顯示原因\n\n'
    '【自動怎麼選】\n'
    '・試跑：CPU 2 執行緒、CPU 4 執行緒（6 核以上）、GPU、NPU，各暖機 2 次再跑 7 次，取中位數比速度\n'
    '・NPU、GPU 只要不比最快的慢 10% 就優先用（依序 NPU → GPU），把 CPU 留給影像解碼\n'
    '・NPU 還要比 CPU 快 10% 以上才算有加速；沒有時改用其他硬體\n'
    '・NPU、GPU 的結果先和 CPU 比對（同一張畫面裡會被認成車的框），算錯（驅動問題）就不用\n'
    '・結果會記住，App 或系統更新後才重測；切到其他選項再切回自動可以馬上重測\n\n'
    '【執行中出錯】\n'
    '・NPU 或 GPU 辨識到一半出錯時，自動改用下一個硬體（自動：NPU → GPU → CPU；指定 NPU / GPU：改用 CPU），辨識不中斷\n'
    '・出錯的硬體會記住，之後自動比速不再試；切到其他選項再切回自動會清除紀錄\n'
    '・驅動直接讓 App 閃退的情況無法自動處理，請改選其他硬體\n\n'
    '【注意】\n'
    '・NPU 需要 Android 8.1 以上，而且晶片廠有提供驅動；很多車機沒有 NPU，自動會略過\n'
    '・GPU 不一定比較快：入門車機（例如 UIS7862 的 Mali-G52）可能比 CPU 慢，用自動最保險\n'
    '・GPU 用半精度運算，框的位置差異可忽略；NPU 直接用 8 位元整數運算\n'
    '・GPU 會分擔 CPU 負擔，但和導航、影像解碼共用 GPU，畫面不順時改用 NPU 或 CPU\n'
    '・第一次自動比速時第一張辨識會多等約 3–10 秒（車機較久）；切換後下一張辨識生效（會重新載入模型）', 'Choose whether the detection model runs on the phone\'s NPU, GPU or CPU.\n\n'
        '【Options】\n'
        '・Auto (default): tries all available hardware on the first detection, then picks and remembers the best setup\n'
        '・NPU: always the NPU (the chip maker\'s AI accelerator through Android NNAPI); falls back to the CPU if unsupported\n'
        '・GPU: always the GPU; falls back to the CPU if unsupported\n'
        '・CPU: always the CPU (2 threads)\n\n'
        '【On screen】\n'
        '・The "3D road view" status shows the hardware in use and milliseconds per frame\n'
        '・This row shows the speed comparison, and why the NPU or GPU was not used\n\n'
        '【How Auto chooses】\n'
        '・Tries CPU with 2 threads, CPU with 4 threads (6 or more cores), GPU and NPU: 2 warm-up runs, then 7 runs, compared by median\n'
        '・The NPU or GPU is preferred if at most 10% slower than the fastest (NPU first, then GPU), leaving the CPU for video decoding\n'
        '・The NPU must also be at least 10% faster than the CPU, otherwise other hardware is used\n'
        '・NPU and GPU results are checked against the CPU (boxes seen as vehicles in the same image) and rejected if wrong (driver problems)\n'
        '・The result is remembered until the app or system is updated; switch to another option and back to Auto to test again\n\n'
        '【Errors while running】\n'
        '・If the NPU or GPU fails, the next hardware takes over (Auto: NPU → GPU → CPU; NPU / GPU: CPU) without stopping detection\n'
        '・Failed hardware is remembered and skipped by Auto; switch to another option and back to clear this\n'
        '・If a driver crashes the whole app, please choose other hardware yourself\n\n'
        '【Notes】\n'
        '・The NPU needs Android 8.1 or newer and a driver from the chip maker. Many head units have none, and Auto skips it\n'
        '・The GPU is not always faster: on entry-level head units (such as the Mali-G52 in UIS7862) it can be slower than the CPU, so Auto is safest\n'
        '・The GPU uses half precision with negligible box differences; the NPU uses 8-bit integers\n'
        '・The GPU relieves the CPU but is shared with navigation and video decoding. If the picture stutters, try the NPU or CPU\n'
        '・The first Auto comparison takes about 3–10 s (longer on head units). Changes apply from the next frame (the model is reloaded)');
String get _helpDetectorPerf => tr('在這台手機 / 車機上測四種辨識性能，給每種的耗時數據和建議的模式。\n\n'
    '【怎麼測】\n'
    '・離線測試：不連 comma、不必開車，隨時都能測（請勿在行駛中操作）\n'
    '・用內建的實車畫面資料（高速公路 30 秒，不含定位）重播 3D 畫面，辨識合成的道路影像\n'
    '・辨識、追蹤、3D 畫面都照平常的流程跑\n'
    '・用目前的辨識硬體；自動時就是比速選出來的 NPU / GPU / CPU\n'
    '・依序測：最高 → 高 → 中 → 低 → 低 → 中 → 高 → 最高，每段 15 秒、共約 2 分鐘\n'
    '・來回各測一次：手機越測越熱會變慢，來回測可以抵銷，對每個模式比較公平\n'
    '・每段前 3 秒不算（剛切換模式還不穩定）\n'
    '・離開測試畫面就停止\n\n'
    '【數據】\n'
    '・原生每張：解碼影像＋推論＋解框的毫秒數（中位數、P90），自動降級看的就是這個\n'
    '・推論、一輪：模型推論、從取畫面到拿到結果的毫秒數\n'
    '・更新間隔、每秒更新：實際兩次辨識結果相隔多久\n'
    '・目標存活：沒再看到時車子還顯示多久\n'
    '・3D 畫面每格：繪製一格畫面的毫秒數\n'
    '・溫度：測試前後的手機熱狀態與電池溫度\n\n'
    '【建議怎麼選】\n'
    '・每張中位數不超過該模式門檻的 70%，P90 不超過門檻（最高 0.45 秒、高與中 0.9 秒、低 1.5 秒）\n'
    '・3D 畫面每格不超過 40 毫秒，至少 4 張、沒有錯誤\n'
    '・符合的模式裡選最高的；結果可以一鍵套用，也可以複製報告\n\n'
    '【注意】\n'
    '・離線測試沒有影像串流的解碼與網路負載，實際開車會慢一些，所以用 70% 預留差距\n'
    '・框數是合成畫面的結果，不代表實際辨識率；看耗時就好\n'
    '・手機接上充電、放在平常的位置測比較準；測試中變熱時報告會提示，冷卻後重測結果會比較好', 'Measures all four quality settings on this phone or head unit, and recommends one.\n\n'
        '【How it works】\n'
        '・Offline test: no comma and no driving, any time (don\'t use it while driving)\n'
        '・Replays 30 s of real highway data (without location) in the 3D view and detects synthetic road images\n'
        '・Detection, tracking and the 3D view run as usual\n'
        '・Uses the current hardware; with Auto, the NPU / GPU / CPU chosen by the comparison\n'
        '・Order: Highest → High → Medium → Low → Low → Medium → High → Highest, 15 s each, about 2 minutes\n'
        '・Going both ways cancels out the slowdown as the phone heats up\n'
        '・The first 3 s of each part are not counted\n'
        '・Leaving the screen stops the test\n\n'
        '【Data】\n'
        '・Native per frame: decode + inference + boxes in ms (median, P90). Automatic step-down uses this\n'
        '・Inference, full cycle: model time, and time from capture to result\n'
        '・Update interval, updates per second: actual time between results\n'
        '・Target kept: how long a car stays after it is no longer seen\n'
        '・3D view per frame: time to draw one frame\n'
        '・Temperature: thermal state and battery temperature before and after\n\n'
        '【How it recommends】\n'
        '・Median at most 70% of the limit and P90 within the limit (Highest 0.45 s, High and Medium 0.9 s, Low 1.5 s)\n'
        '・3D view at most 40 ms per frame, at least 4 frames, no errors\n'
        '・The highest setting that passes. You can apply it with one tap or copy the report\n\n'
        '【Notes】\n'
        '・The offline test has no video decoding or network load. Real driving is a bit slower, so 70% leaves headroom\n'
        '・Box counts come from synthetic images and don\'t show real detection rates; look at the timing\n'
        '・Test with the phone charging in its usual place. The report tells you if it got hot; retest after cooling down');

/// 辨識硬體狀態：比速結果＋NPU / GPU 沒用上的原因（都沒有回傳 null）
String? _accelStatus() {
  final d = ObjectDetectionService.instance;
  final t = [d.bench, d.gpuNote].where((s) => s.isNotEmpty).join(tr('；', '; '));
  return t.isEmpty ? null : t;
}

String get _helpObjectDetection => tr('道路畫面改成三線道 3D 模型。周圍車輛的種類（小車、貨車、機車…）由這支手機用相機影像自己判斷，'
    'comma 端不會辨識車型；判斷結果用對應的車型模型顯示。\n\n'
    '【樣式】\n'
    '・追車視角：本車在下方中央，三條車道照模型偵測到的車道線位置畫，車道線依車速捲動\n'
    '・本車車頭隨方向盤角度轉向（方向盤 90° 約轉 6°）\n'
    '・旁邊沒有車道（路緣離本車道線不到 2.6 公尺）：那一側不畫相鄰車道，外側改畫紅色路緣\n'
    '・車道數與路緣不會跳來跳去：行駛中要持續 1.5 秒才切換、顏色漸變；停車時不切換（停車時模型最不穩）\n'
    '・車型：小車（白）、貨車（橘）、大客車（黃）、機車（藍）、單車（綠）、行人（粉紅）\n'
    '・車型沒認出來、但 openpilot 視覺信心度 50% 以上的車：灰白色「未分類」小客車\n\n'
    '【顯示位置】\n'
    '・所有道路畫面：一般畫面（直向 / 橫向）與四種橫向 HUD 的中央\n'
    '・前車 L1：狙擊鏡標示（圓框、十字線、外圈旋轉）＋車尾地面鎖定條＋距離，20 公尺內紅色\n'
    '・打方向燈：目標車道出現黃色箭頭\n'
    '・盲點有車：相鄰車道本車旁染紅\n\n'
    '【出現條件】\n'
    '・手機影像辨識分數：白天 30% 以上、晚上 20% 以上，清晨與黃昏依太陽高度漸變；連續看到 2 次、相機前方 1–75 公尺\n'
    '・行人的分數打五折再比（機車常被認成行人）：同一個框機車和行人分數接近時算機車，行人要更明確才顯示\n'
    '・前車 L1 / L2、模型目標：位置和辨識到的車型相符時，改用那個車型\n'
    '・車型沒認出來時：openpilot 視覺信心度 50% 以上畫成灰白色「未分類」小客車，未達 50% 不畫\n'
    '・未分類小客車和辨識性能無關：「中 / 低」只辨識正中央時，兩側的目標也照樣顯示\n\n'
    '【需要】\n'
    '・手機影像辨識：Android 手機（模型 EfficientDet-Lite0 / Lite1，見「辨識模型」；在手機上執行，不上傳影像）\n'
    '・雷達點雲：comma 端 webrtcd 更新（openpilot-test、openpilot-dp0111pre），舊版只用前車資料\n\n'
    '【辨識方式】\n'
    '・影像保持比例辨識，車子不會被壓扁；範圍與耗時見「辨識性能」\n'
    '・車型取多次辨識累積的結果，同一台車偶爾認錯不會跟著跳\n'
    '・依估計的實際高度修正車型：休旅車、皮卡不會顯示成貨車\n'
    '・機車、單車上的騎士不另外顯示成行人\n'
    '・40 公尺內的車輛對到雷達點時，改用雷達量到的距離與橫向位置\n\n'
    '【自動關閉】\n'
    '・模型無法載入（記憶體不足或不支援）\n'
    '・辨識連續 2 次逾時（每次 8 秒；第一張載入模型 30 秒）\n'
    '・辨識性能已是低，每張仍超過 1.5 秒（最近 5 張的中位數；較高的辨識性能會先自動降級）\n'
    '・3D 畫面每格超過 50 毫秒，持續約 15 秒\n'
    '・非 Android 裝置\n\n'
    '【注意】\n'
    '・開啟後不顯示相機影像與行駛預測線；關閉恢復原畫面\n'
    '・移植自 carrot 的網頁車種辨識\n'
    '・每 0.25–1.5 秒辨識一張（依手機速度與辨識性能）\n'
    '・日出日落依手機定位計算（已允許定位才用，不會另外要求權限），沒有定位時以台灣中部計算\n'
    '・車道畫到 50 公尺；前車 L1 顯示到 150 公尺，其他周圍車輛 50 公尺；約 15 公尺以外距離平滑壓縮顯示\n'
    '・車道線用模型車道線擬合成平滑曲線，不會出現折角\n'
    '・看不清楚的車道線用相鄰車道線加車道寬補上（車道寬取自左右車道線，看不清楚時用 3.6 公尺）\n'
    '・沒對到雷達點的車輛，距離是平地投影估算，坡道與遠方誤差較大\n'
    '・夜間、逆光、被遮住的車輛可能認不出來\n'
    '・會增加手機耗電與發熱，可在「相機辨識 → 辨識硬體」改用 NPU 或 GPU 分擔\n'
    '・裝置性能不足時自動關閉並切回道路畫面，狀態列顯示原因（條件見【自動關閉】）', 'Turns the road view into a three-lane 3D model. The phone recognizes vehicle types (car, truck, motorcycle…) from the camera image itself; comma does not detect types. Each type gets its own 3D model.\n\n'
        '【Look】\n'
        '・Chase view: your car at the bottom center, three lanes drawn from the detected lane lines, scrolling with your speed\n'
        '・Your car turns with the steering wheel (90° of steering is about 6°)\n'
        '・No lane beside you (road edge less than 2.6 m from your lane line): no side lane is drawn, only a red road edge\n'
        '・Lanes and edges don\'t jump: a change must last 1.5 s while driving and then fades in; nothing changes while stopped (the model is least stable then)\n'
        '・Types: car (white), truck (orange), bus (yellow), motorcycle (blue), bicycle (green), pedestrian (pink)\n'
        '・Type unknown but openpilot vision confidence at least 50%: a gray-white "unclassified" car\n\n'
        '【Where】\n'
        '・Every road view: portrait, landscape and the center of the four landscape HUDs\n'
        '・Lead L1: crosshair (ring, cross, rotating outer ring), ground lock bar and distance; red within 20 m\n'
        '・Turn signal on: a yellow arrow in the target lane\n'
        '・Blind spot occupied: the next lane turns red beside your car\n\n'
        '【When a vehicle appears】\n'
        '・Phone detection score at least 30% by day and 20% at night, changing gradually with the sun; seen twice in a row, 1–75 m ahead\n'
        '・Pedestrian scores are halved (motorcycles are often mistaken for people), so close calls count as motorcycles\n'
        '・Leads L1 / L2 and model targets take the detected type when positions match\n'
        '・Unknown type: drawn as an "unclassified" car at 50% vision confidence or more, otherwise not drawn\n'
        '・Unclassified cars don\'t depend on detection quality: they also show at the sides with Medium / Low\n\n'
        '【Requires】\n'
        '・Phone detection: an Android phone (EfficientDet-Lite0 / Lite1, see "Detection model"; runs on the phone, nothing is uploaded)\n'
        '・Radar points: an updated webrtcd on comma; older versions only use lead data\n\n'
        '【How it detects】\n'
        '・Images keep their proportions; for area and cost see "Detection quality"\n'
        '・The type comes from several detections, so one mistake doesn\'t make it flicker\n'
        '・Types are corrected by estimated height: SUVs and pickups don\'t become trucks\n'
        '・Riders on motorcycles and bicycles are not shown as pedestrians\n'
        '・Within 40 m, vehicles matched to a radar point use the radar distance and position\n\n'
        '【Turns off automatically】\n'
        '・The model can\'t be loaded (memory or support)\n'
        '・Detection times out twice in a row (8 s each; 30 s for the first frame)\n'
        '・Quality is already Low and a frame still takes over 1.5 s (median of the last 5; higher settings step down first)\n'
        '・The 3D view takes over 50 ms per frame for about 15 s\n'
        '・Not an Android device\n\n'
        '【Notes】\n'
        '・The camera image and driving path are hidden while it is on\n'
        '・Ported from carrot\'s web vehicle detection\n'
        '・Detects one frame every 0.25–1.5 s (depends on the phone and quality)\n'
        '・Sunrise and sunset use the phone location (only if already allowed); without it, central Taiwan is used\n'
        '・Lanes are drawn to 50 m, lead L1 to 150 m, other vehicles to 50 m; beyond about 15 m distances are compressed\n'
        '・Lane lines are smooth curves fitted to the model\n'
        '・Unclear lane lines are filled in from the next line plus the lane width (3.6 m if unknown)\n'
        '・Without a radar match, distance is a flat-ground estimate with larger errors on slopes and far away\n'
        '・Vehicles at night, against the light or partly hidden may be missed\n'
        '・Uses more battery and gets warmer; try the NPU or GPU in Camera detection → Detection hardware\n'
        '・If the device is too slow it switches back to the camera view and the status shows why');







String get _helpHudCard => tr('顯示儀表卡片（MAX｜車速｜前車）。\n\n'
    '【注意】\n'
    '・橫向只隱藏卡片，方向燈箭頭保留\n'
    '・原版介面與橫向 HUD 不使用儀表卡片', 'Shows the dashboard card (MAX | speed | lead car).\n\n'
        '【Notes】\n'
        '・Landscape: only the card is hidden, turn arrows stay\n'
        '・Not used by the stock layout and landscape HUDs');
String get _helpRainbow => tr('openpilot 啟用時，行駛預測線改為流動彩虹色。\n\n'
    '【原版顏色】\n'
    '・綠色：模型允許加速\n'
    '・白灰：模型要求收油門（約 0.25 秒漸變）\n'
    '・E2E 模式：依模型加減速，綠 → 黃 → 紅\n\n'
    '【注意】\n'
    '・駕駛介入（踩油門、轉方向盤）或未啟用時，回到原版顏色\n'
    '・只在儀表介面有效，原版介面與橫向 HUD 看不到', 'Draws the driving path in flowing rainbow colors while openpilot is engaged.\n\n'
        '【Stock colors】\n'
        '・Green: the model allows acceleration\n'
        '・Gray-white: the model wants to lift off (fades in about 0.25 s)\n'
        '・E2E mode: green → yellow → red with the model\'s acceleration\n\n'
        '【Notes】\n'
        '・Stock colors return when you override (gas or steering) or when not engaged\n'
        '・Dashboard layout only, not in the stock layout or landscape HUD');
String get _helpBrightness => tr('opview 畫面的螢幕亮度。\n\n'
    '【選項】\n'
    '・開啟：跟隨系統亮度\n'
    '・關閉：用下方滑桿設定 opview 專用亮度（5–100%）\n\n'
    '【注意】\n'
    '・只影響 opview 視窗，離開 APP 回到系統亮度\n'
    '・手機不支援時不會出現這個選項', 'Screen brightness of opview.\n\n'
        '【Options】\n'
        '・On: follow the system brightness\n'
        '・Off: use the slider below for opview only (5–100%)\n\n'
        '【Notes】\n'
        '・Only affects the opview window; leaving the app restores the system brightness\n'
        '・Hidden if the phone doesn\'t support it');
String get _helpHudEvery => tr('儀表文字約每秒更新 5 次，省電、減少發熱。\n\n'
    '【注意】\n'
    '・行駛路徑、前車標記與警示不降頻\n'
    '・關閉後儀表跟著每筆資料更新（約每秒 20 次）', 'Updates dashboard text about 5 times per second to save power and heat.\n\n'
        '【Notes】\n'
        '・The driving path, lead marks and alerts keep their full rate\n'
        '・When off, the dashboard updates with every message (about 20 times per second)');
String get _helpProximity => tr('前方目標太靠近時提醒。\n'
    '（含 openpilot 不會當前車的低信心度目標）\n\n'
    // 觸發條件分「中高速」「低速」兩組，組名獨立一行、兩組之間空一行（v2.0.17）
    '【觸發條件】\n'
    '中高速（20–70 km/h）\n'
    '・模型信心度 0.2 以上\n'
    '・在行駛路徑左右 0.9 公尺內\n'
    '・距車頭 2～3.25 公尺（20～70 km/h）內\n'
    '・連續 5 幀（約 0.25 秒）\n\n'
    '低速（1–19 km/h）\n'
    '・模型信心度 0.5 以上\n'
    '・在行駛路徑左右 0.9 公尺內\n'
    '・距車頭 2 公尺內\n'
    '・連續 5 幀（約 0.25 秒）\n\n'
    '【提醒方式】\n'
    '・道路畫面顯示紅色箭頭\n'
    '・上方警示列顯示「碰撞注意」\n'
    '・中高速：嗶一聲（30 秒內只嗶一次）\n'
    '・低速：語音「注意碰撞」（30 秒一次）\n\n'
    '【注意】\n'
    '・直向、橫向都有；橫向 HUD 只顯示「碰撞注意」，不畫箭頭\n'
    '・不受起步提醒聲音的開關影響\n'
    '・僅供參考，不會控制車輛', 'Warns when something ahead is too close.\n'
        '(Includes low-confidence targets that openpilot does not treat as a lead car)\n\n'
        '【When】\n'
        'Medium and high speed (20–70 km/h)\n'
        '・Model confidence at least 0.2\n'
        '・Within 0.9 m left or right of the driving path\n'
        '・Within 2–3.25 m of your bumper (for 20–70 km/h)\n'
        '・5 frames in a row (about 0.25 s)\n\n'
        'Low speed (1–19 km/h)\n'
        '・Model confidence at least 0.5\n'
        '・Within 0.9 m left or right of the driving path\n'
        '・Within 2 m of your bumper\n'
        '・5 frames in a row (about 0.25 s)\n\n'
        '【How】\n'
        '・A red arrow on the road view\n'
        '・"Collision warning" in the alert bar\n'
        '・Medium and high speed: one beep (at most once every 30 s)\n'
        '・Low speed: the voice says "Collision warning" (once every 30 s)\n\n'
        '【Notes】\n'
        '・Portrait and landscape; landscape HUDs only show the text, no arrow\n'
        '・Not affected by the stop-and-go sound setting\n'
        '・For reference only, it never controls the car');
String get _helpDisengage => tr('行駛中 openpilot 解除時提醒（踩煞車、按取消、系統解除）。\n\n'
    '【提醒方式】\n'
    '・滴滴兩聲（2.0 kHz，類似豐田解除定速）\n'
    '・道路畫面上方顯示藍色「巡航解除」2 秒\n\n'
    '【注意】\n'
    '・踩油門介入不算解除\n'
    '・停車中（低於 3.6 km/h）解除不提示\n'
    '・直向、橫向都有\n'
    '・不受起步提醒聲音設定影響', 'Alerts you when openpilot disengages while driving (brake, cancel button or system).\n\n'
        '【How】\n'
        '・Two short beeps (2.0 kHz, similar to Toyota\'s cruise cancel)\n'
        '・A blue "Disengaged" bar on the road view for 2 s\n\n'
        '【Notes】\n'
        '・Pressing the gas is not a disengagement\n'
        '・No alert when stopped (below 3.6 km/h)\n'
        '・Portrait and landscape\n'
        '・Not affected by the stop-and-go sound setting');
String get _helpStopGoNote => tr('【注意】\n'
    '・畫面提示（道路畫面右側圓形）與聲音，直向、橫向都有\n'
    '・只在停車中且 openpilot 未啟用時運作\n'
    '・提醒僅供參考，起步前請自行確認路況', '【Notes】\n'
        '・Icon (circle on the right of the road view) and sound, in portrait and landscape\n'
        '・Only while stopped with openpilot not engaged\n'
        '・For reference only, always check the road before moving off');
String get _helpLeadDepart => tr('停在前車後方 8 公尺內時，前車開走即提醒。\n\n$_helpStopGoNote', 'Alerts you when the car in front leaves while you are stopped within 8 m of it.\n\n$_helpStopGoNote');
String get _helpGreenLight => tr('停車且前方 8 公尺內沒有車時，模型判斷前方可通行（綠燈）即提醒。\n\n$_helpStopGoNote', 'Alerts you when the model sees the way ahead as clear (green light) while you are stopped with no car within 8 m.\n\n$_helpStopGoNote');
String get _helpStandstill => tr('車輛靜止時在畫面上顯示停等時間（分:秒）。\n\n'
    '【注意】\n'
    '・顯示在道路畫面右側圓形，直向、橫向都有\n'
    '・只在停車中且 openpilot 未啟用時顯示\n'
    '・沒有聲音', 'Shows how long the car has been stopped (min:sec).\n\n'
        '【Notes】\n'
        '・Shown in the circle on the right of the road view, portrait and landscape\n'
        '・Only while stopped with openpilot not engaged\n'
        '・No sound');
String get _helpAlertSound => tr('前車起步、綠燈起步提醒要播的聲音，按「試聽」可以先聽聽看。\n\n'
    '【選項】\n'
    '・靜音（預設）\n'
    '・Google 語音：手機 Google 文字轉語音的台灣中文預設聲音\n'
    '・嗶嗶聲\n\n'
    '【注意】\n'
    '・男聲或女聲由系統決定，要換請到系統「文字轉語音」設定\n'
    '・近距離警示（含低速的「注意碰撞」語音）、巡航解除的提示音不受這個設定影響', 'The sound for lead car departure and green light alerts. Tap "Play" to hear it.\n\n'
        '【Options】\n'
        '・Off (default)\n'
        '・Google voice: the phone\'s Google text-to-speech, in the language opview is set to\n'
        '・Beep\n\n'
        '【Notes】\n'
        '・The voice is chosen by the system; change it in the system text-to-speech settings\n'
        '・Proximity alerts (including the low-speed voice) and disengage alerts are not affected');
String get _helpBackground => tr('切到其他 App 或關閉螢幕時，繼續連線並播放所有語音與提示音。\n\n'
    '【包含】\n'
    '・前車起步、綠燈起步（起步提醒聲音不是靜音）\n'
    '・近距離警示、巡航解除提示音\n\n'
    '【需要】\n'
    '・上面至少開一項；全部關閉時離開 APP 就暫停連線\n\n'
    '【注意】\n'
    '・通知列顯示「opview 背景執行中」，按「停止」可結束\n'
    '・耗電與流量和開著畫面相同\n'
    '・小米、OPPO 等手機請把 opview 的省電策略設為「無限制」\n'
    '・開啟「懸浮窗」時，不論這裡開不開，離開 APP 都會保持連線', 'Stays connected and keeps playing voice and sounds when you switch apps or turn off the screen.\n\n'
        '【Includes】\n'
        '・Lead car departure and green light (if the stop-and-go sound is not off)\n'
        '・Proximity and disengage sounds\n\n'
        '【Requires】\n'
        '・At least one of the above; if all are off, the connection pauses when you leave the app\n\n'
        '【Notes】\n'
        '・A notification shows that opview is running; tap "Stop" to end it\n'
        '・Battery and data use are the same as with the screen on\n'
        '・On Xiaomi, OPPO and similar phones set opview\'s battery mode to "No restrictions"\n'
        '・With the "Floating window" on, the connection is always kept, whatever this setting is');
String get _helpFloat => tr('切到導航等其他 APP 時，在畫面上層顯示一顆狙擊鏡，不用切回 opview 也看得到前車狀況。\n\n'
    '【狙擊鏡】\n'
    '・白色、沒有小車：沒有鎖定前車\n'
    '・介面主色＋白色小車：已鎖定前車（顏色跟著介面配色）\n'
    '・紅色：車距小於 20 公尺\n'
    '・狙擊鏡正下方：車距\n\n'
    '【旁邊的圓】\n'
    '・停車時顯示停等時間，前車起步 / 綠燈起步時換成起步圖示（3 秒）\n'
    '・樣式和道路畫面右上角的起步提醒相同\n\n'
    '【操作】\n'
    '・拖曳移動，放開自動貼左右邊（位置會記住）\n'
    '・點一下回到 opview\n\n'
    '【需要】\n'
    '・允許「顯示在其他應用程式上層」\n'
    '・只在 opview 畫面切出去時顯示，主畫面不顯示\n\n'
    '【注意】\n'
    '・開啟後離開 APP 也保持連線，通知列顯示「opview 背景執行中」\n'
    '・耗電與流量和開著畫面相同', 'Shows a crosshair on top of other apps such as navigation, so you can see the lead car without going back to opview.\n\n'
        '【Crosshair】\n'
        '・White without a car: no lead car locked\n'
        '・Main color with a white car: lead car locked (follows the color setting)\n'
        '・Red: closer than 20 m\n'
        '・Below the crosshair: distance\n\n'
        '【Circle beside it】\n'
        '・Shows the stop timer, and the departure icon for 3 s when the lead car leaves or the light turns green\n'
        '・Same look as the stop-and-go icon on the road view\n\n'
        '【Controls】\n'
        '・Drag to move; it snaps to the left or right edge (position is remembered)\n'
        '・Tap to return to opview\n\n'
        '【Requires】\n'
        '・"Display over other apps" allowed\n'
        '・Only shown when leaving from the opview view, not from the home screen\n\n'
        '【Notes】\n'
        '・Keeps the connection after leaving the app; a notification shows that opview is running\n'
        '・Battery and data use are the same as with the screen on');
String get _helpFloatPermission => tr('Android 規定 App 要在其他 App 上層顯示，必須由使用者在系統設定允許。\n\n'
    '【步驟】\n'
    '・按這一列開啟系統設定\n'
    '・找到 opview，開啟「允許顯示在其他應用程式上層」\n'
    '・返回 opview，這一列會自動消失', 'Android requires you to allow an app to show on top of other apps in the system settings.\n\n'
        '【Steps】\n'
        '・Tap this row to open the system settings\n'
        '・Find opview and turn on "Allow display over other apps"\n'
        '・Return to opview and this row disappears');
String get _helpFloatSize => tr('狙擊鏡的大小；旁邊的停等 / 起步圓與狙擊鏡一樣大。\n\n'
    '【選項】\n'
    '・小、中（預設）、大', 'Size of the crosshair. The stop / departure circle has the same size.\n\n【Options】\n・S, M (default), L');
String get _helpFloatIcon => tr('鎖定前車時，狙擊鏡中間顯示的圖示。\n\n'
    '【選項】\n'
    '・原本小車（預設）：白色車尾\n'
    '・豬、羊、雞：卡通大頭\n\n'
    '【注意】\n'
    '・動物圖疊在狙擊鏡上，會稍微超出內圈\n'
    '・沒有鎖定前車時不顯示圖示，只有中心一點\n'
    '・20 公尺內狙擊鏡一樣變紅色，圖示不變', 'The icon in the middle of the crosshair when a lead car is locked.\n\n'
        '【Options】\n'
        '・Original car (default): white rear view\n'
        '・Pig, Sheep, Chicken: cartoon heads\n\n'
        '【Notes】\n'
        '・Animal icons are drawn over the crosshair and slightly exceed the inner ring\n'
        '・Without a lead car only a center dot is shown\n'
        '・Within 20 m the crosshair turns red, the icon stays the same');
String get _helpFloatOpacity => tr('整個懸浮窗的不透明度，數字越小越透明，可以看到下面導航畫面。\n\n'
    '【範圍】\n'
    '・30% ～ 100%（預設 90%）', 'Opacity of the whole floating window. Lower values show more of the navigation below.\n\n【Range】\n・30% to 100% (default 90%)');
String get _helpFloatStopGo => tr('在狙擊鏡旁邊顯示停等計時與起步提醒圖示。\n\n'
    '【顯示】\n'
    '・停車時：停等中＋分:秒（不受「車輛停等計時」開關影響）\n'
    '・前車起步、綠燈起步：取代計時顯示 3 秒，外框白綠閃爍\n\n'
    '【需要】\n'
    '・起步圖示要先開「前車起步偵測」或「綠燈起步偵測」', 'Shows the stop timer and departure icons beside the crosshair.\n\n'
        '【On screen】\n'
        '・While stopped: "Stopped" and min:sec (independent of the "Stop timer" setting)\n'
        '・Lead car departure or green light: replaces the timer for 3 s with a flashing white-green border\n\n'
        '【Requires】\n'
        '・Turn on "Lead car departure" or "Green light" for the icons');
String get _helpAutoEnter => tr('開啟 APP 時跳過主畫面，直接進入 opview 畫面。', 'Skips the home screen and goes straight to the opview view when the app opens.');
String get _helpAutoFullscreen => tr('連線且畫面開始更新 3 秒後，自動進入全螢幕並轉為橫向。\n\n'
    '【注意】\n'
    '・點畫面角落的退出鈕回到一般畫面，下次連線再自動進入', 'Goes fullscreen in landscape 3 s after the connection is up and the view is updating.\n\n'
        '【Notes】\n'
        '・Tap the exit button in the corner to leave fullscreen; it happens again on the next connection');
String _helpOpSettings(String host) => tr('以瀏覽器開啟 comma 的 OP 設定頁面。\n\n'
    '【選項】\n'
    '・dragonpilot：comma 的設定頁（http://$host:$opSettingsPort）\n'
    '・sunnypilot：sunnylink（$sunnylinkUrl）\n\n'
    '【注意】\n'
    '・限 offroad 或 P 檔\n'
    '・自動找不到 comma 時，按「輸入 IP」手動輸入', 'Opens comma\'s OP settings page in the browser.\n\n'
        '【Options】\n'
        '・dragonpilot: comma\'s settings page (http://$host:$opSettingsPort)\n'
        '・sunnypilot: sunnylink ($sunnylinkUrl)\n\n'
        '【Notes】\n'
        '・Only offroad or in P\n'
        '・If comma is not found automatically, tap "Enter IP"');
String get _helpUpdate => tr('從 GitHub 下載新版 opview 並安裝。\n\n'
    '【流程】\n'
    '・按「檢查更新」比對版本\n'
    '・有新版時按「下載並安裝」，由 Android 系統下載（通知列顯示進度），下載完會核對檔案檢查碼\n'
    '・系統跳出安裝畫面後按「安裝」；設定與資料會保留\n\n'
    '【自動檢查（預設開啟）】\n'
    '・開啟 APP、回到 App 時自動檢查，最多每 6 小時一次\n'
    '・有新版時畫面上方出現提醒，可直接按「更新」；按 × 這次不再提醒，按「略過此版」這一版都不再提醒\n'
    '・開車中（車速超過 2 km/h）不顯示提醒，停下來才出現\n'
    '・自動檢查失敗不會跳錯誤，下次再試\n\n'
    '【注意】\n'
    '・第一次更新時 Android 會要求允許 opview「安裝未知應用程式」，允許後返回再按一次\n'
    '・Android 不允許 App 自己靜默安裝，一定要手動按「安裝」\n'
    '・下載中可以切到其他 App，系統在背景繼續下載；網路中斷會等恢復後自動續傳，回到 opview 時接著顯示進度、下載完跳出安裝畫面\n'
    '・更新來源：github.com/$updateReleasesRepo（公開，只放安裝檔）', 'Downloads and installs new opview versions from GitHub.\n\n'
        '【Steps】\n'
        '・Tap "Check for updates"\n'
        '・If there is a new version, tap "Download and install". Android downloads it (progress in the notification bar) and the checksum is verified\n'
        '・Tap "Install" in the system installer. Settings and data are kept\n\n'
        '【Automatic check (on by default)】\n'
        '・Checks when the app opens or returns to the front, at most every 6 hours\n'
        '・A banner at the top shows new versions. Tap "Update" to install, × to hide it this time, or "Skip this version"\n'
        '・Never shown while driving (above 2 km/h)\n'
        '・A failed automatic check shows no error and is retried later\n\n'
        '【Notes】\n'
        '・The first time, Android asks you to let opview "Install unknown apps". Allow it, return and tap again\n'
        '・Android does not allow silent installs, you always have to tap "Install"\n'
        '・You can use other apps while downloading. After a network loss the download resumes by itself, and the installer opens when you are back in opview\n'
        '・Source: github.com/$updateReleasesRepo (public, installers only)');
String get _helpDebugMode => tr('另外開一條除錯通道，在道路畫面疊加連線與車輛資訊；下方各項可以分別開關，雷達點可選只顯示動態或靜態。\n\n'
    '【畫面】\n'
    '・直向：道路畫面下方是加速度趨勢圖（aEgo / 控制命令 / 實際送出，10 秒）；不顯示儀表卡片，'
    '下方空間給除錯區塊（語音按鈕照舊）\n'
    '・直向道路畫面：雷達點、前車目標（信心度）、方向燈 / 盲點、轉向角 / 橫向加速度（sunnypilot 樣式）；'
    '畫面中央用 comma 警示框樣式顯示目前最嚴重的 onroadEvent\n'
    '・直向下方：裝置狀態橫條圖（CPU 溫度 / 110°C、RAM、風扇、磁碟剩餘）在除錯區塊上方\n'
    '・橫向：不顯示\n'
    '・直向、橫向都不使用 3D 道路畫面（關掉專業模式後恢復原本設定）\n'
    '・除錯區塊右上角「分享」：把完整報告（含錯誤 traceback）用系統分享送出\n\n'
    '【錯誤】\n'
    '・comma 端任何程序的錯誤（含程序崩潰的 traceback）、程序異常停止（例如 segfault），dp / sp 都收得到\n'
    '・只收得到連線中發生的；App 關閉才清空，重新連線不清\n\n'
    '【顯示】\n'
    '・對時 RTT、各項資料的端到端延遲（comma 發出 → 手機收到，p50 / p95 / 最大）\n'
    '・comma 端每項資料實際送出的頻寬、壅塞與略過次數\n'
    '・手機端各通道、影像的接收頻寬與丟幀\n'
    '・雷達點雲俯視圖 0–120 m（虛線 = 相機融合用的 45 m 範圍）\n\n'
    '【說明】\n'
    '・除錯通道不排序、不重傳，掉了就丟，不會拖慢原本的畫面；相機融合仍只用主通道的 45 m 點雲。\n'
    '・需要 comma 端 webrtcd 支援（dplcc、dp0111pre、Candy test 已更新）；未更新時面板會顯示「comma 未回應」，其他功能不受影響。\n'
    '・開關立即生效，不需重新連線。\n'
    '・每 10 秒在 log 記一筆「debug 10s」摘要。', 'Opens an extra debug channel and overlays connection and vehicle data on the road view. Each item below can be switched separately.\n\n'
        '【Screen】\n'
        '・Portrait: an acceleration chart below the road view (aEgo / command / output, 10 s). The dashboard card is hidden to make room for the debug block (the voice button stays)\n'
        '・Portrait road view: radar points, lead targets (confidence), turn signals / blind spot, steering angle / lateral acceleration (sunnypilot style), and the most severe onroadEvent in comma\'s alert style in the center\n'
        '・Portrait bottom: device bars (CPU temperature / 110°C, RAM, fan, free disk) above the debug block\n'
        '・Landscape: not shown\n'
        '・The 3D road view is not used in either orientation (restored when pro mode is off)\n'
        '・"Share" at the top right of the debug block sends the full report (with error tracebacks)\n\n'
        '【Errors】\n'
        '・Errors of any comma process (including crash tracebacks) and processes that stopped (e.g. segfault), on both dp and sp\n'
        '・Only while connected; cleared when the app closes, not on reconnect\n\n'
        '【Data】\n'
        '・Clock RTT and end-to-end latency of each service (sent by comma → received by phone, p50 / p95 / max)\n'
        '・Bandwidth actually sent by comma, congestion and skipped messages\n'
        '・Bandwidth and dropped frames received by the phone\n'
        '・Radar points from above, 0–120 m (dashed line = 45 m range used for camera fusion)\n\n'
        '【Details】\n'
        '・The debug channel is unordered and never resends, so it can\'t slow down the normal view; camera fusion still uses the 45 m points of the main channel\n'
        '・Needs support in comma\'s webrtcd; otherwise the panel shows "no response" and everything else keeps working\n'
        '・Takes effect immediately, no reconnect needed\n'
        '・A "debug 10s" summary is logged every 10 s');

String get _helpTestMode => tr('開發測試用：設定畫面顯示全部選項。\n\n'
    '【選項】\n'
    '・亮度跟隨系統（平常只有支援的手機才顯示）\n'
    '・OP 設定網頁（平常要先找到 comma）\n'
    '・重播測試（顯示在測試模式下方）\n'
    '・3D 道路畫面的效能測試\n\n'
    '【注意】\n'
    '・只影響設定畫面的顯示，不會讓不支援的功能在車上生效\n'
    '・測試完請關閉', 'For development: shows every option in the settings.\n\n'
        '【Options】\n'
        '・Follow system brightness (normally only on supported phones)\n'
        '・OP settings page (normally only when comma is found)\n'
        '・Replay test (below test mode)\n'
        '・Performance test of the 3D road view\n\n'
        '【Notes】\n'
        '・Only changes what the settings show; it does not enable unsupported features in the car\n'
        '・Turn it off when you are done');
String get _helpLanguage => tr('選擇 opview 的介面語言，切換後立即生效。\n\n'
    '【選項】\n'
    '・自動（預設）：手機系統語言是中文時用繁體中文，其他語言用英文；系統語言改變時跟著換\n'
    '・繁體中文、English：固定使用該語言\n\n'
    '【會跟著換】\n'
    '・畫面文字、說明、通知\n'
    '・Google 語音（起步提醒、碰撞注意）與 AI 語音助理的聆聽和回答語言\n\n'
    '【注意】\n'
    '・英文語音需要手機的 Google 文字轉語音有英文語音\n'
    '・comma 自己的警示文字由 comma 決定；log 固定中文', 'Choose the language of opview. It changes right away.\n\n'
    '【Options】\n'
    '・Auto (default): Traditional Chinese if the phone is set to Chinese, English otherwise. Follows changes of the system language\n'
    '・繁體中文, English: always use that language\n\n'
    '【What changes】\n'
    '・Text on screen, descriptions and notifications\n'
    '・Google voice (stop-and-go and collision) and the language the AI voice assistant listens and answers in\n\n'
    '【Notes】\n'
    '・English voice needs an English voice in the phone\'s Google text-to-speech\n'
    '・Alert text from comma itself is decided by comma; logs are always in Chinese');
String get _helpAbout => tr('opview 是 openpilot 的手機顯示 App，原始碼公開，依原作者的授權條款散布。\n\n'
    '【版權】\n'
    '・opview：Copyright (c) 2026, Rick Lan（github.com/efinilan/opview）\n\n'
    '【開源授權】\n'
    '・opview：非商業用途授權；可使用、複製、修改、散布，但必須保留版權聲明與授權條款，未經書面同意不得商業使用\n'
    '・openpilot（設計參考）：MIT License，Copyright (c) 2018 comma.ai\n'
    '・flutter_webrtc 1.3.0：MIT License\n'
    '・影像辨識模型 EfficientDet-Lite0（Google MediaPipe）、EfficientDet-Lite1（Google Coral test_data，移除後處理）、LiteRT（Google）：Apache License 2.0\n'
    '・追蹤器參考 sunnypilot-carrot-cockpit-tw v0.6.5：MIT License\n\n'
    '【注意】\n'
    '・按「開源授權」查看全部套件的授權全文\n'
    '・opview 不是 comma.ai 官方產品；畫面資訊僅供參考，駕駛責任仍在駕駛人', 'opview is a phone display app for openpilot. The source is public and distributed under the original author\'s license.\n\n'
        '【Copyright】\n'
        '・opview: Copyright (c) 2026, Rick Lan (github.com/efinilan/opview)\n\n'
        '【Licenses】\n'
        '・opview: non-commercial license. You may use, copy, modify and distribute it, but must keep the copyright notice and license, and may not use it commercially without written permission\n'
        '・openpilot (design reference): MIT License, Copyright (c) 2018 comma.ai\n'
        '・flutter_webrtc 1.3.0: MIT License\n'
        '・Detection models EfficientDet-Lite0 (Google MediaPipe), EfficientDet-Lite1 (Google Coral test_data, postprocessing removed), LiteRT (Google): Apache License 2.0\n'
        '・Tracker reference sunnypilot-carrot-cockpit-tw v0.6.5: MIT License\n\n'
        '【Notes】\n'
        '・Tap "Licenses" for the full text of all packages\n'
        '・opview is not an official comma.ai product. The display is for reference only; the driver is always responsible');
String get _helpLog => tr('記錄連線、探索、WebRTC、影像與各資料收到的筆數，可分享給開發者排查問題。\n\n'
    '【注意】\n'
    '・只保留最近 3 天\n'
    '・不含金鑰', 'Records connection, discovery, WebRTC, video and message counts. Share it with the developer for troubleshooting. Log text is in Chinese.\n\n'
        '【Notes】\n'
        '・Only the last 3 days are kept\n'
        '・Keys are never included');


/// 「關於 opview」連點三下計數
final _aboutTaps = TripleTap();

/// 分組標題（子頁裡的小標題）
class _Section extends StatelessWidget {
  final String title;
  const _Section(this.title);
  @override
  Widget build(BuildContext context) {
    // 簡約樣式：原本的小標題＋右側橫線
    if (OpStyle.isSimple) {
      final c = Theme.of(context).colorScheme.primary;
      return Padding(
        padding: const EdgeInsets.fromLTRB(4, 16, 4, 6),
        // 英文標題較長：放不下就換行，右側橫線至少留 16
        child: LayoutBuilder(builder: (context, box) => Row(children: [
          ConstrainedBox(constraints: BoxConstraints(maxWidth: (box.maxWidth - 24).clamp(0.0, double.infinity)),
            child: Text(title, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: c, letterSpacing: .5))),
          const SizedBox(width: 8),
          const Expanded(child: Divider(height: 1)),
        ])),
      );
    }
    final c = OpLook.of(UiPalette.current).statusDot;
    // 質感樣式（2026-12-13 跟主畫面一致）：小標題放在面板上方，字距拉開，不再畫橫線
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 18, 0, 8),
      child: Text(title, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: c, letterSpacing: cjkSpacing(2.5))),
    );
  }
}

/// 一個選項：圖示｜名稱（＋狀態）｜控制項（開關、目前的值 ›）。
/// 點整行 = 切換開關或開啟選擇；**長按 = 說明**（2026-12-10 拿掉每列的 ⓘ，子頁右上角「？」列出本頁說明）。
/// 列的幾何（v2.0.12 依實機截圖整理）：圖示欄 32、附屬選項縮排 20（2026-12-10 起左側加一條主色細線串起同一組）。
const double _iconW = 32, _indentW = 20;

class _Opt extends StatelessWidget {
  final Widget? icon;
  final String title;
  /// 一行即時狀態（例如尚未設定）；說明文字請放 [help]
  final String? status;
  final Color? statusColor;
  final String? help;
  final Widget? control;
  /// 較寬的控制項（多個按鈕、輸入框、滑桿）放在名稱下面一行，避免窄螢幕把名稱擠扁
  final Widget? below;
  final VoidCallback? onTap;
  final bool indent;
  /// 字級（簡約樣式主頁分類列放大用：大項 19、說明 14）
  final double titleSize;
  final double statusSize;
  const _Opt({this.icon, required this.title, this.status, this.statusColor, this.help, this.control,
      this.below, this.onTap, this.indent = false, this.titleSize = 15, this.statusSize = 12});

  @override
  Widget build(BuildContext context) {
    final row = ConstrainedBox(constraints: const BoxConstraints(minHeight: 48), child: Row(children: [
      SizedBox(width: _iconW, child: icon == null ? null : IconTheme.merge(
          data: const IconThemeData(size: 22), child: icon!)),
      Expanded(child: Padding(padding: const EdgeInsets.symmetric(vertical: 6), child: Column(
        mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: TextStyle(fontSize: titleSize)),
          if (status != null && status!.isNotEmpty)
            Text(status!, maxLines: 2, overflow: TextOverflow.ellipsis,
                style: _muted.copyWith(fontSize: statusSize, color: statusColor)),
        ]))),
      if (control != null) control!,
    ]));
    final body = below == null ? row : Column(mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      row,
      Padding(padding: const EdgeInsets.only(left: _iconW, bottom: 4),
        child: Align(alignment: Alignment.centerLeft, child: below)),
    ]);
    final tappable = onTap == null && help == null ? body : InkWell(
      onTap: onTap,
      onLongPress: help == null ? null : () => showHelpDialog(context, title, help!),
      borderRadius: BorderRadius.circular(8), child: body);
    if (!indent) return tappable;
    // 附屬選項：縮排＋左側主色細線（上下相鄰的附屬選項連成一條）
    return Container(
      margin: const EdgeInsets.only(left: _indentW - 10),
      padding: const EdgeInsets.only(left: 8),
      decoration: BoxDecoration(border: Border(left: BorderSide(
          color: Theme.of(context).colorScheme.primary.withValues(alpha: .55), width: 2))),
      child: tappable);
  }
}

/// 目前的值＋ ›（主色），放在選項右邊（2026-12-10：取代下拉選單）
class _Value extends StatelessWidget {
  final String text;
  const _Value(this.text);
  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme.primary;
    return Row(mainAxisSize: MainAxisSize.min, children: [
      ConstrainedBox(constraints: const BoxConstraints(maxWidth: 150),
        child: FitText(text, alignment: Alignment.centerRight, style: TextStyle(fontSize: 14, color: c))),
      Icon(Icons.chevron_right, size: 20, color: c),
    ]);
  }
}

/// 從清單選一個（點選項右邊的值時跳出）；回傳 null = 取消
Future<T?> _pickOne<T>(BuildContext context, String title, T current, List<(T, String)> options) =>
    showDialog<T>(context: context, builder: (ctx) => SimpleDialog(
      title: Text(title),
      children: [
        for (final (v, label) in options)
          ListTile(
            dense: true,
            leading: Icon(v == current ? Icons.radio_button_checked : Icons.radio_button_unchecked,
                color: v == current ? Theme.of(ctx).colorScheme.primary : null),
            title: Text(label),
            onTap: () => Navigator.pop(ctx, v),
          ),
      ],
    ));

/// 選擇型選項：右邊顯示目前的值（[short] 可給較短的文字），點了跳出清單
_Opt _choice<T>(BuildContext context, {Widget? icon, required String title, String? status, Color? statusColor,
    String? help, required T value, required List<(T, String)> options, String Function(T)? short,
    required ValueChanged<T> onChanged, bool indent = false, Widget? below}) {
  final label = short?.call(value) ??
      options.firstWhere((o) => o.$1 == value, orElse: () => (value, '$value')).$2;
  return _Opt(icon: icon, title: title, status: status, statusColor: statusColor, help: help, indent: indent,
    below: below, control: _Value(label),
    onTap: () async {
      final v = await _pickOne<T>(context, title, value, options);
      if (v != null && v != value) onChanged(v);
    });
}

/// 語音助理頁（2026-11-24；2026-12-10 改版：金鑰移到「語言、帳號與工具」、說話速度移到「行車提醒」、拿掉「試說一句」）
class _GeminiPage extends StatefulWidget {
  final VoidCallback onOpenKeys;
  const _GeminiPage({required this.onOpenKeys});
  @override
  State<_GeminiPage> createState() => _GeminiPageState();
}

class _GeminiPageState extends State<_GeminiPage> {
  final _modelCtl = TextEditingController();
  GeminiConfig get cfg => GeminiConfig.instance;

  @override
  void initState() {
    super.initState();
    _modelCtl.text = cfg.model;
    cfg.load().then((_) { if (mounted) _modelCtl.text = cfg.model; });
  }

  @override
  void dispose() {
    _modelCtl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(listenable: cfg, builder: (context, _) {
    final on = cfg.enabled;
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      // 底下的說明 2026-12-11 依使用者拿掉（長按或右上角「？」看說明）
      _Opt(icon: const Icon(Icons.mic_none, color: Color(0xFF4FC3F7)), title: tr('Gemini 語音助理', 'Gemini voice assistant'),
        help: helpGeminiAssistant,
        control: _compactSwitch(on, setGeminiAssistant), onTap: () => setGeminiAssistant(!on)),
      if (on && !cfg.hasKey)
        _Opt(icon: const Icon(Icons.vpn_key_outlined, color: _warnColor), indent: true, title: tr('設定 Gemini 金鑰', 'Set Gemini key'),
          status: tr('未設定：只能用手機內建的指令', 'Not set: only built-in phone commands work'), statusColor: _warnColor, help: helpGeminiKey,
          control: const Icon(Icons.chevron_right), onTap: widget.onOpenKeys),
      if (on) ...[
        _Section(tr('模型', 'Model')),
        // 模型：下拉選常用的，也可以自己輸入
        _Opt(icon: const Icon(Icons.psychology_outlined), title: tr('Gemini 模型', 'Gemini model'), help: helpGeminiModel,
          below: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 340), child: Row(children: [
            Expanded(child: TextField(controller: _modelCtl, autocorrect: false,
              decoration: const InputDecoration(isDense: true),
              // 邊打邊存（空白不存，避免打字途中被改回預設）
              onChanged: (v) { if (v.trim().isNotEmpty) cfg.setModel(v); },
              onSubmitted: cfg.setModel)),
            PopupMenuButton<String>(icon: const Icon(Icons.arrow_drop_down), tooltip: tr('選擇模型', 'Choose a model'),
              onSelected: (m) { _modelCtl.text = m; cfg.setModel(m); },
              itemBuilder: (_) => [for (final m in geminiModelChoices) PopupMenuItem(value: m, child: Text(m))]),
          ]))),
        _switch(icon: const Icon(Icons.alt_route), title: tr('失敗時自動換模型', 'Switch models on failure'),
          status: tr('額度用完或伺服器忙碌時改用其他模型', 'Uses another model when out of quota or the server is busy'),
          help: helpGeminiQuota, value: cfg.autoFallback, onChanged: cfg.setAutoFallback),
        _Section(tr('錄影', 'Recordings')),
        _choice<int>(context, icon: const Icon(Icons.videocam_outlined), title: tr('錄影上限', 'Recording limit'),
          status: tr('沒說秒數時自動停止', 'Stops automatically if no length was given'), value: cfg.recordLimitSec,
          options: [for (final s in recordLimitChoices) (s, tr('${s ~/ 60} 分鐘', '${s ~/ 60} min'))],
          onChanged: cfg.setRecordLimit),
        // 錄影查詢（v2.0.16）：語音錄影存的檔案，部分手機相簿不好找
        _Opt(icon: const Icon(Icons.video_library_outlined), title: tr('錄影查詢', 'Recordings'),
          status: tr('語音錄影存的檔案：點一下播放、長按刪除', 'Voice recordings: tap to play, long-press to delete'),
          control: const Icon(Icons.chevron_right),
          onTap: () => CapturesPage.open(context, CaptureKind.video)),
      ],
    ]);
  });
}

/// 開關語音助理：開啟時順便要通知權限（Android 13+，錄影完成通知用；只問一次）
void setGeminiAssistant(bool v) {
  GeminiConfig.instance.setEnabled(v);
  if (v) askCaptureNotifyPermission();
}

/// Gemini 金鑰（「語言、帳號與工具」頁）：已設定時只有「更換」；沒設定或按了更換才顯示輸入框
class _GeminiKeyOpt extends StatefulWidget {
  const _GeminiKeyOpt();
  @override
  State<_GeminiKeyOpt> createState() => _GeminiKeyOptState();
}

class _GeminiKeyOptState extends State<_GeminiKeyOpt> {
  final _keyCtl = TextEditingController();
  bool _showKey = false;
  bool _editKey = false;
  String? _result;
  GeminiConfig get cfg => GeminiConfig.instance;

  @override
  void dispose() {
    _keyCtl.dispose();
    super.dispose();
  }

  Future<void> _saveKey() async {
    final k = _keyCtl.text.trim();
    if (k.isEmpty) return;
    await cfg.setApiKey(k);
    _keyCtl.clear();
    FocusManager.instance.primaryFocus?.unfocus();
    if (mounted) setState(() { _editKey = false; _result = tr('金鑰已儲存', 'Key saved'); });
  }

  Future<void> _clearKey() async {
    await cfg.setApiKey('');
    if (mounted) setState(() { _editKey = false; _result = tr('金鑰已清除', 'Key cleared'); });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(listenable: cfg, builder: (context, _) {
    final editing = _editKey || !cfg.hasKey;
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      _Opt(icon: Icon(Icons.vpn_key_outlined, color: cfg.hasKey ? null : _warnColor),
        title: tr('Gemini 金鑰', 'Gemini key'), help: helpGeminiKey,
        status: cfg.hasKey ? tr('已設定｜語音助理用', 'Set | used by the voice assistant') : tr('未設定：語音助理只能用手機內建的指令', 'Not set: the voice assistant only knows built-in commands'),
        statusColor: cfg.hasKey ? null : _warnColor,
        control: editing ? null : TextButton(onPressed: () => setState(() => _editKey = true), child: Text(tr('更換', 'Change'))),
        below: !editing ? null : ConstrainedBox(constraints: const BoxConstraints(maxWidth: 340),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            TextField(
              controller: _keyCtl, obscureText: !_showKey, autocorrect: false, enableSuggestions: false,
              decoration: InputDecoration(isDense: true, hintText: tr('貼上 AI Studio 的 API 金鑰', 'Paste your AI Studio API key'),
                suffixIcon: IconButton(icon: Icon(_showKey ? Icons.visibility_off : Icons.visibility, size: 20),
                  onPressed: () => setState(() => _showKey = !_showKey))),
              onSubmitted: (_) => _saveKey()),
            Row(mainAxisSize: MainAxisSize.min, children: [
              TextButton(onPressed: _saveKey, child: Text(tr('儲存', 'Save'))),
              TextButton(onPressed: () => system.openUrl('https://aistudio.google.com/apikey'), child: Text(tr('申請金鑰', 'Get a key'))),
              if (cfg.hasKey) ...[
                TextButton(onPressed: _clearKey, child: Text(tr('清除', 'Clear'))),
                TextButton(onPressed: () => setState(() { _editKey = false; _keyCtl.clear(); }), child: Text(tr('取消', 'Cancel'))),
              ],
            ]),
          ]))),
      if (_result != null) _resultLine(_result!),
    ]);
  });
}

/// 選項下方的一行結果（試聽結果、最近一次播報）：對齊上一列的名稱，最多兩行（v2.0.12 排版整理）
Widget _resultLine(String text, {bool indent = false}) => Padding(
  padding: EdgeInsets.only(left: (indent ? _indentW : 0) + _iconW, right: 8, bottom: 6),
  child: Text(text, style: _muted, maxLines: 2, overflow: TextOverflow.ellipsis));

/// 專業模式子項目的開關（縮排）
_Opt _proSwitch(ViewerSettings s, String key, IconData icon, String title, bool value, {String? status}) =>
    _switch(icon: Icon(icon), indent: true, title: title, status: status, value: value,
        onChanged: (v) => s.setPro(key, v));

/// 開關選項（點整行也會切換）
_Opt _switch({Widget? icon, required String title, String? status, Color? statusColor, String? help,
    required bool value, required ValueChanged<bool> onChanged, bool indent = false}) =>
  _Opt(icon: icon, title: title, status: status, statusColor: statusColor, help: help, indent: indent,
    control: _compactSwitch(value, onChanged), onTap: () => onChanged(!value));

/// 開關：不另外加觸控邊距（整列都可以點），省下寬度給名稱
Widget _compactSwitch(bool value, ValueChanged<bool> onChanged) =>
    Switch(value: value, onChanged: onChanged, materialTapTargetSize: MaterialTapTargetSize.shrinkWrap);

/// 設定的子頁（2026-12-10 改版：主頁＋子頁）
enum SettingsPage {
  display('行車畫面', 'Driving view', Icons.dashboard_outlined),
  alerts('行車提醒', 'Driving alerts', Icons.notifications_active_outlined),
  assist('相機辨識', 'Camera detection', Icons.directions_car_filled_outlined),
  openLeave('開啟或離開 APP', 'Open or leave the app', Icons.open_in_new),
  assistant('AI 語音助理', 'AI voice assistant', Icons.mic_none),
  tools('語言、帳號與工具', 'Language & tools', Icons.build_outlined);

  final String _zh, _en;
  final IconData icon;
  String get title => tr(_zh, _en);
  const SettingsPage(this._zh, this._en, this.icon);
}

/// 子頁右上角「？」的開頭說明（點了列出本頁每一項的說明）
Map<SettingsPage, String> get _pageIntro => <SettingsPage, String>{
  SettingsPage.display: tr('行車畫面的版面、亮度與 3D 道路畫面。', 'Layout, brightness and the 3D road view.'),
  SettingsPage.alerts: tr('行駛中與停等時的提醒，以及提醒用的聲音。', 'Alerts while driving and when stopped, and their sounds.'),
  SettingsPage.assist: tr('3D 道路畫面用的相機辨識設定。', 'Camera detection for the 3D road view.'),
  SettingsPage.openLeave: tr('開啟 APP 時的行為，以及切到導航等其他 APP 時 opview 要怎麼運作。', 'What happens when the app opens, and what opview does when you switch to navigation or another app.'),
  SettingsPage.assistant: tr('AI 語音助理（Gemini）。Gemini 金鑰在「語言、帳號與工具」，說話速度在「行車提醒」。', 'AI voice assistant (Gemini). The Gemini key is in "Language & tools", speech speed is in "Driving alerts".'),
  SettingsPage.tools: tr('語言、金鑰、App 更新、OP 設定網頁、紀錄分享與關於。', 'Language, keys, app updates, OP settings page, log sharing and about.'),
};

/// 手機顯示設定（2026-12-10 依使用者改版）
///
/// 全螢幕；主頁 = 6 個分類（副標題只寫目前狀態；2026-12-11 拿掉快速開關），
/// 點分類進子頁。子頁在同一個畫面切換（不另開 route）：系統返回鍵在子頁回主頁、在主頁關閉；
/// 道路畫面有 comma 警示時自動關閉（augmented_road_view.dart）會一起關掉子頁。
/// 每列沒有 ⓘ：長按看說明，子頁右上角「？」列出本頁說明。顏色跟隨「介面配色」。
class ViewerSettingsDialog extends StatefulWidget {
  final ViewerSettings settings;
  /// 取得 comma IP（OP 設定網頁用）；null = 不顯示
  final String? Function()? opHost;
  /// 直接打開某一個子頁（測試、從其他地方跳過來用）
  final SettingsPage? initialPage;
  const ViewerSettingsDialog({super.key, required this.settings, this.opHost, this.initialPage});

  @override
  State<ViewerSettingsDialog> createState() => _ViewerSettingsDialogState();
}

class _ViewerSettingsDialogState extends State<ViewerSettingsDialog> {
  SettingsPage? _page;
  ViewerSettings get settings => widget.settings;
  String? Function()? get opHost => widget.opHost;

  @override
  void initState() {
    super.initState();
    _page = widget.initialPage;
    // 系統導覽列維持隱藏（2026-12-11 依使用者改回）：設定頁開著時切成顯示會讓 Android 縮短整個 App 視窗，
    // 主畫面往上縮、行車畫面影像重建而卡頓。返回用左上角 ← / ✕；需要系統導覽列時從底部往上滑
  }

  void _go(SettingsPage? p) => setState(() => _page = p);

  /// App 更新（帳號與工具）：檢查 → 下載並安裝（進度）→ 系統安裝畫面
  Widget _updateOpt() {
    final up = AppUpdater.instance;
    final st = up.state.value;
    final info = st.info;
    final cur = up.currentVersion.isEmpty ? '' : tr('目前 v${up.currentVersion}', 'Current v${up.currentVersion}');
    String? status;
    Color? statusColor;
    switch (st.phase) {
      case UpdatePhase.idle: status = cur.isEmpty ? null : cur;
      case UpdatePhase.checking: status = tr('檢查中…', 'Checking…');
      case UpdatePhase.upToDate: status = tr('已是最新版（$cur）', 'Up to date ($cur)');
      case UpdatePhase.available:
        status = st.message ?? tr('有新版 v${info!.versionName}（$cur）', 'New version v${info.versionName} ($cur)');
        statusColor = const Color(0xFF2EAD4B);
      case UpdatePhase.downloading:
        final p = st.progress;
        status = (p == null ? tr('下載中…', 'Downloading…') : tr('下載中 ${(p * 100).round()}%', 'Downloading ${(p * 100).round()}%')) +
            (st.message != null ? tr('｜${st.message}', ' | ${st.message}') : tr('｜可切到其他 App', ' | you can use other apps'));
      case UpdatePhase.installing: status = st.message ?? tr('開啟安裝畫面…', 'Opening the installer…');
      case UpdatePhase.error:
        status = st.message;
        statusColor = _warnColor;
    }
    final busy = st.phase == UpdatePhase.checking || st.phase == UpdatePhase.installing;
    return _Opt(icon: Icon(Icons.system_update_outlined,
        color: st.phase == UpdatePhase.available ? const Color(0xFF2EAD4B) : null),
      title: tr('App 更新', 'App update'), status: status, statusColor: statusColor, help: _helpUpdate,
      below: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (st.phase == UpdatePhase.downloading)
          Padding(padding: const EdgeInsets.symmetric(vertical: 4),
            child: LinearProgressIndicator(value: st.progress)),
        Wrap(spacing: 4, children: [
          if (st.phase == UpdatePhase.downloading)
            TextButton(onPressed: up.cancel, child: Text(tr('取消', 'Cancel')))
          else ...[
            OutlinedButton.icon(icon: const Icon(Icons.refresh, size: 18), label: Text(tr('檢查更新', 'Check for updates')),
              onPressed: busy ? null : () => up.check()),
            if (info != null && (st.phase == UpdatePhase.available ||
                (st.phase == UpdatePhase.error && info.versionCode > 0)))
              FilledButton.icon(icon: const Icon(Icons.download, size: 18),
                label: Text(tr('下載並安裝 v${info.versionName}', 'Download and install v${info.versionName}')),
                onPressed: () => up.downloadAndInstall(info)),
          ],
        ]),
        // 自動檢查更新（v2.0.16）：有新版時畫面上方提醒（行車中不顯示）
        Row(children: [
          Expanded(child: Text(tr('自動檢查更新，有新版就提醒', 'Check automatically and notify me'), style: TextStyle(fontSize: 13))),
          Switch(value: up.autoCheckEnabled.value, onChanged: (v) => up.setAutoCheck(v)),
        ]),
        if (info != null && info.notes.isNotEmpty && st.phase != UpdatePhase.upToDate)
          Padding(padding: const EdgeInsets.only(top: 4),
            child: Text(info.notes.length > 400 ? '${info.notes.substring(0, 400)}…' : info.notes, style: _muted)),
      ]));
  }

  static String _layoutLabel(ViewerLayout l) => switch (l) {
    ViewerLayout.dashboard => tr('儀表介面', 'Dashboard'),
    ViewerLayout.classic => tr('原版介面', 'Stock'),
    ViewerLayout.detailed => tr('儀表介面＋資訊框', 'Dashboard + info box'),
  };

  static List<(String, String)> get _accelOptions => <(String, String)>[
    ('auto', tr('自動（最佳配置）', 'Auto (best setup)')), ('npu', 'NPU'), ('gpu', 'GPU'), ('cpu', 'CPU')];
  // ───────────── 主頁 ─────────────

  /// 各分類的一行狀態摘要（只寫目前狀態）；回傳 (文字, 是否警示)
  (String, bool) _summary(SettingsPage p) {
    final cfg = GeminiConfig.instance;
    String onOff(bool v) => v ? tr('開', 'on') : tr('關', 'off');
    switch (p) {
      case SettingsPage.display:
        return (tr('${_layoutLabel(settings.layout)}・彩虹${onOff(settings.rainbowPath)}・3D ${onOff(settings.objectDetection)}', '${_layoutLabel(settings.layout)} · rainbow ${onOff(settings.rainbowPath)} · 3D ${onOff(settings.objectDetection)}'), false);
      case SettingsPage.alerts:
        final n = [
          settings.proximityAlert, settings.disengageAlert, settings.leadDepartAlert,
          settings.greenLightAlert, settings.standstillTimer,
        ].where((x) => x).length;
        return (tr('$n 項開啟・${alertSoundLabel(settings.alertSound)}', '$n on · ${alertSoundLabel(settings.alertSound)}'), false);
      case SettingsPage.assist:
        final accel = settings.detectorAccel == 'auto' ? tr('自動', 'Auto') : settings.detectorAccel.toUpperCase();
        return (tr('辨識 $accel', 'Detection $accel'), false);
      case SettingsPage.openLeave:
        if (settings.floatWindow && FloatWindow.instance.permitted.value == false) {
          return (tr('懸浮窗尚未允許顯示在其他應用程式上層', 'Floating window not allowed to show over other apps'), true);
        }
        final on = [
          if (settings.autoEnterOpview) tr('自動進入 opview', 'Open opview directly'),
          if (settings.autoFullscreen) tr('自動全螢幕', 'Auto fullscreen'),
          if (settings.backgroundRun) tr('背景執行', 'Run in background'),
          if (settings.floatWindow) tr('懸浮窗', 'Floating window'),
        ];
        return (on.isEmpty ? tr('全部關閉', 'All off') : on.join('・'), false);
      case SettingsPage.assistant:
        if (cfg.enabled && !cfg.hasKey) return (tr('開・尚未設定 Gemini 金鑰', 'On · Gemini key not set'), true);
        return (cfg.enabled ? tr('開・${cfg.model}', 'On · ${cfg.model}') : tr('關', 'off'), false);
      case SettingsPage.tools:
        final up = AppUpdater.instance.state.value.phase == UpdatePhase.available;
        return (tr('Gemini 金鑰${cfg.hasKey ? tr('已設定', 'set') : tr('未設定', 'not set')}${up ? tr('・有新版', ' · update available') : ''}', 'Gemini key ${cfg.hasKey ? tr('已設定', 'set') : tr('未設定', 'not set')}${up ? tr('・有新版', ' · update available') : ''}'), false);
    }
  }

  Widget _mainPage(BuildContext context) {
    final pages = SettingsPage.values;
    // 主頁只有分類（2026-12-11 依使用者拿掉「常用」快速開關與標籤）
    // 簡約樣式：原本的清單列（名稱 19、狀態 14）
    if (OpStyle.isSimple) {
      // 簡約樣式（2026-12-13 跟簡約主畫面一致）：分類放在主畫面同款圓角卡片裡，圖示用主畫面按鈕的顏色
      final pal = UiPalette.current;
      return ListView(key: const PageStorageKey('settings-main'), padding: const EdgeInsets.fromLTRB(16, 8, 16, 16), children: [
        _simpleCard(Column(children: [
          for (var i = 0; i < pages.length; i++)
            Builder(builder: (context) {
              final p = pages[i];
              final (text, isWarn) = _summary(p);
              return KeyedSubtree(key: ValueKey('settings-cat-${p.name}'), child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: _Opt(
                  icon: Icon(p.icon, color: pal.multi(i) ?? pal.home),
                  title: p.title, status: text, statusColor: isWarn ? _warnColor : null,
                  titleSize: 19, statusSize: 14,
                  control: const Icon(Icons.chevron_right), onTap: () => _go(p))));
            }),
        ])),
      ]);
    }
    // 2026-12-13 跟主畫面一致：分類放在毛玻璃面板裡，左邊圓角方塊圖示
    return ListView(key: const PageStorageKey('settings-main'), padding: const EdgeInsets.fromLTRB(16, 8, 16, 24), children: [
      OpPanel(child: Column(children: [
        for (var i = 0; i < pages.length; i++) ...[
          if (i > 0) const OpDivider(),
          Builder(builder: (context) {
            final p = pages[i];
            final (text, isWarn) = _summary(p);
            // key：測試與日後跳轉用
            return KeyedSubtree(key: ValueKey('settings-cat-${p.name}'), child: InkWell(
              onTap: () => _go(p),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 13, 18, 13),
                child: Row(children: [
                  OpTile(icon: p.icon, index: i),
                  const SizedBox(width: 14),
                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(p.title, style: TextStyle(fontSize: 16.5, fontWeight: FontWeight.w500, letterSpacing: cjkSpacing(1.5),
                        color: const Color(0xF2FFFFFF))),
                    if (text.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(text, maxLines: 1, overflow: TextOverflow.ellipsis,
                          style: OpType.mixed(size: 13, spacing: .8,
                              color: isWarn ? _warnColor : const Color(0x85FFFFFF))),
                    ],
                  ])),
                  const Icon(Icons.arrow_forward_ios_rounded, size: 15, color: Color(0x73FFFFFF)),
                ]),
              ),
            ));
          }),
        ],
      ])),
    ]);
  }

  /// 簡約樣式的卡片：簡約主畫面「車型選擇」同款（圓角 16、主畫面卡片底色）
  Widget _simpleCard(Widget child) => Container(
    padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
    decoration: BoxDecoration(color: UiPalette.current.homeTile(2), borderRadius: BorderRadius.circular(16)),
    child: child);

  /// 簡約樣式子頁：依小標題分組，每組一張卡片（小標題在卡片上方）
  List<Widget> _simpleGrouped(List<Widget> rows) {
    final out = <Widget>[];
    var group = <Widget>[];
    void flush() {
      if (group.isEmpty) return;
      out.add(_simpleCard(Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: group)));
      group = <Widget>[];
    }
    for (final r in rows) {
      if (r is _Section) { flush(); out.add(r); } else { group.add(r); }
    }
    flush();
    return out;
  }

  /// 子頁：依小標題分組，每組放一個面板（小標題在面板上方）
  List<Widget> _grouped(List<Widget> rows) {
    final out = <Widget>[];
    var group = <Widget>[];
    void flush() {
      if (group.isEmpty) return;
      out.add(OpPanel(glow: false, child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 8, 4),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: group))));
      group = <Widget>[];
    }
    for (final r in rows) {
      if (r is _Section) { flush(); out.add(r); } else { group.add(r); }
    }
    flush();
    return out;
  }

  // ───────────── 子頁 ─────────────

  List<Widget> _pageRows(BuildContext context, SettingsPage p, {required bool test}) {
    final classic = settings.layout == ViewerLayout.classic;
    switch (p) {
      // ── ① 畫面 ──
      case SettingsPage.display:
        return [
          _Section(tr('版面', 'Layout')),
          _choice<ViewerLayout>(context, icon: const Icon(Icons.dashboard_outlined), title: tr('介面樣式', 'Interface style'),
            help: _helpLayout, value: settings.layout,
            options: [for (final l in ViewerLayout.values) (l, _layoutLabel(l))],
            onChanged: settings.setLayout),
          _choice<LandscapeHud>(context, icon: const Icon(Icons.screen_rotation), title: tr('橫向 HUD', 'Landscape HUD'),
            help: _helpLandscapeHud, value: settings.landscapeHud,
            options: [for (final h in LandscapeHud.values) (h, landscapeHudLabel(h))],
            onChanged: settings.setLandscapeHud),
          // 介面配色：2026-11-16 移到主畫面「介面配色」按鈕（palette_picker.dart）
          _switch(icon: const Icon(Icons.speed), title: tr('顯示儀表卡片', 'Show dashboard card'), help: _helpHudCard,
            value: !settings.hideHudCard, onChanged: (v) => settings.setHideHudCard(!v)),
          _switch(icon: const Icon(Icons.gradient), title: tr('彩虹模式', 'Rainbow mode'), help: _helpRainbow,
            status: classic ? tr('原版介面不適用', 'Not used in the stock layout') : null,
            value: settings.rainbowPath, onChanged: settings.setRainbowPath),
          // 速度單位固定 km/h（2026-12-01 依使用者取消「公制 km/h」開關）
          if (system.brightnessSupported.value || test) ...[
            _Section(tr('亮度', 'Brightness')),
            _switch(icon: const Icon(Icons.brightness_6_outlined), title: tr('亮度跟隨系統', 'Follow system brightness'), help: _helpBrightness,
              value: settings.brightness == null, onChanged: (v) => settings.setBrightness(v ? null : .6)),
            if (settings.brightness != null)
              _Opt(indent: true, title: tr('亮度', 'Brightness'), control: Text('${(settings.brightness! * 100).round()}%', style: _muted),
                below: SizedBox(width: 260, child: Slider(min: .05, max: 1, value: settings.brightness!,
                  onChanged: settings.setBrightness))),
          ],
          _Section(tr('3D 與效能', '3D & performance')),
          // 3D 道路畫面：辨識設定（模型、硬體、性能）在「相機辨識」
          _switch(icon: const Icon(Icons.view_in_ar_outlined), title: tr('3D 道路畫面', '3D road view'), help: _helpObjectDetection,
            status: settings.objectDetection && settings.debugMode ? tr('專業除錯模式中不使用', 'Not used in pro debug mode')
                : !settings.objectDetection
                ? (ObjectDetectionService.instance.fallbackReason != null
                    ? tr('已自動關閉：${ObjectDetectionService.instance.fallbackReason}', 'Turned off automatically: ${ObjectDetectionService.instance.fallbackReason}') : tr('辨識設定在「相機辨識」', 'Detection settings are in "Camera detection"'))
                : !ObjectDetectionService.supported ? tr('只支援 Android', 'Android only')
                : ObjectDetectionService.instance.lastError != null ? tr('辨識失敗：請看記錄', 'Detection failed, see the log')
                : ObjectDetectionService.instance.running && ObjectDetectionService.instance.frames > 0
                    ? tr('辨識中｜${ObjectDetectionService.instance.backend}｜每張 ${ObjectDetectionService.instance.lastTotalMs} 毫秒', 'Running | ${ObjectDetectionService.instance.backend} | ${ObjectDetectionService.instance.lastTotalMs} ms per frame')
                    : tr('辨識設定在「相機辨識」', 'Detection settings are in "Camera detection"'),
            value: settings.objectDetection, onChanged: settings.setObjectDetection),
          _switch(icon: const Icon(Icons.battery_saver_outlined), title: tr('降低儀表板更新頻率', 'Lower dashboard refresh rate'), help: _helpHudEvery,
            status: settings.hudEvery == 4 ? tr('儀表文字約每秒 5 次', 'Dashboard text about 5 times per second') : tr('儀表文字約每秒 20 次', 'Dashboard text about 20 times per second'),
            value: settings.hudEvery == 4, onChanged: (v) => settings.setHudEvery(v ? 4 : 1)),
        ];

      // ── ② 行車提醒（原「行車提醒」＋「停等與起步」＋說話速度）──
      case SettingsPage.alerts:
        return [
          _Section(tr('行駛中', 'While driving')),
          _switch(icon: const Icon(Icons.warning_amber_rounded, color: Color(0xFFFF3B30)),
            title: tr('近距離警示', 'Proximity alert'), help: _helpProximity,
            value: settings.proximityAlert, onChanged: settings.setProximityAlert),
          _switch(icon: const Icon(Icons.pause_circle_filled_rounded, color: Color(0xFF4A90D9)),
            title: tr('巡航解除提示', 'Disengage alert'), help: _helpDisengage,
            value: settings.disengageAlert, onChanged: settings.setDisengageAlert),
          _Section(tr('停等與起步', 'Stop and go')),
          _switch(icon: stopGoSettingIcon(StopGoKind.leadDepart), title: tr('前車起步偵測', 'Lead car departure'), help: _helpLeadDepart,
            value: settings.leadDepartAlert, onChanged: settings.setLeadDepartAlert),
          _switch(icon: stopGoSettingIcon(StopGoKind.greenLight), title: tr('綠燈起步偵測', 'Green light'), help: _helpGreenLight,
            value: settings.greenLightAlert, onChanged: settings.setGreenLightAlert),
          _switch(icon: stopGoSettingIcon(null), title: tr('車輛停等計時', 'Stop timer'), help: _helpStandstill,
            value: settings.standstillTimer, onChanged: settings.setStandstillTimer),
          _Section(tr('聲音', 'Sound')),
          _choice<AlertSoundMode>(context, icon: const Icon(Icons.campaign_outlined), title: tr('起步提醒聲音', 'Stop-and-go sound'),
            help: _helpAlertSound, value: settings.alertSound,
            options: [for (final m in AlertSoundMode.values) (m, alertSoundLabel(m))],
            onChanged: settings.setAlertSound,
            below: settings.alertSound == AlertSoundMode.mute ? null
                : TextButton.icon(icon: const Icon(Icons.volume_up_outlined, size: 18), label: Text(tr('試聽', 'Play'), style: _bold),
                    onPressed: () => playStopGoSound(StopGoKind.leadDepart, settings.alertSound))),
          // 試聽結果：例如「媒體音量 0/15（靜音…）」「手機沒有中文語音資料…」，方便現場判斷沒聲音的原因
          ValueListenableBuilder<String?>(valueListenable: lastAlertSoundStatus,
            builder: (context, s, _) => s == null || settings.alertSound == AlertSoundMode.mute
                ? const SizedBox.shrink()
                : _resultLine(tr('試聽結果：$s', 'Result: $s'))),
          // 說話速度：語音助理、起步提醒共用（2026-12-10 從語音助理移來）
          ListenableBuilder(listenable: GeminiConfig.instance, builder: (context, _) =>
            _choice<double>(context, icon: const Icon(Icons.record_voice_over_outlined), title: tr('說話速度', 'Speech speed'),
              status: tr('AI 語音助理、起步提醒共用', 'Assistant and alerts'), value: GeminiConfig.instance.speechRate,
              options: [for (final r in speechRateChoices) (r, speechRateLabel(r))],
              onChanged: (v) {
                GeminiConfig.instance.setSpeechRate(v);
                // 新語速要等引擎套用：稍等一下再試念
                Future<void>.delayed(const Duration(milliseconds: 300),
                    () => VoiceAssistant.instance.speak(tr('這是目前的說話速度', 'This is the current speech speed'), label: tr('試聽語速', 'Speech speed test')));
              })),
        ];

      // ── ③ 相機辨識 ──
      case SettingsPage.assist:
        return [
          _Section(tr('相機辨識（3D 道路畫面用）', 'Camera detection (for the 3D road view)')),
          _choice<String>(context, icon: const Icon(Icons.model_training), title: tr('辨識模型', 'Detection model'), help: _helpDetectorModel,
            value: settings.detectorModel,
            options: [('lite0', tr('Lite0（預設，最快）', 'Lite0 (default, fastest)')), ('lite1', tr('Lite1（較準、較慢）', 'Lite1 (more accurate, slower)'))],
            short: (v) => v == 'lite1' ? 'Lite1' : 'Lite0',
            onChanged: settings.setDetectorModel),
          _choice<String>(context, icon: const Icon(Icons.memory), title: tr('辨識硬體', 'Detection hardware'), help: _helpDetectorAccel,
            // 比速結果＋沒用上 NPU / GPU 的原因
            status: _accelStatus(), value: settings.detectorAccel, options: _accelOptions,
            short: (v) => v == 'auto' ? tr('自動', 'Auto') : v.toUpperCase(),
            onChanged: settings.setDetectorAccel),
          _choice<String>(context, icon: const Icon(Icons.speed), title: tr('辨識性能', 'Detection quality'), help: _helpDetectorMode,
            value: settings.detectorMode,
            options: [('ultra', tr('最高（推論 2 次）', 'Highest (2 inferences)')), ('high', tr('高（推論 2 次）', 'High (2 inferences)')),
                ('mid', tr('中（推論 1 次）', 'Medium (1 inference)')), ('low', tr('低（推論 1 次）', 'Low (1 inference)'))],
            short: (v) => switch (v) { 'ultra' => tr('最高', 'Highest'), 'high' => tr('高', 'High'), 'low' => tr('低', 'Low'), _ => tr('中', 'Medium') },
            onChanged: settings.setDetectorMode),
          // 效能測試：只在測試模式顯示（2026-12-01 依使用者）
          if (test)
            _Opt(icon: const Icon(Icons.timer_outlined), title: tr('效能測試', 'Performance test'), help: _helpDetectorPerf,
              status: ObjectDetectionService.instance.perfRunning ? tr('測試中', 'Testing')
                  : ObjectDetectionService.instance.lastPerfReport?.summary ?? tr('約 2 分鐘，不連 comma、不必開車', 'About 2 minutes, no comma or driving needed'),
              // 離線測試：不連 comma、不必開車（開新畫面；關掉設定再開）
              below: TextButton.icon(
                icon: const Icon(Icons.play_arrow_rounded),
                label: Text(tr('開始離線測試', 'Start offline test')),
                onPressed: !ObjectDetectionService.supported || ObjectDetectionService.instance.perfRunning ? null : () {
                  final nav = Navigator.of(context);
                  nav.pop();
                  nav.push(MaterialPageRoute<void>(builder: (_) => OfflinePerfTestPage(settings: settings)));
                })),
        ];

      // ── ④ 開啟或離開 APP ──
      case SettingsPage.openLeave:
        return [
          // 上層：開啟 APP 時
          _Section(tr('開啟 APP 時', 'When the app opens')),
          _switch(icon: const Icon(Icons.login), title: tr('自動進入 opview', 'Open opview directly'), status: tr('開啟 APP 時跳過主畫面', 'Skip the home screen when the app opens'), help: _helpAutoEnter,
            value: settings.autoEnterOpview, onChanged: settings.setAutoEnterOpview),
          _switch(icon: const Icon(Icons.fullscreen), title: tr('自動進入全螢幕', 'Auto fullscreen'), help: _helpAutoFullscreen,
            value: settings.autoFullscreen, onChanged: settings.setAutoFullscreen),
          // 下層：離開 APP 時（背景執行、懸浮窗與它的細項）
          _Section(tr('離開 APP 時', 'When you leave the app')),
          // 背景執行：懸浮窗開啟時一定保持連線，狀態列寫原因
          _switch(icon: const Icon(Icons.play_circle_outline), title: tr('背景執行', 'Run in background'),
            status: settings.floatWindow
                ? tr('懸浮窗開啟中：離開 APP 一定保持連線', 'Floating window is on: always stays connected')
                : tr('離開 APP 時保留連線與語音', 'Keep the connection and voice after leaving the app'),
            help: _helpBackground, value: settings.backgroundRun, onChanged: settings.setBackgroundRun),
          _switch(icon: const Icon(Icons.gps_fixed), title: tr('啟用懸浮窗', 'Enable floating window'), help: _helpFloat,
            // 只有確定未允許（查詢結果 false）才警告；還沒查到（null）照一般顯示
            status: settings.floatWindow && FloatWindow.instance.permitted.value == false
                ? tr('尚未允許「顯示在其他應用程式上層」', '"Display over other apps" is not allowed yet') : tr('離開 opview 時顯示狙擊鏡', 'Shows a crosshair when you leave opview'),
            statusColor: settings.floatWindow && FloatWindow.instance.permitted.value == false ? _warnColor : null,
            value: settings.floatWindow, onChanged: (v) {
              settings.setFloatWindow(v);
              // 打開時：沒有權限才跳到系統設定頁，已允許就不跳
              if (v) FloatWindow.instance.requestIfNeeded();
            }),
          if (settings.floatWindow) ...[
            if (FloatWindow.instance.permitted.value == false)
              _Opt(icon: const Icon(Icons.layers_outlined), indent: true, title: tr('顯示在其他應用程式上層', 'Display over other apps'),
                status: tr('按一下開啟系統設定，允許 opview', 'Tap to open system settings and allow opview'), statusColor: _warnColor, help: _helpFloatPermission,
                onTap: FloatWindow.instance.openPermission),
            _choice<int>(context, indent: true, title: tr('大小', 'Size'), help: _helpFloatSize, value: settings.floatSize,
              options: [for (var i = 0; i < floatSizeLabels.length; i++) (i, floatSizeLabels[i])],
              onChanged: settings.setFloatSize),
            _choice<String>(context, indent: true, title: tr('瞄準鏡圖示', 'Crosshair icon'), help: _helpFloatIcon, value: settings.floatIcon,
              options: floatIcons, onChanged: settings.setFloatIcon),
            _choice<int>(context, indent: true, title: tr('不透明度', 'Opacity'), help: _helpFloatOpacity,
              value: (settings.floatOpacity * 10).round(),
              options: [for (var i = 10; i >= 3; i--) (i, '${i * 10}%')],
              onChanged: (v) => settings.setFloatOpacity(v / 10)),
            _switch(indent: true, title: tr('停等計時與起步圖示', 'Stop timer and departure icons'),
              help: _helpFloatStopGo, value: settings.floatStopGo, onChanged: settings.setFloatStopGo),
          ],
        ];

      // ── ⑤ 語音助理 ──
      case SettingsPage.assistant:
        return [_GeminiPage(onOpenKeys: () => _go(SettingsPage.tools))];

      // ── ⑥ 語言、帳號與工具 ──
      case SettingsPage.tools:
        return [
          _Section(tr('語言', 'Language')),
          _choice<LangMode>(context, icon: const Icon(Icons.language), title: tr('介面語言', 'Display language'),
            help: _helpLanguage, status: '繁體中文 / English', value: AppLang.instance.mode,
            options: [for (final m in LangMode.values) (m, langModeLabel(m))],
            short: (m) => m == LangMode.auto ? tr('自動', 'Auto') : langModeLabel(m),
            onChanged: AppLang.instance.setMode),
          _Section(tr('金鑰', 'Keys')),
          const _GeminiKeyOpt(),
          _Section(tr('更新與 comma', 'Updates & comma')),
          _updateOpt(),
          if (opHost != null || test)
            _Opt(icon: const Icon(Icons.open_in_browser), title: tr('OP 設定網頁', 'OP settings page'),
              help: _helpOpSettings(opHost?.call() ?? '<comma IP>'),
              below: Wrap(spacing: 4, children: [
                OutlinedButton.icon(icon: const Icon(Icons.open_in_browser, size: 18), label: Text(tr('開啟 OP 設定', 'Open OP settings')),
                  onPressed: () => openOpSettings(context, opHost?.call())),
                TextButton(child: Text(tr('輸入 IP', 'Enter IP')),
                  onPressed: () => openOpSettings(context, opHost?.call(), forceAsk: true)),
              ])),
          _Section(tr('紀錄（給開發者排查）', 'Logs (for troubleshooting)')),
          _Opt(icon: const Icon(Icons.receipt_long_outlined), title: tr('連線紀錄（log）', 'Connection log'), help: _helpLog,
            status: _logResult.value,
            below: Wrap(spacing: 4, children: [
              OutlinedButton.icon(icon: const Icon(Icons.share, size: 18), label: Text(tr('分享 log', 'Share log')),
                onPressed: () async {
                  _logResult.value = tr('匯出中…', 'Exporting…');
                  _logResult.value = await AppLog.instance.share();
                }),
              TextButton(child: Text(tr('清除 log', 'Clear log')),
                onPressed: () async {
                  await AppLog.instance.clear();
                  _logResult.value = tr('log 已清除', 'Log cleared');
                }),
            ])),
          // ── 關於（v2.0.9；連點三下顯示 / 隱藏開發者選項）──
          _Section(tr('關於', 'About')),
          _Opt(icon: const Icon(Icons.info_outline), title: tr('關於 opview', 'About opview'), help: _helpAbout,
            status: [
              if (AppUpdater.instance.currentVersion.isNotEmpty) 'v${AppUpdater.instance.currentVersion}',
              '© 2026 Rick Lan',
              if (devOptionsUnlocked.value) tr('開發者選項已顯示', 'Developer options shown'),
            ].join(tr('｜', ' | ')),
            onTap: () {
              if (_aboutTaps.tap()) devOptionsUnlocked.value = !devOptionsUnlocked.value;
            },
            below: OutlinedButton.icon(icon: const Icon(Icons.description_outlined, size: 18),
              label: Text(tr('開源授權', 'Licenses')),
              onPressed: () => showOpviewLicenses(context, AppUpdater.instance.currentVersion))),
          // 開發者選項（2026-11-30 依使用者整理）：
          //   測試模式（開啟後多出「重播測試」）→ 專業模式（開啟後多出各區塊開關）
          //   專業模式開著時開發者選項一律顯示，方便關閉
          if (devOptionsUnlocked.value || test || settings.debugMode) ...[
            _Section(tr('開發者選項', 'Developer options')),
            _switch(icon: Icon(Icons.science_outlined, color: test ? const Color(0xFFFF9500) : null), indent: true,
              title: tr('測試模式', 'Test mode'), status: test ? tr('顯示全部選項', 'Showing all options') : null, help: _helpTestMode,
              value: test, onChanged: settings.setTestMode),
            if (test) ...[
              // 重播測試：只在測試模式顯示（2026-12-01 依使用者）
              _Opt(icon: const Icon(Icons.movie_outlined), indent: true, title: tr('重播測試', 'Replay test'), help: _helpReplay,
                status: tr('載入 openpilot 紀錄與影像重播，不必開車', 'Replays openpilot logs and video, no driving needed'),
                below: TextButton.icon(
                  icon: const Icon(Icons.folder_open_rounded),
                  label: Text(tr('選擇重播檔', 'Choose a replay file')),
                  onPressed: ObjectDetectionService.instance.perfRunning ? null : () {
                    final nav = Navigator.of(context);
                    nav.pop();
                    nav.push(MaterialPageRoute<void>(builder: (_) => ReplayTestPage(settings: settings)));
                  })),
            ],
            _switch(icon: Icon(Icons.bug_report_outlined, color: settings.debugMode ? const Color(0xFFFF9500) : null), indent: true,
              title: tr('專業模式', 'Pro mode'), status: settings.debugMode ? tr('只在直向顯示', 'Portrait only') : tr('頻寬、延遲、雷達點雲、錯誤、裝置狀態（直向）', 'Bandwidth, latency, radar points, errors, device (portrait)'),
              help: _helpDebugMode, value: settings.debugMode, onChanged: settings.setDebugMode),
            if (settings.debugMode) ...[
              _proSwitch(settings, 'radar', Icons.radar, tr('雷達點', 'Radar points'), settings.proRadar, status: tr('道路畫面上的雷達點雲（0–120 m）', 'Radar points on the road view (0–120 m)')),
              if (settings.proRadar)
                _choice<String>(context, icon: const Icon(Icons.filter_alt_outlined), indent: true, title: tr('雷達點顯示', 'Radar point filter'),
                  status: tr('動態：絕對速度 ≥ 3.6 km/h；靜態：其餘（含停住的車）', 'Moving: absolute speed ≥ 3.6 km/h. Static: the rest (including stopped cars)'), value: settings.proRadarFilter,
                  options: [('all', tr('全部', 'All')), ('moving', tr('只顯示動態', 'Moving only')), ('static', tr('只顯示靜態', 'Static only'))],
                  onChanged: settings.setProRadarFilter),
              _proSwitch(settings, 'leads', Icons.directions_car_outlined, tr('前車目標', 'Lead targets'), settings.proLeads,
                  status: tr('leadsV3 信心度（lead[i]NN%）', 'leadsV3 confidence (lead[i]NN%)')),
              _proSwitch(settings, 'signals', Icons.turn_left, tr('方向燈 / 盲點', 'Turn signals / blind spot'), settings.proSignals),
              _proSwitch(settings, 'lateral', Icons.rotate_right, tr('轉向角 / 橫向加速度', 'Steering angle / lateral accel'), settings.proLateral),
              _proSwitch(settings, 'events', Icons.warning_amber_outlined, tr('onroadEvents 警示', 'onroadEvents alerts'), settings.proEvents,
                  status: tr('道路畫面中央，comma 警示框樣式', 'Center of the road view, comma alert style')),
              _proSwitch(settings, 'accel', Icons.show_chart, tr('加速度趨勢圖', 'Acceleration chart'), settings.proAccel, status: tr('道路畫面下方', 'Below the road view')),
              _proSwitch(settings, 'device', Icons.memory, tr('裝置狀態', 'Device status'), settings.proDevice,
                  status: tr('CPU 溫度、RAM、風扇、磁碟剩餘', 'CPU temp, RAM, fan, free disk')),
              _proSwitch(settings, 'debug_block', Icons.terminal, tr('除錯區塊', 'Debug block'), settings.proDebugBlock,
                  status: tr('延遲、頻寬、錯誤、分享', 'Latency, bandwidth, errors, share')),
            ],
          ],
        ];
    }
  }

  /// 子頁右上角「？」：本頁開頭說明＋每一項（有說明的）列表，點了看說明
  Future<void> _showPageHelp(BuildContext context, SettingsPage p, List<Widget> rows) {
    final items = <(String, String)>[
      for (final r in rows)
        if (r is _Opt && r.help != null) (r.title, r.help!),
      if (p == SettingsPage.assistant) ...[
        (tr('Gemini 語音助理', 'Gemini voice assistant'), helpGeminiAssistant), (tr('Gemini 模型', 'Gemini model'), helpGeminiModel), (tr('失敗時自動換模型', 'Switch models on failure'), helpGeminiQuota)],
      if (p == SettingsPage.tools) (tr('Gemini 金鑰', 'Gemini key'), helpGeminiKey),
    ];
    return showDialog<void>(context: context, builder: (ctx) => AlertDialog(
      title: Text(p.title),
      contentPadding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      content: SizedBox(width: 400, child: ListView(shrinkWrap: true, children: [
        Text(_pageIntro[p] ?? '', style: const TextStyle(fontSize: 14)),
        const SizedBox(height: 6),
        Text(tr('小技巧：長按任何一項也會跳出它的說明。', 'Tip: long-press any item to see its description.'), style: _muted),
        const Divider(height: 18),
        for (final (title, help) in items)
          ListTile(dense: true, contentPadding: EdgeInsets.zero,
            title: Text(title), trailing: const Icon(Icons.chevron_right),
            onTap: () => showHelpDialog(ctx, title, help)),
      ])),
      actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('知道了', 'Got it')))],
    ));
  }

  /// 圓形毛玻璃按鈕（主畫面「介面配色」膠囊同款外框）
  Widget _roundButton(IconData icon, String tooltip, VoidCallback onTap) {
    final l = OpLook.of(UiPalette.current);
    return Center(child: Tooltip(message: tooltip, child: Material(
      color: l.pillFill, shape: CircleBorder(side: BorderSide(color: l.pillBorder, width: 1.2)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(onTap: onTap, child: SizedBox(width: 42, height: 42,
          child: Icon(icon, size: 20, color: l.pillIcon))))));
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([settings, FloatWindow.instance.permitted, system.pipSupported,
      system.brightnessSupported, _logResult, devOptionsUnlocked, GeminiConfig.instance, AppLang.instance,
      AppUpdater.instance.state,
      AppUpdater.instance.autoCheckEnabled]),
    builder: (context, _) {
      final test = settings.testMode; // 測試模式：顯示全部選項
      final p = _page;
      final rows = p == null ? const <Widget>[] : _pageRows(context, p, test: test);
      // 字體放大最多 1.2 倍（和道路畫面的文字上限相同），否則系統字體放大時名稱欄太窄（v2.0.12）
      final mq = MediaQuery.of(context);
      return MediaQuery(
        data: mq.copyWith(textScaler: mq.textScaler.clamp(minScaleFactor: 1.0, maxScaleFactor: 1.2)),
        child: PopScope(
          // 子頁按返回 = 回主頁；主頁按返回 = 關閉設定
          canPop: p == null,
          onPopInvokedWithResult: (didPop, _) { if (!didPop) _go(null); },
          child: OpStyle.isSimple
            // 簡約樣式：原本的全螢幕設定頁（一般標題列、清單不分面板）
            ? Dialog.fullscreen(backgroundColor: UiPalette.current.homeBg ?? Colors.black, child: Scaffold(
                // 簡約樣式（2026-12-13 跟簡約主畫面一致）：主畫面同款底色，標題列不另外畫灰底
                backgroundColor: UiPalette.current.homeBg ?? Colors.black,
                appBar: AppBar(
                  backgroundColor: UiPalette.current.homeBg ?? Colors.black,
                  surfaceTintColor: Colors.transparent, scrolledUnderElevation: 0,
                  titleSpacing: 0,
                  leading: p == null
                      ? IconButton(tooltip: tr('關閉', 'Close'), icon: const Icon(Icons.close), onPressed: () => Navigator.pop(context))
                      : IconButton(tooltip: tr('返回', 'Back'), icon: const Icon(Icons.arrow_back), onPressed: () => _go(null)),
                  title: Row(children: [
                    Flexible(child: FitText(p?.title ?? tr('手機顯示設定', 'Display settings'), alignment: Alignment.centerLeft)),
                  ]),
                  actions: [
                    if (p != null)
                      IconButton(tooltip: tr('本頁說明', 'Help for this page'), icon: const Icon(Icons.help_outline),
                        onPressed: () => _showPageHelp(context, p, rows)),
                  ],
                ),
                body: Center(child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 560),
                  child: p == null
                      ? _mainPage(context)
                      : ListView(key: PageStorageKey('settings-${p.name}'),
                          padding: const EdgeInsets.fromLTRB(16, 0, 16, 24), children: _simpleGrouped(rows)))),
              ))
            // 質感樣式（2026-12-13 跟主畫面一致）：同款漸層底、透明標題列、圓形毛玻璃返回鍵
            : Dialog.fullscreen(backgroundColor: OpLook.of(UiPalette.current).bgTop,
              child: OpBackground(child: Scaffold(
              backgroundColor: Colors.transparent,
              appBar: AppBar(
                backgroundColor: Colors.transparent, surfaceTintColor: Colors.transparent,
                scrolledUnderElevation: 0, elevation: 0,
                titleSpacing: 4, toolbarHeight: 64,
                leading: Padding(padding: const EdgeInsets.only(left: 10),
                  child: _roundButton(p == null ? Icons.close : Icons.arrow_back_ios_new_rounded,
                      p == null ? tr('關閉', 'Close') : tr('返回', 'Back'), p == null ? () => Navigator.pop(context) : () => _go(null))),
                leadingWidth: 62,
                title: Row(children: [
                  Flexible(child: FitText(p?.title ?? tr('手機顯示設定', 'Display settings'), alignment: Alignment.centerLeft,
                      style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600, letterSpacing: cjkSpacing(3),
                          color: Colors.white))),
                ]),
                actions: [
                  if (p != null)
                    IconButton(tooltip: tr('本頁說明', 'Help for this page'), icon: const Icon(Icons.help_outline),
                      onPressed: () => _showPageHelp(context, p, rows)),
                ],
              ),
              body: Center(child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 560),
                child: p == null
                    ? _mainPage(context)
                    : ListView(key: PageStorageKey('settings-${p.name}'),
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 24), children: _grouped(rows)))),
            ))),
        ),
      );
    },
  );
}
