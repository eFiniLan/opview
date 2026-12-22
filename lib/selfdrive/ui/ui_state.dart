// UI state — the single source of truth
// ported from openpilot selfdrive/ui/ui_state.py
//
// one ChangeNotifier, fed by telemetry parser.
// data-driven refresh: notifyListeners on modelV2 arrival.

import 'package:opview/services/stop_go_alerts.dart';
import 'package:opview/services/proximity_alert.dart';
import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:opview/common/i18n.dart';

// -- constants --

const uiBorderSize = 30;
const setSpeedNA = 255;
const msToKph = 3.6;

// -- radarState LeadData --
// 有沒有前車：dragonpilot（dplcc / dp0111pre，舊 cereal）欄位叫 status，
// sunnypilot / openpilot 新版 cereal 改名為 present（同一個欄位編號 @11）。兩個都認。
bool leadPresent(Map<String, dynamic>? lead) =>
    lead != null && (lead['status'] == true || lead['present'] == true);

/// leadTwo 是否和 leadOne 是不同目標（opview 只在不同時畫紅色箭頭；與 model_renderer 的判斷相同）。
/// openpilot 的 leadTwo 不是「第二台車」，而是模型「2 秒後的前車」預測（modelV2.leadsV3[1]）
/// 配對到的目標，大多數時間就是 leadOne 那台車；只有切入、變換車道、前車離開等情況才會不同。
bool leadTwoSeparate(Map<String, dynamic>? one, Map<String, dynamic>? two) {
  if (!leadPresent(two)) return false;
  if (!leadPresent(one)) return true;
  final d1 = (one!['dRel'] as num?)?.toDouble(), y1 = (one['yRel'] as num?)?.toDouble();
  final d2 = (two!['dRel'] as num?)?.toDouble(), y2 = (two['yRel'] as num?)?.toDouble();
  if (d1 == null || y1 == null || d2 == null || y2 == null) return true;
  return (d2 - d1).abs() >= 3 || (y2 - y1).abs() >= 1.5;
}

/// modelV2.leadsV3 的一個目標（t=0 的位置；x 為相機前方距離 m、y 為模型座標右正 m）。
/// leadsV3 有三筆（0 / 2 / 4 秒後會成為前車的目標），多數時間是同一台車，切入時才會不同。
class VisionLead {
  final double x, y, prob;
  /// 在 modelV2.leadsV3 裡的索引（專業除錯模式的前車目標標示「lead[i]」用）
  final int index;
  const VisionLead(this.x, this.y, this.prob, {this.index = 0});
}

/// 雷達點（comma 端 webrtcd 附在 radarState 的 opviewTracks，v2.0.9）：
/// d = 前方距離（m，同 dRel）、y = 橫向（m，**右正**；已把雷達 yRel 的左正取負號）、v = 相對速度（m/s）
class RadarPoint {
  final int id;
  final double d, y, v;
  const RadarPoint(this.id, this.d, this.y, this.v);
}

/// selfdriveState.personality（LongitudinalPersonality：aggressive @0、standard @1、relaxed @2）
const _personalityNames = ['aggressive', 'standard', 'relaxed'];

// -- engagement status (matches ui_state.py UIStatus) --

enum UIStatus { disengaged, engaged, override_ }

// -- state --

class UIState extends ChangeNotifier {
  // engagement
  UIStatus status = UIStatus.disengaged;
  bool started = false;

  // Phone-only presentation state. Never sent back to comma.
  bool modernOverlay = true;
  bool rainbowPath = false; // 彩虹模式（顯示設定；只影響儀表介面的路徑）
  bool hideHudCard = false; // 儀表介面不顯示儀表卡片（顯示設定「顯示儀表卡片」）
  DateTime? lastModelAt;
  DateTime? lastRadarAt;
  /// 最新一筆資料比「最順時」多晚到（ms，由 ConnectionManager 依 logMonoTime 計算）。
  /// 超過 [dataLagLimitMs] 時畫面上的速度、路徑已是好幾秒前的狀態，改顯示「資料延遲」。
  int dataLagMs = 0;
  static const dataLagLimitMs = 1500;
  bool get dataLagging => isConnected && dataLagMs > dataLagLimitMs;
  double? get leadDistance {
    if (!leadPresent(leadOne)) return null;
    if (lastRadarAt != null && DateTime.now().difference(lastRadarAt!).inMilliseconds > 2000) return null;
    final value = leadOne?['dRel'];
    if (value is! num || !value.isFinite || value <= 0) return null;
    return value.toDouble();
  }
  // Time headway, NOT time to collision. Undefined at walking speed/stopped.
  double? get leadHeadway => leadDistance != null && vEgo.isFinite && vEgo > 1.0
      ? leadDistance! / vEgo : null;

  double? steeringAngleDeg;
  double? aEgo;

  // ── 本車轉向角速度（v2.0.13，3D 道路畫面：追蹤目標的速度扣掉本車轉向、連續車頭角度）──
  /// modelV2.orientationRate.z[0]（rad/s，右轉為正；openpilot 模型座標 z 向下）。comma 端 webrtcd 精簡 modelV2
  /// 有帶 orientationRate 才有（2026-11-23 起），舊版為 null
  double? modelYawRate;
  DateTime? modelYawRateAt;
  /// 本車轉向角速度（rad/s，右轉為正）：模型的 orientationRate 優先（0.5 秒內），沒有時用方向盤角度推算
  /// （前輪轉角 = 方向盤角度 ÷ 15、軸距 2.7 m：ω = v·tan(δ) / L）。兩者都沒有回傳 null
  double? get egoYawRate {
    final at = modelYawRateAt;
    if (modelYawRate != null && at != null && DateTime.now().difference(at).inMilliseconds <= 500) return modelYawRate;
    return yawRateFromSteering(steeringAngleDeg, vEgo);
  }
  /// 目前 [egoYawRate] 的來源（log 用）：model / steering / none
  String get egoYawRateSource {
    final at = modelYawRateAt;
    if (modelYawRate != null && at != null && DateTime.now().difference(at).inMilliseconds <= 500) return 'model';
    return steeringAngleDeg != null ? 'steering' : 'none';
  }
  bool leftBlinker = false, rightBlinker = false;
  bool leftBlindspot = false, rightBlindspot = false;

  // carState.gearShifter（car.capnp enum GearShifter：unknown / park / drive / neutral /
  // reverse / sport / low / brake / eco / manumatic）。pycapnp to_dict 給名稱字串。
  String gearShifter = 'unknown';
  static const _gearNames = ['unknown', 'park', 'drive', 'neutral', 'reverse',
    'sport', 'low', 'brake', 'eco', 'manumatic'];
  bool get inPark => gearShifter == 'park';
  /// 儀表板碼表中間改顯示的擋位字母；D / S / L 等行駛擋回傳 null（照常顯示車速）
  String? get gearLetter => switch (gearShifter) {
    'park' => 'P',
    'reverse' => 'R',
    'neutral' => 'N',
    _ => null,
  };

  // carState
  double vEgo = 0.0;
  double vEgoCluster = 0.0;
  double vCruiseCluster = 0.0;
  bool vEgoClusterSeen = false;

  // selfdriveState
  bool enabled = false;
  // carState.standstill / gasPressed（停等計時、前車 / 綠燈起步偵測）
  bool standstill = false;
  bool gasPressed = false;
  bool experimentalMode = false;
  /// comma 的 selfdriveState 有沒有 experimentalMode 欄位（2026-12-05）：
  ///   null = 還沒收到 selfdriveState；false = 新版 upstream（已移除實驗模式，sptest2 等），預測線改照新版畫法。
  bool? selfdriveHasExperimentalField;
  /// 右上角實驗模式符號要不要亮：看 comma 回報的 selfdriveState.experimentalMode
  bool get e2eBadge => experimentalMode;
  /// comma 是否使用 openpilot 縱向控制；null = 不知道（當作有）。新版 upstream 有縱向控制時預測線一律畫加速度漸層，沒有時畫原廠綠色漸層。
  /// 2026-12-10：原本由 GET /api/experimental_mode 的 long_control 填入；實驗模式按鈕與端點移除後已沒有來源，一律為 null。
  bool? commaLongControl;
  /// selfdriveState.engageable（sp HUD 實驗模式鈕：不能啟用時圖示半透明）
  bool engageable = false;
  String alertText1 = '';
  String alertText2 = '';
  int alertSize = 0;     // 0=none, 1=small, 2=mid, 3=full
  int alertStatus = 0;   // 0=normal, 1=userPrompt, 2=critical
  String openpilotState = '';

  // controlsState
  double vCruiseDEPRECATED = 0.0;

  // modelV2 — raw lists from cereal
  List<double> pathX = [];
  List<double> pathY = [];
  List<double> pathZ = [];
  List<List<double>> laneLineX = [[], [], [], []];
  List<List<double>> laneLineY = [[], [], [], []];
  List<List<double>> laneLineZ = [[], [], [], []];
  List<double> laneLineProbs = [0, 0, 0, 0];
  List<List<double>> roadEdgeX = [[], []];
  List<List<double>> roadEdgeY = [[], []];
  List<List<double>> roadEdgeZ = [[], []];
  List<double> roadEdgeStds = [0, 0];
  List<double> accelerationX = [];

  // liveCalibration
  List<double> rpyCalib = [];
  List<double> wideFromDeviceEuler = [];
  String calStatus = '';
  List<double> calibHeight = [];

  // radarState
  /// modelV2.leadsV3[0] 在 t=0 的純視覺前車（近距離警示用）；comma 端沒送 leadsV3 時為 null
  double? visionLeadX, visionLeadY, visionLeadProb;
  bool visionLeadSeen = false; // 曾收到 leadsV3
  bool _leadsV3Warned = false;
  Map<String, dynamic>? leadOne;
  Map<String, dynamic>? leadTwo;
  /// 雷達點雲（前方 45 m 內、measured；comma 端 10 Hz）。舊版 webrtcd 沒有 → radarPointsSeen = false
  List<RadarPoint> radarPoints = const [];
  DateTime? radarPointsAt;
  bool radarPointsSeen = false;
  /// 雷達點資料 0.6 秒內才使用
  List<RadarPoint> get freshRadarPoints => radarPointsAt != null &&
      DateTime.now().difference(radarPointsAt!).inMilliseconds <= 600 ? radarPoints : const [];
  /// modelV2.leadsV3 全部（橫向 HUD 投影標記用；機率篩選在 cluster_hud.dart）
  final List<VisionLead> visionLeads = [];

  // ── 橫向 HUD（吉米 / 樣式2 / 樣式1）用：comma 端 webrtcd 更新後才有，舊版為預設值 ──
  /// selfdriveState.personality（aggressive / standard / relaxed），沒收到為空字串
  String personality = '';
  /// deviceState.memoryUsagePercent / cpuUsagePercent（各核心平均）/ maxTempC，沒收到為 null
  int? memoryUsagePercent;
  int? cpuUsagePercent;
  double? maxTempC;
  /// deviceState.opviewEgpu：comma 端回報的 eGPU 狀態（egpuSeen = 曾收到這個欄位）
  bool egpuSeen = false;
  bool egpuPresent = false;  // 偵測到 eGPU
  bool egpuActive = false;   // 模型正在 eGPU 上跑（大模型）
  bool egpuLoading = false;  // 大模型載入中（sunnypilot 系）
  bool egpuCompiled = false; // 大模型已編譯（dragonpilot 系）

  // longitudinalPlan
  bool allowThrottle = true;

  /// 近距離警示觸發中（信心度 0.2 以上的目標在 2–3.25 m 內）：事件列顯示「碰撞注意」。
  /// 斷線時不顯示。空字串 = 沒有。
  String get collisionText {
    if (!isConnected) return '';
    final t = ProximityAlert.instance.active;
    if (t == null) return '';
    return tr('碰撞注意  前方 ${(t.dRel < 0 ? 0 : t.dRel).toStringAsFixed(1)} m', 'Collision warning  ${(t.dRel < 0 ? 0 : t.dRel).toStringAsFixed(1)} m ahead');
  }

  // ---- 巡航解除提示（2026-11-14）----
  // 行駛中 openpilot 從啟用變成未啟用（selfdriveState.enabled true → false）：滴滴兩聲（app.dart）+ 警示列「巡航解除」。
  // 踩油門介入時 enabled 仍是 true（state = overriding），不會觸發；停車中（vEgo < disengageMinSpeed）解除不提示。
  // 斷線重連後的第一筆 selfdriveState 不算（距離上一筆超過 disengageMaxGap）。

  /// 顯示設定「巡航解除提示」（app.dart 同步）；關閉時不發事件、不顯示
  bool disengageAlert = false;
  static String get disengageBannerText => tr('巡航解除', 'Disengaged');
  static const disengageShowFor = Duration(seconds: 2);
  static const disengageMinSpeed = 1.0; // m/s（約 3.6 km/h）
  static const disengageMaxGap = Duration(seconds: 2);
  /// 測試用：替換目前時間
  @visibleForTesting
  DateTime Function() clock = DateTime.now;
  final _parkEvents = StreamController<void>.broadcast();
  /// 打 P 檔時發出一次（P 以外的已知檔位 → park；app.dart 記錄停車位置，見 services/parked_car.dart）。
  /// 一開始就在 P（剛連上、檔位還是 unknown）不算。
  Stream<void> get parkEvents => _parkEvents.stream;
  final _disengageEvents = StreamController<void>.broadcast();
  /// 巡航解除時發出一次（app.dart 播滴滴兩聲）
  Stream<void> get disengageEvents => _disengageEvents.stream;
  DateTime? _lastSelfdriveAt;
  DateTime? _disengageUntil;

  void _checkDisengage(bool wasEnabled, bool nowEnabled) {
    final now = clock();
    final fresh = _lastSelfdriveAt == null || now.difference(_lastSelfdriveAt!) > disengageMaxGap;
    _lastSelfdriveAt = now;
    if (fresh || !disengageAlert || !wasEnabled || nowEnabled || vEgo < disengageMinSpeed) return;
    _disengageUntil = now.add(disengageShowFor);
    _disengageEvents.add(null);
  }

  /// 警示列的「巡航解除」（觸發後 disengageShowFor 內），沒有為空字串
  String get disengageText {
    final u = _disengageUntil;
    if (u == null || !disengageAlert || !isConnected || !clock().isBefore(u)) return '';
    return disengageBannerText;
  }

  /// 事件位置要顯示的文字與樣式：碰撞注意（紅）> 巡航解除（藍）
  ({String text, bool collision, bool disengage}) get eventBanner {
    final c = collisionText;
    if (c.isNotEmpty) return (text: c, collision: true, disengage: false);
    return (text: disengageText, collision: false, disengage: disengageText.isNotEmpty);
  }

  // throttle blend — smooth fade between throttle/no-throttle path colors
  // first-order filter: tau=0.25s, updated at modelV2 rate (~20Hz)
  double throttleBlend = 1.0; // 1.0 = full throttle colors, 0.0 = no-throttle

  // deviceState / roadCameraState — for camera intrinsics lookup
  String deviceType = '';
  String sensor = '';

  // active camera: 'road' or 'wideRoad' (switches on experimental mode)
  String streamType = 'road';

  // connection state — drives "Connecting..." overlay + screen wake lock
  bool isConnected = false;

  /// 離線重播（效能測試的離線測試，v2.0.11）：不觸發全域的提醒（停等提醒、近距離警示）與聲音
  bool replay = false;

  // rolling status log shown on the connecting overlay (newest last)
  final List<String> connectionLog = [];
  static const _maxLogLines = 8;

  void addConnectionStatus(String msg) {
    connectionLog.add(msg);
    if (connectionLog.length > _maxLogLines) connectionLog.removeAt(0);
  }

  /// monotonic version counter — incremented on each notify.
  /// used by painters to detect state changes in shouldRepaint.
  int version = 0;

  /// notify listeners and bump version
  void _notify() {
    version++;
    notifyListeners();
  }

  /// force immediate notify (for connection state changes)
  void notifyNow() {
    _notify();
  }

  // -- apply methods: one per cereal service --

  void applyCarState(Map<String, dynamic> data) {
    steeringAngleDeg = _finite(data['steeringAngleDeg']);
    aEgo = _finite(data['aEgo']);
    leftBlinker = data['leftBlinker'] == true;
    rightBlinker = data['rightBlinker'] == true;
    leftBlindspot = data['leftBlindspot'] == true;
    rightBlindspot = data['rightBlindspot'] == true;
    final prevGear = gearShifter;
    final gear = data['gearShifter'];
    gearShifter = gear is String ? gear
        : gear is int && gear >= 0 && gear < _gearNames.length ? _gearNames[gear] : 'unknown';
    if (gearShifter == 'park' && prevGear != 'park' && prevGear != 'unknown') _parkEvents.add(null);
    vEgo = (data['vEgo'] as num?)?.toDouble() ?? 0.0;
    standstill = data['standstill'] == true;
    gasPressed = data['gasPressed'] == true;
    vEgoCluster = (data['vEgoCluster'] as num?)?.toDouble() ?? 0.0;
    vCruiseCluster = (data['vCruiseCluster'] as num?)?.toDouble() ?? 0.0;
    if (!vEgoClusterSeen && vEgoCluster != 0.0) vEgoClusterSeen = true;
    // no notify — picked up on next modelV2
  }

  void applySelfdriveState(Map<String, dynamic> data) {
    final wasEnabled = enabled;
    enabled = data['enabled'] as bool? ?? false;
    _checkDisengage(wasEnabled, enabled);
    selfdriveHasExperimentalField = data.containsKey('experimentalMode');
    experimentalMode = data['experimentalMode'] as bool? ?? false;
    engageable = data['engageable'] as bool? ?? false;
    alertText1 = data['alertText1'] as String? ?? '';
    alertText2 = data['alertText2'] as String? ?? '';
    alertSize = _alertSizeFromString(data['alertSize']);
    alertStatus = _alertStatusFromString(data['alertStatus']);
    openpilotState = data['state'] as String? ?? '';
    final p = data['personality'];
    personality = p is String ? p
        : p is int && p >= 0 && p < _personalityNames.length ? _personalityNames[p] : personality;

    // update engagement status
    started = true;
    if (openpilotState == 'preEnabled' || openpilotState == 'overriding') {
      status = UIStatus.override_;
    } else {
      status = enabled ? UIStatus.engaged : UIStatus.disengaged;
    }
    // no notify — picked up on next modelV2
  }

  void applyControlsState(Map<String, dynamic> data) {
    vCruiseDEPRECATED = (data['vCruiseDEPRECATED'] as num?)?.toDouble() ?? 0.0;
    // no notify — picked up on next modelV2
  }

  void applyModelV2(Map<String, dynamic> data) {
    lastModelAt = DateTime.now();
    _fillDoubles(pathX, data['position']?['x']);
    _fillDoubles(pathY, data['position']?['y']);
    _fillDoubles(pathZ, data['position']?['z']);

    final lanes = data['laneLines'] as List? ?? [];
    for (int i = 0; i < 4 && i < lanes.length; i++) {
      _fillDoubles(laneLineX[i], lanes[i]['x']);
      _fillDoubles(laneLineY[i], lanes[i]['y']);
      _fillDoubles(laneLineZ[i], lanes[i]['z']);
    }
    _fillDoublesFixed(laneLineProbs, data['laneLineProbs'], 4);

    final edges = data['roadEdges'] as List? ?? [];
    for (int i = 0; i < 2 && i < edges.length; i++) {
      _fillDoubles(roadEdgeX[i], edges[i]['x']);
      _fillDoubles(roadEdgeY[i], edges[i]['y']);
      _fillDoubles(roadEdgeZ[i], edges[i]['z']);
    }
    _fillDoublesFixed(roadEdgeStds, data['roadEdgeStds'], 2);
    _fillDoubles(accelerationX, data['acceleration']?['x']);
    // 本車轉向角速度：orientationRate.z 的第一點（t = 0）
    final orz = data['orientationRate'] is Map ? (data['orientationRate'] as Map)['z'] : null;
    final yr = orz is List && orz.isNotEmpty && orz.first is num ? (orz.first as num).toDouble() : null;
    if (yr != null && yr.isFinite) {
      modelYawRate = yr.clamp(-1.5, 1.5).toDouble();
      modelYawRateAt = lastModelAt;
    }

    // smooth throttle blend: first-order filter (tau=0.25s at ~20Hz → k≈0.167)
    const k = 0.167; // dt / (tau + dt) = 0.05 / (0.25 + 0.05)
    final target = allowThrottle ? 1.0 : 0.0;
    throttleBlend = throttleBlend + k * (target - throttleBlend);

    // 純視覺前車（modelV2.leadsV3[0]，t=0）：comma 端精簡 modelV2 有帶 leadsV3 才有
    final leads = data['leadsV3'];
    final l0 = leads is List && leads.isNotEmpty && leads.first is Map ? leads.first as Map : null;
    double? first(Object? v) => v is List && v.isNotEmpty && v.first is num ? (v.first as num).toDouble() : null;
    visionLeadX = l0 == null ? null : first(l0['x']);
    visionLeadY = l0 == null ? null : first(l0['y']);
    visionLeadProb = l0 == null ? null : (l0['prob'] as num?)?.toDouble();
    visionLeads.clear();
    if (leads is List) {
      for (var i = 0; i < leads.length; i++) {
        final l = leads[i];
        if (l is! Map) continue;
        final x = first(l['x']), y = first(l['y']);
        final prob = l['prob'];
        if (x == null || y == null || prob is! num || !x.isFinite || !y.isFinite) continue;
        visionLeads.add(VisionLead(x, y, prob.toDouble(), index: i));
      }
    }
    if (l0 != null) visionLeadSeen = true;
    if (l0 == null && !visionLeadSeen && !_leadsV3Warned && ProximityAlert.instance.enabled) {
      _leadsV3Warned = true;
      debugPrint('[opview] 近距離警示：comma 端 modelV2 沒有 leadsV3（webrtcd 未更新），警示不會觸發');
    }

    if (!replay) {
      StopGoAlerts.instance.update(this); // 前車起步 / 綠燈起步 / 停等計時（20 Hz）
      ProximityAlert.instance.update(ProximityInput(
        vEgo: vEgo, leadX: visionLeadX, leadY: visionLeadY, leadProb: visionLeadProb,
        pathX: pathX, pathY: pathY,
      ));
    }
    _notify();  // data-driven: render on modelV2 arrival
  }

  void applyLiveCalibration(Map<String, dynamic> data) {
    _fillDoubles(rpyCalib, data['rpyCalib']);
    _fillDoubles(wideFromDeviceEuler, data['wideFromDeviceEuler']);
    calStatus = data['calStatus'] as String? ?? '';
    _fillDoubles(calibHeight, data['height']);
    // no notify — picked up on next modelV2
  }

  // log：每 60 秒記錄一次前車資料統計，確認 leadOne / leadTwo 有沒有資料、leadTwo 多常和 leadOne 不同
  int _leadMsgs = 0, _leadOneCount = 0, _leadTwoCount = 0, _leadTwoSeparateCount = 0;
  // 雷達點診斷（2026-11-20）：60 秒內收到幾次點清單、點數總和 / 最多、空清單次數，以及 comma 端最近一次的來源資訊
  int _trkLists = 0, _trkPoints = 0, _trkMax = 0, _trkEmpty = 0;
  Map<String, dynamic>? _trkSrc;
  String _leadField = '-';
  DateTime? _leadStatsSince;

  void applyRadarState(Map<String, dynamic> data) {
    final now = DateTime.now();
    lastRadarAt = now;
    leadOne = data['leadOne'] as Map<String, dynamic>?;
    leadTwo = data['leadTwo'] as Map<String, dynamic>?;
    final tracks = data['opviewTracks'];
    if (tracks is List) { // 只有隔一筆附一次（10 Hz），沒附的那筆保留上一次的點
      radarPointsSeen = true;
      radarPointsAt = now;
      radarPoints = [
        for (final t in tracks)
          if (t is List && t.length >= 4 && t[1] is num && t[2] is num && t[3] is num)
            RadarPoint((t[0] as num?)?.toInt() ?? 0, (t[1] as num).toDouble(), -(t[2] as num).toDouble(),
                (t[3] as num).toDouble()),
      ];
      _trkLists++;
      _trkPoints += radarPoints.length;
      if (radarPoints.length > _trkMax) _trkMax = radarPoints.length;
      if (radarPoints.isEmpty) _trkEmpty++;
    }
    final src = data['opviewTracksSrc'];
    if (src is Map) _trkSrc = src.cast<String, dynamic>();
    _leadStatsSince ??= now;
    _leadMsgs++;
    if (leadPresent(leadOne)) _leadOneCount++;
    if (leadPresent(leadTwo)) _leadTwoCount++;
    if (leadTwoSeparate(leadOne, leadTwo)) _leadTwoSeparateCount++;
    if (_leadField == '-' && leadOne != null) {
      _leadField = leadOne!.containsKey('present') ? 'present'
          : leadOne!.containsKey('status') ? 'status' : '無（看不出有沒有前車）';
    }
    if (now.difference(_leadStatsSince!).inSeconds >= 60) {
      debugPrint('[opview] 前車資料（60 秒）：radarState $_leadMsgs 筆，有 leadOne $_leadOneCount、'
          '有 leadTwo $_leadTwoCount（其中與 leadOne 不同、會畫紅色箭頭 $_leadTwoSeparateCount），欄位 $_leadField');
      debugPrint('[opview] 雷達點（60 秒）：${_trkLists == 0 ? '沒收到（comma 端 webrtcd 未更新）' : '收到 $_trkLists 次，'
          '平均 ${(_trkPoints / _trkLists).toStringAsFixed(1)} 點、最多 $_trkMax 點、空的 $_trkEmpty 次'}'
          '${_trkSrc == null ? '' : '｜comma 端：來源 ${_trkSrc!['src'] == '' ? '無（找不到 radarTracks / liveTracks）' : _trkSrc!['src']}、'
              '每秒收到 ${_trkSrc!['rx']} 筆、最近一筆 ${_trkSrc!['raw']} 點（measured ${_trkSrc!['meas']}）、'
              '距上次收到 ${_trkSrc!['age']} 秒${_trkSrc!['err'] != null ? '、錯誤 ${_trkSrc!['err']}' : ''}'}');
      _trkLists = _trkPoints = _trkMax = _trkEmpty = 0;
      _leadMsgs = _leadOneCount = _leadTwoCount = _leadTwoSeparateCount = 0;
      _leadStatsSince = now;
    }
    // no notify — picked up on next modelV2
  }

  void applyLongitudinalPlan(Map<String, dynamic> data) {
    allowThrottle = data['allowThrottle'] as bool? ?? true;
    // no notify — picked up on next modelV2
  }

  void applyDeviceState(Map<String, dynamic> data) {
    deviceType = data['deviceType'] as String? ?? '';
    started = data['started'] as bool? ?? started;
    final mem = data['memoryUsagePercent'];
    memoryUsagePercent = mem is num ? mem.toInt() : null;
    final cpu = data['cpuUsagePercent'];
    if (cpu is List && cpu.isNotEmpty) {
      final cores = [for (final c in cpu) if (c is num) c.toDouble()];
      cpuUsagePercent = cores.isEmpty ? null : (cores.reduce((a, b) => a + b) / cores.length).round();
    } else {
      cpuUsagePercent = cpu is num ? cpu.toInt() : null;
    }
    final temp = data['maxTempC'];
    maxTempC = temp is num && temp.isFinite && temp > 0 ? temp.toDouble() : null;
    final egpu = data['opviewEgpu'];
    egpuSeen = egpu is Map;
    egpuPresent = egpu is Map && egpu['present'] == true;
    egpuActive = egpu is Map && egpu['active'] == true;
    egpuLoading = egpu is Map && egpu['loading'] == true;
    egpuCompiled = egpu is Map && egpu['compiled'] == true;
    // no notify — picked up on next modelV2
  }

  void applyRoadCameraState(Map<String, dynamic> data) {
    sensor = data['sensor'] as String? ?? '';
    // no notify — picked up on next modelV2
  }

  // -- derived values --

  /// display speed（km/h；2026-12-17 起英制 mph 移除，單位固定公制）
  double get displaySpeed {
    final v = vEgoClusterSeen ? vEgoCluster : vEgo;
    final s = v * msToKph;
    return s > 0 ? s : 0;
  }

  /// raw cruise speed in kph (before unit conversion)
  double get _rawSetSpeed => vCruiseCluster != 0.0 ? vCruiseCluster : vCruiseDEPRECATED;

  /// is cruise actively set
  bool get isCruiseSet => _rawSetSpeed > 0 && _rawSetSpeed < setSpeedNA;

  /// cruise set speed（km/h）
  double get setSpeed => _rawSetSpeed;

  /// is cruise available (not -1)
  bool get isCruiseAvailable => _rawSetSpeed != -1;

  double? _finite(dynamic value) => value is num && value.isFinite ? value.toDouble() : null;

  // -- helpers --

  /// Clear [target] and refill from [source] — reuses the existing list.
  void _fillDoubles(List<double> target, dynamic source) {
    target.clear();
    if (source is List) {
      for (final e in source) {
        target.add((e as num?)?.toDouble() ?? 0.0);
      }
    }
  }

  /// Clear [target] and refill from [source], ensuring exactly [n] elements.
  void _fillDoublesFixed(List<double> target, dynamic source, int n) {
    target.clear();
    if (source is List) {
      for (int i = 0; i < n && i < source.length; i++) {
        target.add((source[i] as num?)?.toDouble() ?? 0.0);
      }
    }
    while (target.length < n) {
      target.add(0.0);
    }
  }

  int _alertSizeFromString(dynamic v) {
    if (v is int) return v;
    if (v is String) {
      switch (v) {
        case 'none': return 0;
        case 'small': return 1;
        case 'mid': return 2;
        case 'full': return 3;
      }
    }
    return 0;
  }

  int _alertStatusFromString(dynamic v) {
    if (v is int) return v;
    if (v is String) {
      switch (v) {
        case 'normal': return 0;
        case 'userPrompt': return 1;
        case 'critical': return 2;
      }
    }
    return 0;
  }

}

/// 方向盤角度 → 本車轉向角速度（rad/s，右轉為正；openpilot steeringAngleDeg 左正）。
/// 前輪轉角 = 方向盤 ÷ 15（opview 沒有 carParams，同 lane_model_view.dart egoSteerRatio）、軸距 2.7 m、限制 ±35°
double? yawRateFromSteering(double? steeringDeg, double vEgo) {
  if (steeringDeg == null || !steeringDeg.isFinite || !vEgo.isFinite) return null;
  final wheel = (-steeringDeg / 15.0).clamp(-35.0, 35.0).toDouble() * math.pi / 180;
  return vEgo * math.tan(wheel) / 2.7;
}
