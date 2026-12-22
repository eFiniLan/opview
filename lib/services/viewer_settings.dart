import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'viewer_system.dart' as system;
import 'alert_sound.dart';
import 'package:opview/selfdrive/ui/ui_palette.dart';
import 'package:opview/selfdrive/ui/op_look.dart';
import 'package:opview/common/i18n.dart';

enum ViewerLayout { dashboard, classic, detailed }

/// 橫向 HUD 樣式（2026-11-19）：只在橫向、非子母畫面時套用，直向不受影響。
///   off：照「介面樣式」（儀表 / 原版）；jimmy：吉米；
///   style1：雙圓錶；style2：六角錶框；style3：中央寶石形。
/// 順序 = 選單與切換順序；設定存的是名稱，改順序不影響。
/// 各樣式中央都是相機畫面（不畫 3D 視圖），前車 / 視覺目標以投影方式標記。
enum LandscapeHud { off, jimmy, style1, style2, style3 }

String landscapeHudLabel(LandscapeHud h) => switch (h) {
  LandscapeHud.off => tr('關閉', 'Off'),
  LandscapeHud.jimmy => tr('吉米', 'Jimmy'),
  LandscapeHud.style1 => tr('樣式1', 'Style 1'),
  LandscapeHud.style2 => tr('樣式2', 'Style 2'),
  LandscapeHud.style3 => tr('樣式3', 'Style 3'),
};

/// 側欄按鈕用的短名稱
String landscapeHudShort(LandscapeHud h) => switch (h) {
  LandscapeHud.off => tr('關', 'off'),
  LandscapeHud.jimmy => tr('吉米', 'Jimmy'),
  LandscapeHud.style1 => tr('樣式1', 'Style 1'),
  LandscapeHud.style2 => tr('樣式2', 'Style 2'),
  LandscapeHud.style3 => tr('樣式3', 'Style 3'),
};

/// 開發者選項（測試模式）是否顯示：在顯示設定「關於 opview」連點三下切換。
/// 只存在記憶體（重開 App 會再隱藏）；測試模式已開啟時一律顯示開關，方便關閉
final devOptionsUnlocked = ValueNotifier<bool>(false);

class ViewerSettings extends ChangeNotifier {
  ViewerLayout layout = ViewerLayout.dashboard;
  LandscapeHud landscapeHud = LandscapeHud.off; // 橫向 HUD 樣式（預設關閉 = 改版前畫面）
  /// 「3D 道路畫面」（v2.0.9，預設關閉）：開啟後所有道路畫面（一般畫面、橫向 HUD）改成
  /// 三線道 3D 模型，並在手機上辨識車型（EfficientDet-Lite0；辨識只有 Android）
  bool objectDetection = false;
  String detectorAccel = 'auto'; // 辨識硬體：auto（NPU / GPU / CPU 比速選最佳配置，v2.0.11）、npu、gpu、cpu
  /// 辨識模型（v2.0.13）：lite0（EfficientDet-Lite0，預設）、lite1；見 detectorModelLabel
  String detectorModel = 'lite0';
  /// 辨識性能（v2.0.10）：ultra 最高 / high 高（左右兩塊，推論 2 次）、mid 中 / low 低（正中央一塊，推論 1 次）；見 detectorModeParams
  String detectorMode = 'mid';
  bool pictureInPicture = false;
  bool autoFullscreen = false; // 連線後自動收起側欄
  bool autoEnterOpview = false; // 打開 App 直接進入 opview 畫面（跳過主畫面）
  // 停等與起步提醒（移植自 sunnypilot：LeadDepartAlert / GreenLightAlert / StandstillTimer）
  bool leadDepartAlert = false;
  bool greenLightAlert = false;
  bool standstillTimer = false;
  AlertSoundMode alertSound = AlertSoundMode.mute; // 預設靜音
  bool backgroundRun = true; // 背景執行：離開 App 時保留連線與所有語音 / 提示音（見 backgroundSoundWanted、app.dart _wantBackground）
  // 懸浮窗（狙擊鏡，2026-12-10）：離開 opview 時在其他 App 上層顯示前車鎖定 / 車距 / 停等與起步
  // （lib/services/float_window.dart、android OpviewFloatWindow.kt）。開啟時離開 App 也保持連線
  bool floatWindow = false;
  /// 大小：0 小、1 中（預設）、2 大
  int floatSize = 1;
  /// 不透明度 0.3–1.0
  double floatOpacity = .9;
  /// 狙擊鏡旁顯示停等計時與起步圖示
  bool floatStopGo = true;
  /// 瞄準鏡中間的圖示：car 原本小車（預設）/ pig 豬 / sheep 羊 / chicken 雞
  String floatIcon = 'car';
  bool rainbowPath = false; // 彩虹模式：儀表介面的行駛路徑改為流動彩虹色
  bool hideHudCard = false; // 儀表介面不顯示儀表卡片
  bool disengageAlert = false; // 巡航解除提示（預設關閉，2026-11-14）：行駛中 openpilot 從啟用變成未啟用 → 滴滴兩聲 + 警示列「巡航解除」2 秒
  String palette = 'teal'; // 介面配色（lib/selfdrive/ui/ui_palette.dart 的 id；預設青綠 = 改版前配色）
  String uiStyle = 'quality'; // 介面樣式（主畫面「版面設定」）：quality 質感樣式 / simple 簡約樣式（op_look.dart OpStyle）
  bool testMode = false;          // 測試模式：設定裡顯示全部選項（含不支援車款、未偵測到的功能）
  /// 專業模式（2026-11-27，顯示設定「專業模式」大項）：另開除錯通道，畫面疊加頻寬 / 延遲 / 0–120 m 雷達點雲（services/debug_link.dart）
  bool debugMode = false;
  /// 專業模式各區塊（預設全部開啟；只在專業模式開啟時有作用）
  bool proAccel = true;     // 道路畫面下方：加速度趨勢圖
  bool proRadar = true;     // 道路畫面：雷達點
  bool proLeads = true;     // 道路畫面：前車目標（leadsV3）
  bool proSignals = true;   // 道路畫面：方向燈 / 盲點
  bool proLateral = true;   // 道路畫面：轉向角 / 橫向加速度
  bool proEvents = true;    // 道路畫面：onroadEvents 警示框
  bool proDevice = true;    // 下方：裝置狀態
  bool proDebugBlock = true; // 下方：除錯區塊（只有直向）
  /// 雷達點顯示哪些：all 全部、moving 只動態、static 只靜態（見 radarPointMoving）
  String proRadarFilter = 'all';
  bool proximityAlert = false; // 近距離警示：20–70 km/h、信心度 0.2 以上的目標（2026-11-25 拿掉 < 0.5 上限）在路徑 ±0.9 m、車頭 2 m（20 km/h）～3.25 m（70 km/h）內、連續 5 幀、30 秒內只嗶一次 → 箭頭 + 嗶一聲
  double? brightness;
  int hudEvery = 4; // HUD ~5 Hz when modelV2 is 20 Hz; path and alerts unchanged.
  SharedPreferences? _prefs;
  bool _disposed = false;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    if (_disposed) return;
    _prefs = prefs;
    final name = prefs.getString('viewer_layout');
    layout = ViewerLayout.values.firstWhere((e) => e.name == name, orElse: () => ViewerLayout.dashboard);
    final hud = prefs.getString('viewer_landscape_hud');
    landscapeHud = LandscapeHud.values.firstWhere((e) => e.name == hud, orElse: () => LandscapeHud.off);
    objectDetection = prefs.getBool('viewer_object_detection') ?? false;
    final accel = prefs.getString('viewer_detector_accel');
    detectorAccel = const ['auto', 'npu', 'gpu', 'cpu'].contains(accel) ? accel! : 'auto';
    final dm = prefs.getString('viewer_detector_model');
    detectorModel = const ['lite0', 'lite1'].contains(dm) ? dm! : 'lite0';
    final mode = prefs.getString('viewer_detector_mode');
    detectorMode = const ['ultra', 'high', 'mid', 'low'].contains(mode) ? mode! : 'mid';
    prefs.remove('viewer_metric'); // 舊版的單位設定（mph）不再使用
    // v23：取消子母畫面（PiP）功能，一律關閉（舊設定忽略）
    pictureInPicture = false;
    autoFullscreen = prefs.getBool('viewer_auto_fullscreen') ?? false;
    autoEnterOpview = prefs.getBool('viewer_auto_enter_opview') ?? false;
    leadDepartAlert = prefs.getBool('viewer_lead_depart_alert') ?? false;
    greenLightAlert = prefs.getBool('viewer_green_light_alert') ?? false;
    standstillTimer = prefs.getBool('viewer_standstill_timer') ?? false;
    final snd = prefs.getString('viewer_alert_sound');
    alertSound = AlertSoundMode.values.firstWhere((e) => e.name == snd, orElse: () => AlertSoundMode.mute);
    backgroundRun = prefs.getBool('viewer_background_run') ?? true;
    floatWindow = prefs.getBool('viewer_float_window') ?? false;
    floatSize = (prefs.getInt('viewer_float_size') ?? 1).clamp(0, 2);
    floatOpacity = (prefs.getDouble('viewer_float_opacity') ?? .9).clamp(.3, 1.0).toDouble();
    floatStopGo = prefs.getBool('viewer_float_stop_go') ?? true;
    floatIcon = _floatIconOf(prefs.getString('viewer_float_icon'));
    rainbowPath = prefs.getBool('viewer_rainbow_path') ?? false;
    hideHudCard = prefs.getBool('viewer_hide_hud_card') ?? false;
    proximityAlert = prefs.getBool('viewer_proximity_alert') ?? false;
    testMode = prefs.getBool('viewer_test_mode') ?? false;
    debugMode = prefs.getBool('viewer_debug_mode') ?? false;
    proAccel = prefs.getBool('viewer_pro_accel') ?? true;
    proRadar = prefs.getBool('viewer_pro_radar') ?? true;
    proLeads = prefs.getBool('viewer_pro_leads') ?? true;
    proSignals = prefs.getBool('viewer_pro_signals') ?? true;
    proLateral = prefs.getBool('viewer_pro_lateral') ?? true;
    proEvents = prefs.getBool('viewer_pro_events') ?? true;
    proDevice = prefs.getBool('viewer_pro_device') ?? true;
    proDebugBlock = prefs.getBool('viewer_pro_debug_block') ?? true;
    final rf = prefs.getString('viewer_pro_radar_filter');
    proRadarFilter = const ['all', 'moving', 'static'].contains(rf) ? rf! : 'all';
    palette = opPaletteById(prefs.getString('viewer_palette')).id;
    UiPalette.apply(palette);
    uiStyle = OpStyle.byId(prefs.getString('viewer_ui_style')).id;
    OpStyle.apply(uiStyle);
    disengageAlert = prefs.getBool('viewer_disengage_alert') ?? false;
    final b = prefs.getDouble('viewer_brightness');
    brightness = b != null && b.isFinite && b >= 0 ? b.clamp(.05, 1.0).toDouble() : null;
    hudEvery = prefs.getInt('viewer_hud_every') == 1 ? 1 : 4;
    await system.setAppBrightness(brightness);
    if (!_disposed) notifyListeners();
  }
  void setLayout(ViewerLayout value) {
    layout = value; _prefs?.setString('viewer_layout', value.name); notifyListeners();
  }
  void setLandscapeHud(LandscapeHud value) {
    landscapeHud = value; _prefs?.setString('viewer_landscape_hud', value.name); notifyListeners();
  }
  void setDetectorMode(String value) {
    detectorMode = value; _prefs?.setString('viewer_detector_mode', value); notifyListeners();
  }

  void setDetectorAccel(String value) {
    detectorAccel = value; _prefs?.setString('viewer_detector_accel', value); notifyListeners();
  }
  void setDetectorModel(String value) {
    detectorModel = value; _prefs?.setString('viewer_detector_model', value); notifyListeners();
  }
  void setObjectDetection(bool value) {
    objectDetection = value; _prefs?.setBool('viewer_object_detection', value); notifyListeners();
  }
  /// 側欄「HUD」按鈕 / 雙擊 HUD：關閉 → 吉米 → 樣式1 → 樣式2 → 樣式3 → 關閉
  LandscapeHud cycleLandscapeHud() {
    final next = LandscapeHud.values[(landscapeHud.index + 1) % LandscapeHud.values.length];
    setLandscapeHud(next);
    return next;
  }
  void setAutoFullscreen(bool value) {
    autoFullscreen = value; _prefs?.setBool('viewer_auto_fullscreen', value); notifyListeners();
  }
  void setAutoEnterOpview(bool value) {
    autoEnterOpview = value; _prefs?.setBool('viewer_auto_enter_opview', value); notifyListeners();
  }
  void setHideHudCard(bool value) {
    hideHudCard = value; _prefs?.setBool('viewer_hide_hud_card', value); notifyListeners();
  }
  void setDisengageAlert(bool value) {
    disengageAlert = value; _prefs?.setBool('viewer_disengage_alert', value); notifyListeners();
  }
  void setProximityAlert(bool value) {
    proximityAlert = value; _prefs?.setBool('viewer_proximity_alert', value); notifyListeners();
  }
  void setPalette(String id) {
    palette = opPaletteById(id).id; UiPalette.apply(palette);
    _prefs?.setString('viewer_palette', palette); notifyListeners();
  }
  void setUiStyle(String id) {
    uiStyle = OpStyle.byId(id).id; OpStyle.apply(uiStyle);
    _prefs?.setString('viewer_ui_style', uiStyle); notifyListeners();
  }
  void setTestMode(bool value) {
    testMode = value; _prefs?.setBool('viewer_test_mode', value); notifyListeners();
  }
  void setDebugMode(bool value) {
    debugMode = value; _prefs?.setBool('viewer_debug_mode', value); notifyListeners();
  }
  /// 專業模式各區塊開關（key：accel / radar / leads / signals / lateral / events / device / debug_block）
  void setPro(String key, bool value) {
    switch (key) {
      case 'accel': proAccel = value;
      case 'radar': proRadar = value;
      case 'leads': proLeads = value;
      case 'signals': proSignals = value;
      case 'lateral': proLateral = value;
      case 'events': proEvents = value;
      case 'device': proDevice = value;
      case 'debug_block': proDebugBlock = value;
      default: return;
    }
    _prefs?.setBool('viewer_pro_$key', value);
    notifyListeners();
  }
  void setProRadarFilter(String value) {
    if (!const ['all', 'moving', 'static'].contains(value)) return;
    proRadarFilter = value; _prefs?.setString('viewer_pro_radar_filter', value); notifyListeners();
  }
  void setRainbowPath(bool value) {
    rainbowPath = value; _prefs?.setBool('viewer_rainbow_path', value); notifyListeners();
  }
  void setLeadDepartAlert(bool value) {
    leadDepartAlert = value; _prefs?.setBool('viewer_lead_depart_alert', value); notifyListeners();
  }
  void setGreenLightAlert(bool value) {
    greenLightAlert = value; _prefs?.setBool('viewer_green_light_alert', value); notifyListeners();
  }
  void setStandstillTimer(bool value) {
    standstillTimer = value; _prefs?.setBool('viewer_standstill_timer', value); notifyListeners();
  }
  void setAlertSound(AlertSoundMode value) {
    alertSound = value; _prefs?.setString('viewer_alert_sound', value.name); notifyListeners();
  }
  void setBackgroundRun(bool value) {
    backgroundRun = value; _prefs?.setBool('viewer_background_run', value); notifyListeners();
  }
  void setFloatWindow(bool value) {
    floatWindow = value; _prefs?.setBool('viewer_float_window', value); notifyListeners();
  }
  void setFloatSize(int value) {
    floatSize = value.clamp(0, 2); _prefs?.setInt('viewer_float_size', floatSize); notifyListeners();
  }
  void setFloatOpacity(double value) {
    floatOpacity = value.clamp(.3, 1.0).toDouble(); _prefs?.setDouble('viewer_float_opacity', floatOpacity); notifyListeners();
  }
  void setFloatStopGo(bool value) {
    floatStopGo = value; _prefs?.setBool('viewer_float_stop_go', value); notifyListeners();
  }
  void setFloatIcon(String value) {
    floatIcon = _floatIconOf(value); _prefs?.setString('viewer_float_icon', floatIcon); notifyListeners();
  }
  static String _floatIconOf(String? v) => const ['car', 'pig', 'sheep', 'chicken'].contains(v) ? v! : 'car';
  void setPip(bool value) {
    pictureInPicture = value; _prefs?.setBool('viewer_pip', value); notifyListeners();
  }
  void setBrightness(double? value) {
    brightness = value == null || !value.isFinite ? null : value.clamp(.05, 1.0).toDouble();
    system.setAppBrightness(brightness);
    _prefs?.setDouble('viewer_brightness', brightness ?? -1);
    notifyListeners();
  }
  void setHudEvery(int value) {
    hudEvery = value == 1 ? 1 : 4;
    _prefs?.setInt('viewer_hud_every', hudEvery); notifyListeners();
  }
  @override
  void dispose() { _disposed = true; super.dispose(); }
}

/// 背景執行時要保留的聲音（v2.0.14）：每一項會發出聲音、且目前開啟的提醒。
/// 有任何一項就保持連線（前景服務），離開 App、關閉螢幕都照常播放
List<String> backgroundSoundList(ViewerSettings s) => [
  if ((s.greenLightAlert || s.leadDepartAlert) && s.alertSound != AlertSoundMode.mute) tr('起步提醒', 'stop-and-go alerts'),
  if (s.proximityAlert) tr('近距離警示', 'Proximity alert'),
  if (s.disengageAlert) tr('巡航解除', 'Disengaged'),
];

bool backgroundSoundWanted(ViewerSettings s) => backgroundSoundList(s).isNotEmpty;
