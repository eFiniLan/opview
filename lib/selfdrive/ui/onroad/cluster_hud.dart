// 橫向 HUD（2026-11-19）：吉米 / 樣式1 / 樣式2 / 樣式3（v2.0.9）
//
// 只在橫向、非子母畫面、顯示設定「橫向 HUD」不是「關閉」時取代原本的道路畫面（augmented_road_view.dart）。
// 「3D 道路畫面」開啟時（v2.0.9），三種樣式中央都改畫三線道 3D 模型 + 車型辨識
//   （lane_model_view.dart、services/object_detection.dart）；關閉時是下方的相機畫面
// 相機畫面共通：
//   ・中央是相機畫面（RTCVideoView，BoxFit.cover，不畫 3D 視圖、不畫路徑）
//   ・前車與視覺目標用「投影」方式標記：comma 的校正（liveCalibration）+ 相機內參把車輛位置投影到畫面，
//     畫地面足跡（1.8 m × 4 m）+ 車身四角框（高 1.5 m）+ 距離標籤。不是影像辨識框。
//   ・標記條件：radarState.leadOne 一律標記（openpilot 實際跟車目標）；
//     leadTwo、modelV2.leadsV3（三個時間點的目標）視覺信心度 ≥ 0.4 才標記，與已標記目標重疊（3 m / 1.5 m 內）不重複畫。
//   ・eGPU 狀態：comma 端 webrtcd 附在 deviceState 的 opviewEgpu（eGPU / 載入中 / stock / --）
//
// 參考：
//   吉米：carrot cluster（openpilot-carrot-wip selfdrive/carrot/cluster）9.2 吋 cluster 的 GIF。
//         carrot 周圍車輛來源是 modelV2.leadsV3 + radarState + liveTracks + 現代角雷達 CAN，並沒有 YOLO；
//         opview 只收得到 radarState.leadOne / leadTwo 與 leadsV3，所以標記這兩種來源。
//   樣式2：六角錶框（左車速刻度沿外框、右錶改為加速 / 回收力道）。
//   樣式1：雙圓錶（左車速、右力道錶 CHARGE / 0–100%），上方資訊框、下方狀態列。
//   樣式3：中央道路畫面、左右小圓錶、六角網紋、斜框線；
//         左車速＋擋位、右 G 力＋雷達點、中央寶石形道路畫面。不畫任何品牌標誌或文字商標。
//   opview 沒有引擎轉速，原本轉速錶的位置改顯示加速度（aEgo）換算的力道。

import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:opview/common/transformations.dart' show heightInit, matvec3;
import 'package:opview/services/proximity_alert.dart' show radarToCamera;
import 'package:opview/services/viewer_settings.dart' show LandscapeHud;
import 'package:opview/selfdrive/ui/ui_state.dart';
import 'package:opview/selfdrive/ui/ui_palette.dart';
import 'package:opview/services/object_detection.dart' show CameraObject;
import 'model_renderer.dart' show clipMargin, leadBoxRed, leadBoxRedDistance;
import 'lane_model_view.dart';
import 'throttled_hud.dart';
import 'package:opview/common/i18n.dart';

// ─────────────────────────── 投影目標 ───────────────────────────

/// 標記的最低視覺信心度（leadTwo、leadsV3）
const clusterMinVisionProb = 0.4;

enum ClusterTargetKind { lead1, lead2, vision }

class ClusterTarget {
  final ClusterTargetKind kind;
  /// 前方距離（m，同 radarState.dRel：從雷達 / 車頭算）
  final double d;
  /// 橫向位置（m，模型 / 校正座標：右正；radarState 的 yRel 是左正，取負號）
  final double y;
  /// 視覺信心度（leadOne / leadTwo 用 modelProb，leadsV3 用 prob）
  final double prob;
  /// 雷達確認（radarState LeadData.radar）
  final bool radar;
  /// 前車絕對速度（m/s）；純視覺目標沒有（opview 收到的精簡 leadsV3 不含速度）
  final double? vLead;
  const ClusterTarget({required this.kind, required this.d, required this.y, required this.prob,
    this.radar = false, this.vLead});
}

double? _num(Object? v) => v is num && v.isFinite ? v.toDouble() : null;

/// 要標記的目標（由遠到近排序，近的後畫、疊在上面）。資料超過 2 秒沒更新的來源不標記。
List<ClusterTarget> clusterTargets(UIState s, {DateTime? now}) {
  final t = now ?? DateTime.now();
  final out = <ClusterTarget>[];
  bool fresh(DateTime? at) => at != null && t.difference(at).inMilliseconds <= 2000;

  if (fresh(s.lastRadarAt)) {
    final leads = [s.leadOne, s.leadTwo];
    for (var i = 0; i < leads.length; i++) {
      final lead = leads[i];
      if (lead == null || !leadPresent(lead)) continue;
      if (i == 1 && !leadTwoSeparate(s.leadOne, s.leadTwo)) continue;
      final d = _num(lead['dRel']), yRel = _num(lead['yRel']);
      if (d == null || yRel == null || d <= 0) continue;
      final prob = _num(lead['modelProb']) ?? 0.0;
      // leadOne 是 openpilot 實際跟車的目標：一律標記；leadTwo 要視覺信心度 ≥ 0.4
      if (i == 1 && prob < clusterMinVisionProb) continue;
      final vRel = _num(lead['vRel']) ?? 0.0;
      out.add(ClusterTarget(
        kind: i == 0 ? ClusterTargetKind.lead1 : ClusterTargetKind.lead2,
        d: d, y: -yRel, prob: prob, radar: lead['radar'] == true,
        vLead: _num(lead['vLead']) ?? s.vEgo + vRel));
    }
  }

  if (fresh(s.lastModelAt)) {
    for (final v in s.visionLeads) {
      if (v.prob < clusterMinVisionProb) continue;
      final d = v.x - radarToCamera; // 同 radard 的 dRel
      if (d <= 0.5) continue;
      if (out.any((o) => (o.d - d).abs() < 3 && (o.y - v.y).abs() < 1.5)) continue;
      out.add(ClusterTarget(kind: ClusterTargetKind.vision, d: d, y: v.y, prob: v.prob));
    }
  }
  out.sort((a, b) => b.d.compareTo(a.d));
  return out;
}

/// 目標顏色：leadOne 主色（20 m 內亮紅，同儀表介面鎖定框）、leadTwo 琥珀、純視覺淡藍
Color clusterTargetColor(ClusterTarget t) => switch (t.kind) {
  ClusterTargetKind.lead1 => t.d < leadBoxRedDistance ? leadBoxRed : UiPalette.current.accent,
  ClusterTargetKind.lead2 => const Color(0xFFFFB547),
  ClusterTargetKind.vision => const Color(0xFF9FD8FF),
};

/// 中央相機畫面上的投影標記
class ClusterObjectsPainter extends CustomPainter {
  final UIState state;
  final List<List<double>> transform;
  final int _version;

  ClusterObjectsPainter({required this.state, required this.transform})
      : _version = state.version;

  static const _halfWidthM = 0.9;  // 一般小客車寬約 1.8 m
  static const _heightM = 1.5;
  static const _lengthM = 4.0;     // 地面足跡長度

  bool get _zero => transform.every((row) => row.every((v) => v == 0));

  @override
  void paint(Canvas canvas, Size size) {
    if (state.rpyCalib.isEmpty || _zero) return;
    final targets = clusterTargets(state);
    if (targets.isEmpty) return;
    final clip = (Offset.zero & size).inflate(clipMargin);
    final camH = state.calibHeight.isNotEmpty ? state.calibHeight[0] : heightInit;
    final scale = (math.min(size.width, size.height) / 360).clamp(0.6, 1.6).toDouble();

    Offset? map(double x, double y, double z) {
      final p = matvec3(transform, [x, y, z]);
      if (p[2] < 1e-6) return null; // 相機後方
      final o = Offset(p[0] / p[2], p[1] / p[2]);
      return clip.contains(o) ? o : null;
    }

    double pathZ(double d) {
      final xs = state.pathX, zs = state.pathZ;
      for (var i = 0; i < xs.length && i < zs.length; i++) {
        if (xs[i] >= d) return zs[i];
      }
      return zs.isNotEmpty ? zs.last : 0.0;
    }

    final labels = <(ClusterTarget, Rect, Color)>[];
    for (final t in targets) {
      final color = clusterTargetColor(t);
      final gz = pathZ(t.d) + camH; // 地面（相機座標 z 向下為正，同 model_renderer）
      // 地面足跡：車尾 d → 車頭 d + 4 m、左右各 0.9 m
      final fp = [
        map(t.d, t.y - _halfWidthM, gz), map(t.d, t.y + _halfWidthM, gz),
        map(t.d + _lengthM, t.y + _halfWidthM, gz), map(t.d + _lengthM, t.y - _halfWidthM, gz),
      ];
      if (fp.every((p) => p != null)) {
        final path = Path()..addPolygon([for (final p in fp) p!], true);
        canvas.drawPath(path, Paint()..color = color.withAlpha(0x38));
        canvas.drawPath(path, Paint()..color = color.withAlpha(0xA0)..style = PaintingStyle.stroke
          ..strokeWidth = 1.4 * scale);
      }
      // 車身（車尾面）：左右 ±0.9 m、地面 → 1.5 m 高
      final l = map(t.d, t.y - _halfWidthM, gz), r = map(t.d, t.y + _halfWidthM, gz);
      final top = map(t.d, t.y, gz - _heightM), bottom = map(t.d, t.y, gz);
      if (l == null || r == null || top == null || bottom == null || top.dy >= bottom.dy) continue;
      var rect = Rect.fromLTRB(math.min(l.dx, r.dx), top.dy, math.max(l.dx, r.dx), bottom.dy);
      // 太遠時框太小：最小 16 × 12
      if (rect.width < 16 * scale || rect.height < 12 * scale) {
        rect = Rect.fromCenter(center: rect.center, width: math.max(rect.width, 16 * scale),
            height: math.max(rect.height, 12 * scale));
      }
      _drawBrackets(canvas, rect, color, scale, solid: t.kind != ClusterTargetKind.vision);
      labels.add((t, rect, color));
    }
    // 標籤：L1 先放（位置固定在框上方），L2、視覺目標依序放；與已放的標籤重疊就往上讓
    labels.sort((a, b) => a.$1.kind.index.compareTo(b.$1.kind.index));
    final placed = <Rect>[];
    for (final (t, rect, color) in labels) {
      placed.add(_drawLabel(canvas, t, rect, color, scale, size, placed));
    }
  }

  void _drawBrackets(Canvas canvas, Rect rect, Color color, double scale, {required bool solid}) {
    final arm = math.max(5 * scale, math.min(rect.width, rect.height) * .28);
    final stroke = Paint()..color = color..style = PaintingStyle.stroke
      ..strokeWidth = (solid ? 2.4 : 1.8) * scale..strokeCap = StrokeCap.round;
    final glow = Paint()..color = color.withAlpha(0x55)..style = PaintingStyle.stroke
      ..strokeWidth = 5 * scale..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3);
    final p = Path()
      ..moveTo(rect.left, rect.top + arm)..lineTo(rect.left, rect.top)..lineTo(rect.left + arm, rect.top)
      ..moveTo(rect.right - arm, rect.top)..lineTo(rect.right, rect.top)..lineTo(rect.right, rect.top + arm)
      ..moveTo(rect.right, rect.bottom - arm)..lineTo(rect.right, rect.bottom)..lineTo(rect.right - arm, rect.bottom)
      ..moveTo(rect.left + arm, rect.bottom)..lineTo(rect.left, rect.bottom)..lineTo(rect.left, rect.bottom - arm);
    canvas.drawPath(p, glow);
    canvas.drawPath(p, stroke);
    if (solid) {
      canvas.drawRect(rect, Paint()..color = color.withAlpha(0x1C));
    }
  }

  Rect _drawLabel(Canvas canvas, ClusterTarget t, Rect rect, Color color, double scale, Size size,
      List<Rect> placed) {
    final dist = '${t.d.toStringAsFixed(t.d < 10 ? 1 : 0)} m';
    final String text;
    if (t.kind == ClusterTargetKind.vision) {
      text = '$dist  ${(t.prob * 100).round()}%';
    } else {
      final v = t.vLead;
      final spd = v == null ? '' : '  ${(math.max(0.0, v) * msToKph).round()}';
      text = '${t.kind == ClusterTargetKind.lead1 ? 'L1' : 'L2'}${t.radar ? '' : ' V'}  $dist$spd';
    }
    final tp = TextPainter(
      text: TextSpan(text: text, style: TextStyle(color: Colors.white, fontSize: 12.5 * scale,
          fontWeight: FontWeight.w700, height: 1.0)),
      textDirection: TextDirection.ltr)..layout();
    final w = tp.width + 10 * scale, h = tp.height + 6 * scale;
    var x = rect.center.dx - w / 2;
    var y = rect.top - h - 4 * scale;
    x = x.clamp(2.0, math.max(2.0, size.width - w - 2)).toDouble();
    y = y.clamp(2.0, math.max(2.0, size.height - h - 2)).toDouble();
    for (var i = 0; i < 4 && placed.any((r) => r.overlaps(Rect.fromLTWH(x, y, w, h).inflate(1))); i++) {
      y = math.max(2.0, y - h - 3 * scale);
    }
    final area = Rect.fromLTWH(x, y, w, h);
    final box = RRect.fromRectAndRadius(area, Radius.circular(5 * scale));
    canvas.drawRRect(box, Paint()..color = const Color(0xCC0A0F16));
    canvas.drawRRect(box, Paint()..color = color.withAlpha(0xCC)..style = PaintingStyle.stroke..strokeWidth = 1.2);
    tp.paint(canvas, Offset(x + 5 * scale, y + 3 * scale));
    return area;
  }

  @override
  bool shouldRepaint(ClusterObjectsPainter old) =>
      old._version != _version || old.transform != transform;
}

// ─────────────────────────── HUD 資料快照 ───────────────────────────

/// 畫錶時用的資料（建構時從 UIState 取一次，painter 不再讀即時狀態）
class ClusterSnapshot {
  final double speed;          // km/h
  final int? setSpeed;         // 巡航設定速度（km/h），沒設定為 null
  final String gear;           // P / R / N / D / S / L / B / -
  final UIStatus status;
  final bool experimental;
  final bool leftBlinker, rightBlinker, leftBlindspot, rightBlindspot;
  final bool blinkOn;          // 方向燈閃爍相位
  final double? leadDist;      // m
  final double steer;          // 方向盤角度（左正）
  final double accel;          // aEgo（m/s²）
  final double latAccel;       // 橫向加速度（m/s²，右正；模型路徑曲率 × v² 推算）
  final double? planAccel;     // 模型預測約 1 秒後的縱向加速度（modelV2.acceleration.x）
  final double? headway;       // 跟車時距（s）
  final double? leadVRel;      // 與前車相對速度（m/s，正 = 前車較快）
  final String personality;    // aggressive / standard / relaxed / ''
  final bool egpuSeen, egpuActive, egpuLoading, egpuPresent;
  final int? mem, cpu;
  final double? temp;
  final DateTime now;

  ClusterSnapshot.from(UIState s)
      : speed = s.displaySpeed,
        setSpeed = s.isCruiseSet ? s.setSpeed.round() : null,
        gear = clusterGear(s.gearShifter),
        status = s.status,
        experimental = s.e2eBadge,
        leftBlinker = s.leftBlinker,
        rightBlinker = s.rightBlinker,
        leftBlindspot = s.leftBlindspot,
        rightBlindspot = s.rightBlindspot,
        blinkOn = (DateTime.now().millisecondsSinceEpoch ~/ 400).isEven,
        leadDist = s.leadDistance,
        steer = s.steeringAngleDeg ?? 0.0,
        accel = s.aEgo ?? 0.0,
        latAccel = clusterLatAccel(s.vEgo, s.pathX, s.pathY),
        planAccel = s.accelerationX.length > 10 ? s.accelerationX[10]
            : s.accelerationX.isNotEmpty ? s.accelerationX.last : null,
        headway = s.leadHeadway,
        leadVRel = s.leadDistance != null ? _num(s.leadOne?['vRel']) : null,
        personality = s.personality,
        egpuSeen = s.egpuSeen,
        egpuActive = s.egpuActive,
        egpuLoading = s.egpuLoading,
        egpuPresent = s.egpuPresent,
        mem = s.memoryUsagePercent,
        cpu = s.cpuUsagePercent,
        temp = s.maxTempC,
        now = DateTime.now();

  bool get engaged => status == UIStatus.engaged;
  String get unit => 'km/h';
  String get speedText => speed.round().toString();

  /// eGPU 標籤：eGPU（大模型在 eGPU 上跑）/ 載入中 / stock（comma 本機 GPU）/ --（comma 端未更新）
  String get egpuText => !egpuSeen ? '--' : egpuActive ? 'eGPU' : egpuLoading ? tr('載入中', 'Loading') : 'stock';
  Color get egpuColor => egpuActive ? const Color(0xFF2ED47A)
      : egpuLoading ? const Color(0xFFF5A623)
      : egpuPresent ? const Color(0xFFFF8A65) // 偵測到 eGPU 但沒在用（例如大模型未編譯）
      : Colors.white;

  String get personalityText => switch (personality) {
    'aggressive' => 'aggr.',
    'standard' => 'std.',
    'relaxed' => 'relax.',
    _ => '--',
  };
  String get clock => '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
  String get steerText => '${steer >= 0 ? '+' : ''}${steer.toStringAsFixed(1)}';
  String get tempText => temp == null ? '--°C' : '${temp!.round()}°C';

  /// 縱向 / 橫向 G（加速、右轉為正）
  double get lonG => accel / 9.81;
  double get latG => latAccel / 9.81;

  /// 力道（-1 = 最大回收 / 煞車 -3 m/s²，+1 = 最大加速 2 m/s²）
  double get power => accel >= 0 ? (accel / 2.0).clamp(0.0, 1.0).toDouble()
      : (accel / 3.0).clamp(-1.0, 0.0).toDouble();
}

/// 橫向加速度（m/s²，右正）：取約 1 秒後（8–30 m）的模型路徑點，曲率 κ ≈ 2y / x²，a = v² κ。
/// opview 收不到 yawRate / 轉向比，所以用模型預測路徑推算；低速（< 3 m/s）視為 0。
double clusterLatAccel(double v, List<double> xs, List<double> ys) {
  if (!v.isFinite || v < 3) return 0.0;
  final look = (v * 1.0).clamp(8.0, 30.0).toDouble();
  for (var i = 1; i < xs.length && i < ys.length; i++) {
    if (xs[i] >= look) {
      final x = xs[i];
      if (x < 1) return 0.0;
      return (v * v * 2 * ys[i] / (x * x)).clamp(-6.0, 6.0).toDouble();
    }
  }
  return 0.0;
}

String clusterGear(String gearShifter) => switch (gearShifter) {
  'park' => 'P',
  'reverse' => 'R',
  'neutral' => 'N',
  'drive' || 'eco' || 'manumatic' => 'D',
  'sport' => 'S',
  'low' => 'L',
  'brake' => 'B',
  _ => '-',
};

// ─────────────────────────── 版面 ───────────────────────────

/// 長條螢幕（寬高比 > 2:1）：吉米 / 樣式2 的左右錶框依「高度 × 2」為基準維持原比例並貼齊兩側，
/// 中間（相機、狀態列）吃掉多出來的寬度；2:1 以內與原本相同（u = 螢幕寬）。樣式1本來就依高度決定錶的大小。
const clusterDesignAspect = 2.0;
double clusterUnit(Size size) => math.min(size.width, size.height * clusterDesignAspect);

/// 各樣式中央相機畫面的位置
Rect clusterCameraRect(LandscapeHud style, Size size) {
  final w = size.width, h = size.height, u = clusterUnit(size);
  final g = Style1Geometry(size);
  return switch (style) {
    LandscapeHud.jimmy => Rect.fromLTRB(u * .255, h * .255, w - u * .255, h - 2),
    LandscapeHud.style2 => Rect.fromLTRB(u * .31, h * .075, w - u * .31, h * .86),
    LandscapeHud.style1 => Rect.fromLTRB(g.left.dx + g.r * .85, h * .215, g.right.dx - g.r * .85, h * .845),
    LandscapeHud.style3 => Style3Geometry(size).cameraRect, // 寶石形的外接矩形（ClusterHudView 用寶石輪廓裁切）
    LandscapeHud.off => Offset.zero & size,
  };
}

/// 橫向 HUD 主元件：背景 → 相機畫面（含投影標記）→ 錶框 / 文字 → 相機區上方的提示（[overlays]）
class ClusterHudView extends StatelessWidget {
  final UIState state;
  final LandscapeHud style;
  /// 影像（augmented_road_view 的 _videoLayer()）
  final Widget video;
  final bool stale;
  final int hudEvery;
  /// 依相機區大小取得 3D → 2D 投影矩陣（augmented_road_view 的 _getTransform）
  final List<List<double>> Function(double w, double h) transformFor;
  /// 疊在相機區上的元件（警示、碰撞注意、起步提醒），參數為相機區大小；回傳的元件放在 Stack 裡
  final List<Widget> Function(Size camera) overlays;
  /// 「3D 道路畫面」開啟：中央改畫三線道 3D 模型（三種樣式都套用，v2.0.9）
  final bool laneModel;
  /// 三線道模型用的相機車種辨識目標（object_detection.dart）
  final List<CameraObject> Function()? cameraObjects;

  const ClusterHudView({super.key, required this.state, required this.style, required this.video,
    required this.stale, required this.hudEvery, required this.transformFor,
    required this.overlays, this.laneModel = false, this.cameraObjects});

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, box) {
    final size = Size(box.maxWidth, box.maxHeight);
    final cam = clusterCameraRect(style, size);
    final model = laneModel;
    final transform = model ? const <List<double>>[] : transformFor(cam.width, cam.height);
    final radius = style == LandscapeHud.style2 ? 10.0 : 14.0;
    // 樣式3：中央道路畫面裁成寶石形（gem = false 時退回圓 / 膠囊，圓角半徑 = 高度一半）
    final round = style == LandscapeHud.style3;
    // 樣式3長條螢幕：兩側尖角的長條寶石形（Style3Geometry.outline）
    final gemPath = round && Style3Geometry(size).gem ? Style3Geometry(size).outline().shift(-cam.topLeft) : null;
    final borderColor = switch (state.status) {
      UIStatus.engaged => const Color(0xFF167F40),
      UIStatus.override_ => const Color(0xFF89928D),
      UIStatus.disengaged => const Color(0xFF1E3A52),
    };
    return Stack(fit: StackFit.expand, children: [
      DecoratedBox(decoration: BoxDecoration(gradient: _background(style))),
      Positioned.fromRect(rect: cam, child: _ClipCenter(
        path: gemPath,
        radius: round ? cam.height / 2 : radius,
        child: model
          ? LaneModelView(state: state, stale: stale,
              cameraObjects: cameraObjects ?? () => const <CameraObject>[])
          : Stack(fit: StackFit.expand, children: [
              video,
              if (!stale) CustomPaint(size: cam.size,
                painter: ClusterObjectsPainter(state: state, transform: transform)),
            ]))),
      // 相機外框（openpilot 啟用狀態色）
      Positioned.fromRect(rect: cam, child: IgnorePointer(child: gemPath != null
        ? CustomPaint(painter: _PathBorderPainter(gemPath, borderColor.withAlpha(0xE0)))
        : DecoratedBox(decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(round ? cam.height / 2 : radius),
            border: Border.all(color: borderColor.withAlpha(0xE0), width: 2))))),
      IgnorePointer(child: ThrottledHud(
        version: state.version,
        every: hudEvery,
        invalidateKey: (style, size, stale, state.status, state.e2eBadge, state.gearShifter,
          state.leftBlinker, state.rightBlinker,
          state.egpuActive, state.egpuLoading, state.egpuSeen),
        builder: () => CustomPaint(size: size, painter: switch (style) {
          LandscapeHud.style2 => Style2HudPainter(ClusterSnapshot.from(state), stale: stale),
          LandscapeHud.style1 => Style1HudPainter(ClusterSnapshot.from(state), stale: stale),
          LandscapeHud.style3 => Style3HudPainter(ClusterSnapshot.from(state), state: state,
              camera: cameraObjects?.call() ?? const <CameraObject>[], stale: stale),
          _ => JimmyHudPainter(ClusterSnapshot.from(state), stale: stale),
        }))),
      Positioned.fromRect(rect: cam, child: Stack(fit: StackFit.expand, children: overlays(cam.size))),
    ]);
  });

  static Gradient _background(LandscapeHud style) => switch (style) {
    LandscapeHud.style2 => const LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter,
        colors: [Color(0xFF000000), Color(0xFF05070B)]),
    LandscapeHud.style3 => const RadialGradient(center: Alignment(0, -.1), radius: 1.2,
        colors: [Color(0xFF14161B), Color(0xFF050608)]),
    LandscapeHud.style1 => const LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter,
        colors: [Color(0xFF060A12), Color(0xFF0B1424), Color(0xFF05080E)], stops: [0, .55, 1]),
    _ => const RadialGradient(center: Alignment(0, -.2), radius: 1.1,
        colors: [Color(0xFF111B2B), Color(0xFF070B12)]),
  };
}

// ─────────────────────────── 共用繪圖 ───────────────────────────

const _grayIcon = Color(0xFF8A93A0);
const _engagedGreen = Color(0xFF2ED47A);
const _blindOrange = Color(0xFFF5A623);
const _expAmber = Color(0xFFFFC542);
const _blinkGreen = Color(0xFF3DDC84);

void _text(Canvas c, String text, Offset anchor, double size, Color color, {
  FontWeight weight = FontWeight.w700, Alignment align = Alignment.center, double letterSpacing = 0,
  bool italic = false, List<Shadow>? shadows}) {
  final tp = TextPainter(
    text: TextSpan(text: text, style: TextStyle(fontSize: size, color: color, fontWeight: weight,
      letterSpacing: letterSpacing, height: 1.0, shadows: shadows,
      fontStyle: italic ? FontStyle.italic : FontStyle.normal)),
    textDirection: TextDirection.ltr)..layout();
  tp.paint(c, Offset(anchor.dx - tp.width * (align.x + 1) / 2, anchor.dy - tp.height * (align.y + 1) / 2));
}

void _icon(Canvas c, IconData icon, Offset center, double size, Color color) {
  final tp = TextPainter(
    text: TextSpan(text: String.fromCharCode(icon.codePoint), style: TextStyle(fontSize: size, color: color,
      fontFamily: icon.fontFamily, package: icon.fontPackage, height: 1.0)),
    textDirection: TextDirection.ltr)..layout();
  tp.paint(c, center - Offset(tp.width / 2, tp.height / 2));
}

/// 方向盤圖示（依角度旋轉；openpilot 角度左正 → 畫面逆時針）
void _wheel(Canvas c, Offset center, double r, double angleDeg, Color color) {
  c.save();
  c.translate(center.dx, center.dy);
  c.rotate(-angleDeg * math.pi / 180);
  final ring = Paint()..color = color..style = PaintingStyle.stroke..strokeWidth = r * .24;
  c.drawCircle(Offset.zero, r * .86, ring);
  c.drawCircle(Offset.zero, r * .26, Paint()..color = color);
  final spoke = Paint()..color = color..strokeWidth = r * .22..strokeCap = StrokeCap.round;
  c.drawLine(Offset(-r * .2, 0), Offset(-r * .78, -r * .08), spoke);
  c.drawLine(Offset(r * .2, 0), Offset(r * .78, -r * .08), spoke);
  c.drawLine(Offset(0, r * .2), Offset(0, r * .76), spoke);
  c.restore();
}

/// 方向燈箭頭（實心三角＋短桿）
void _blinker(Canvas c, Offset center, double size, bool left, bool on) {
  final color = on ? _blinkGreen : const Color(0x33FFFFFF);
  final s = left ? -1.0 : 1.0;
  final p = Path()
    ..moveTo(center.dx + s * size * .5, center.dy)
    ..lineTo(center.dx, center.dy - size * .45)
    ..lineTo(center.dx, center.dy - size * .18)
    ..lineTo(center.dx - s * size * .45, center.dy - size * .18)
    ..lineTo(center.dx - s * size * .45, center.dy + size * .18)
    ..lineTo(center.dx, center.dy + size * .18)
    ..lineTo(center.dx, center.dy + size * .45)
    ..close();
  if (on) c.drawPath(p, Paint()..color = color.withAlpha(0x66)..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4));
  c.drawPath(p, Paint()..color = color);
}

/// 小標籤（圓角框＋文字）
void _badge(Canvas c, String text, Offset center, double h, Color color, {bool filled = false}) {
  final tp = TextPainter(
    text: TextSpan(text: text, style: TextStyle(fontSize: h * .58, height: 1.0, fontWeight: FontWeight.w800,
      color: filled ? Colors.black : color)),
    textDirection: TextDirection.ltr)..layout();
  final rect = Rect.fromCenter(center: center, width: tp.width + h * .6, height: h);
  final rr = RRect.fromRectAndRadius(rect, Radius.circular(h * .22));
  if (filled) {
    c.drawRRect(rr, Paint()..color = color);
  } else {
    c.drawRRect(rr, Paint()..color = color..style = PaintingStyle.stroke..strokeWidth = math.max(1.2, h * .07));
  }
  tp.paint(c, center - Offset(tp.width / 2, tp.height / 2));
}

/// G 力球：圓心 = 0 g，外圈 = [maxG]；點的位置 = (橫向, 縱向)（右轉往右、加速往上）
void _gBall(Canvas c, Offset center, double r, double latG, double lonG, Color color, {double maxG = .5}) {
  c.drawCircle(center, r, Paint()..color = const Color(0x55FFFFFF)..style = PaintingStyle.stroke..strokeWidth = 1);
  c.drawCircle(center, r * .5, Paint()..color = const Color(0x33FFFFFF)..style = PaintingStyle.stroke..strokeWidth = 1);
  final cross = Paint()..color = const Color(0x33FFFFFF)..strokeWidth = 1;
  c.drawLine(center - Offset(r, 0), center + Offset(r, 0), cross);
  c.drawLine(center - Offset(0, r), center + Offset(0, r), cross);
  final dx = (latG / maxG).clamp(-1.0, 1.0).toDouble() * r;
  final dy = -(lonG / maxG).clamp(-1.0, 1.0).toDouble() * r;
  final p = center + Offset(dx, dy);
  c.drawCircle(p, r * .17, Paint()..color = color.withAlpha(0x66)..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4));
  c.drawCircle(p, r * .11, Paint()..color = color);
}

/// 縱向 G 分段條（樣式2 G-FORCE）：上半加速（黃 → 橘）、下半減速（藍），[value] -1..1
void _segBar(Canvas c, Rect rect, double value, {int segments = 7}) {
  final mid = rect.center.dy;
  final segH = rect.height / 2 / segments;
  for (var i = 0; i < segments; i++) {
    final f = (i + 1) / segments;
    final upOn = value > 0 && value * segments >= i + .5;
    final downOn = value < 0 && -value * segments >= i + .5;
    c.drawRect(Rect.fromLTWH(rect.left, mid - segH * (i + 1) + 1, rect.width, segH - 2),
        Paint()..color = upOn ? Color.lerp(const Color(0xFFFFD84A), const Color(0xFFFF7A1A), f)! : const Color(0x22FFFFFF));
    c.drawRect(Rect.fromLTWH(rect.left, mid + segH * i + 1, rect.width, segH - 2),
        Paint()..color = downOn ? const Color(0xFF3DB2FF) : const Color(0x22FFFFFF));
  }
  c.drawLine(Offset(rect.left - 3, mid), Offset(rect.right + 3, mid), Paint()..color = const Color(0x99FFFFFF)..strokeWidth = 1);
}

/// 水平小錶（樣式1錶內的油量 / 水溫錶樣式）：從 [zero] 填到 [frac]（0..1），[marker] 為綠色三角標記
void _miniBar(Canvas c, Offset left, double width, double frac, Color color,
    {double zero = 0, double? marker, List<double> ticks = const [0, .5, 1]}) {
  final h = math.max(2.0, width * .045);
  final track = Rect.fromLTWH(left.dx, left.dy - h / 2, width, h);
  c.drawRRect(RRect.fromRectAndRadius(track, Radius.circular(h / 2)), Paint()..color = const Color(0x33FFFFFF));
  final z = zero.clamp(0.0, 1.0).toDouble(), f = frac.clamp(0.0, 1.0).toDouble();
  final a = left.dx + width * math.min(z, f), b = left.dx + width * math.max(z, f);
  if (b - a > .5) {
    c.drawRRect(RRect.fromRectAndRadius(Rect.fromLTRB(a, track.top, b, track.bottom), Radius.circular(h / 2)),
        Paint()..color = color);
  }
  for (final t in ticks) {
    final x = left.dx + width * t;
    c.drawLine(Offset(x, track.top - h), Offset(x, track.bottom + h), Paint()..color = const Color(0x88FFFFFF)..strokeWidth = 1);
  }
  if (marker != null) {
    final mx = left.dx + width * marker.clamp(0.0, 1.0).toDouble();
    final tri = Path()
      ..moveTo(mx, track.top - 1)
      ..lineTo(mx - h * 1.6, track.top - h * 2.8)
      ..lineTo(mx + h * 1.6, track.top - h * 2.8)
      ..close();
    c.drawPath(tri, Paint()..color = _engagedGreen);
  }
}

/// 裝置狀態門檻色：未達 [warn] 用主題色，≥ warn 琥珀、≥ [crit] 紅
Color _levelColor(double v, double warn, double crit, Color normal) =>
    v >= crit ? const Color(0xFFFF4D5E) : v >= warn ? const Color(0xFFFFB547) : normal;

/// 細長狀態條：圓角軌道 + 漸層填色 + 端點光點
void _statBar(Canvas c, Rect track, double frac, Color color) {
  final r = Radius.circular(track.height / 2);
  c.drawRRect(RRect.fromRectAndRadius(track, r), Paint()..color = const Color(0x1FFFFFFF));
  final f = frac.clamp(0.0, 1.0).toDouble();
  if (f <= 0) return;
  final fill = Rect.fromLTWH(track.left, track.top, math.max(track.height, track.width * f), track.height);
  c.drawRRect(RRect.fromRectAndRadius(fill, r), Paint()..shader = LinearGradient(
      colors: [color.withAlpha(0x55), color]).createShader(fill));
  final tip = Offset(fill.right - track.height / 2, track.center.dy);
  c.drawCircle(tip, track.height * 1.3, Paint()..color = color.withAlpha(0x66)
    ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3));
  c.drawCircle(tip, track.height * .55, Paint()..color = Colors.white);
}

/// 樣式2 右錶上方的「OP 裝置狀態」卡：玻璃質感底、標題列（OP DEVICE ＋ eGPU / stock 膠囊）、
/// MEM / CPU / TEMP 三條狀態條（MEM、CPU ≥ 75% 琥珀、≥ 90% 紅；TEMP 30–100 °C，≥ 70 琥珀、≥ 85 紅）
void _deviceCard(Canvas c, Rect box, ClusterSnapshot s, Color theme, {required bool stale}) {
  final rr = RRect.fromRectAndRadius(box, Radius.circular(box.height * .1));
  c.drawRRect(rr, Paint()..shader = const LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter,
      colors: [Color(0x26FFFFFF), Color(0x0AFFFFFF)]).createShader(box));
  c.drawRRect(rr, Paint()..color = theme.withAlpha(0x55)..style = PaintingStyle.stroke..strokeWidth = 1);
  // 上緣高光
  c.drawLine(Offset(box.left + box.width * .12, box.top + .5), Offset(box.right - box.width * .12, box.top + .5),
      Paint()..color = const Color(0x55FFFFFF)..strokeWidth = 1);

  final pad = box.width * .07;
  final rowH = box.height / 4.2;
  final label = rowH * .42, value = rowH * .52;
  // 標題列：狀態點 + OP DEVICE ＋ 右側 GPU 膠囊
  final ty = box.top + rowH * .62;
  final dot = !stale ? theme : const Color(0xFF6A7380);
  c.drawCircle(Offset(box.left + pad + label * .3, ty), label * .26, Paint()..color = dot.withAlpha(0x66)
    ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3));
  c.drawCircle(Offset(box.left + pad + label * .3, ty), label * .17, Paint()..color = dot);
  _text(c, 'OP DEVICE', Offset(box.left + pad + label * .8, ty), label, const Color(0xDDFFFFFF),
      align: Alignment.centerLeft, weight: FontWeight.w800, letterSpacing: 1.2);
  _badge(c, s.egpuText, Offset(box.right - pad - label * 1.6, ty), label * 1.45, s.egpuColor, filled: s.egpuActive);
  c.drawLine(Offset(box.left + pad, box.top + rowH * 1.15), Offset(box.right - pad, box.top + rowH * 1.15),
      Paint()..shader = LinearGradient(colors: [theme.withAlpha(0), theme.withAlpha(0x88), theme.withAlpha(0)])
          .createShader(Rect.fromLTWH(box.left, 0, box.width, 1))..strokeWidth = 1);

  final rows = <(String, String, double, Color)>[
    ('MEM', s.mem == null ? '--' : '${s.mem}%', (s.mem ?? 0) / 100,
        _levelColor((s.mem ?? 0).toDouble(), 75, 90, theme)),
    ('CPU', s.cpu == null ? '--' : '${s.cpu}%', (s.cpu ?? 0) / 100,
        _levelColor((s.cpu ?? 0).toDouble(), 75, 90, theme)),
    ('TEMP', s.temp == null ? '--' : '${s.temp!.round()}°', ((s.temp ?? 30) - 30) / 70,
        _levelColor(s.temp ?? 0, 70, 85, theme)),
  ];
  final labelW = label * 3.5, valueW = value * 2.4;
  for (var i = 0; i < rows.length; i++) {
    final (name, text, frac, color) = rows[i];
    final y = box.top + rowH * (1.75 + i * .9);
    _text(c, name, Offset(box.left + pad, y), label, const Color(0x99FFFFFF),
        align: Alignment.centerLeft, weight: FontWeight.w700, letterSpacing: .8);
    _statBar(c, Rect.fromLTRB(box.left + pad + labelW, y - rowH * .07, box.right - pad - valueW, y + rowH * .07),
        stale || text == '--' ? 0.0 : frac, color);
    _text(c, stale ? '--' : text, Offset(box.right - pad, y), value, Colors.white,
        align: Alignment.centerRight, weight: FontWeight.w800);
  }
}

/// 樣式2 外框下角的小錶（原車為油量 / 機油溫度）：上半圓弧，[frac] 0..1
void _cornerGauge(Canvas c, Offset center, double r, double frac, Color color, IconData icon, String value) {
  final rect = Rect.fromCircle(center: center, radius: r);
  c.drawArc(rect, math.pi, math.pi, false,
      Paint()..color = const Color(0x33FFFFFF)..style = PaintingStyle.stroke..strokeWidth = r * .18);
  final f = frac.clamp(0.0, 1.0).toDouble();
  if (f > 0) {
    c.drawArc(rect, math.pi, math.pi * f, false, Paint()..color = color.withAlpha(0x88)..style = PaintingStyle.stroke
      ..strokeWidth = r * .32..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4));
    c.drawArc(rect, math.pi, math.pi * f, false, Paint()..color = color..style = PaintingStyle.stroke..strokeWidth = r * .18);
  }
  _icon(c, icon, center - Offset(0, r * .55), r * .42, const Color(0xCCFFFFFF));
  _text(c, value, center - Offset(0, r * .17), r * .3, Colors.white);
}

/// 樣式2 下方扭力條：左紅（加速）、右藍（減速 / 回收），斜切分段；[power] -1..1
void _powerStrip(Canvas c, double cx, double y, double half, double h, double power, {int n = 12}) {
  final segW = half / n, sk = h * .6;
  for (var i = 0; i < n; i++) {
    for (final side in const [-1.0, 1.0]) {
      final x0 = cx + side * (segW * i + 2), x1 = cx + side * (segW * (i + 1) - 1);
      final on = side < 0 ? power > 0 && power * n >= i + .5 : power < 0 && -power * n >= i + .5;
      final col = on ? (side < 0 ? const Color(0xFFFF2D55) : const Color(0xFF3DB2FF)) : const Color(0x22FFFFFF);
      final l = math.min(x0, x1), r = math.max(x0, x1);
      final p = Path()..moveTo(l, y + h / 2)..lineTo(r, y + h / 2)..lineTo(r + sk, y - h / 2)..lineTo(l + sk, y - h / 2)..close();
      c.drawPath(p, Paint()..color = col);
    }
  }
}

/// 樣式1 跟車距離格：時距 ≥ 2.2 s 四格、≥ 1.6 三格、≥ 1.1 兩格，其餘一格；沒有前車全暗
void _gapBars(Canvas c, Offset center, double w, double h, double? headway, Color color) {
  final lit = headway == null ? 0 : headway >= 2.2 ? 4 : headway >= 1.6 ? 3 : headway >= 1.1 ? 2 : 1;
  for (var i = 0; i < 4; i++) {
    final rect = Rect.fromCenter(center: center + Offset(0, (1.5 - i) * h * 1.7), width: w * (.55 + i * .15), height: h);
    c.drawRRect(RRect.fromRectAndRadius(rect, Radius.circular(h / 2)), Paint()..color = i < lit ? color : const Color(0x33FFFFFF));
  }
}

/// 資料中斷 / 未連線時的錶面文字
const _staleText = '--';

// ─────────────────────────── 吉米 ───────────────────────────

/// 吉米：左 SPEED、右 GEAR 兩塊斜切面板（銀色倒角邊），上方一排狀態圖示（巡航 / 前車 / 方向盤 / 個性 / GPU）
class JimmyHudPainter extends CustomPainter {
  final ClusterSnapshot s;
  final bool stale;
  JimmyHudPainter(this.s, {required this.stale});

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    final u = clusterUnit(size);
    double xl(double f) => u * f;              // 左錶框（貼齊左緣）
    double xr(double f) => w - u * (1 - f);    // 右錶框（貼齊右緣）
    double xc(double f) => w / 2 + (f - .5) * u; // 中央
    final hh = h * .11; // 標題列高
    _panel(canvas, size, left: true, top: hh);
    _panel(canvas, size, left: false, top: hh);

    final label = h * .055;
    _text(canvas, 'SPEED', Offset(xl(.012), hh * .55), label, const Color(0xFF7D8796),
        align: Alignment.centerLeft, weight: FontWeight.w600, letterSpacing: 1);
    _text(canvas, 'GEAR', Offset(w - 66, hh * .55), label, const Color(0xFF7D8796),
        align: Alignment.centerRight, weight: FontWeight.w600, letterSpacing: 1);

    // MEM / CPU（左面板上方）、TEMP（右面板上方）
    final small = h * .045;
    const statColor = Color(0xFFC9D2DE);
    _text(canvas, 'MEM ${s.mem == null ? '--' : '${s.mem}%'}', Offset(xl(.19), hh + h * .05), small, statColor,
        align: Alignment.centerRight, weight: FontWeight.w800);
    _text(canvas, 'CPU ${s.cpu == null ? '--' : '${s.cpu}%'}', Offset(xl(.19), hh + h * .105), small, statColor,
        align: Alignment.centerRight, weight: FontWeight.w800);
    _text(canvas, 'TEMP ${s.temp == null ? '--' : '${s.temp!.round()}C'}', Offset(xr(.81), hh + h * .05), small,
        statColor, align: Alignment.centerLeft, weight: FontWeight.w800);

    // 車速 / 擋位
    final big = h * .30;
    final glow = [const Shadow(color: Color(0x66FFFFFF), blurRadius: 10)];
    _text(canvas, stale ? _staleText : s.speedText, Offset(xl(.115), h * .54), big, Colors.white,
        weight: FontWeight.w900, shadows: glow);
    _text(canvas, s.unit, Offset(xl(.115), h * .78), h * .05, const Color(0xFF9AA4B2), weight: FontWeight.w600);
    _text(canvas, stale ? _staleText : s.gear, Offset(xr(.885), h * .54), big,
        s.gear == 'P' ? const Color(0xFFFF6B5E) : Colors.white, weight: FontWeight.w900, shadows: glow);

    // 上方狀態列
    final rowY = h * .075, valY = h * .17;
    final iconSize = h * .085, valSize = h * .05;
    final active = !stale && s.engaged;
    final color = stale ? _grayIcon : active ? _engagedGreen : _grayIcon;
    final xs = [xc(.37), xc(.435), xc(.5), xc(.565), xc(.63)];
    _icon(canvas, Icons.speed, Offset(xs[0], rowY), iconSize, color);
    _text(canvas, s.setSpeed?.toString() ?? '--', Offset(xs[0], valY), valSize, color);
    _icon(canvas, Icons.add_road, Offset(xs[1], rowY), iconSize, color);
    _text(canvas, s.leadDist != null ? s.leadDist!.round().toString() : active ? 'na.' : '--',
        Offset(xs[1], valY), valSize, color);
    _wheel(canvas, Offset(xs[2], rowY), iconSize * .48, stale ? 0.0 : s.steer, color);
    _text(canvas, stale ? '--' : s.steerText, Offset(xs[2], valY), valSize, color);
    _icon(canvas, Icons.blur_circular, Offset(xs[3], rowY), iconSize, color);
    _text(canvas, s.personalityText, Offset(xs[3], valY), valSize, color);
    _gpuChip(canvas, Offset(xs[4], rowY), iconSize, s.egpuActive ? s.egpuColor : const Color(0xFFDDE3EA));
    _text(canvas, s.egpuText, Offset(xs[4], valY), valSize, s.egpuColor);

    // 方向燈（狀態列兩側）
    _blinker(canvas, Offset(xc(.30), rowY + h * .04), h * .075, true, s.leftBlinker && s.blinkOn);
    _blinker(canvas, Offset(xc(.70), rowY + h * .04), h * .075, false, s.rightBlinker && s.blinkOn);

    // 實驗模式
    if (s.experimental && !stale) {
      _text(canvas, 'E2E MODE', Offset(xc(.5), h * .225), h * .04, _expAmber, letterSpacing: 1.5);
    }
  }

  /// GIF 的 GPU 晶片圖示：圓角框內 "GPU" 加底線
  void _gpuChip(Canvas c, Offset center, double size, Color color) {
    final rect = Rect.fromCenter(center: center, width: size * 1.05, height: size * .78);
    c.drawRRect(RRect.fromRectAndRadius(rect, Radius.circular(size * .12)), Paint()..color = color.withAlpha(0x2A));
    c.drawRRect(RRect.fromRectAndRadius(rect, Radius.circular(size * .12)),
        Paint()..color = color..style = PaintingStyle.stroke..strokeWidth = size * .07);
    _text(c, 'GPU', center - Offset(0, size * .04), size * .38, color, weight: FontWeight.w900);
    c.drawLine(Offset(rect.left + size * .22, rect.bottom - size * .12), Offset(rect.right - size * .22, rect.bottom - size * .12),
        Paint()..color = color..strokeWidth = size * .06);
  }

  /// 斜切面板：外側貼齊畫面邊緣，內側為 V 形尖角（銀色倒角邊＋淡光暈）
  void _panel(Canvas c, Size size, {required bool left, required double top}) {
    final w = size.width, h = size.height;
    final u = clusterUnit(size);
    double x(double f) => left ? u * f : w - u * f;
    final edge = [Offset(x(.215), top), Offset(x(.275), h * .56), Offset(x(.215), h - 2)];
    final body = Path()
      ..moveTo(x(0), top)
      ..lineTo(edge[0].dx, edge[0].dy)
      ..lineTo(edge[1].dx, edge[1].dy)
      ..lineTo(edge[2].dx, edge[2].dy)
      ..lineTo(x(0), h - 2)
      ..close();
    c.drawPath(body, Paint()..shader = const LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter,
        colors: [Color(0xFF1B2433), Color(0xFF0D131C), Color(0xFF151D29)], stops: [0, .6, 1])
        .createShader(Rect.fromLTWH(0, top, w, h - top)));
    // 上緣斜線（標題分隔）
    c.drawLine(Offset(x(0), top), edge[0], Paint()..color = const Color(0x553A4658)..strokeWidth = 1.2);
    final rim = Path()..moveTo(edge[0].dx, edge[0].dy)..lineTo(edge[1].dx, edge[1].dy)..lineTo(edge[2].dx, edge[2].dy);
    c.drawPath(rim, Paint()..color = const Color(0x5590A8C8)..style = PaintingStyle.stroke..strokeWidth = 9
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 7));
    c.drawPath(rim, Paint()..style = PaintingStyle.stroke..strokeWidth = 3.2..strokeJoin = StrokeJoin.round
      ..shader = const LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter,
          colors: [Color(0x22FFFFFF), Color(0xFFEFF4FA), Color(0x22FFFFFF)])
          .createShader(Rect.fromLTRB(0, top, w, h)));
    // 內側暗邊（倒角立體感）
    final inner = Path()
      ..moveTo(edge[0].dx + (left ? -6 : 6), edge[0].dy + 4)
      ..lineTo(edge[1].dx + (left ? -7 : 7), edge[1].dy)
      ..lineTo(edge[2].dx + (left ? -6 : 6), edge[2].dy - 4);
    c.drawPath(inner, Paint()..color = const Color(0x66000000)..style = PaintingStyle.stroke..strokeWidth = 4);
  }

  @override
  bool shouldRepaint(JimmyHudPainter old) => true;
}

// ─────────────────────────── 樣式2 ───────────────────────────

/// 樣式2：左右六角錶框，左車速刻度沿外框（0–330），右力道（加速 / 回收）。
/// 主題色：openpilot 啟用 = 藍；實驗模式啟用 = 紅；未啟用 = 白；介入 = 灰。
class Style2HudPainter extends CustomPainter {
  final ClusterSnapshot s;
  final bool stale;
  Style2HudPainter(this.s, {required this.stale});

  static const _marks = [0, 20, 60, 100, 140, 180, 220, 330];
  static const _fracs = [0.0, .17, .31, .45, .59, .72, .85, 1.0];
  static const _powerMarks = ['0', '25', '50', '75', '100'];

  Color get _theme => stale ? const Color(0xFF6A7380)
      : s.status == UIStatus.override_ ? const Color(0xFFB0B8C0)
      : s.engaged ? (s.experimental ? const Color(0xFFFF2D55) : const Color(0xFF3D8BFF))
      : const Color(0xFFD8DEE6);

  static double speedFrac(double v) {
    if (v <= 0) return 0;
    for (var i = 1; i < _marks.length; i++) {
      if (v <= _marks[i]) {
        final t = (v - _marks[i - 1]) / (_marks[i] - _marks[i - 1]);
        return _fracs[i - 1] + (_fracs[i] - _fracs[i - 1]) * t;
      }
    }
    return 1.0;
  }

  /// 外框（0 端在下方內側，往外、往上繞到頂端內側）；右錶為鏡像
  Path _outline(Size size, bool left) {
    final w = size.width, h = size.height;
    final u = clusterUnit(size);
    double x(double f) => left ? u * f : w - u * f;
    return Path()
      ..moveTo(x(.255), h * .84)
      ..lineTo(x(.085), h * .84)
      ..quadraticBezierTo(x(.06), h * .84, x(.052), h * .80)
      ..lineTo(x(.018), h * .56)
      ..lineTo(x(.055), h * .23)
      ..quadraticBezierTo(x(.062), h * .18, x(.10), h * .165)
      ..lineTo(x(.27), h * .07);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    final u = clusterUnit(size);
    double xl(double f) => u * f;              // 左錶框（貼齊左緣）
    double xr(double f) => w - u * (1 - f);    // 右錶框（貼齊右緣）
    double xc(double f) => w / 2 + (f - .5) * u; // 中央
    final theme = _theme;
    final speed = stale ? 0.0 : s.speed;
    final power = stale ? 0.0 : s.power;

    for (final left in [true, false]) {
      final path = _outline(size, left);
      final metric = path.computeMetrics().first;
      final len = metric.length;
      // 錶面（框內淡色漸層）
      final face = Path.from(path)..close();
      canvas.drawPath(face, Paint()..shader = LinearGradient(begin: Alignment.bottomCenter, end: Alignment.topCenter,
          colors: [theme.withAlpha(0x40), const Color(0x10FFFFFF), const Color(0x00000000)], stops: const [0, .5, 1])
          .createShader(Rect.fromLTWH(0, 0, w, h)));
      // 外框光暈 + 白線
      canvas.drawPath(path, Paint()..color = theme.withAlpha(0x99)..style = PaintingStyle.stroke..strokeWidth = 8
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 7));
      canvas.drawPath(path, Paint()..color = const Color(0xE6FFFFFF)..style = PaintingStyle.stroke..strokeWidth = 2.2
        ..strokeJoin = StrokeJoin.round);
      // 進度（左：車速；右：力道，回收時改藍色）
      final frac = left ? speedFrac(speed) : power.abs();
      final fillColor = left ? theme : power < 0 ? const Color(0xFF3DB2FF) : theme;
      if (frac > 0.002) {
        final seg = metric.extractPath(0, len * frac);
        canvas.drawPath(seg, Paint()..color = fillColor.withAlpha(0xAA)..style = PaintingStyle.stroke..strokeWidth = 12
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6));
        canvas.drawPath(seg, Paint()..color = fillColor..style = PaintingStyle.stroke..strokeWidth = 5
          ..strokeCap = StrokeCap.round);
      }
      // 刻度與數字（往框內）
      final labels = left ? [for (final m in _marks) '$m'] : _powerMarks;
      final fracs = left ? _fracs : const [0.0, .25, .5, .75, 1.0];
      for (var i = 0; i < labels.length; i++) {
        final tan = metric.getTangentForOffset(len * fracs[i]);
        if (tan == null) continue;
        final v = tan.vector;
        final n = left ? Offset(-v.dy, v.dx) : Offset(v.dy, -v.dx); // 指向框內
        final p = tan.position;
        canvas.drawLine(p, p + n * 9, Paint()..color = Colors.white..strokeWidth = 2);
        _text(canvas, labels[i], p + n * (h * .075), h * .05, Colors.white, weight: FontWeight.w700);
      }
      // 小刻度
      for (var f = 0.0; f <= 1.0001; f += .05) {
        final tan = metric.getTangentForOffset(len * f);
        if (tan == null) continue;
        final v = tan.vector;
        final n = left ? Offset(-v.dy, v.dx) : Offset(v.dy, -v.dx);
        canvas.drawLine(tan.position, tan.position + n * 4, Paint()..color = const Color(0x99FFFFFF)..strokeWidth = 1);
      }
    }

    // 左：數位車速 + 底線 + 巡航
    final digit = h * .17;
    _text(canvas, stale ? _staleText : s.speedText, Offset(xl(.225), h * .50), digit, Colors.white,
        align: Alignment.centerRight, weight: FontWeight.w800);
    _text(canvas, s.unit, Offset(xl(.232), h * .535), h * .045, Colors.white, align: Alignment.centerLeft,
        weight: FontWeight.w500);
    canvas.drawLine(Offset(xl(.09), h * .595), Offset(xl(.285), h * .595), Paint()..color = const Color(0xCCFFFFFF)..strokeWidth = 1.5);
    final accColor = !stale && s.engaged ? _engagedGreen : _grayIcon;
    _wheel(canvas, Offset(xl(.12), h * .675), h * .032, 0.0, accColor);
    _text(canvas, s.setSpeed == null ? 'SET --' : 'SET ${s.setSpeed} ${s.unit}', Offset(xl(.145), h * .675),
        h * .045, accColor, align: Alignment.centerLeft);

    // 左錶內上方：G-FORCE（縱向分段條 + G 力球；原車為 G 值條）
    _segBar(canvas, Rect.fromLTWH(xl(.128), h * .235, u * .012, h * .165), stale ? 0.0 : s.lonG / .3);
    _gBall(canvas, Offset(xl(.215), h * .32), h * .07, stale ? 0.0 : s.latG, stale ? 0.0 : s.lonG, theme);

    // 右錶內上方：OP 裝置狀態卡（原車為胎壓圖）
    _deviceCard(canvas, Rect.fromLTRB(xr(.715), h * .182, xr(.872), h * .392), s, theme, stale: stale);

    // 右：擋位 + 底線 + 前車 / 時距 / 個性
    _text(canvas, stale ? _staleText : s.gear, Offset(xr(.80), h * .50), digit,
        s.gear == 'P' ? const Color(0xFFFF6B5E) : Colors.white, weight: FontWeight.w800);
    _text(canvas, s.personalityText, Offset(xr(.865), h * .535), h * .04, const Color(0xCCFFFFFF),
        align: Alignment.centerLeft);
    canvas.drawLine(Offset(xr(.715), h * .595), Offset(xr(.91), h * .595), Paint()..color = const Color(0xCCFFFFFF)..strokeWidth = 1.5);
    final leadColor = s.leadDist != null && !stale ? _engagedGreen : _grayIcon;
    _icon(canvas, Icons.directions_car, Offset(xr(.75), h * .675), h * .06, leadColor);
    _text(canvas, s.leadDist == null || stale ? '-- m' : '${s.leadDist!.round()} m', Offset(xr(.775), h * .675),
        h * .045, leadColor, align: Alignment.centerLeft);
    _text(canvas, power < -0.02 ? 'CHARGE' : 'POWER', Offset(xr(.80), h * .75), h * .035,
        power < -0.02 ? const Color(0xFF3DB2FF) : const Color(0xAAFFFFFF), letterSpacing: 2);
    _text(canvas, s.headway == null || stale ? '' : '${s.headway!.toStringAsFixed(1)} s', Offset(xr(.91), h * .675),
        h * .04, leadColor, align: Alignment.centerRight);

    // 下方狀態列
    final by = h * .93;
    _powerStrip(canvas, xc(.5), h * .878, u * .2, h * .022, stale ? 0.0 : s.power);
    _text(canvas, s.clock, Offset(xc(.27), by), h * .05, Colors.white, align: Alignment.centerLeft, weight: FontWeight.w600);
    _blinker(canvas, Offset(xc(.385), by), h * .06, true, s.leftBlinker && s.blinkOn);
    if (s.experimental && !stale) {
      _badge(canvas, 'E2E', Offset(xc(.455), by), h * .058, _expAmber);
    }
    _badge(canvas, s.egpuText, Offset(xc(.53), by), h * .058, s.egpuColor, filled: s.egpuActive);
    _blinker(canvas, Offset(xc(.60), by), h * .06, false, s.rightBlinker && s.blinkOn);
    _text(canvas, s.tempText, Offset(xc(.70), by), h * .05, Colors.white, align: Alignment.centerRight,
        weight: FontWeight.w600);
    // 外框下角小錶（原車油量 / 機油溫度）：左 comma 溫度（40–100 °C）、右 CPU 負載
    // 盲點改由畫面邊緣光暈（BlindspotGlow）顯示
    final t = s.temp;
    _cornerGauge(canvas, Offset(xl(.055), h * .985), h * .085, t == null ? 0.0 : (t - 40) / 60,
        t != null && t >= 80 ? const Color(0xFFFF3B4E) : const Color(0xFFFF6B7A), Icons.thermostat,
        t == null ? '--' : '${t.round()}');
    final cpu = s.cpu;
    _cornerGauge(canvas, Offset(xr(.945), h * .985), h * .085, cpu == null ? 0.0 : cpu / 100,
        const Color(0xFFFF6B7A), Icons.memory, cpu == null ? '--' : '$cpu');
  }

  @override
  bool shouldRepaint(Style2HudPainter old) => true;
}

// ─────────────────────────── 樣式1 ───────────────────────────

/// 樣式1雙圓錶的幾何（相機區位置也依此計算）
class Style1Geometry {
  final double r;
  final Offset left, right;
  factory Style1Geometry(Size size) {
    final r = math.min(size.height * .44, size.width * .155);
    final margin = size.width * .012;
    return Style1Geometry._(r, Offset(margin + r, size.height * .5), Offset(size.width - margin - r, size.height * .5));
  }
  const Style1Geometry._(this.r, this.left, this.right);
}

/// 樣式1：左車速錶（0–260 km/h、紅色指針與尾光、綠色巡航設定標記），右力道錶（CHARGE / 0–100%）、
/// 擋位橫列；中央上方資訊框（巡航 / 車速 / 前車），下方狀態列（HOLD / eGPU / OP / 溫度）。
class Style1HudPainter extends CustomPainter {
  final ClusterSnapshot s;
  final bool stale;
  Style1HudPainter(this.s, {required this.stale});

  static const _start = 135.0, _sweep = 270.0; // 度（0 = 右、順時針）
  static const _needle = Color(0xFFFF2B3A);
  static const _style1Blue = Color(0xFF2E8BFF);

  static double _rad(double deg) => deg * math.pi / 180;
  static Offset _polar(Offset c, double r, double deg) =>
      c + Offset(math.cos(_rad(deg)), math.sin(_rad(deg))) * r;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    final g = Style1Geometry(size);
    const maxSpeed = 260.0;
    final speed = stale ? 0.0 : s.speed.clamp(0.0, maxSpeed).toDouble();

    // ── 左：車速錶 ──
    _dialFace(canvas, g.left, g.r);
    const step = 20;
    const labelEvery = 40;
    for (var v = 0; v <= maxSpeed; v += step) {
      final deg = _start + _sweep * v / maxSpeed;
      final major = v % labelEvery == 0 || v == maxSpeed;
      canvas.drawLine(_polar(g.left, g.r * (major ? .80 : .85), deg), _polar(g.left, g.r * .93, deg),
          Paint()..color = major ? Colors.white : const Color(0x99FFFFFF)..strokeWidth = major ? 2 : 1.2);
      if (major) _text(canvas, '$v', _polar(g.left, g.r * .66, deg), g.r * .12, Colors.white, weight: FontWeight.w600);
    }
    // 巡航設定速度：外圈綠色標記
    final cruise = s.setSpeed;
    if (cruise != null && !stale) {
      final deg = _start + _sweep * (math.min(cruise.toDouble(), maxSpeed) / maxSpeed);
      canvas.drawArc(Rect.fromCircle(center: g.left, radius: g.r * .98), _rad(deg - 3), _rad(6), false,
          Paint()..color = _engagedGreen..style = PaintingStyle.stroke..strokeWidth = 5);
    }
    _needleWithTrail(canvas, g.left, g.r, _start + _sweep * speed / maxSpeed, _needle);
    _text(canvas, s.unit, g.left - Offset(0, g.r * .32), g.r * .1, const Color(0xCCFFFFFF), weight: FontWeight.w500);

    // ── 右：力道錶（-50 CHARGE … 0 … 100%）──
    _dialFace(canvas, g.right, g.r);
    const pMin = -50.0, pMax = 100.0;
    double pDeg(double v) => _start + _sweep * (v - pMin) / (pMax - pMin);
    canvas.drawArc(Rect.fromCircle(center: g.right, radius: g.r * .89), _rad(pDeg(pMin)), _rad(pDeg(0) - pDeg(pMin)), false,
        Paint()..color = _style1Blue.withAlpha(0xCC)..style = PaintingStyle.stroke..strokeWidth = g.r * .07);
    for (var v = -50; v <= 100; v += 25) {
      final deg = pDeg(v.toDouble());
      canvas.drawLine(_polar(g.right, g.r * .80, deg), _polar(g.right, g.r * .93, deg),
          Paint()..color = Colors.white..strokeWidth = 2);
      if (v >= 0) _text(canvas, '$v', _polar(g.right, g.r * .66, deg), g.r * .12, Colors.white, weight: FontWeight.w600);
    }
    _text(canvas, 'CHARGE', _polar(g.right, g.r * .62, pDeg(-30)), g.r * .075, _style1Blue, letterSpacing: 1);
    _text(canvas, '%', g.right - Offset(0, g.r * .32), g.r * .1, const Color(0xCCFFFFFF), weight: FontWeight.w500);
    final pv = stale ? 0.0 : (s.power >= 0 ? s.power * 100 : s.power * 50);
    _needleWithTrail(canvas, g.right, g.r, pDeg(pv), pv < 0 ? _style1Blue : _needle, fromDeg: pDeg(0));
    // 擋位橫列（右錶下方缺口）：P R N D，目前擋位放大
    const gears = ['P', 'R', 'N', 'D'];
    for (var i = 0; i < gears.length; i++) {
      final cur = !stale && (s.gear == gears[i] || (gears[i] == 'D' && 'SLB'.contains(s.gear)));
      _text(canvas, gears[i] == 'D' && cur ? s.gear : gears[i],
          Offset(g.right.dx + g.r * (i - 1.5) * .17, g.right.dy + g.r * .80), g.r * (cur ? .19 : .11),
          cur ? Colors.white : const Color(0x66FFFFFF), weight: cur ? FontWeight.w900 : FontWeight.w600);
    }
    _text(canvas, s.personalityText, g.right + Offset(0, g.r * .22), g.r * .1, const Color(0xCCFFFFFF));

    // 方向燈、盲點（兩錶下方缺口，不壓刻度）
    _blinker(canvas, g.left + Offset(-g.r * .2, g.r * .36), g.r * .16, true, s.leftBlinker && s.blinkOn);
    if (s.leftBlindspot) _icon(canvas, Icons.warning_amber_rounded, g.left + Offset(g.r * .2, g.r * .36), g.r * .16, _blindOrange);
    _blinker(canvas, g.right + Offset(g.r * .2, g.r * .40), g.r * .16, false, s.rightBlinker && s.blinkOn);
    if (s.rightBlindspot) _icon(canvas, Icons.warning_amber_rounded, g.right + Offset(-g.r * .2, g.r * .40), g.r * .16, _blindOrange);

    // 左錶下方：加速度小錶（原車油量錶位置）。-3 … 0 … +2 m/s²，綠色三角 = 模型預測約 1 秒後的加速度
    final accFrac = (s.accel + 3) / 5;
    final plan = s.planAccel;
    _miniBar(canvas, g.left + Offset(-g.r * .34, g.r * .58), g.r * .46, stale ? .6 : accFrac,
        s.accel < 0 ? _style1Blue : _needle, zero: .6, marker: stale || plan == null ? null : (plan + 3) / 5,
        ticks: const [0, .6, 1]);
    _text(canvas, stale ? '--' : '${s.accel >= 0 ? '+' : ''}${s.accel.toStringAsFixed(1)}',
        g.left + Offset(g.r * .16, g.r * .58), g.r * .085, Colors.white, align: Alignment.centerLeft);
    _text(canvas, stale ? 'ACCEL  G --' : 'ACCEL  G ${s.lonG.abs().toStringAsFixed(2)} / ${s.latG.abs().toStringAsFixed(2)}',
        g.left + Offset(0, g.r * .73), g.r * .07, const Color(0xAAFFFFFF), letterSpacing: .5);

    // 右錶下方：comma 溫度小錶（原車水溫錶位置），40–100 °C
    final temp = s.temp;
    _icon(canvas, Icons.thermostat, g.right + Offset(-g.r * .38, g.r * .58), g.r * .12, const Color(0xCCFFFFFF));
    _miniBar(canvas, g.right + Offset(-g.r * .3, g.r * .58), g.r * .48, temp == null ? 0.0 : (temp - 40) / 60,
        temp != null && temp >= 80 ? _needle : const Color(0xFFDDE3EA));
    _text(canvas, temp == null ? '--' : '${temp.round()}°', g.right + Offset(g.r * .22, g.r * .58), g.r * .085,
        Colors.white, align: Alignment.centerLeft);

    // ── 中央上方資訊框 ──
    final cl = g.left.dx + g.r * .62, cr = g.right.dx - g.r * .62;
    final top = Rect.fromLTRB(cl + w * .01, h * .03, cr - w * .01, h * .19);
    _infoBox(canvas, top);
    final cy = top.center.dy;
    // 巡航設定（綠圈數字）
    final sign = Offset(top.left + top.height * .55, cy);
    canvas.drawCircle(sign, top.height * .36, Paint()..color = Colors.white);
    canvas.drawCircle(sign, top.height * .36, Paint()..color = cruise != null && !stale ? _engagedGreen : const Color(0xFF8A93A0)
      ..style = PaintingStyle.stroke..strokeWidth = top.height * .09);
    _text(canvas, cruise?.toString() ?? '--', sign, top.height * .3, Colors.black, weight: FontWeight.w900);
    // 前車
    final leadColor = s.leadDist != null && !stale ? _engagedGreen : _grayIcon;
    _icon(canvas, Icons.directions_car, Offset(top.left + top.height * 1.25, cy - top.height * .12), top.height * .38, leadColor);
    _text(canvas, s.leadDist == null || stale ? '--' : '${s.leadDist!.round()}m',
        Offset(top.left + top.height * 1.25, cy + top.height * .27), top.height * .22, leadColor);
    // 跟車距離格 + 時距
    _gapBars(canvas, Offset(top.left + top.height * 1.85, cy - top.height * .12), top.height * .32, top.height * .06,
        stale ? null : s.headway, leadColor);
    _text(canvas, s.headway == null || stale ? '--' : '${s.headway!.toStringAsFixed(1)}s',
        Offset(top.left + top.height * 1.85, cy + top.height * .27), top.height * .2, leadColor);
    // 車速
    _text(canvas, stale ? _staleText : s.speedText, Offset(top.center.dx, cy - top.height * .06), top.height * .6,
        Colors.white, weight: FontWeight.w300);
    _text(canvas, s.unit, Offset(top.center.dx, cy + top.height * .36), top.height * .17, const Color(0xCCFFFFFF),
        weight: FontWeight.w500);
    // 車道維持（openpilot 啟用）＋方向盤角度
    final lkColor = !stale && s.engaged ? (s.experimental ? _expAmber : _engagedGreen) : _grayIcon;
    _wheel(canvas, Offset(top.right - top.height * 1.2, cy - top.height * .1), top.height * .2, stale ? 0.0 : s.steer, lkColor);
    _text(canvas, stale ? '--' : s.steerText, Offset(top.right - top.height * 1.2, cy + top.height * .27),
        top.height * .2, lkColor);
    _text(canvas, s.clock, Offset(top.right - top.height * .2, cy), top.height * .22, const Color(0xCCFFFFFF),
        align: Alignment.centerRight, weight: FontWeight.w600);

    // ── 中央下方狀態列 ──
    final bottom = Rect.fromLTRB(cl + w * .01, h * .86, cr - w * .01, h * .975);
    _infoBox(canvas, bottom);
    final bh = bottom.height * .58, by = bottom.center.dy;
    final items = <({String text, Color color, bool filled})>[
      (text: s.egpuText == '--' ? 'GPU --' : s.egpuText, color: s.egpuColor, filled: s.egpuActive),
      (text: s.experimental ? 'E2E' : 'OP', color: stale ? const Color(0xFF6A7380)
          : s.engaged ? (s.experimental ? _expAmber : _engagedGreen) : const Color(0xFF6A7380), filled: !stale && s.engaged),
    ];
    final slot = bottom.width / (items.length + 1);
    for (var i = 0; i < items.length; i++) {
      _badge(canvas, items[i].text, Offset(bottom.left + slot * (i + .6), by), bh, items[i].color, filled: items[i].filled);
    }
    _icon(canvas, Icons.thermostat, Offset(bottom.right - slot * .75, by), bh * .9, const Color(0xCCFFFFFF));
    _text(canvas, s.tempText, Offset(bottom.right - slot * .55, by), bh * .62, Colors.white,
        align: Alignment.centerLeft, weight: FontWeight.w600);
  }

  void _infoBox(Canvas c, Rect rect) {
    final rr = RRect.fromRectAndRadius(rect, Radius.circular(rect.height * .18));
    c.drawRRect(rr, Paint()..color = const Color(0xD90A1220));
    c.drawRRect(rr, Paint()..color = _style1Blue.withAlpha(0x99)..style = PaintingStyle.stroke..strokeWidth = 1.4);
  }

  void _dialFace(Canvas c, Offset center, double r) {
    c.drawCircle(center, r, Paint()..shader = const RadialGradient(
        colors: [Color(0xF0101A2A), Color(0xF0070B12)]).createShader(Rect.fromCircle(center: center, radius: r)));
    c.drawCircle(center, r, Paint()..color = const Color(0x55B8C6D8)..style = PaintingStyle.stroke..strokeWidth = 6
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 5));
    c.drawCircle(center, r, Paint()..color = const Color(0xCCB8C6D8)..style = PaintingStyle.stroke..strokeWidth = 1.6);
    c.drawArc(Rect.fromCircle(center: center, radius: r * .95), _rad(_start), _rad(_sweep), false,
        Paint()..color = const Color(0x22FFFFFF)..style = PaintingStyle.stroke..strokeWidth = r * .06);
  }

  /// 指針＋尾光（從 [fromDeg]（預設刻度起點）到指針的漸層弧）
  void _needleWithTrail(Canvas c, Offset center, double r, double deg, Color color, {double? fromDeg}) {
    final from = fromDeg ?? _start;
    final sweep = deg - from;
    if (sweep.abs() > .5) {
      final rect = Rect.fromCircle(center: center, radius: r * .86);
      c.drawArc(rect, _rad(from), _rad(sweep), false, Paint()..color = color.withAlpha(0x55)
        ..style = PaintingStyle.stroke..strokeWidth = r * .14..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6));
      c.drawArc(rect, _rad(from), _rad(sweep), false, Paint()..color = color.withAlpha(0x99)
        ..style = PaintingStyle.stroke..strokeWidth = r * .05);
    }
    final tip = _polar(center, r * .93, deg), tail = _polar(center, r * .18, deg);
    c.drawLine(tail, tip, Paint()..color = color.withAlpha(0x88)..strokeWidth = 7..strokeCap = StrokeCap.round
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4));
    c.drawLine(tail, tip, Paint()..color = color..strokeWidth = 3..strokeCap = StrokeCap.round);
    c.drawCircle(center, r * .07, Paint()..color = const Color(0xFF1A2232));
    c.drawCircle(center, r * .07, Paint()..color = color..style = PaintingStyle.stroke..strokeWidth = 1.5);
  }

  @override
  bool shouldRepaint(Style1HudPainter old) => true;
}

/// 中央道路畫面裁切：有 [path]（樣式3寶石形）用 ClipPath，否則圓角矩形
class _ClipCenter extends StatelessWidget {
  final Path? path;
  final double radius;
  final Widget child;
  const _ClipCenter({required this.path, required this.radius, required this.child});
  @override
  Widget build(BuildContext context) => path == null
      ? ClipRRect(borderRadius: BorderRadius.circular(radius), child: child)
      : ClipPath(clipper: _PathClipper(path!), child: child);
}

class _PathClipper extends CustomClipper<Path> {
  final Path path;
  _PathClipper(this.path);
  @override
  Path getClip(Size size) => path;
  @override
  bool shouldReclip(_PathClipper old) => true;
}

class _PathBorderPainter extends CustomPainter {
  final Path path;
  final Color color;
  _PathBorderPainter(this.path, this.color);
  @override
  void paint(Canvas canvas, Size size) => canvas.drawPath(path, Paint()..color = color..style = PaintingStyle.stroke
    ..strokeWidth = 2..strokeJoin = StrokeJoin.round);
  @override
  bool shouldRepaint(_PathBorderPainter old) => old.color != color || old.path != path;
}

// ─────────────────────────── 樣式3（v2.0.9）───────────────────────────

/// 樣式3版面：中央道路畫面（寶石形：2:1 以內是短寶石，長條螢幕拉長）＋外圈力道刻度，
/// 兩側〈 〉紅橘雙線框線包住中央；左車速＋擋位錶、右 G 力＋雷達點錶，緊貼框線與螢幕邊。
class Style3Geometry {
  /// 中央輪廓的中心與半高 [R]；[a] = 中間拉長段的一半長度（2:1 以內為 0）
  final Offset center;
  final double R, a;
  /// 左右錶圓心與半徑
  final Offset left, right;
  final double r;
  /// 每側可用寬度（螢幕邊 → 框線尖端）；兩側錶都在這個寬度內
  final double side;
  const Style3Geometry._(this.center, this.R, this.a, this.left, this.right, this.r, this.side);

  factory Style3Geometry(Size size) {
    final w = size.width, h = size.height;
    final u = clusterUnit(size); // 2:1 以內 = 螢幕寬；更寬的部分分給兩側與中央
    final R = math.min(h * .37, u * .185);
    var a = (w - u) / 2;
    final c = Offset(w / 2, h * .5);
    // 每側：螢幕邊 → 框線尖端。長條螢幕多出的寬度先分一部分給兩側（每側最多 0.70 × 高），
    // 其餘拉長中央寶石。
    // 兩側錶：圓心在 43% 高、半徑最大 0.28 × 高
    final side0 = u / 2 - R * 1.45;
    final grow = math.min(a * .6, math.max(0.0, h * .70 - side0));
    a -= grow;
    final side = side0 + grow;
    final r = math.min(h * .28, side * .48);
    final lx = side / 2;
    return Style3Geometry._(c, R, a, Offset(lx, h * .43), Offset(w - lx, h * .43), r, side);
  }

  Rect get cameraRect => Rect.fromLTRB(center.dx - a - R, center.dy - R, center.dx + a + R, center.dy + R);

  /// 中央一律是兩側尖角的「寶石」形（六邊形；手機 2:1 以內是短寶石、長條螢幕拉長）。
  /// 保留圓 / 膠囊的程式路徑（gem = false）以便日後切換
  bool get gem => true;

  /// 寶石兩端尖角的水平長度
  double get gemTip => R * .55;

  /// 中央道路畫面輪廓（整個 HUD 座標）：寶石六邊形，或圓角 = 高度一半的圓 / 膠囊
  Path outline() {
    final rc = cameraRect;
    if (!gem) return Path()..addRRect(RRect.fromRectAndRadius(rc, Radius.circular(R)));
    final t = gemTip;
    return Path()
      ..moveTo(rc.left + t, rc.top)..lineTo(rc.right - t, rc.top)..lineTo(rc.right, rc.center.dy)
      ..lineTo(rc.right - t, rc.bottom)..lineTo(rc.left + t, rc.bottom)..lineTo(rc.left, rc.center.dy)..close();
  }

  /// 刻度環沿中央輪廓走，下方留缺口：
  ///   圓 / 膠囊：t = 0（左下 135°）→ 左半圓 → 上緣直線 → 右半圓 → 1（右下 45°）
  ///   寶石：t = 0（左下角）→ 左尖角 → 上緣 → 右尖角 → 1（右下角），下緣不畫
  /// 回傳輪廓往外 [off] 處的點與往外的法向量
  (Offset, Offset) ring(double t, double off) {
    if (gem) return _gemRing(t, off);
    final arc = math.pi * .75 * R, straight = 2 * a, total = arc * 2 + straight;
    var len = t.clamp(0.0, 1.0) * total;
    Offset dir(double deg) => Offset(math.cos(deg * math.pi / 180), math.sin(deg * math.pi / 180));
    if (len <= arc) {
      final n = dir(135 + 135 * len / arc);
      return (center - Offset(a, 0) + n * (R + off), n);
    }
    len -= arc;
    if (len <= straight) {
      return (Offset(center.dx - a + len, center.dy - R - off), const Offset(0, -1));
    }
    len -= straight;
    final n = dir(270 + 135 * len / arc);
    return (center + Offset(a, 0) + n * (R + off), n);
  }

  (Offset, Offset) _gemRing(double t, double off) {
    final rc = cameraRect, tip = gemTip;
    final pts = [Offset(rc.left + tip, rc.bottom), Offset(rc.left, rc.center.dy), Offset(rc.left + tip, rc.top),
      Offset(rc.right - tip, rc.top), Offset(rc.right, rc.center.dy), Offset(rc.right - tip, rc.bottom)];
    final lens = [for (var i = 0; i < pts.length - 1; i++) (pts[i + 1] - pts[i]).distance];
    var len = t.clamp(0.0, 1.0) * lens.reduce((x, y) => x + y);
    for (var i = 0; i < lens.length; i++) {
      if (len <= lens[i] || i == lens.length - 1) {
        final d = (pts[i + 1] - pts[i]) / lens[i];
        final n = Offset(d.dy, -d.dx); // 順時針走，外側在左手邊（螢幕座標 y 向下）
        return (pts[i] + d * math.min(len, lens[i]) + n * off, n);
      }
      len -= lens[i];
    }
    return (pts.last, const Offset(0, 1));
  }
}

/// 樣式3：車用數位儀表風格（六角網紋底、紅橘雙線〈 〉框線、紅白配色；長條螢幕中央是兩側尖角的寶石形）。只做版面與配色風格，不畫品牌標誌、文字商標。
///   ・中央：道路畫面（相機或 3D 模型；寶石形，長條螢幕拉長），外圈 0–10 刻度 = 力道
///     （加速 0–100% 主色、8–10 紅區、回收 / 煞車藍色）；上方左溫度、右時間
///   ・左：車速錶（刻度弧＋中央大數字）與擋位、巡航設定速度、前車距離
///   ・右：G 力錶（外圈上 / 下 / 左 / 右四段弧 = 加速 / 減速 / 左 / 右 G），
///     中央改成雷達點：本車在下方，前方 80 公尺內的目標相對位置（橫向放大 ×4 方便看出車道）
///       雷達前車 L1（主色，20 公尺內紅）、L2（琥珀）、leadsV3 三個時間點（藍色空心圈，越淡信心度越低）、
///       雷達點雲（白點，comma 端 webrtcd 更新後才有）、3D 道路畫面的相機目標（車型色小方塊）
///   ・下方：跟車個性、OP 狀態、HOLD、eGPU 膠囊標籤；兩側方向燈、盲點
class Style3HudPainter extends CustomPainter {
  final ClusterSnapshot s;
  final UIState state;
  final List<CameraObject> camera;
  final bool stale;
  Style3HudPainter(this.s, {required this.state, required this.camera, required this.stale});

  static const red = Color(0xFFFF2D2D);
  /// 框線配色（依 Gemini 版面）：紅 → 橘雙線、上緣橫線轉綠
  static const frameRed = Color(0xFFFF3B1F);
  static const frameOrange = Color(0xFFFF8A2A);
  static const topGreen = Color(0xFF3DDC84);
  static const regenBlue = Color(0xFF2E8BFF);
  static const _start = 135.0, _sweep = 270.0;
  static double _rad(double d) => d * math.pi / 180;
  static Offset _polar(Offset c, double r, double deg) => c + Offset(math.cos(_rad(deg)), math.sin(_rad(deg))) * r;

  @override
  void paint(Canvas canvas, Size size) {
    final g = Style3Geometry(size);
    final accent = UiPalette.current.accent;
    final w = size.width, h = size.height;

    // ── 底：六角網紋（避開中央道路畫面）──
    canvas.save();
    canvas.clipPath(Path()..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size)..addPath(g.outline(), Offset.zero));
    _hexMesh(canvas, size, h * .045);
    canvas.restore();

    // ── 框線：兩側〈 〉紅→橘雙線往外凸包住中央；
    //    上緣橫線從框線頂端往螢幕邊，橘→綠漸層；下方從框線底端往螢幕邊斜下的細橘線 ──
    for (final sgn in [-1.0, 1.0]) {
      final base = g.center.dx + sgn * g.a;
      final top = Offset(base + sgn * g.R * .85, h * .06);
      final vertex = Offset(base + sgn * g.R * 1.42, h * .50); // 寶石形尖端在 R，框線尖端在外 0.42 R
      final bottom = Offset(base + sgn * g.R * .85, h * .97);
      final shader = ui.Gradient.linear(Offset(0, 0), Offset(0, h), [frameRed, frameOrange, frameRed], [0, .5, 1]);
      final outer = Path()..moveTo(top.dx, top.dy)..lineTo(vertex.dx, vertex.dy)..lineTo(bottom.dx, bottom.dy);
      final inset = g.R * .09;
      final inner = Path()..moveTo(top.dx - sgn * inset, top.dy + inset)..lineTo(vertex.dx - sgn * inset, vertex.dy)
        ..lineTo(bottom.dx - sgn * inset, bottom.dy - inset);
      canvas.drawPath(outer, Paint()..color = frameRed.withAlpha(0x55)..style = PaintingStyle.stroke..strokeWidth = 6
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4));
      canvas.drawPath(outer, Paint()..shader = shader..style = PaintingStyle.stroke..strokeWidth = 2.6
        ..strokeJoin = StrokeJoin.miter);
      canvas.drawPath(inner, Paint()..color = frameOrange.withAlpha(0xB0)..style = PaintingStyle.stroke..strokeWidth = 1.3);
      // 上緣橫線：框線頂端 → 螢幕邊（橘 → 綠）
      final edgeX = sgn < 0 ? w * .015 : w * .985;
      canvas.drawLine(top, Offset(edgeX, h * .06), Paint()..strokeWidth = 2.2
        ..shader = ui.Gradient.linear(top, Offset(edgeX, h * .06), [frameOrange, topGreen, topGreen.withAlpha(0x99)], [0, .35, 1]));
      // 下方細線：框線底端 → 螢幕邊斜下
      canvas.drawLine(bottom, Offset(sgn < 0 ? 0 : w, h * .90), Paint()..strokeWidth = 1.2
        ..shader = ui.Gradient.linear(bottom, Offset(sgn < 0 ? 0 : w, h * .90), [frameOrange.withAlpha(0xCC), frameRed.withAlpha(0x22)]));
    }

    _powerRing(canvas, g, accent);
    // 溫度 / 時間：上緣框線上方、兩側錶正上方
    _text(canvas, s.tempText, Offset(g.left.dx, h * .03), h * .045, Colors.white, weight: FontWeight.w600);
    _text(canvas, s.clock, Offset(g.right.dx, h * .03), h * .045, Colors.white, weight: FontWeight.w600);

    _speedGear(canvas, g);   // 左
    _gRadar(canvas, g, accent); // 右

    // ── 方向燈、盲點（兩側錶上方外側）──
    final by = g.left.dy - g.r * 1.12;
    _blinker(canvas, Offset(g.left.dx - g.r * .62, by), g.r * .2, true, s.leftBlinker && s.blinkOn);
    if (s.leftBlindspot) _icon(canvas, Icons.warning_amber_rounded, Offset(g.left.dx + g.r * .62, by), g.r * .2, _blindOrange);
    _blinker(canvas, Offset(g.right.dx + g.r * .62, by), g.r * .2, false, s.rightBlinker && s.blinkOn);
    if (s.rightBlindspot) _icon(canvas, Icons.warning_amber_rounded, Offset(g.right.dx - g.r * .62, by), g.r * .2, _blindOrange);

    // ── 下方膠囊：跟車個性｜OP｜eGPU ──
    final pills = <(String, Color, bool)>[
      (s.personalityText.toUpperCase(), Colors.white, false),
      (s.engaged ? 'OP' : 'OP OFF', s.engaged ? _engagedGreen : _grayIcon, s.engaged),
      (s.egpuText, s.egpuColor, false),
    ];
    final ph = h * .062;
    final widths = [for (final p in pills) _pillWidth(p.$1, ph)];
    var total = 0.0;
    for (final x in widths) {
      total += x + ph * .3;
    }
    var px = g.center.dx - (total - ph * .3) / 2;
    for (var i = 0; i < pills.length; i++) {
      _badge(canvas, pills[i].$1, Offset(px + widths[i] / 2, h - ph * .75), ph, pills[i].$2, filled: pills[i].$3);
      px += widths[i] + ph * .3;
    }

    if (stale) canvas.drawRect(Offset.zero & size, Paint()..color = const Color(0x88000000));
  }

  static double _pillWidth(String t, double h) {
    final tp = TextPainter(text: TextSpan(text: t, style: TextStyle(fontSize: h * .58, fontWeight: FontWeight.w800)),
        textDirection: TextDirection.ltr)..layout();
    return tp.width + h * .6;
  }

  void _hexMesh(Canvas c, Size size, double a) {
    final p = Paint()..color = const Color(0x1AFFFFFF)..style = PaintingStyle.stroke..strokeWidth = 1;
    final dx = a * math.sqrt(3), dy = a * 1.5;
    var row = 0;
    for (var y = 0.0; y < size.height + a; y += dy, row++) {
      for (var x = (row.isOdd ? dx / 2 : 0.0); x < size.width + dx; x += dx) {
        final path = Path();
        for (var k = 0; k < 6; k++) {
          final ang = _rad(60.0 * k - 30);
          final pt = Offset(x + a * .9 * math.cos(ang), y + a * .9 * math.sin(ang));
          if (k == 0) {
            path.moveTo(pt.dx, pt.dy);
          } else {
            path.lineTo(pt.dx, pt.dy);
          }
        }
        c.drawPath(path..close(), p);
      }
    }
  }

  /// 力道刻度：沿中央輪廓（圓 / 膠囊）0–10，8–10 紅區
  void _powerRing(Canvas c, Style3Geometry g, Color accent) {
    final R = g.R;
    for (var i = 0; i <= 50; i++) {
      final t = i / 50, v = t * 10;
      final major = i % 5 == 0;
      final redZone = v >= 8;
      final (p0, _) = g.ring(t, R * (major ? .03 : .05));
      final (p1, _) = g.ring(t, R * .11);
      c.drawLine(p0, p1, Paint()..color = redZone ? red : (major ? Colors.white : const Color(0x88FFFFFF))
        ..strokeWidth = major ? 2.4 : 1.2);
      if (major) {
        final (pl, _) = g.ring(t, R * .2);
        _text(c, '${v.round()}', pl, R * .1, redZone ? red : Colors.white, weight: FontWeight.w700);
      }
    }
    if (stale) return;
    final p = s.power; // -1..1
    if (p == 0) return;
    final to = p > 0 ? p : -p * .3;
    final path = Path();
    final steps = math.max(2, (to * 80).ceil());
    for (var i = 0; i <= steps; i++) {
      final (pt, _) = g.ring(to * i / steps, R * .075);
      if (i == 0) {
        path.moveTo(pt.dx, pt.dy);
      } else {
        path.lineTo(pt.dx, pt.dy);
      }
    }
    final col = p < 0 ? regenBlue : (p > .8 ? red : accent);
    if (p > 0) {
      c.drawPath(path, Paint()..color = col.withAlpha(0x66)..style = PaintingStyle.stroke..strokeWidth = R * .09
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6));
    }
    c.drawPath(path, Paint()..color = col..style = PaintingStyle.stroke..strokeWidth = R * .05);
  }

  void _gaugeFace(Canvas c, Offset o, double r) {
    c.drawCircle(o, r, Paint()..shader = RadialGradient(colors: const [Color(0xFF15171C), Color(0xFF060708)])
        .createShader(Rect.fromCircle(center: o, radius: r)));
    c.drawCircle(o, r, Paint()..color = const Color(0x55FFFFFF)..style = PaintingStyle.stroke..strokeWidth = 1.5);
    c.drawCircle(o, r * .97, Paint()..color = const Color(0x22FFFFFF)..style = PaintingStyle.stroke..strokeWidth = 1);
  }

  /// 右：G 力＋雷達點
  void _gRadar(Canvas c, Style3Geometry g, Color accent) {
    final o = g.right, r = g.r;
    _gaugeFace(c, o, r);
    // 外圈四段 G 弧：上 = 加速、下 = 減速 / 煞車、左 / 右 = 橫向（0.5 g 滿格）
    const maxG = .5;
    final arcR = Rect.fromCircle(center: o, radius: r * .9);
    final base = Paint()..color = const Color(0x33FFFFFF)..style = PaintingStyle.stroke..strokeWidth = r * .06;
    for (final mid in [270.0, 90.0, 180.0, 0.0]) {
      c.drawArc(arcR, _rad(mid - 35), _rad(70), false, base);
    }
    void gArc(double mid, double frac, Color col) {
      if (stale || frac <= .02) return;
      final f = frac.clamp(0.0, 1.0).toDouble();
      c.drawArc(arcR, _rad(mid - 35 * f), _rad(70 * f), false,
          Paint()..color = col..style = PaintingStyle.stroke..strokeWidth = r * .06..strokeCap = StrokeCap.round);
    }
    gArc(270, s.lonG / maxG, red);
    gArc(90, -s.lonG / maxG, regenBlue);
    gArc(180, -s.latG / maxG, Colors.white);
    gArc(0, s.latG / maxG, Colors.white);
    String gv(double v) => stale ? '--' : v.abs().toStringAsFixed(1);
    final fs = r * .13;
    _text(c, gv(math.max(0.0, s.lonG)), o - Offset(0, r * 1.12), fs, s.lonG > .05 ? red : Colors.white);
    _text(c, gv(math.min(0.0, s.lonG)), o + Offset(0, r * 1.12), fs, s.lonG < -.05 ? regenBlue : Colors.white);
    // 橫向 G 標在左上 / 右上斜角（正左 / 正右會壓到框線或超出螢幕）
    _text(c, gv(math.min(0.0, s.latG)), _polar(o, r * 1.1, 225), fs, Colors.white);
    _text(c, gv(math.max(0.0, s.latG)), _polar(o, r * 1.1, 315), fs, Colors.white);

    // ── 中央雷達點 ──
    final rs = r * .74;
    c.save();
    c.clipPath(Path()..addOval(Rect.fromCircle(center: o, radius: rs)));
    c.drawCircle(o, rs, Paint()..color = const Color(0xFF0A0F14));
    final ego = o + Offset(0, rs * .55);
    const range = 80.0, latSpan = 9.0; // 前方 80 公尺到頂；橫向 ±9 公尺到邊（×4 放大）
    final kd = rs * 1.5 / range, ky = rs / latSpan;
    Offset at(double d, double y) => ego + Offset(y * ky, -d * kd);
    final grid = Paint()..color = const Color(0x33FFFFFF)..strokeWidth = 1;
    for (final d in [20.0, 40.0, 60.0]) {
      final y = at(d, 0).dy;
      c.drawLine(Offset(o.dx - rs, y), Offset(o.dx + rs, y), grid);
      _text(c, '${d.round()}', Offset(o.dx + rs * .72, y - rs * .06), rs * .1, const Color(0x66FFFFFF),
          weight: FontWeight.w500);
    }
    // 車道線（本車道 ±1.8 公尺、相鄰車道外緣 ±5.4 公尺）
    final lane = Paint()..color = const Color(0x40FFFFFF)..strokeWidth = 1;
    for (final y in [-5.4, -1.8, 1.8, 5.4]) {
      for (var d = 0.0; d < range; d += 8) {
        c.drawLine(at(d, y), at(d + 4, y), lane);
      }
    }
    if (!stale) {
      for (final p in state.freshRadarPoints) {
        c.drawCircle(at(p.d, p.y), rs * .025, Paint()..color = const Color(0xB3FFFFFF));
      }
      for (final v in state.visionLeads) {
        final d = v.x - radarToCamera;
        if (d <= 0 || d > range) continue;
        final a = (v.prob.clamp(0.0, 1.0) * 255).round().clamp(40, 255).toInt();
        c.drawCircle(at(d, v.y), rs * .05, Paint()..color = const Color(0xFF6FC3FF).withAlpha(a)
          ..style = PaintingStyle.stroke..strokeWidth = 1.6);
      }
      for (final o2 in camera) {
        if (o2.d > range) continue;
        c.drawRect(Rect.fromCenter(center: at(o2.d, o2.y), width: rs * .07, height: rs * .07),
            Paint()..color = LaneModelPainter.classColor(o2.cls));
      }
      for (final t in clusterTargets(state)) {
        if (t.kind == ClusterTargetKind.vision) continue;
        final col = clusterTargetColor(t);
        final pt = at(t.d, t.y);
        c.drawCircle(pt, rs * .1, Paint()..color = col.withAlpha(0x55)..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4));
        c.drawCircle(pt, rs * .055, Paint()..color = col);
      }
    }
    final tri = Path()
      ..moveTo(ego.dx, ego.dy - rs * .09)..lineTo(ego.dx - rs * .06, ego.dy + rs * .05)..lineTo(ego.dx + rs * .06, ego.dy + rs * .05)
      ..close();
    c.drawPath(tri, Paint()..color = s.engaged ? accent : Colors.white);
    c.restore();
    c.drawCircle(o, rs, Paint()..color = const Color(0x66FFFFFF)..style = PaintingStyle.stroke..strokeWidth = 1.2);
    _text(c, 'G · RADAR', o + Offset(0, r * .86), r * .085, const Color(0x99FFFFFF), weight: FontWeight.w600, letterSpacing: 1);
  }

  /// 左：車速＋擋位
  void _speedGear(Canvas c, Style3Geometry g) {
    final o = g.left, r = g.r;
    _gaugeFace(c, o, r);
    const maxSpeed = 200.0;
    const step = 20;
    for (var v = 0; v <= maxSpeed; v += step ~/ 2) {
      final deg = _start + _sweep * v / maxSpeed;
      final major = v % step == 0;
      final redZone = v >= maxSpeed * .8;
      c.drawLine(_polar(o, r * (major ? .78 : .84), deg), _polar(o, r * .9, deg),
          Paint()..color = redZone ? red : (major ? Colors.white : const Color(0x88FFFFFF))..strokeWidth = major ? 2 : 1);
      if (major && v % (step * 2) == 0) {
        _text(c, '$v', _polar(o, r * .66, deg), r * .1, redZone ? red : const Color(0xCCFFFFFF), weight: FontWeight.w600);
      }
    }
    final speed = stale ? 0.0 : s.speed.clamp(0.0, maxSpeed).toDouble();
    final arc = Rect.fromCircle(center: o, radius: r * .95);
    c.drawArc(arc, _rad(_start), _rad(_sweep * speed / maxSpeed), false,
        Paint()..color = speed >= maxSpeed * .8 ? red : Colors.white..style = PaintingStyle.stroke..strokeWidth = r * .045);
    final cruise = s.setSpeed;
    if (cruise != null && !stale) {
      final deg = _start + _sweep * math.min(cruise.toDouble(), maxSpeed) / maxSpeed;
      c.drawArc(arc, _rad(deg - 3), _rad(6), false,
          Paint()..color = _engagedGreen..style = PaintingStyle.stroke..strokeWidth = r * .09);
    }
    final gear = stale ? '-' : s.gear;
    final gr = Rect.fromCenter(center: o - Offset(0, r * .36), width: r * .34, height: r * .3);
    c.drawRRect(RRect.fromRectAndRadius(gr, Radius.circular(r * .05)),
        Paint()..color = red..style = PaintingStyle.stroke..strokeWidth = 2);
    _text(c, gear, gr.center, r * .24, red, weight: FontWeight.w900, italic: true);
    _text(c, stale ? '--' : s.speedText, o + Offset(0, r * .06), r * .42, Colors.white, weight: FontWeight.w800);
    _text(c, s.unit, o + Offset(0, r * .36), r * .1, const Color(0xCCFFFFFF), weight: FontWeight.w600);
    _text(c, cruise == null || stale ? 'SET --' : 'SET $cruise', o + Offset(0, r * .56), r * .1,
        cruise == null ? const Color(0x88FFFFFF) : _engagedGreen, weight: FontWeight.w700);
    final lead = s.leadDist;
    _text(c, lead == null || stale ? 'LEAD --' : 'LEAD ${lead.round()} m', o + Offset(0, r * 1.12), r * .11,
        Colors.white, weight: FontWeight.w600);
  }

  @override
  bool shouldRepaint(covariant Style3HudPainter old) => true;
}
