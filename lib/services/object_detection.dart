// 吉米 HUD 車種辨識（2026-11-19，v2.0.9）
//
// 移植自 sunnypilot-carrot-wip 的網頁 viewer 相機物件辨識（selfdrive/carrot/web）：
//   carrot：瀏覽器擷取 webrtc 影像 → MediaPipe EfficientDet-Lite0 → 框底中心投影到地面 → 追蹤 → 與雷達目標融合
//   opview：MediaStreamTrack.captureFrame()（JPEG）→ Android 原生 LiteRT 跑同一個模型（ObjectDetector.kt）
//           → 同樣用框底中心投影到地面 → 追蹤 → 與 radarState.leadOne / leadTwo 融合 → 吉米三線道模型畫面
//
// 和 carrot 不同的地方（刻意）：
//   ・顯示門檻依日夜動態調整（carrot 固定 0.5；v2.0.9 固定 0.35）：白天（太陽仰角 ≥ 6°）0.3、晚上（≤ −6°，民用曙暮光結束）0.2，
//     清晨與黃昏依太陽仰角線性過渡（dayNightMinScore）。實測夜間路口車輛分數只有 0.34–0.39、v2.0.10 夜間實車常常 0 個框；
//     白天原本 0.5（減少誤判），v2.0.11 依使用者需求降到 0.3（白天車輛也常常認不出來）。
//     誤判另靠「連續看到 2 次才顯示」與高度修正過濾；原生端只取分數最高的 100 個候選框再合併。
//     位置用手機最後已知定位（已有定位權限時，10 分鐘更新一次；不另外要求權限），沒有時用台灣中部（23.7°N, 121.0°E）
//   ・雷達點雲只送 40 m（+5 m 容錯）內、10 Hz、每點 [id, d, y, v]（carrot 拿完整 liveTracks）；
//     comma 端 webrtcd 未更新時只和 leadOne / leadTwo 融合
//   ・融合距離門檻放寬為 max(2.5, 0.25·距離) m、橫向 1.2 m：單一相機平地投影在 40 m 外誤差可達數公尺，
//     carrot 的 min(2, 0.6+0.03x) 只配得到近距離；也沒有比對速度差（相機追蹤的速度太抖）
//   ・追蹤用貪婪最近鄰（carrot 用匈牙利演算法）：目標數少（≤ 24），結果幾乎相同
//   ・（2026-11-20 準確度修正，車型常認錯）
//     - 影像切成正方形推論，比例不變（carrot / MediaPipe 把整張 16:10 拉伸成正方形，車子被橫向壓扁 1.6 倍，
//       小車常被認成貨車 / 大客車）。辨識性能中：正中央一塊對準消失點（vanishingPointX）；高：左右兩塊。見 ObjectDetector.kt
//     - 小車 / 貨車 / 大客車跨類別合併、騎士不另外當行人（ObjectDetector.kt）
//     - 追蹤配對只要求同一組類別（carrot 要求完全相同），車種用累積分數決定（CameraObject.vote）
//     - 用估計的實際高度修正車種（correctClassByHeight）
//   ・雷達點雲（opviewTracks，comma 端 10 Hz、45 m 內）：相機車輛目標配到雷達點就用雷達位置，
//     門檻 |Δd| ≤ max(2, 0.12·d)、|Δy| ≤ 1.0（lane_model_view.dart buildLaneScene）

import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' show MediaStreamTrack;
import 'package:geolocator/geolocator.dart';
import 'package:opview/common/transformations.dart';
import 'package:opview/selfdrive/ui/ui_state.dart';
import 'package:opview/services/proximity_alert.dart' show radarToCamera;
import 'package:opview/services/detector_perf.dart';
import 'package:opview/services/traffic_signal.dart';
import 'package:opview/common/i18n.dart';

/// 車種（EfficientDet COCO 標籤裡車道上會遇到的六類；unknown = 雷達 / 模型目標，相機沒認出來）
enum RoadClass { car, truck, bus, motorcycle, bicycle, person, unknown }

RoadClass roadClassFromName(String? name) => switch (name) {
  'car' => RoadClass.car,
  'truck' => RoadClass.truck,
  'bus' => RoadClass.bus,
  'motorcycle' => RoadClass.motorcycle,
  'bicycle' => RoadClass.bicycle,
  'person' => RoadClass.person,
  _ => RoadClass.unknown,
};

String roadClassLabel(RoadClass c) => switch (c) {
  RoadClass.car => tr('小車', 'Car'),
  RoadClass.truck => tr('貨車', 'Truck'),
  RoadClass.bus => tr('大客車', 'Bus'),
  RoadClass.motorcycle => tr('機車', 'Motorcycle'),
  RoadClass.bicycle => tr('單車', 'Bicycle'),
  RoadClass.person => tr('行人', 'Pedestrian'),
  RoadClass.unknown => '',
};

/// 會和雷達前車融合的類別（行人不融合：雷達前車一定是車）
bool roadClassIsVehicle(RoadClass c) =>
    c == RoadClass.car || c == RoadClass.truck || c == RoadClass.bus ||
    c == RoadClass.motorcycle || c == RoadClass.bicycle;

/// 一個辨識框（影像正規化座標 0–1）
class Detection {
  final RoadClass cls;
  final double score, x0, y0, x1, y1;
  const Detection(this.cls, this.score, this.x0, this.y0, this.x1, this.y1);
}

/// 追蹤中的相機目標。d = 前方距離（m，同 radarState.dRel：從雷達 / 車頭算）、y = 橫向（m，右正）
/// 車頭方向（v2.0.13，3D 畫面用）：同向（車尾朝本車）、對向（車頭朝本車）、橫放往左 / 往右開
enum VehicleHeading { same, oncoming, crossLeft, crossRight }

/// 車頭方向新判斷要持續這麼久才換（防止一兩張誤判就翻來翻去）
const headingHold = Duration(milliseconds: 800);

/// 車頭方向 → 車頭角度（rad，0 = 和本車同向、右正；v2.0.13 連續角度）
double headingYaw(VehicleHeading h) => switch (h) {
  VehicleHeading.same => 0,
  VehicleHeading.oncoming => math.pi,
  VehicleHeading.crossRight => math.pi / 2,
  VehicleHeading.crossLeft => -math.pi / 2,
};

/// 車頭角度 → 最接近的車頭方向（±45° 同向、135° 以上對向，其他橫放）
VehicleHeading quantizeHeading(double yaw) {
  final a = wrapAngle(yaw);
  if (a.abs() <= math.pi / 4) return VehicleHeading.same;
  if (a.abs() >= math.pi * 3 / 4) return VehicleHeading.oncoming;
  return a > 0 ? VehicleHeading.crossRight : VehicleHeading.crossLeft;
}

/// 角度換到 (−π, π]
double wrapAngle(double a) {
  var x = a % (2 * math.pi);
  if (x > math.pi) x -= 2 * math.pi;
  if (x <= -math.pi) x += 2 * math.pi;
  return x;
}

/// 連續車頭角度的平滑時間常數（秒）與每秒最多轉多少（rad）
const yawTau = .35, yawMaxRate = 2.5;

class CameraObject {
  final int id;
  /// 顯示的類別：各類別累積分數（每次衰減 0.85）最高者，要多 20% 才換。同一台車偶爾被認成別的車種不會跟著跳
  RoadClass cls;
  /// 濾波後的位置（[lastSeen] 那一刻）：d = 前方距離（radarState 基準）、y = 橫向（右正）
  double d, y, score;
  int hits;
  DateTime lastSeen;
  final Map<RoadClass, double> votes;
  CameraObject(this.id, this.cls, this.d, this.y, this.score, this.lastSeen) : hits = 1, votes = {cls: score};
  /// 地面寬度（m，v2.0.13）：辨識框寬投影到框底距離，時間平滑；框被畫面左右邊緣截斷時不更新。null = 還沒量到
  double? widthM;
  /// 相對本車的前後 / 橫向速度（m/s，α-β 濾波，v2.0.13）。已扣掉本車轉向（ω·y / −ω·d），
  /// 所以本車轉彎時路邊靜止的車不會被當成橫向移動。[velN] = 量到的次數
  double vd = 0, vy = 0;
  int velN = 0;
  /// 上一次辨識沒配到的次數（> 0 = 預測中：畫成淡色，位置照速度往前推）
  int missed = 0;
  /// 車頭方向（v2.0.13）：新判斷持續 [headingHold] 才換。畫面用連續的 [yaw]
  VehicleHeading heading = VehicleHeading.same;
  VehicleHeading? _headingCand;
  DateTime? _headingCandAt;
  /// 連續車頭角度（rad，0 = 同向、右正、±π = 對向）與上次更新時間
  double yaw = 0;
  bool yawInit = false;
  DateTime? _yawAt;
  /// 畫面位置（觀測之間內插、平滑）
  double? _dispD, _dispY;
  DateTime? _dispAt;

  /// 預測中（上一次辨識沒看到）
  bool get coasting => missed > 0;

  /// 套用一次車頭方向判斷（同一個新方向持續 [headingHold] 才換）
  void settleHeading(VehicleHeading h, DateTime now) {
    if (h == heading) { _headingCand = null; return; }
    if (_headingCand != h) { _headingCand = h; _headingCandAt = now; return; }
    if (now.difference(_headingCandAt!) >= headingHold) { heading = h; _headingCand = null; }
  }

  /// 連續車頭角度往 [target] 平滑（時間常數 [yawTau]、每秒最多 [yawMaxRate]）；第一次直接設定
  void settleYaw(double target, DateTime now) {
    final at = _yawAt;
    _yawAt = now;
    if (!yawInit || at == null) { yaw = wrapAngle(target); yawInit = true; return; }
    final dt = (now.difference(at).inMicroseconds / 1e6).clamp(0.0, 1.0).toDouble();
    final diff = wrapAngle(target - yaw);
    final step = (diff * (1 - math.exp(-dt / yawTau))).clamp(-yawMaxRate * dt, yawMaxRate * dt).toDouble();
    yaw = wrapAngle(yaw + step);
  }

  /// 量到的車頭角度（由速度算出）：連續角度平滑過去，車頭方向直接跟著角度（不等 [headingHold]）
  void setMeasuredYaw(double measured, DateTime now) {
    settleYaw(measured, now);
    heading = quantizeHeading(yaw);
    _headingCand = null;
  }

  /// 預測 [now] 的位置：照相對速度往前推（量到 2 次以上才推，最多推 [maxDt] 秒）＋本車轉向（[yawRate]，右正）
  (double, double) predict(DateTime now, {double? yawRate, double maxDt = .7, int minVel = 2}) {
    final dt = (now.difference(lastSeen).inMicroseconds / 1e6).clamp(0.0, maxDt).toDouble();
    if (dt <= 0) return (d, y);
    final w = yawRate ?? 0;
    final vdd = velN >= minVel ? vd : 0.0, vyy = velN >= minVel ? vy : 0.0;
    return (d + (vdd + w * y) * dt, y + (vyy - w * d) * dt);
  }

  /// 畫面位置（v2.0.13 追蹤器升級）：觀測之間照速度內插（[predict]），再以 0.12 秒時間常數平滑，
  /// 新的觀測進來時不會一格一格跳；差太多（> 6 m 或 2.5 m 橫向）直接跳過去
  (double, double) display(DateTime now, {double? yawRate}) {
    final (td, ty) = predict(now, yawRate: yawRate);
    final at = _dispAt;
    final pd = _dispD, py = _dispY;
    _dispAt = now;
    if (at == null || pd == null || py == null || now.isBefore(at) || (td - pd).abs() > 6 || (ty - py).abs() > 2.5) {
      _dispD = td; _dispY = ty;
      return (td, ty);
    }
    final dt = (now.difference(at).inMicroseconds / 1e6).clamp(0.0, .5).toDouble();
    final k = 1 - math.exp(-dt / .12);
    _dispD = pd + (td - pd) * k;
    _dispY = py + (ty - py) * k;
    return (_dispD!, _dispY!);
  }

  /// 連續看到 2 次以上才顯示（carrot：confirmed）
  bool get confirmed => hits >= 2;

  void vote(RoadClass c, double s) {
    votes.updateAll((_, v) => v * .85);
    votes[c] = (votes[c] ?? 0) + s;
    var best = cls;
    for (final e in votes.entries) {
      if (e.value > (votes[best] ?? 0)) best = e.key;
    }
    // 要比目前的類別多 20% 才換，避免交替出現時來回跳
    if (best != cls && (votes[best] ?? 0) > (votes[cls] ?? 0) * 1.2) cls = best;
  }
}

/// 太陽仰角（度）：NOAA 簡化公式，誤差約 1° 以內（日出日落時刻約差 1–2 分鐘）
double solarElevationDeg(DateTime t, double lat, double lon) {
  const rad = math.pi / 180;
  final n = t.toUtc().millisecondsSinceEpoch / 86400000.0 + 2440587.5 - 2451545.0; // 距 J2000 的日數
  final l = (280.460 + 0.9856474 * n) % 360;
  final g = ((357.528 + 0.9856003 * n) % 360) * rad;
  final lambda = (l + 1.915 * math.sin(g) + 0.020 * math.sin(2 * g)) * rad;
  final eps = (23.439 - 0.0000004 * n) * rad;
  final dec = math.asin(math.sin(eps) * math.sin(lambda));
  final ra = math.atan2(math.cos(eps) * math.sin(lambda), math.cos(lambda));
  final gmst = (280.46061837 + 360.98564736629 * n) % 360;
  final h = (gmst + lon) * rad - ra; // 時角
  final phi = lat * rad;
  return math.asin(math.sin(phi) * math.sin(dec) + math.cos(phi) * math.cos(dec) * math.cos(h)) / rad;
}

/// 顯示門檻依太陽仰角：≥ 6°（白天）0.3、≤ −6°（晚上，民用曙暮光結束）0.2，中間線性過渡（清晨、黃昏）
/// （白天 v2.0.10 為 0.5，v2.0.11 改 0.3）
const dayMinScore = 0.3, nightMinScore = 0.2;
double dayNightMinScore(double elevationDeg) {
  final t = ((elevationDeg + 6) / 12).clamp(0.0, 1.0);
  return nightMinScore + (dayMinScore - nightMinScore) * t;
}

/// 辨識性能（v2.0.10，四種）。tiles = 每張推論次數（2 = 左右兩塊、1 = 正中央一塊對準消失點）；
/// 間隔 = mult × 每張辨識時間，限制在 250 ms–maxMs；maxMs 也是「太慢」門檻；
/// 目標存活時間 = max(minTtl, 2.5 × 間隔)，漏抓一張不會消失。太慢時依序降一級：最高 → 高 → 中 → 低 → 關閉
typedef DetectorModeParams = ({String label, int tiles, double mult, int maxMs, int minTtlMs, String? next});

DetectorModeParams detectorModeParams(String mode) => switch (mode) {
  'ultra' => (label: tr('最高', 'Highest'), tiles: 2, mult: 1.5, maxMs: 450, minTtlMs: 900, next: 'high'),
  'high' => (label: tr('高', 'High'), tiles: 2, mult: 2.0, maxMs: 900, minTtlMs: 1200, next: 'mid'),
  'low' => (label: tr('低', 'Low'), tiles: 1, mult: 2.0, maxMs: 1500, minTtlMs: 1500, next: null),
  _ => (label: tr('中', 'Medium'), tiles: 1, mult: 2.0, maxMs: 900, minTtlMs: 1200, next: 'low'),
};

/// 依辨識性能與每張辨識時間算出（辨識間隔, 目標存活時間）
(Duration, Duration) detectorTiming(String mode, int totalMs) {
  final p = detectorModeParams(mode);
  final iv = (totalMs * p.mult).round().clamp(250, p.maxMs).toInt();
  return (Duration(milliseconds: iv), Duration(milliseconds: math.max(p.minTtlMs, iv * 5 ~/ 2)));
}

/// 追蹤配對用的類別組：小車 / 貨車 / 大客車同一組、機車 / 單車同一組、行人自己一組
/// （carrot 要求類別完全相同；opview 放寬，車種靠累積分數決定，見 CameraObject.vote）
int roadClassGroup(RoadClass c) => switch (c) {
  RoadClass.car || RoadClass.truck || RoadClass.bus => 2,
  RoadClass.motorcycle || RoadClass.bicycle => 1,
  _ => 0,
};

/// 用估計的實際高度修正車種（m）：COCO 的「truck」常把休旅車、皮卡、廂型車算進去，
/// 「bus」也常誤判廂型車。框高（像素）÷ 焦距 × 距離 ≈ 實際高度
///   ・貨車 / 大客車 < 2.0 m → 小車；大客車 < 2.4 m → 貨車
///   ・小車 > 2.8 m → 貨車
/// 框上緣貼著畫面頂端（被截斷）時不修正
RoadClass correctClassByHeight(RoadClass c, double heightM, {bool truncated = false}) {
  if (truncated || !heightM.isFinite || heightM <= 0) return c;
  return switch (c) {
    RoadClass.truck when heightM < 2.0 => RoadClass.car,
    RoadClass.bus when heightM < 2.0 => RoadClass.car,
    RoadClass.bus when heightM < 2.4 => RoadClass.truck,
    RoadClass.car when heightM > 2.8 => RoadClass.truck,
    _ => c,
  };
}

// ───────────────────────── 地面投影 ─────────────────────────

/// view_from_calib（道路相機）或 view_from_wide_calib（廣角）；同 augmented_road_view 的計算
List<List<double>> detectionViewFromCalib(UIState s) {
  if (s.rpyCalib.length != 3 || s.calStatus != 'calibrated') return viewFrameFromDeviceFrame;
  final deviceFromCalib = rotFromEuler(s.rpyCalib);
  if (s.streamType == 'wideRoad' && s.wideFromDeviceEuler.length == 3) {
    return matmul3x3(viewFrameFromDeviceFrame, matmul3x3(rotFromEuler(s.wideFromDeviceEuler), deviceFromCalib));
  }
  return matmul3x3(viewFrameFromDeviceFrame, deviceFromCalib);
}

CameraConfig detectionCamera(UIState s) {
  final dev = (s.deviceType.isNotEmpty && s.sensor.isNotEmpty)
      ? deviceCameras[(s.deviceType, s.sensor)] ?? defaultDeviceCamera
      : defaultDeviceCamera;
  return s.streamType == 'wideRoad' ? dev.ecam : dev.fcam;
}

/// 影像正規化座標 (u, v) → 地面點（校正座標：x 前、y 右，m；以相機為原點）。
/// 射線往上（地平線以上）回傳 null。廣角相機是魚眼，這裡和 openpilot UI 一樣當針孔近似。
(double, double)? groundPoint(double u, double v,
    {required CameraConfig cam, required List<List<double>> viewFromCalib, required double height}) {
  final f = cam.focalLength;
  final ray = [(u * cam.width - cam.width / 2) / f, (v * cam.height - cam.height / 2) / f, 1.0];
  // calib = view_from_calib^T @ view（旋轉矩陣的反矩陣 = 轉置）
  final m = viewFromCalib;
  final cx = m[0][0] * ray[0] + m[1][0] * ray[1] + m[2][0] * ray[2];
  final cy = m[0][1] * ray[0] + m[1][1] * ray[1] + m[2][1] * ray[2];
  final cz = m[0][2] * ray[0] + m[1][2] * ray[1] + m[2][2] * ray[2]; // z 向下
  if (cz <= 1e-4) return null;
  final t = height / cz;
  return (cx * t, cy * t);
}

/// carrot 的範圍：相機前方 1–75 m、橫向 ±20 m
const detMinRange = 1.0, detMaxRange = 75.0, detMaxLateral = 20.0;

// ───────────────────────── 追蹤 ─────────────────────────

class ObjectTracker {
  /// carrot：目標 1.2 秒沒再看到就移除
  static const defaultTtl = Duration(milliseconds: 1200);
  /// 目前的存活時間：服務依辨識間隔調整為 max(1.2 秒, 2.5 × 間隔)，漏抓一張不會消失
  /// （2026-11-20：辨識間隔 0.6–0.9 秒時，固定 1.2 秒等於漏抓一次就移除，車輛很少確認、出現機率低）
  Duration ttl = defaultTtl;
  final List<CameraObject> tracks = [];
  int _nextId = 1;

  /// 最近一次 [update] 用的本車轉向角速度（rad/s，右正；畫面內插用）
  double? yawRate;

  /// α-β 濾波係數（位置 / 速度）
  static const alpha = .5, beta = .3;

  /// [points]：(類別, 分數, 前方距離 d, 橫向 y)；[widths]：和 [points] 同順序的地面寬度（m，null = 框被截斷，v2.0.13）。
  /// [yawRate]：本車轉向角速度（rad/s，右正；UIState.egoYawRate），用來把本車轉向造成的視角移動從目標速度扣掉。
  ///
  /// v2.0.13 追蹤器升級（參考 carrot cockpit object_tracker.js）：
  ///   ・配對用「預測位置」（上次位置 + 速度 × 經過時間 + 本車轉向），門檻隨經過時間放大（+2 m/s、橫向 +1.2 m/s）
  ///   ・全部「偵測 × 追蹤」配對依成本由小到大一對一指派（同成本分數高的先）；carrot 用匈牙利演算法，目標少時結果幾乎相同
  ///   ・速度用 α-β 濾波（α 0.5、β 0.3），限制前後 45、橫向 15 m/s
  ///   ・沒配到的追蹤 missed + 1（預測中：畫淡色）
  void update(List<(RoadClass, double, double, double)> points, DateTime now,
      {List<double?>? widths, double? yawRate}) {
    this.yawRate = yawRate;
    final w = yawRate ?? 0.0;
    tracks.removeWhere((t) => now.difference(t.lastSeen) > ttl);
    // 候選配對：(成本, 偵測, 追蹤)
    final pairs = <(double, int, CameraObject)>[];
    for (var i = 0; i < points.length; i++) {
      final (cls, _, d, y) = points[i];
      for (final t in tracks) {
        if (roadClassGroup(t.cls) != roadClassGroup(cls)) continue; // 同一組類別才配對
        final dt = (now.difference(t.lastSeen).inMicroseconds / 1e6).clamp(0.0, 1.5).toDouble();
        final (pd, py) = t.predict(now, yawRate: w, maxDt: 1.5, minVel: 1);
        // 橫向門檻隨距離放寬（遠處框底抖動與距離誤差會放大橫向位置）；隔越久門檻越大
        final gx = math.max(3.0, 0.15 * pd) + 2.0 * dt, gy = math.max(1.5, 0.05 * pd) + 1.2 * dt;
        final dx = (pd - d).abs(), dy = (py - y).abs();
        if (dx > gx || dy > gy) continue;
        pairs.add((dx / gx + dy / gy, i, t));
      }
    }
    pairs.sort((a, b) {
      final c = a.$1.compareTo(b.$1);
      return c != 0 ? c : points[b.$2].$2.compareTo(points[a.$2].$2);
    });
    final usedDet = <int>{};
    final usedTrack = <CameraObject>{};
    for (final (_, i, t) in pairs) {
      if (usedDet.contains(i) || usedTrack.contains(t)) continue;
      usedDet.add(i);
      usedTrack.add(t);
      _apply(t, points[i], widths != null && i < widths.length ? widths[i] : null, now, w);
    }
    for (final t in tracks) {
      if (!usedTrack.contains(t) && t.lastSeen.isBefore(now)) t.missed++;
    }
    // 沒配到的偵測：新追蹤（分數高的先，id 依序）
    final rest = [for (var i = 0; i < points.length; i++) if (!usedDet.contains(i)) i]
      ..sort((a, b) => points[b].$2.compareTo(points[a].$2));
    for (final i in rest) {
      final (cls, score, d, y) = points[i];
      tracks.add(CameraObject(_nextId++, cls, d, y, score, now)
        ..widthM = widths != null && i < widths.length ? widths[i] : null);
    }
  }

  void _apply(CameraObject t, (RoadClass, double, double, double) p, double? width, DateTime now, double w) {
    final (cls, score, d, y) = p;
    final dt = now.difference(t.lastSeen).inMicroseconds / 1e6;
    if (dt > .05 && dt < 2.5 && t.velN > 0) {
      // α-β：預測 → 殘差修正位置與速度
      final (pd, py) = t.predict(now, yawRate: w, maxDt: 2.5, minVel: 1);
      final rd = d - pd, ry = y - py;
      t.d = pd + alpha * rd;
      t.y = py + alpha * ry;
      t.vd = (t.vd + beta * rd / dt).clamp(-45.0, 45.0).toDouble();
      t.vy = (t.vy + beta * ry / dt).clamp(-15.0, 15.0).toDouble();
      t.velN++;
    } else {
      if (dt > .05 && dt < 2.5) {
        // 第一次量速度：和上一次位置比，扣掉本車轉向（靜止目標：dd/dt = ω·y、dy/dt = −ω·d）
        t.vd = ((d - t.d) / dt - w * t.y).clamp(-45.0, 45.0).toDouble();
        t.vy = ((y - t.y) / dt + w * t.d).clamp(-15.0, 15.0).toDouble();
        t.velN = 1;
      } else if (dt >= 2.5) {
        t.velN = 0;
      }
      t.d = t.d * .5 + d * .5;
      t.y = t.y * .5 + y * .5;
    }
    if (width != null) t.widthM = t.widthM == null ? width : t.widthM! * .6 + width * .4;
    t.score = math.max(score, t.score * .8);
    t.vote(cls, score);
    t.hits++;
    t.missed = 0;
    t.lastSeen = now;
  }

  List<CameraObject> alive(DateTime now) =>
      tracks.where((t) => t.confirmed && now.difference(t.lastSeen) <= ttl).toList();

  void clear() => tracks.clear();
}

// ───────────────────────── 服務 ─────────────────────────

/// 效能測試進度：running = 測試中（step / steps 段、這段的模式、是否暖機、剩餘時間）；
/// 結束時 [report]；無法開始或中止時 [error]
class PerfProgress {
  final bool running;
  final int step, steps;
  final String modeLabel;
  final bool warmup;
  final Duration remaining;
  final PerfReport? report;
  final String? error;
  const PerfProgress({this.running = false, this.step = 0, this.steps = 0, this.modeLabel = '', this.warmup = false,
    this.remaining = Duration.zero, this.report, this.error});
}

/// 擷取 → 辨識 → 投影 → 追蹤。只在「吉米 + 三線道模型 + 車種辨識」時執行（augmented_road_view 控制）。
class ObjectDetectionService {
  ObjectDetectionService._();
  static final instance = ObjectDetectionService._();

  static const _channel = MethodChannel('org.dragonpilot.opview/detector');
  /// 顯示門檻：依日夜動態（[dayNightMinScore]，見檔頭）；這一張用的值
  double minScore = dayMinScore;
  double _lat = 23.7, _lon = 121.0;
  bool _hasFix = false;
  DateTime? _locAt;

  /// 手機最後已知定位（已有權限才讀，不跳權限視窗）；10 分鐘更新一次
  Future<void> _refreshLocation() async {
    final now = DateTime.now();
    if (_locAt != null && now.difference(_locAt!) < const Duration(minutes: 10)) return;
    _locAt = now;
    try {
      final perm = await Geolocator.checkPermission();
      if (perm != LocationPermission.always && perm != LocationPermission.whileInUse) return;
      final p = await Geolocator.getLastKnownPosition();
      if (p != null) {
        _lat = p.latitude;
        _lon = p.longitude;
        _hasFix = true;
      }
    } catch (_) {}
  }

  /// 依目前時間與位置更新 [minScore]
  void _updateMinScore() {
    unawaited(_refreshLocation());
    minScore = dayNightMinScore(solarElevationDeg(DateTime.now(), _lat, _lon));
  }

  // ── 性能不足 → 切回道路畫面（v2.0.9）──
  // 判定（任一成立）：
  //   ・模型無法載入（原生端回傳 load 錯誤：記憶體不足、不支援的指令集等）
  //   ・辨識逾時連續 2 次（每次 8 秒）
  //   ・辨識太慢：第 2 張起最近 5 張的中位數 > 該辨識性能的門檻（最高 450、高 / 中 900、低 1500 ms；carrot 1200 ms）。
  //     先自動降一級（最高 → 高 → 中 → 低，[downgrade] 通知畫面改設定），「低」仍太慢才關閉
  //   ・3D 畫面太重：每 90 格的平均 build + raster > 50 ms（< 20 fps），連續 3 次（約 15 秒）。
  //     （2026-11-23：SM6115 原本自動選 GPU 推論，和 3D 畫面搶 GPU，光柵化每格 50–120 ms 被關閉；
  //      ObjectDetector.kt 改成 GPU 要比 CPU 快 10% 以上才用）
  //   ・非 Android（無法執行模型）
  // 成立時停止辨識、通知 augmented_road_view（關閉「3D 道路畫面」、恢復相機畫面、提示原因）
  static const slowFrameMs = 50.0;
  /// 每次判定性能不足就 +1（augmented_road_view 監聽）
  final fallback = ValueNotifier<int>(0);
  /// 辨識性能「高」太慢、自動降到「中」時 +1（augmented_road_view 監聽：改設定並提示）
  final downgrade = ValueNotifier<int>(0);
  /// 最近一次自動降級的原因
  String? downgradeReason;
  /// 自動降級後、設定還沒跟上時的目標辨識性能：設定傳來別的值先忽略（避免被改回去）
  String? _forcedMode;
  /// 最近一次自動關閉的原因（設定頁顯示；重新開啟時清除）
  String? fallbackReason;
  bool _failed = false;
  bool get failed => _failed;

  final _recentTotals = <int>[];
  int _detectTimeouts = 0;
  /// 還沒成功辨識過（第一張要載入模型並比 NPU / GPU / CPU 速度，可能超過 8 秒）
  bool _needLoad = true;
  bool _timingsOn = false;
  int _frameCount = 0;
  double _frameSum = 0;
  int _slowWindows = 0;
  /// 最近 90 格的平均畫面時間（build + raster，ms；log 用）
  double lastFrameAvgMs = 0;

  final tracker = ObjectTracker();
  /// 號誌路口偵測（2026-11-23：燈色不顯示，改用號誌框判斷前方路口）
  final intersection = IntersectionCue();
  /// 紅綠燈路口偵測（一律開啟，2026-11-24 起沒有顯示設定）
  bool signalsEnabled = true;
  /// 這張辨識到的號誌框數 / 其中在前方的框數（log 用）
  int lastSignalHeads = 0, lastSignalRead = 0;
  UIState? _state;
  MediaStreamTrack? Function()? _track;
  bool _running = false;
  /// 推論硬體：auto / npu / gpu / cpu（顯示設定「辨識硬體」）
  String accel = 'auto';
  /// 辨識模型：lite0 / lite1（顯示設定「辨識模型」，v2.0.13）
  String model = 'lite0';
  /// 上次寫進 log 的模型（換模型時就算硬體沒變也記一行）
  String _loggedModel = '';
  /// 辨識性能：mid（正中央一塊）/ high（左右兩塊）（顯示設定「辨識性能」）
  String mode = 'mid';
  int _gen = 0;
  Timer? _timer;
  int _errors = 0;

  /// 狀態（設定說明 / log 用）
  /// 實際使用的硬體（NPU / GPU / CPU / CPU×4）、NPU / GPU 沒用上的原因、自動模式的比速結果
  String backend = '';
  String gpuNote = '';
  String bench = '';
  int lastInferMs = 0;
  int lastTotalMs = 0;
  int frames = 0;
  String? lastError;
  DateTime? lastResultAt;

  // ── 效能測試（v2.0.11，見 detector_perf.dart；只有離線測試）──
  /// 測試進度與結果（離線測試畫面監聽：進度、結果對話框）
  final perf = ValueNotifier<PerfProgress?>(null);
  /// 最近一次的測試報告（設定頁顯示結論）
  PerfReport? lastPerfReport;
  /// 測試中：這一段要用的辨識性能（null = 沒在測試，用設定的 [mode]）
  String? _perfMode;
  int _perfSeg = 0;
  DateTime? _perfSegAt, _perfStartAt;
  Timer? _perfTimer;
  final _perfSamples = <PerfSample>[];
  final _perfBySeg = <int, List<PerfSample>>{};
  final _perfErrors = <String, int>{};
  final _perfUiSum = <String, double>{}, _perfUiN = <String, int>{};
  int _perfThermal0 = -1, _perfThermalMax = -1;
  double? _perfBattery0;
  String _perfDevice = '';

  /// 離線測試（v2.0.11）：用內建的重播資料與畫面辨識，不連 comma、不必開車。
  /// 期間忽略道路畫面傳來的 ensure / monitor3d（設定頁之下的道路畫面仍在），結束後恢復
  bool _offline = false;
  Future<Uint8List> Function()? _offlineFrame;
  bool get offline => _offline;

  bool get perfRunning => _perfMode != null;
  /// 這一段的暖機時間內（切換模式後 3 秒）不記錄
  bool get _perfCounting => _perfMode != null && _perfSegAt != null &&
      DateTime.now().difference(_perfSegAt!) >= perfWarmup;

  /// 開始離線測試：[state] = 重播用的 UIState（由測試畫面餵資料），[frame] = 每次辨識要用的 JPEG
  /// [accel] / [model]：顯示設定目前的值（離線測試期間不接收 ensure，沒先開過道路畫面時也要用設定的模型測）
  void beginOffline(UIState state, Future<Uint8List> Function() frame, {String? accel, String? model}) {
    cancelPerfTest(tr('改做離線測試', 'switched to the offline test'));
    if (_running) stop();
    if (accel != null) this.accel = accel;
    if (model != null) this.model = model;
    _offline = true;
    _offlineFrame = frame;
    _state = state;
    _failed = false;
    start();
    monitor3d(true, force: true);
  }

  /// 結束離線測試：停止、恢復道路畫面的辨識（道路畫面下一次重建時由 ensure 重新開始）
  void endOffline() {
    if (!_offline) return;
    cancelPerfTest();
    stop();
    monitor3d(false, force: true);
    _offline = false;
    _offlineFrame = null;
    _state = null;
    perf.value = null;
  }

  /// 離線測試：模型載入、比速完成（已有 2 張結果）才能開始輪測
  bool get offlineReady => _offline && _sessionFrames >= 2 && !_needLoad;
  /// 這次開始（start）後成功辨識的張數
  int _sessionFrames = 0;

  Future<Map<String, dynamic>> _thermal() async {
    try {
      return await _channel.invokeMapMethod<String, dynamic>('thermal') ?? const {};
    } catch (_) {
      return const {};
    }
  }

  /// 開始效能測試（離線測試畫面呼叫；[beginOffline] 之後、[offlineReady] 時）：
  /// 依 [perfPlan] 輪流用四種辨識性能實際辨識（ABBA、每段 15 秒），結束後產生報告
  Future<void> startPerfTest() async {
    final block = !_offline ? tr('只能在離線測試畫面執行', 'Only available on the offline test screen') : perfRunning ? tr('測試中', 'Testing') : !offlineReady ? tr('辨識還在啟動', 'Detection is still starting') : null;
    if (block != null) {
      perf.value = PerfProgress(error: block);
      return;
    }
    final th = await _thermal();
    _perfThermal0 = (th['thermal'] as num?)?.toInt() ?? -1;
    _perfThermalMax = _perfThermal0;
    _perfBattery0 = (th['battery'] as num?)?.toDouble();
    _perfDevice = tr('${th['model'] ?? 'Android'}（Android API ${th['sdk'] ?? '?'}、${th['cpus'] ?? '?'} 核）', '${th['model'] ?? 'Android'} (Android API ${th['sdk'] ?? '?'}, ${th['cpus'] ?? '?'} cores)');
    _perfSamples.clear(); _perfBySeg.clear(); _perfErrors.clear(); _perfUiSum.clear(); _perfUiN.clear();
    _perfSeg = 0;
    _perfStartAt = _perfSegAt = DateTime.now();
    _perfMode = perfPlan[0];
    _recentTotals.clear();
    debugPrint('[opview] 3D 道路畫面效能測試開始（離線）：$_perfDevice，${detectorModelLabel(model)}，硬體 $backend（設定 $accel）');
    _perfTimer?.cancel();
    _perfTimer = Timer.periodic(const Duration(milliseconds: 250), (_) => _perfStep());
    _perfStep();
  }

  void cancelPerfTest([String? reason]) {
    if (_perfMode == null) return;
    _perfTimer?.cancel();
    _perfTimer = null;
    _perfMode = null;
    _recentTotals.clear();
    debugPrint('[opview] 3D 道路畫面效能測試中止${reason == null ? '' : '：$reason'}');
    perf.value = PerfProgress(error: reason ?? tr('已取消效能測試', 'Performance test canceled'));
  }

  void _perfStep() {
    if (_perfMode == null) return;
    final now = DateTime.now();
    if (now.difference(_perfSegAt!) >= perfSegment) {
      unawaited(_thermal().then((t) {
        final v = (t['thermal'] as num?)?.toInt() ?? -1;
        if (v > _perfThermalMax) _perfThermalMax = v;
      }));
      if (++_perfSeg >= perfPlan.length) {
        unawaited(_finishPerf());
        return;
      }
      _perfSegAt = now;
      _perfMode = perfPlan[_perfSeg];
    }
    final left = perfSegment * (perfPlan.length - _perfSeg) - now.difference(_perfSegAt!);
    perf.value = PerfProgress(running: true, step: _perfSeg + 1, steps: perfPlan.length,
        modeLabel: detectorModeParams(_perfMode!).label, warmup: !_perfCounting, remaining: left);
  }

  Future<void> _finishPerf() async {
    _perfTimer?.cancel();
    _perfTimer = null;
    _perfMode = null;
    _recentTotals.clear();
    final th = await _thermal();
    final t = (th['thermal'] as num?)?.toInt() ?? -1;
    final report = buildPerfReport(
      at: _perfStartAt ?? DateTime.now(), device: _perfDevice, backend: backend, accel: accel, model: model,
      seconds: DateTime.now().difference(_perfStartAt ?? DateTime.now()).inSeconds,
      samples: [..._perfSamples], bySegment: {for (final e in _perfBySeg.entries) e.key: [...e.value]},
      errors: {..._perfErrors},
      uiFrameMs: {for (final m in _perfUiSum.keys) if ((_perfUiN[m] ?? 0) > 0) m: _perfUiSum[m]! / _perfUiN[m]!},
      thermalStart: _perfThermal0, thermalMax: math.max(_perfThermalMax, t),
      batteryStart: _perfBattery0, batteryEnd: (th['battery'] as num?)?.toDouble());
    lastPerfReport = report;
    debugPrint('[opview] 3D 道路畫面效能測試結果：\n${report.toText()}');
    perf.value = PerfProgress(report: report);
  }

  void _perfError() {
    final m = _perfMode;
    if (m != null && _perfCounting) _perfErrors[m] = (_perfErrors[m] ?? 0) + 1;
  }

  bool get running => _running;
  static bool get supported => !kIsWeb && Platform.isAndroid;

  /// 目前要顯示的相機目標（已確認、未過期）
  List<CameraObject> objects([DateTime? now]) => _running ? tracker.alive(now ?? DateTime.now()) : const [];

  /// 前方有號誌路口（2026-11-23）：辨識中、設定開啟才有；[vEgo] 用來累積看到後開過的距離
  bool signalAhead(double vEgo, [DateTime? now]) {
    if (!_running || !signalsEnabled) return false;
    intersection.tick(now ?? DateTime.now(), vEgo);
    return intersection.active;
  }

  /// [want]：現在要不要辨識（設定開啟且有畫面）；[enabled]：設定「3D 道路畫面」是否開啟
  void ensure(bool want, {bool? enabled, UIState? state, MediaStreamTrack? Function()? track, String? accel,
      String? mode, String? model, bool? signals}) {
    if (signals != null) {
      if (!signals) intersection.clear();
      signalsEnabled = signals;
    }
    if (_offline) return; // 離線測試中：道路畫面的請求先不管（結束後由 endOffline 交還）
    if (accel != null && accel != this.accel) _needLoad = true; // 改了會在下一張由原生端重新載入
    if (accel != null) this.accel = accel;
    if (model != null && model != this.model) _needLoad = true; // 換模型：下一張由原生端重新載入（含比速）
    if (model != null) this.model = model;
    if (mode != null && (_forcedMode == null || mode == _forcedMode)) { // 下一張生效
      this.mode = mode;
      _forcedMode = null; // 設定已跟上
    }
    if (enabled == false) _failed = false; // 設定已關閉（含自動關閉之後）→ 下次開啟重新判定
    if ((enabled ?? want) && !supported) {
      _fail(tr('此裝置不支援 3D 道路畫面（只支援 Android）', 'This device doesn\'t support the 3D road view (Android only)'));
      return;
    }
    if (want && supported && !_failed) {
      _state = state ?? _state;
      _track = track ?? _track;
      if (!_running) start();
    } else if (_running) {
      stop();
    }
  }

  void start() {
    if (_running) return;
    _running = true;
    _errors = 0;
    fallbackReason = null;
    _recentTotals.clear();
    _detectTimeouts = 0;
    _needLoad = true;
    _sessionFrames = 0;
    final gen = ++_gen;
    debugPrint('[opview] 3D 道路畫面開始');
    _schedule(gen, const Duration(milliseconds: 500));
  }

  void stop() {
    if (!_running) return;
    cancelPerfTest(tr('3D 道路畫面已停止', '3D road view stopped'));
    _running = false;
    _gen++;
    _timer?.cancel();
    _timer = null;
    tracker.clear();
    intersection.clear();
    debugPrint('[opview] 3D 道路畫面停止（$frames 張，推論 ${lastInferMs}ms）');
    _channel.invokeMethod('release').catchError((_) => null);
  }

  void _schedule(int gen, Duration delay) {
    _timer?.cancel();
    _timer = Timer(delay, () => _tick(gen));
  }

  /// 辨識間隔與目標存活時間依辨識性能（[detectorTiming]；carrot：3 × 推論時間、上限 1200 ms、存活 1.2 秒）

  Future<void> _tick(int gen) async {
    if (gen != _gen || !_running) return;
    final st = _state;
    final offlineFrame = _offlineFrame;
    final track = offlineFrame == null ? _track?.call() : null;
    if (st == null || (offlineFrame == null && track == null) || !st.isConnected) {
      _schedule(gen, const Duration(seconds: 1));
      return;
    }
    var detecting = false;
    // 效能測試中用測試這一段的辨識性能；只在擷取前決定，這一張整張都用同一個
    final runMode = _perfMode ?? mode;
    final runModel = model;
    final counting = _perfCounting;
    final t0 = DateTime.now();
    try {
      // 離線測試：內建的 JPEG；平常：從串流擷取
      final Uint8List jpeg;
      if (offlineFrame != null) {
        jpeg = await offlineFrame();
      } else {
        jpeg = (await track!.captureFrame().timeout(const Duration(seconds: 2))).asUint8List();
      }
      if (gen != _gen) return;
      final t1 = DateTime.now();
      detecting = true;
      _updateMinScore();
      final res = await _channel.invokeMapMethod<String, dynamic>('detect', {
        'jpeg': jpeg,
        'minScore': minScore,
        'accel': accel,
        'model': runModel,
        'mode': runMode,
        'centerX': vanishingPointX(st),
        'sensorAspect': detectionCamera(st).width / detectionCamera(st).height,
        // 載入模型＋比速的那一張給 30 秒（2026-11-20：實機第一張常超過 8 秒，連兩次逾時就被誤判性能不足）
      }).timeout(Duration(seconds: _needLoad ? 30 : 8));
      if (gen != _gen || res == null) return;
      _needLoad = false;
      lastInferMs = (res['inferMs'] as num?)?.toInt() ?? 0;
      lastTotalMs = (res['totalMs'] as num?)?.toInt() ?? 0;
      final newBackend = res['backend'] as String? ?? '';
      if (newBackend != backend || _loggedModel != runModel) {
        _loggedModel = runModel;
        debugPrint('[opview] 3D 道路畫面的辨識硬體：$newBackend（設定 $accel，${detectorModelLabel(runModel)}）'
            '${(res['bench'] as String?)?.isNotEmpty == true ? '，${res['bench']}' : ''}'
            '${(res['gpuNote'] as String?)?.isNotEmpty == true ? '，${res['gpuNote']}' : ''}');
      }
      backend = newBackend;
      gpuNote = res['gpuNote'] as String? ?? '';
      bench = res['bench'] as String? ?? '';
      final dets = <Detection>[
        for (final o in (res['objects'] as List? ?? const []))
          if (o is Map)
            Detection(roadClassFromName(o['cls'] as String?), (o['score'] as num).toDouble(),
                (o['x0'] as num).toDouble(), (o['y0'] as num).toDouble(),
                (o['x1'] as num).toDouble(), (o['y1'] as num).toDouble()),
      ];
      final now = DateTime.now();
      final widths = <double?>[];
      // 本車轉向角速度（模型 orientationRate，沒有時用方向盤推算）：追蹤器扣掉本車轉向造成的視角移動
      tracker.update(projectDetections(dets, st, widthsOut: widths), now, widths: widths, yawRate: st.egoYawRate);
      // 紅綠燈燈頭（v2.0.13）
      final cx = vanishingPointX(st);
      var lights = 0, ahead = 0;
      for (final o in (res['objects'] as List? ?? const [])) {
        if (o is! Map || o['cls'] != 'traffic light') continue;
        lights++;
        double n(Object? v) => (v as num?)?.toDouble() ?? 0;
        final isAhead = IntersectionCue.aheadBox(n(o['score']), n(o['x0']), n(o['y0']), n(o['x1']), n(o['y1']), centerX: cx);
        if (isAhead) ahead++;
      }
      lastSignalHeads = lights;
      lastSignalRead = ahead;
      // 「連續兩張」的時間窗口跟著實際間隔走（2026-12-08：間隔 1.5–1.7 秒時固定 1.5 秒永遠湊不成）
      final prevResult = lastResultAt;
      if (prevResult != null) {
        final period = now.difference(prevResult);
        if (period < const Duration(seconds: 10)) {
          final w = period * 5 ~/ 2;
          intersection.window = w > const Duration(milliseconds: 1500) ? w : const Duration(milliseconds: 1500);
        }
      }
      if (signalsEnabled) intersection.observe(ahead > 0, now);
      frames++;
      _sessionFrames++;
      // 效能測試：記錄這一張（暖機不算；模式在這一張途中換段了也不算）
      if (counting && _perfMode == runMode) {
        final smp = PerfSample(mode: runMode, captureMs: t1.difference(t0).inMilliseconds, nativeMs: lastTotalMs,
            inferMs: lastInferMs, cycleMs: now.difference(t0).inMilliseconds, objects: dets.length, at: now);
        _perfSamples.add(smp);
        (_perfBySeg[_perfSeg] ??= []).add(smp);
      }
      lastResultAt = now;
      _errors = 0;
      _detectTimeouts = 0;
      lastError = null;
      // 太慢判定（第 1 張含載入模型與 NPU / GPU / CPU 比速，不算；效能測試中不自動降級，最高也要測完）
      if (frames > 1 && _perfMode == null && !_offline) {
        _recentTotals.add(lastTotalMs);
        if (_recentTotals.length > 5) _recentTotals.removeAt(0);
        if (_recentTotals.length >= 3) {
          final sorted = [..._recentTotals]..sort();
          final median = sorted[sorted.length ~/ 2];
          final p = detectorModeParams(mode);
          if (median > p.maxMs) {
            final next = p.next;
            if (next != null) {
              // 先降一級，重新取樣
              mode = next;
              _forcedMode = next;
              _recentTotals.clear();
              downgradeReason = tr('辨識每張約 $median 毫秒', 'Detection takes about $median ms per frame');
              debugPrint('[opview] 3D 道路畫面辨識太慢（$median ms），辨識性能由「${p.label}」改為「${detectorModeParams(next).label}」');
              Future.microtask(() => downgrade.value++);
            } else {
              _fail(tr('裝置性能不足（辨識每張約 $median 毫秒）', 'This device is too slow (about $median ms per frame)'));
              return;
            }
          }
        }
      }
      if (frames == 1 || frames % 300 == 0) {
        debugPrint('[opview] 3D 道路畫面辨識：第 $frames 張，${detectorModelLabel(runModel)}，$backend 推論 ${lastInferMs}ms / 全部 ${lastTotalMs}ms，'
            '${dets.length} 個框、追蹤 ${tracker.alive(now).length} 個，雷達點 '
            '${st.radarPointsSeen ? '${st.freshRadarPoints.length} 個' : '無（comma 端 webrtcd 未更新）'}，'
            '分數門檻 ${minScore.toStringAsFixed(2)}（太陽仰角 ${solarElevationDeg(DateTime.now(), _lat, _lon).toStringAsFixed(1)}°，'
            '${_hasFix ? '手機定位' : '預設台灣中部'}），本車轉向角速度來源 ${st.egoYawRateSource}，'
            '3D 畫面每格約 ${lastFrameAvgMs.toStringAsFixed(1)} ms，'
            '號誌 ${signalsEnabled ? '$lastSignalHeads 個框、前方 $lastSignalRead 個，'
                '${intersection.active ? '判定前方路口' : '未判定路口'}' : '關閉'}');
      }
      final (iv, ttl) = detectorTiming(runMode, lastTotalMs);
      tracker.ttl = ttl;
      _schedule(gen, iv);
    } on PlatformException catch (e) {
      if (gen != _gen) return;
      if (e.code == 'load') {
        _fail(tr('裝置性能不足或不支援，模型無法載入', 'This device is too slow or unsupported, the model can\'t be loaded'));
        return;
      }
      _onError(gen, e);
    } on TimeoutException catch (e) {
      if (gen != _gen) return;
      _perfError();
      if (detecting && ++_detectTimeouts >= 2) {
        _fail(tr('裝置性能不足（辨識逾時）', 'This device is too slow (detection timed out)'));
        return;
      }
      _onError(gen, e);
    } catch (e) {
      if (gen != _gen) return;
      _onError(gen, e);
    }
  }

  void _onError(int gen, Object e) {
    _errors++;
    _perfError();
    lastError = e.toString();
    if (_errors == 1 || _errors % 20 == 0) debugPrint('[opview] 3D 道路畫面辨識失敗（$_errors）：$e');
    // 其他錯誤（擷取失敗等）一直重試沒有意義：連續 3 次以上改成每 10 秒試一次
    _schedule(gen, _errors >= 3 ? const Duration(seconds: 10) : const Duration(seconds: 1));
  }

  /// 判定性能不足：停止辨識、記錄原因、通知畫面（microtask：避免在 build 中改設定）
  void _fail(String reason) {
    if (_failed) return;
    if (_offline) { // 離線測試：只中止測試，不關閉使用者的設定
      cancelPerfTest(tr('測試中止（$reason）', 'Test stopped ($reason)'));
      stop();
      return;
    }
    _failed = true;
    fallbackReason = reason;
    debugPrint('[opview] 3D 道路畫面自動關閉：$reason');
    cancelPerfTest(tr('3D 道路畫面自動關閉（$reason）', '3D road view turned off ($reason)'));
    stop();
    monitor3d(false);
    Future.microtask(() => fallback.value++);
  }

  /// 3D 畫面是否顯示中：顯示時監看每格 build + raster 時間
  void monitor3d(bool on, {bool force = false}) {
    if (_offline && !force) return; // 離線測試中由測試畫面控制
    if (on == _timingsOn) return;
    if (!on) cancelPerfTest(tr('離開 3D 道路畫面', 'Left the 3D road view'));
    _timingsOn = on;
    _frameCount = 0;
    _frameSum = 0;
    _slowWindows = 0;
    if (on) {
      SchedulerBinding.instance.addTimingsCallback(_onTimings);
    } else {
      SchedulerBinding.instance.removeTimingsCallback(_onTimings);
    }
  }

  void _onTimings(List<FrameTiming> timings) {
    final pm = _perfCounting ? _perfMode : null;
    for (final t in timings) {
      final ms = (t.buildDuration + t.rasterDuration).inMicroseconds / 1000;
      _frameSum += ms;
      _frameCount++;

      if (pm != null) { _perfUiSum[pm] = (_perfUiSum[pm] ?? 0) + ms; _perfUiN[pm] = (_perfUiN[pm] ?? 0) + 1; }
    }
    if (_frameCount < 90) return;
    final avg = _frameSum / _frameCount;
    lastFrameAvgMs = avg;
    _frameCount = 0;
    _frameSum = 0;
    if (avg > slowFrameMs) {
      if (++_slowWindows >= 3) _fail(tr('裝置性能不足（3D 畫面每格約 ${avg.round()} 毫秒）', 'This device is too slow (about ${avg.round()} ms per 3D frame)'));
    } else {
      _slowWindows = 0;
    }
  }
}


/// 消失點（正前方無限遠）在畫面上的水平位置（0–1）：「辨識性能：中」的正方形中心對準這裡，
/// comma 裝歪或偏一邊時照樣對準道路正前方（同 openpilot 模型 warp 的概念）。沒有校正資料時 0.5
double vanishingPointX(UIState s) {
  final cam = detectionCamera(s);
  final m = detectionViewFromCalib(s);
  // 校正座標的正前方 [1, 0, 0] → view：第 0 欄
  final vx = m[0][0], vz = m[2][0];
  if (vz <= 1e-3) return .5;
  final u = (cam.focalLength * vx / vz + cam.width / 2) / cam.width;
  return u.isFinite ? u.clamp(0.0, 1.0).toDouble() : .5;
}

/// 辨識框 → 地面點（框底中心；carrot groundPoint），轉成 (類別, 分數, d, y)。
/// [widthsOut]（v2.0.13）：同順序加入每個目標的地面寬度（m）；框碰到畫面左右邊緣（被截斷）時加入 null
List<(RoadClass, double, double, double)> projectDetections(List<Detection> dets, UIState s,
    {List<double?>? widthsOut}) {
  final cam = detectionCamera(s);
  final view = detectionViewFromCalib(s);
  final h = s.calibHeight.isNotEmpty && s.calibHeight.first > 0.5 ? s.calibHeight.first : heightInit;
  final out = <(RoadClass, double, double, double)>[];
  for (final d in dets) {
    if (d.cls == RoadClass.unknown) continue;
    final g = groundPoint((d.x0 + d.x1) / 2, d.y1, cam: cam, viewFromCalib: view, height: h);
    if (g == null) continue;
    final (x, y) = g;
    if (x < detMinRange || x > detMaxRange || y.abs() > detMaxLateral) continue;
    // 估計實際高度修正車種
    final heightM = (d.y1 - d.y0) * cam.height / cam.focalLength * x;
    final cls = correctClassByHeight(d.cls, heightM, truncated: d.y0 < .01);
    // 框底是車尾的地面接觸點；d 換成 radarState.dRel 的基準（雷達在相機前 1.52 m）
    out.add((cls, d.score, x - radarToCamera, y));
    // 地面寬度：框寬（影像像素）÷ 焦距 × 前方距離（針孔近似，同上面的高度）
    widthsOut?.add(d.x0 < .01 || d.x1 > .99 ? null : (d.x1 - d.x0) * cam.width / cam.focalLength * x);
  }
  return out;
}

/// 車身長 / 寬（m；和 3D 畫面的車種模型同尺寸）
(double, double) vehicleSize(RoadClass c) => switch (c) {
  RoadClass.truck => (6.0, 2.2),
  RoadClass.bus => (8.0, 2.2),
  RoadClass.motorcycle => (1.9, .7),
  RoadClass.bicycle => (1.7, .6),
  _ => (4.4, 1.8),
};

/// 車頭方向估計（v2.0.13，依使用者回報：橫放的車、對向來車也畫成車尾朝本車）。判斷不出來回傳 null（維持原本的方向）。
///   ① 對向：絕對速度（雷達 vRel 或相機距離變化率 ＋ 本車車速）往本車方向超過 4 m/s
///   ② 橫向移動：橫向速度 > 3 m/s 且大於前後速度 → 往那一邊開（本車轉彎時視角在轉，[turning] 時不用）
///   ③ 框寬：比「同向車的車尾寬＋斜看到的側面」寬很多，而且至少有車寬＋半個車身長 → 橫放
///      （同向車在相鄰車道近處，框會包到側面，所以門檻依橫向位置加寬）；方向看橫向速度，看不出來當作往右開
///      （右側通行：橫向道路靠近本車那半邊的車往右開）
/// [d]：前方距離（radarState 基準）、[y]：橫向（右正）、[widthM]：地面寬度、[vAbs]：前後絕對速度、[vy]：橫向速度（相對本車）
VehicleHeading? estimateHeading({required RoadClass cls, required double d, required double y,
    double? widthM, double? vAbs, double? vy, bool turning = false}) {
  if (cls == RoadClass.person) return VehicleHeading.same; // 行人不分方向
  final (len, wid) = vehicleSize(cls);
  if (vAbs != null && vAbs < -4) return VehicleHeading.oncoming;
  if (!turning && vy != null && vy.abs() > 3 && (vAbs == null || vy.abs() > vAbs.abs())) {
    return vy > 0 ? VehicleHeading.crossRight : VehicleHeading.crossLeft;
  }
  if (widthM != null) {
    final x = math.max(1.0, d + radarToCamera); // 相機前方距離
    final side = math.max(0.0, y.abs() - wid / 2);
    final expectSame = wid + len * side / (x + len);
    final limit = math.max(expectSame + math.max(wid * .6, .5), wid + len * .45);
    if (widthM > limit) {
      if (!turning && vy != null && vy.abs() > 1) {
        return vy > 0 ? VehicleHeading.crossRight : VehicleHeading.crossLeft;
      }
      return VehicleHeading.crossRight;
    }
  }
  if (vAbs != null && vAbs > 1) return VehicleHeading.same;
  return widthM != null ? VehicleHeading.same : null;
}
