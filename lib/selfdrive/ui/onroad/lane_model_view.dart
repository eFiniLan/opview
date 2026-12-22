// 吉米 HUD 三線道模型畫面（2026-11-19，v2.0.9）
//
// 「3D 道路畫面」開啟時取代所有道路畫面的相機影像：一般畫面（直向 / 橫向）與橫向 HUD 三種樣式的中央。
//   ・虛擬追車視角：攝影機在本車後方 24 m、高 7 m、俯角 0.27 rad；遠處距離平滑壓縮（約 15 m 起過渡到 0.6 倍），只畫到 50 m，
//     讓遠處的前車不會小到看不見（車道線與目標用同一個壓縮，位置關係不變）。
//     目標顯示距離：前車 L1 150 m、其他周圍目標 50 m（v2.0.11）
//   ・三條車道：照 modelV2 的 4 條車道線（laneLines[0]–[3]，機率 ≥ 0.3）實際位置畫，跟目標同一個座標（本車為原點、右正），
//     旁邊車輛在哪條車道就畫在哪條車道。看不到的線用相鄰線 ± 車道寬補（車道寬取 laneLines[1]、[2] 在 10 m 處的間距，
//     限制 2.8–4.2 m，否則 3.6 m，慢慢平滑）；4 條都看不到才退回「模型路徑 ± 車道寬」。
//     旁邊沒有車道（模型路緣 roadEdges 離本車道線不到 2.6 m）時，那一側不畫相鄰車道，外側改畫紅色路緣
//     （同 openpilot 相機畫面的路緣顏色；路緣標準差 ≥ 1 視為不可靠不用；進出門檻 2.6 / 3.0 m 防閃爍）。
//     （2026-11-20 修正：原本一律以規劃路徑為中心硬畫三條，變換車道、彎道內切或車子偏離車道中央時整組車道跟著位移，
//       旁邊的車看起來壓線或在錯的車道；只有前車因為也在路徑上才看起來對）
//   ・車道線：外側實線、內側虛線（4 m 線 6 m 空白），依本車車速捲動。
//     柔化（2026-11-22）：整條決定用量到或補的線、路緣平滑取小 / 取大、本車後方沿切線延伸，
//     最終 4 條線重新擬合成二次曲線並依時間平滑（[_settleLine]），沒有折角、不會一幀跳過去
//   ・目標：radarState.leadOne / leadTwo、leadsV3（信心度 ≥ 0.4），加上相機車種辨識的目標；
//     雷達 / 模型目標若和相機目標位置相符（融合），用相機辨識的車種畫。
//     沒配到相機車種的目標（v2.0.11 起）：openpilot 視覺信心度（leadOne / leadTwo 的 modelProb、leadsV3 的 prob）
//     ≥ 0.5 → 「未分類」，一律畫成灰白色小客車（標籤「未分類」）；< 0.5 → 當作沒有、不畫。
//     與車型辨識的辨識性能無關：「中 / 低」只辨識正中央一塊時，兩側（leadsV3 切入預測、leadTwo）也照樣顯示。
//     （v2.0.9 是「只有雷達看到就不畫」、leadsV3 未配到一律畫；carrot 會畫所有未分類的雷達目標）
//   ・雷達點雲（v2.0.9，comma 端 webrtcd 附在 radarState 的 opviewTracks，40 m 內）：相機車輛目標配到雷達點時
//     改用雷達的距離 / 橫向；只有雷達點、沒有相機目標的不畫
//   ・車種模型：小車、貨車、大客車、機車、單車、行人（低多邊形方塊，畫家演算法由遠到近）
//   ・方向燈：目標車道畫箭頭；盲點：相鄰車道本車旁邊染紅
//   ・（v2.0.13，2026-11-23 依使用者回報與錄影）
//     ① 前車 L1：50 m 內（使用者指定，原本 20 m）維持「視覺信心度 ≥ 0.5 或相機辨識出車種」才畫（雷達雜訊、路面物）；
//        50 m 外雷達確認（radar）的前車即使視覺信心度 < 0.5、相機沒辨識也畫（未分類）——遠處視覺信心度常偏低，
//        原本整台消失、狙擊鏡也不見
//     ② 車頭方向：雷達絕對速度、相機距離 / 橫向變化率、辨識框地面寬度判斷同向 / 對向 / 橫放（estimateHeading），
//        對向車畫車頭（頭燈）朝本車、橫放的車畫側面；判斷不出來維持同向
//     ③ 路口 / 轉彎：打方向燈、低速，而且本車道線看不到或模型路徑往該方向急轉 → 本車道線畫到停止線為止，
//        後面改畫橫向道路、沿模型路徑的轉彎車道與箭頭。T 字 / 十字用路緣判定（依使用者建議）：路口範圍內另一側的
//        模型路緣一直貼著本方向道路 → 那一側是連續路緣（T 字），路緣離開或不可靠 → 有路（十字），持續 0.8 秒才改；
//        沒打方向燈但模型路徑急轉（≥ 45°）→ 只畫沿路徑的轉彎車道。0.5 秒漸變，方向燈關掉後保留 1.5 秒。
//        原本車道線是 y = f(x) 的二次曲線，急轉時被擬合成一條橫躺的細帶（錄影 0:33）。
//        直行方向路口後有沒有路模型看不出來，一律畫（淡一點）
//     ④（同日第二版，參考 sunnypilot-carrot-cockpit-tw，MIT）連續車頭角度（atan2(橫向速度, 前後相對速度 + 本車車速)）、
//        追蹤器內插與預測（淡色）、紅綠燈燈箱
//     ⑤（同日第三版）轉彎車道沿模型路徑畫（[CurveFrame]）

import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:opview/selfdrive/ui/ui_state.dart';
import 'package:opview/selfdrive/ui/ui_palette.dart';
import 'package:opview/services/object_detection.dart';
import 'package:opview/services/proximity_alert.dart' show radarToCamera;
import 'cluster_hud.dart' show clusterTargets, ClusterTargetKind;
import 'model_renderer.dart' show leadBoxRed, leadBoxRedDistance;
import 'package:opview/common/i18n.dart';

// ───────────────────────── 場景（融合） ─────────────────────────

/// radar：保留給舊版（v2.0.9 起只有雷達看到的目標不畫，不再產生這種目標）
enum SceneKind { lead1, lead2, vision, camera, radar }

class SceneObject {
  final RoadClass cls;
  final SceneKind kind;
  /// 前方距離（m，同 radarState.dRel）、橫向（m，右正）
  final double d, y;
  final bool radar;
  /// 前車在煞車（radarState aLeadK < -1.5 m/s²）→ 尾燈亮
  final bool braking;
  /// 相機辨識有配到（車種來自相機）
  final bool classified;
  /// 車頭方向（v2.0.13）：[yaw] 最接近的四個方向之一（標籤 / 測試用）
  final VehicleHeading heading;
  /// 連續車頭角度（rad，0 = 和本車同向、右正、±π = 對向；v2.0.13 由目標速度算出，畫面依這個角度旋轉車身）
  final double yaw;
  /// 預測中（上一次辨識沒看到，位置照速度往前推）：畫淡色
  final bool predicted;
  /// 前車鎖定（鎖定條 + 狙擊鏡）：前車 L1 而且 openpilot 視覺信心度（平滑後）≥ 0.5（2026-11-23 依使用者）
  final bool locked;
  const SceneObject({required this.cls, required this.kind, required this.d, required this.y,
    this.radar = false, this.braking = false, this.classified = false, this.heading = VehicleHeading.same,
    double? yaw, this.predicted = false, this.locked = false}) : yaw = yaw ?? 0;
}

/// 相機目標要算車頭角度的最低絕對速度（m/s）：有雷達點 2（同 carrot cockpit），只有相機 3 + 0.05·距離
/// （單相機平地投影的距離變化率雜訊大，路邊停著的車容易被算成在動）
const yawMinSpeedRadar = 2.0;
double yawMinSpeedCamera(double d) => 3.0 + .05 * d;

/// 橫向速度的死區（m/s）：同向車的橫向抖動不會讓車身歪來歪去
const yawLateralDeadband = .8;

/// 前車 L1 / L2 視覺信心度平滑的時間常數（s）：單幀跳到 0.5 以上（夜間雜訊）不算（2026-11-23）
const leadProbTau = .3;
/// 相機單獨看到（沒配到雷達點）的車，這個距離內不畫：夜間引擎蓋反光、儀表板倒影常被認成 4 m 的小車（2026-11-23 錄影）
const cameraOnlyMinD = 6.0;
/// 未分類目標這個距離內不畫（和本車重疊，雷達雜訊）
const unclassifiedMinD = 2.5;

final _leadProb = <ClusterTargetKind, (double, DateTime)>{};

/// 前車 L1 / L2 的視覺信心度，依時間平滑（[leadProbTau]）；超過 1 秒沒更新或同一時間點重算時直接用新值
double smoothLeadProb(ClusterTargetKind kind, double raw, DateTime now) {
  final prev = _leadProb[kind];
  var v = raw;
  if (prev != null) {
    final dt = now.difference(prev.$2).inMicroseconds / 1e6;
    if (dt > 0 && dt <= 1) v = prev.$1 + (raw - prev.$1) * (1 - math.exp(-dt / leadProbTau));
  }
  _leadProb[kind] = (v, now);
  return v;
}

/// 畫面上的車頭角度：橫向（側面）只給確定在橫越的車（2026-11-23 依使用者：周圍的車常被畫成橫的）。
/// 其他一律收到「同向 ±20°」或「對向 ±20°」
double displayYaw(double yaw, {required bool crossing}) {
  if (crossing) return yaw;
  const lim = 20 * math.pi / 180;
  final y = wrapAngle(yaw);
  if (math.cos(y) >= 0) return y.clamp(-lim, lim).toDouble();
  return wrapAngle(math.pi + wrapAngle(y - math.pi).clamp(-lim, lim).toDouble());
}

/// 雷達 / 模型目標與相機目標的配對門檻（opview 放寬，見 object_detection.dart 檔頭）
bool sceneMatch(double d1, double y1, double d2, double y2) =>
    (d1 - d2).abs() <= math.max(2.5, .25 * d1) && (y1 - y2).abs() <= 1.2;

/// 相機目標對雷達點（opviewTracks）的配對門檻：|Δd| ≤ max(2, 0.12·d)、|Δy| ≤ 1.0。
/// carrot 是 min(2, 0.6+0.03x) / 0.65 m，但 opview 單相機平地投影 30 m 誤差可達 2–4 m，用 carrot 的門檻幾乎配不到
bool radarPointMatch(double camD, double camY, RadarPoint p) =>
    (camD - p.d).abs() <= math.max(2.0, .12 * camD) && (camY - p.y).abs() <= 1.0;

/// 沒配到相機車種時，openpilot 視覺信心度達這個值才畫成「未分類」小客車（v2.0.11）
const unclassifiedMinProb = 0.5;

/// 雷達點雲只用 40 m 內（comma 端送 45 m，多 5 m 給配對容錯）
const radarPointRange = 40.0;

class _CamView {
  final CameraObject obj;
  final double d, y;
  final bool radar;
  /// 配到的雷達點（有的話用它的相對速度判斷對向）
  final RadarPoint? point;
  const _CamView(this.obj, this.d, this.y, this.radar, [this.point]);
}

/// 本車在轉彎（方向盤 > 40° 或打方向燈且低速）：相機看到的橫向 / 前後移動混了本車轉向，不拿來判斷車頭方向
bool _egoTurning(UIState s) =>
    (s.steeringAngleDeg?.abs() ?? 0) > 40 || (s.leftBlinker || s.rightBlinker) && s.vEgo < 8;

List<SceneObject> buildLaneScene(UIState s, List<CameraObject> camera, {DateTime? now}) {
  final out = <SceneObject>[];
  double? aLead(Map<String, dynamic>? lead) {
    final v = lead?['aLeadK'];
    return v is num && v.isFinite ? v.toDouble() : null;
  }

  // 1) 相機車輛目標對雷達點：配到就改用雷達量到的位置（40 m 內準確）；分數高的先配，一對一
  final points = s.freshRadarPoints;
  final usedPoints = <RadarPoint>{};
  final views = <_CamView>[];
  final t0 = now ?? DateTime.now();
  final yawRate = s.egoYawRate;
  for (final c in [...camera]..sort((a, b) => b.score.compareTo(a.score))) {
    // 畫面位置：觀測之間照速度內插、平滑（v2.0.13 追蹤器升級）
    final (cd, cy) = c.display(t0, yawRate: yawRate);
    RadarPoint? best;
    if (roadClassIsVehicle(c.cls) && cd <= radarPointRange + 5) {
      var bestCost = double.infinity;
      for (final p in points) {
        if (usedPoints.contains(p) || !radarPointMatch(cd, cy, p)) continue;
        final cost = (cd - p.d).abs() / math.max(2.0, .12 * cd) + (cy - p.y).abs();
        if (cost < bestCost) { bestCost = cost; best = p; }
      }
    }
    if (best != null) usedPoints.add(best);
    views.add(best != null ? _CamView(c, best.d, best.y, true, best) : _CamView(c, cd, cy, false));
  }

  // 車頭方向（v2.0.13）：
  //   ① 連續角度（參考 carrot cockpit）：絕對速度夠大時 車頭角度 = atan2(橫向速度, 前後相對速度 + 本車車速)。
  //      前後速度有雷達點用雷達的相對速度，否則用相機追蹤（量到 3 次以上）；速度都已扣掉本車轉向（UIState.egoYawRate）。
  //      本車轉向角速度拿不到（舊版 comma、沒有方向盤角度）時，本車轉彎中不用相機速度（同 v2.0.13 初版）
  //   ② 速度不夠（停著、慢速）：雷達絕對速度、框寬判斷同向 / 對向 / 橫放（estimateHeading），轉成 0 / ±90° / 180°
  final turning = _egoTurning(s) && yawRate == null;
  double camYaw(_CamView v) {
    final o = v.obj;
    final w = yawRate ?? 0;
    final moving = o.velN >= 3 && !turning;
    // 前後絕對速度：雷達點（扣掉本車轉向造成的距離變化 ω·y）或相機追蹤
    final vAbs = v.point != null ? s.vEgo + v.point!.v - w * v.y : moving ? s.vEgo + o.vd : null;
    double? measured;
    if (vAbs != null) {
      final vy = moving ? (o.vy.abs() <= yawLateralDeadband ? 0.0 : o.vy - o.vy.sign * yawLateralDeadband) : 0.0;
      final speed = math.sqrt(vAbs * vAbs + vy * vy);
      final minSpeed = v.point != null ? yawMinSpeedRadar : yawMinSpeedCamera(v.d);
      final a = math.atan2(vy, vAbs);
      // 往本車開（|角度| > 100°）要確實往本車方向超過 4 m/s 才算（同 estimateHeading 的對向條件）
      if (speed > minSpeed && (a.abs() <= math.pi * 100 / 180 || vAbs < -4)) measured = a;
    }
    if (o.cls == RoadClass.person) measured = null; // 行人不分方向
    // 確定在橫越：本車沒在轉彎、追蹤 8 次以上、橫向速度 > 3 m/s（夜間單相機的橫向速度雜訊大，其他情況不畫側面）
    final crossing = !turning && w.abs() < .1 && o.velN >= 8 && moving && o.vy.abs() > 3;
    if (measured != null) {
      o.setMeasuredYaw(measured, t0);
    } else {
      final h = estimateHeading(cls: o.cls, d: v.d, y: v.y, widthM: o.widthM, vAbs: vAbs,
          vy: moving ? o.vy : null, turning: turning);
      if (h != null) o.settleHeading(h, t0);
      // 角度和目前的方向不符（或還沒有角度）→ 轉到這個方向的標準角度；相符就保留量到的角度（停下來的車維持原本角度）
      if (!o.yawInit || quantizeHeading(o.yaw) != o.heading) o.settleYaw(headingYaw(o.heading), t0);
    }
    return displayYaw(o.yaw, crossing: crossing);
  }

  // 2) 雷達前車 / 模型目標套用相機車種
  final used = <_CamView>{};
  for (final t in clusterTargets(s, now: now)) {
    _CamView? best;
    var bestCost = double.infinity;
    for (final c in views) {
      if (used.contains(c) || !roadClassIsVehicle(c.obj.cls)) continue;
      if (!sceneMatch(t.d, t.y, c.d, c.y)) continue;
      final cost = (t.d - c.d).abs() / math.max(2.5, .25 * t.d) + (t.y - c.y).abs() / 1.2;
      if (cost < bestCost) { bestCost = cost; best = c; }
    }
    // 相機沒辨識出車種：openpilot 視覺信心度 ≥ 0.5 → 未分類小客車；未達 → 當作沒有。
    // 2026-11-23（依使用者）：取消「50 m 外雷達確認的前車照樣畫」，一律要視覺信心度 ≥ 0.5；
    // 前車 L1 / L2 的信心度依時間平滑（單幀跳到 0.5 以上不算），鎖定（狙擊鏡）也要 ≥ 0.5
    final prob = t.kind == ClusterTargetKind.vision ? t.prob : smoothLeadProb(t.kind, t.prob, t0);
    if (best == null && (prob < unclassifiedMinProb || t.d < unclassifiedMinD)) continue;
    // 停等時只有視覺、雷達沒確認的前車不畫（2026-11-24 重播比對：停在路口停止線，模型把 30 m 外路口對面的車當前車，
    // modelProb 0.6–0.86、radar = false；真的停在前面的車雷達都看得到）
    if (best == null && t.kind != ClusterTargetKind.vision && !t.radar && s.vEgo < 2) continue;
    if (best != null) used.add(best);
    // 車頭方向：相機目標的判斷，雷達前車的絕對速度可以改判對向 / 同向
    var yaw = best != null ? camYaw(best) : 0.0;
    var heading = best != null ? best.obj.heading : VehicleHeading.same;
    final vl = t.vLead;
    if (t.radar && vl != null) {
      if (vl < -4 && heading != VehicleHeading.oncoming) {
        heading = VehicleHeading.oncoming;
        yaw = math.pi;
      } else if (heading == VehicleHeading.oncoming && vl > 1) {
        heading = VehicleHeading.same;
        yaw = 0;
      }
    }
    final a = switch (t.kind) {
      ClusterTargetKind.lead1 => aLead(s.leadOne),
      ClusterTargetKind.lead2 => aLead(s.leadTwo),
      ClusterTargetKind.vision => null,
    };
    out.add(SceneObject(
      cls: best?.obj.cls ?? RoadClass.unknown,
      kind: switch (t.kind) {
        ClusterTargetKind.lead1 => SceneKind.lead1,
        ClusterTargetKind.lead2 => SceneKind.lead2,
        ClusterTargetKind.vision => SceneKind.vision,
      },
      d: t.d, y: t.y, radar: t.radar, braking: a != null && a < -1.5, classified: best != null, heading: heading,
      yaw: yaw, locked: t.kind == ClusterTargetKind.lead1 && prob >= unclassifiedMinProb));
  }

  // 3) 其他相機目標（配到雷達點的用雷達位置）
  for (final c in views) {
    if (used.contains(c)) continue;
    // 夜間引擎蓋反光、倒影：相機單獨看到、很近的車不畫
    if (roadClassIsVehicle(c.obj.cls) && !c.radar && c.d < cameraOnlyMinD) continue;
    // 前車 L1 同一車道（橫向差 1.5 m 內）、在它和它後方 30 m 內、相機單獨看到的車：多半是同一台前車
    // （夜間相機距離估錯），而且真的在前車正後方也被前車擋住看不到 → 不畫（2026-11-24 重播：前車 8 m、上面又疊一台「小車 18–25 m」）
    if (roadClassIsVehicle(c.obj.cls) && !c.radar &&
        out.any((o) => o.kind == SceneKind.lead1 && (o.y - c.y).abs() < 1.5 && c.d < o.d + 30)) {
      continue;
    }
    // 行人一律單獨畫；車輛若和已畫的雷達 / 模型目標同一位置（被別的相機目標配走了）就不重複畫
    if (!roadClassIsVehicle(c.obj.cls) || !out.any((o) => sceneMatch(o.d, o.y, c.d, c.y))) {
      final yaw = camYaw(c);
      out.add(SceneObject(cls: c.obj.cls, kind: SceneKind.camera, d: c.d, y: c.y, radar: c.radar, classified: true,
          heading: c.obj.heading, yaw: yaw, predicted: c.obj.coasting && !c.radar));
    }
  }

  // 只有雷達點雲看到（沒有相機目標配到）的點不畫：相機沒辨識出來就當作沒有
  out.sort((a, b) => b.d.compareTo(a.d)); // 由遠到近
  return out;
}

// ───────────────────────── 元件 ─────────────────────────

/// 三線道模型畫面（每次 UIState 更新重建；車道虛線依車速捲動）
class LaneModelView extends StatefulWidget {
  final UIState state;
  final bool stale;
  final List<CameraObject> Function() cameraObjects;
  const LaneModelView({super.key, required this.state, required this.stale,
    required this.cameraObjects});
  @override
  State<LaneModelView> createState() => _LaneModelViewState();
}

class _LaneModelViewState extends State<LaneModelView> {
  double _odo = 0;
  DateTime? _last;

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    if (_last != null && !widget.stale) {
      final dt = now.difference(_last!).inMicroseconds / 1e6;
      if (dt > 0 && dt < .5) _odo = (_odo + widget.state.vEgo * dt) % 1000;
    }
    _last = now;
    final scene = widget.stale ? const <SceneObject>[] : buildLaneScene(widget.state, widget.cameraObjects(), now: now);
    // 號誌路口（2026-11-23）：服務沒在執行時是 false
    return RepaintBoundary(child: CustomPaint(painter: LaneModelPainter(
      state: widget.state, scene: scene, odo: _odo, stale: widget.stale,
      blinkOn: now.millisecondsSinceEpoch % 800 < 450, phase: now.millisecondsSinceEpoch % 4000 / 4000,
      signalAhead: !widget.stale && ObjectDetectionService.instance.signalAhead(widget.state.vEgo, now))));
  }
}

// ───────────────────────── 投影 ─────────────────────────

/// 遠處距離壓縮（只影響畫面位置）：約 15 m 內不變，之後平滑過渡到 0.6 倍。
/// 2026-11-20：原本 18 m 處直接折成 0.6 倍，車道線在 18 m 處出現明顯折角；改用 softplus 平滑過渡
double laneCompress(double d) {
  const knee = 20.0, w = 4.0;
  final x = (d - knee) / w;
  final soft = x > 20 ? x * w : w * math.log(1 + math.exp(x)); // softplus
  return d - .4 * soft;
}

/// 車道線平滑：取模型車道線（相機座標 x ≤ 60 m 的點）做二次多項式最小平方擬合 y = a + b·u + c·u²（u = x / 60），
/// 遠處不會出現模型點之間的折角；[smoothKey] 不為 null 時再對係數做時間平滑（避免每一幀跳動）
final _polyState = <int, List<double>>{};

/// 二次最小平方擬合 → [a, b, c]（u = x / 60）；點不夠或退化回傳 null
List<double>? _fitCoeffs(List<double> xs, List<double> ys) {
  double s0 = 0, s1 = 0, s2 = 0, s3 = 0, s4 = 0, t0 = 0, t1 = 0, t2 = 0;
  var n = 0;
  for (var k = 0; k < xs.length && k < ys.length; k++) {
    final x = xs[k], y = ys[k];
    if (x < 0 || x > 60 || !y.isFinite) continue;
    final u = x / 60, u2 = u * u; // 正規化到 0–1，正規方程數值較穩
    s0 += 1; s1 += u; s2 += u2; s3 += u2 * u; s4 += u2 * u2;
    t0 += y; t1 += u * y; t2 += u2 * y;
    n++;
  }
  if (n < 3) return null;
  // 解 3×3 正規方程（Cramer）
  final det = s0 * (s2 * s4 - s3 * s3) - s1 * (s1 * s4 - s3 * s2) + s2 * (s1 * s3 - s2 * s2);
  if (det.abs() < 1e-9) return null;
  final a = (t0 * (s2 * s4 - s3 * s3) - s1 * (t1 * s4 - s3 * t2) + s2 * (t1 * s3 - s2 * t2)) / det;
  final b = (s0 * (t1 * s4 - t2 * s3) - t0 * (s1 * s4 - s3 * s2) + s2 * (s1 * t2 - t1 * s2)) / det;
  final c = (s0 * (s2 * t2 - s3 * t1) - s1 * (s1 * t2 - s2 * t1) + t0 * (s1 * s3 - s2 * s2)) / det;
  return [a, b, c];
}

/// 係數 → 車道線函式（d = 前方距離）。本車後方（u < 0）沿車頭處的切線直線延伸
/// （2026-11-22：原本後方固定成 u = 0 的值，彎道時本車後方水平、前方彎曲，在車尾處折一個角）
double Function(double) _polyFn(List<double> k) {
  final a = k[0], b = k[1], c = k[2];
  return (double d) {
    final u = (d + radarToCamera) / 60;
    return u < 0 ? a + b * u : a + b * u + c * u * u;
  };
}

double Function(double)? _fitLine(List<double> xs, List<double> ys, {int? smoothKey}) {
  final k = _fitCoeffs(xs, ys);
  if (k == null) return null;
  if (smoothKey != null) {
    final prev = _polyState[smoothKey];
    if (prev != null && (prev[0] - k[0]).abs() < 2.5) { // 換線（例如變換車道）時不平滑，直接跳過去
      const r = .35; // 輸入端輕微平滑；主要的柔化在 [_settleLine]（畫出來的最終車道線）
      for (var i = 0; i < 3; i++) { k[i] = prev[i] + (k[i] - prev[i]) * r; }
    }
    _polyState[smoothKey] = [...k];
  }
  return _polyFn(k);
}

/// 平滑取小 / 取大（k = 過渡寬度，m）：兩條曲線相差 k 以內時用二次曲線混合，交會處是圓弧、不會折角；
/// 相差超過 k 時和 min / max 完全相同（斜率連續的多項式 smooth min）
double _softMin(double a, double b, [double k = .3]) {
  final h = math.max(k - (a - b).abs(), 0.0) / k;
  return math.min(a, b) - h * h * k / 4;
}
double _softMax(double a, double b, [double k = .3]) {
  final h = math.max(k - (a - b).abs(), 0.0) / k;
  return math.max(a, b) + h * h * k / 4;
}

/// 兩條線在 0–45 m 的間距都合理（2.5–5 m）→ 整條用量到的線；否則整條用補的線
/// （2026-11-22：原本每個距離各自判斷，同一條線前段用模型、後段用補的，接縫處折角）
bool _widthOk(double Function(double) inner, double Function(double) outer, bool outerIsRight) {
  for (final d in const [0.0, 15.0, 30.0, 45.0]) {
    final w = outerIsRight ? outer(d) - inner(d) : inner(d) - outer(d);
    if (!(w > 2.5 && w < 5)) return false;
  }
  return true;
}

/// 畫面用的最終車道線（v2.0.11 柔化）：
///   ① 把組好的車道線（可能是模型線、補的線、路緣）在 0–50 m 取樣，重新擬合成一條二次曲線 → 整條沒有折角
///   ② 係數依時間平滑（時間常數 0.3 秒，和更新頻率無關）：車道線機率跨過門檻、路緣判定切換、
///      補線換成量到的線時，車道線在約 0.5 秒內滑過去，不會一幀跳過去
///   ③ 換到相鄰車道（差 2.5 m 以上，變換車道時模型的車道線編號換了）直接跳過去，不慢慢滑
final _settled = <int, List<double>>{};
DateTime? _settledAt;
double Function(double) _settleLine(int key, double Function(double) f, double dt) {
  final xs = <double>[], ys = <double>[];
  for (var d = 0.0; d <= 50; d += 5) { xs.add(d + radarToCamera); ys.add(f(d)); }
  final k = _fitCoeffs(xs, ys);
  if (k == null) return f;
  final prev = _settled[key];
  if (prev != null && (prev[0] - k[0]).abs() < 2.5) {
    final r = 1 - math.exp(-dt / .3);
    for (var i = 0; i < 3; i++) { k[i] = prev[i] + (k[i] - prev[i]) * r; }
  }
  _settled[key] = [...k];
  return _polyFn(k);
}

class LaneCamera {
  /// 橫向 / 一般比例：本車車頭後 24 m、高 7 m、俯角 0.27 rad；地平線 17%、本車車尾 90%
  static const landscape = (back: 24.0, height: 7.0, pitch: .27, horizon: .17, ego: .90);
  /// 直向（高 > 寬 × 1.2，v2.0.9）：畫面窄、焦距受寬度限制 → 攝影機拉近、拉高、俯角加大，
  /// 讓本車落在約 88% 高（橫向參數在直向時本車只到約 60% 高，下半部都是近處路面）
  static const portrait = (back: 18.0, height: 8.0, pitch: .36, horizon: .18, ego: .88);

  final double camBack, camHeight, pitch;
  final double f, cx, cy;
  /// 攝影機落後本車車頭的角度（rad，右正；2026-11-24 依使用者：轉彎時要看得到車身側面）：
  /// 攝影機方向跟著本車方向但慢一點（[cameraLagTau]），轉彎中畫面裡的本車與前方道路一起轉 [yaw]
  final double yaw;
  LaneCamera._(this.camBack, this.camHeight, this.pitch, this.f, this.cx, this.cy, [this.yaw = 0]);

  /// 同一台攝影機、換一個落後角度
  LaneCamera withYaw(double y) => LaneCamera._(camBack, camHeight, pitch, f, cx, cy, y);

  /// 攝影機繞本車中央（車頭後 2.2 m）轉
  static const yawPivot = -2.2;

  /// 畫面最近的路面（攝影機前 4 m）
  double get near => -(camBack - 4);

  factory LaneCamera(Size size) {
    final p = size.height > size.width * 1.2 ? portrait : landscape;
    final sp = math.sin(p.pitch), cp = math.cos(p.pitch);
    // 本車車尾（d = -4.4 m，地面）在畫面上的相對位置
    final rx = p.back - 4.4, rz = -p.height;
    final depth = rx * cp - rz * sp, up = rx * sp + rz * cp;
    final span = -up / depth + math.tan(p.pitch);
    var f = (p.ego - p.horizon) * size.height / span;
    f = math.min(f, size.width * 2.4); // 很窄的畫面避免車道太寬
    final horizon = p.horizon * size.height;
    return LaneCamera._(p.back, p.height, p.pitch, f, size.width / 2, horizon + f * math.tan(p.pitch));
  }

  /// (d 前方, y 右, z 上) → 畫面座標；在攝影機後面回傳 null
  Offset? project(double d, double y, double z) {
    if (yaw != 0) {
      final dd = d - yawPivot, c = math.cos(yaw), s = math.sin(yaw);
      final nd = yawPivot + dd * c - y * s;
      y = dd * s + y * c;
      d = nd;
    }
    final sp = math.sin(pitch), cp = math.cos(pitch);
    final rx = laneCompress(d) + camBack, rz = z - camHeight;
    final depth = rx * cp - rz * sp;
    if (depth < .5) return null;
    final up = rx * sp + rz * cp;
    return Offset(cx + f * y / depth, cy - f * up / depth);
  }

  double get horizonY => cy - f * math.tan(pitch);
}

double _interp(double x, List<double> xs, List<double> ys) {
  final n = math.min(xs.length, ys.length);
  if (n == 0) return 0;
  if (x <= xs[0]) return ys[0];
  for (var i = 1; i < n; i++) {
    if (x <= xs[i]) {
      final t = (x - xs[i - 1]) / math.max(1e-6, xs[i] - xs[i - 1]);
      return ys[i - 1] + (ys[i] - ys[i - 1]) * t;
    }
  }
  return ys[n - 1];
}

double _smoothLaneWidth = 3.6;

/// 路緣顏色（同 openpilot 相機畫面的紅色路緣）
const _roadEdgeColor = Color(0xE6FF4D4D);
/// 本車車頭方向（v2.0.11）：前輪轉角 = 方向盤角度 ÷ 轉向比（rad，右正；openpilot steeringAngleDeg 左正）。
/// opview 沒有 carParams，轉向比用一般車常見的 15（Corolla TSS2 約 13.9、RAV4 約 14.3–15.3）；限制 ±35°（前輪最大轉角）
const egoSteerRatio = 15.0;
double egoYawFromSteering(double? steeringDeg) {
  if (steeringDeg == null || !steeringDeg.isFinite) return 0;
  final wheel = (-steeringDeg / egoSteerRatio).clamp(-35.0, 35.0).toDouble();
  return wheel * math.pi / 180;
}

/// 未分類小客車（openpilot 視覺信心度 ≥ 0.5、車型沒認出來）：灰白色
const unclassifiedColor = Color(0xFFB4BAC2);

/// 車道線位置（相機座標 x = d + 1.52；右正）。i = 0 左外、1 左、2 右、3 右外
class LaneLines {
  final double Function(double d) l0, l1, l2, l3;
  /// 4 條都看不到、退回模型路徑時為 false
  final bool fromModel;
  /// 左 / 右側沒有車道：[l0] / [l3] 是路緣（不是車道線）
  final bool noLeft, noRight;
  /// 外側線的路緣比例 0–1（0 = 白色車道線、1 = 紅色路緣；切換時 0.4 秒漸變，見 [_LaneStability]）
  final double edgeMixL, edgeMixR;
  /// 模型路緣（標準差夠小才有；v2.0.13 路口 T 字 / 十字判斷用）
  final double Function(double)? edgeL, edgeR;
  /// 路緣緊貼本車道線（< 0.8 m，v2.0.13）：[l0] / [l3] 就是本車道線，只畫一條紅色路緣（不畫白線 + 緊貼的紅線兩條）
  final bool mergeL, mergeR;
  /// 左邊是對向車道（v2.0.13）：模型把中線當成左路緣，但左側看到對向來車 → 左邊畫一個對向車道，本車道左線畫雙黃線
  final bool oppositeL;
  /// 轉彎收窄成單線道的位置（路徑座標 s，v2.0.13）：之後只畫本車道（白色實線），外側線與路緣不畫
  final double? collapseAt;
  const LaneLines(this.l0, this.l1, this.l2, this.l3, this.fromModel, {this.noLeft = false, this.noRight = false,
    double? edgeMixL, double? edgeMixR, this.edgeL, this.edgeR, this.mergeL = false, this.mergeR = false,
    this.oppositeL = false, this.collapseAt})
      : edgeMixL = edgeMixL ?? (noLeft ? 1 : 0), edgeMixR = edgeMixR ?? (noRight ? 1 : 0);
}

/// 畫面用的防跳動狀態（v2.0.11，2026-11-22 依使用者回報：停車時路緣與車道數跳來跳去）。
/// openpilot 的畫法是車道線透明度 = 機率、路緣透明度 = 1 − 標準差，不做「有 / 沒有」的二選一，所以模型抖動時只會稍微變淡變濃；
/// opview 的 3D 畫面要決定「畫幾條車道、外側是路緣還是車道線」，所以改成：
///   ① 機率、標準差先做時間平滑（時間常數 0.5 秒）再判斷，並有進出門檻（車道線 0.35 進 / 0.25 出，路緣標準差 0.9 進 / 1.1 出）
///   ② 「旁邊沒車道（畫路緣）」要連續成立 1.5 秒才切換
///   ③ 停車（< 0.5 m/s）時不切換：停車時模型輸出抖動最大，路口機車、行人、斑馬線最容易讓路緣忽近忽遠
///   ④ 外側線白 ↔ 紅、內側線虛 ↔ 實用 0.4 秒漸變，不會一幀跳過去
/// 只在畫面（smooth = true）用；測試（smooth = false）維持逐幀判斷，結果才可預期
class _LaneStability {
  final probS = List<double?>.filled(4, null);
  final stdS = List<double?>.filled(2, null);
  final lineOn = List<bool>.filled(4, false);
  final edgeOn = List<bool>.filled(2, false);
  final noLane = [false, false];
  final since = <DateTime?>[null, null];
  final mix = [0.0, 0.0];
  /// 已經有過一次判斷（第一次不受停車凍結、不等 1.5 秒）
  bool init = false;
}
var _stab = _LaneStability();

/// 指數平滑（依實際經過時間，和更新頻率無關）
double _ema(double? prev, double x, double dt, double tau) =>
    prev == null ? x : prev + (x - prev) * (1 - math.exp(-dt / tau));

/// 路緣判定的遲滯（上一次是否判定為「旁邊沒車道」）
bool _noLeftLane = false, _noRightLane = false;
/// 路緣與本車道線合併（遲滯：0.8 m 進、1.1 m 出）
bool _mergeLeft = false, _mergeRight = false;
/// 最近一次在本車道左側看到對向來車（v2.0.13）
DateTime? _oncomingLeftAt;

/// 測試用：重設路緣判定的遲滯
void resetLaneEdgeState() {
  _noLeftLane = false; _noRightLane = false; _polyState.clear(); _settled.clear(); _settledAt = null;
  _mergeLeft = false; _mergeRight = false; _oncomingLeftAt = null;
  _stab = _LaneStability();
  _junc = _JunctionState();
  _curve = _CurveState();
  _world = _WorldState();
  _leadProb.clear();
}

/// 防跳動用的常數（見 [_LaneStability]）
const _probTau = .5, _lineOnProb = .35, _lineOffProb = .25, _edgeOnStd = .9, _edgeOffStd = 1.1;
const _noLaneHold = Duration(milliseconds: 1500), _edgeFade = .4, _stoppedSpeed = .5;
/// 路緣與本車道線合併的距離（m，遲滯）
const _mergeEnter = .8, _mergeExit = 1.1;
/// 路緣只信這個距離內（m）：更遠改成和本車道線平行（模型遠處路緣抖動，擬合後彎來彎去）；[_edgeTrustBlend] m 內漸變
const _edgeTrust = 30.0, _edgeTrustBlend = 6.0;
/// 對向車道判定：左側對向來車多久內有效
const _oncomingHold = Duration(seconds: 15);

/// 路緣離本車道線多近就算「旁邊沒車道」（m）：進入 2.6、離開 3.0（防閃爍）
const _noLaneEnter = 2.6, _noLaneExit = 3.0;

/// 由 modelV2 laneLines 組出 4 條車道線；機率 < 0.3 的線用相鄰線 ± 車道寬補，
/// 量到的寬度不合理（0–45 m 任一處 < 2.5 或 > 5 m）整條改用車道寬，避免外側線亂跳
/// [smooth]：車道線做柔化（[_settleLine]：重新擬合＋時間平滑；畫面用。測試不平滑，結果才可預期）
LaneLines laneLinesFrom(UIState s, double laneW, double Function(double) center,
    {bool stale = false, bool smooth = false}) {
  // 畫面用（smooth）：依實際經過時間平滑、停車時不切換（見 [_LaneStability]）
  final live = smooth && !stale;
  final now = DateTime.now();
  final dt = !live || _settledAt == null ? 1.0
      : (now.difference(_settledAt!).inMicroseconds / 1e6).clamp(0.0, 1.0).toDouble();
  if (live) _settledAt = now;
  final hold = live && _stab.init && s.vEgo < _stoppedSpeed; // 停車：維持上一次的判斷
  bool valid(int i) => !stale && s.laneLineProbs.length > i &&
      s.laneLineX[i].length > 2 && s.laneLineY[i].length == s.laneLineX[i].length;
  final on = List<bool>.generate(4, (i) {
    if (!valid(i)) return false;
    final raw = s.laneLineProbs[i];
    if (!live) return raw >= .3;
    final p = _stab.probS[i] = _ema(_stab.probS[i], raw, dt, _probTau);
    if (!hold) _stab.lineOn[i] = _stab.lineOn[i] ? p >= _lineOffProb : p >= _lineOnProb;
    return _stab.lineOn[i];
  });
  double Function(double)? line(int i) =>
      on[i] ? _fitLine(s.laneLineX[i], s.laneLineY[i], smoothKey: smooth ? i : null) : null;
  final m1 = line(1), m2 = line(2);
  final fromModel = m1 != null || m2 != null;
  late final double Function(double) l1, l2;
  if (m1 != null && m2 != null) {
    l1 = m1;
    // 本車道寬不合理時以左線為準
    l2 = _widthOk(m1, m2, true) ? m2 : (d) => m1(d) + laneW;
  } else if (m1 != null) {
    l1 = m1; l2 = (d) => m1(d) + laneW;
  } else if (m2 != null) {
    l2 = m2; l1 = (d) => m2(d) - laneW;
  } else {
    l1 = (d) => center(d) - laneW / 2; l2 = (d) => center(d) + laneW / 2;
  }
  final m0 = line(0), m3 = line(3);
  final double Function(double) lane0 = m0 != null && _widthOk(l1, m0, false) ? m0 : (d) => l1(d) - laneW;
  final double Function(double) lane3 = m3 != null && _widthOk(l2, m3, true) ? m3 : (d) => l2(d) + laneW;
  // 路緣（roadEdges[0] 左、[1] 右；標準差 < 1 才用）：離本車道線不到 2.6 m（容不下一個車道）→ 那一側沒有車道
  bool edgeOk(int i) {
    if (stale || !fromModel || s.roadEdgeStds.length <= i ||
        s.roadEdgeX[i].length <= 2 || s.roadEdgeY[i].length != s.roadEdgeX[i].length) {
      return false;
    }
    final raw = s.roadEdgeStds[i];
    if (!live) return raw < 1;
    final sd = _stab.stdS[i] = _ema(_stab.stdS[i], raw, dt, _probTau);
    if (!hold) _stab.edgeOn[i] = _stab.edgeOn[i] ? sd < _edgeOffStd : sd < _edgeOnStd;
    return _stab.edgeOn[i];
  }
  final edgeFits = [for (var i = 0; i < 2; i++)
    edgeOk(i) ? _fitLine(s.roadEdgeX[i], s.roadEdgeY[i], smoothKey: smooth ? 4 + i : null) : null];
  double edgeY(int i, double d) => edgeFits[i]?.call(d) ?? 0;
  const ref = 10.0; // 判定用的距離
  final rawLeft = edgeFits[0] != null && l1(ref) - edgeY(0, ref) < (_noLeftLane ? _noLaneExit : _noLaneEnter);
  final rawRight = edgeFits[1] != null && edgeY(1, ref) - l2(ref) < (_noRightLane ? _noLaneExit : _noLaneEnter);
  // 畫面用：連續成立 1.5 秒才切換、停車時不切換
  bool settle(int side, bool raw) {
    if (!live) return raw;
    final cur = _stab.noLane[side];
    if (raw == cur || hold) {
      _stab.since[side] = null;
      return cur;
    }
    final t0 = _stab.since[side] ??= now;
    if (!_stab.init || now.difference(t0) >= _noLaneHold) {
      _stab.noLane[side] = raw;
      _stab.since[side] = null;
    }
    return _stab.noLane[side];
  }
  // 判定為「沒車道」但這一幀沒有路緣可畫 → 這一幀照車道線畫（判定保留）
  final noLeft = settle(0, rawLeft) && edgeFits[0] != null;
  final noRight = settle(1, rawRight) && edgeFits[1] != null;
  if (!stale) { _noLeftLane = live ? _stab.noLane[0] : noLeft; _noRightLane = live ? _stab.noLane[1] : noRight; }
  if (live) {
    _stab.init = true;
    final step = dt / _edgeFade;
    _stab.mix[0] = (_stab.mix[0] + (noLeft ? step : -step)).clamp(0.0, 1.0).toDouble();
    _stab.mix[1] = (_stab.mix[1] + (noRight ? step : -step)).clamp(0.0, 1.0).toDouble();
  }
  // 路緣只信 30 m 內：更遠改成和本車道線平行（24–30 m 漸變）
  double edgeAt(int i, double d) {
    final e = edgeY(i, d);
    if (d <= _edgeTrust - _edgeTrustBlend) return e;
    final inner = i == 0 ? l1 : l2;
    final par = inner(d) + (edgeY(i, _edgeTrust) - inner(_edgeTrust));
    if (d >= _edgeTrust) return par;
    final k = (d - (_edgeTrust - _edgeTrustBlend)) / _edgeTrustBlend;
    return e + (par - e) * k;
  }
  // 路緣緊貼本車道線（10 m 處 < 0.8 m）：合併成一條（本車道線直接畫成紅色路緣）
  final gapL = l1(ref) - edgeY(0, ref), gapR = edgeY(1, ref) - l2(ref);
  final mergeL = noLeft && gapL < (_mergeLeft ? _mergeExit : _mergeEnter);
  final mergeR = noRight && gapR < (_mergeRight ? _mergeExit : _mergeEnter);
  if (!stale) { _mergeLeft = mergeL; _mergeRight = mergeR; }
  // 路緣至少離本車道線 0.3 m（平滑取小 / 取大，交會處不折角）；合併時就是本車道線
  double Function(double) o0 = mergeL ? l1 : noLeft ? (d) => _softMin(edgeAt(0, d), l1(d) - .3) : lane0;
  double Function(double) o3 = mergeR ? l2 : noRight ? (d) => _softMax(edgeAt(1, d), l2(d) + .3) : lane3;
  var i1 = l1, i2 = l2;
  if (live) {
    o0 = _settleLine(10, o0, dt); i1 = _settleLine(11, i1, dt);
    i2 = _settleLine(12, i2, dt); o3 = _settleLine(13, o3, dt);
  }
  return LaneLines(o0, i1, i2, o3, fromModel, noLeft: noLeft, noRight: noRight,
      edgeMixL: live ? _stab.mix[0] : null, edgeMixR: live ? _stab.mix[1] : null,
      edgeL: edgeFits[0], edgeR: edgeFits[1], mergeL: mergeL, mergeR: mergeR);
}

/// 雙向各一線道的路（v2.0.13）：模型常把中線當成左路緣（左邊畫成紅色路緣、沒有對向車道）。
/// 15 秒內在本車道左線外側 0.3–1.6 個車道寬看過對向來車（車頭方向 = 對向），就把左邊畫成一個對向車道：
/// 本車道左線畫雙黃線、外側畫一個車道寬的路面與白色外線。分隔島道路的對向也是對向車流，一樣這樣畫。
/// 只改畫面，左邊不算「可變換的車道」（不畫方向燈箭頭、盲點）
LaneLines applyOncomingLane(LaneLines ln, double laneW, List<SceneObject> scene, {DateTime? now}) {
  final t = now ?? DateTime.now();
  for (final o in scene) {
    if (o.heading != VehicleHeading.oncoming || o.d < 2 || o.d > 60) continue;
    final gap = ln.l1(o.d) - o.y;
    if (gap > .3 && gap < laneW * 1.6) _oncomingLeftAt = t;
  }
  final seen = _oncomingLeftAt != null && t.difference(_oncomingLeftAt!) <= _oncomingHold;
  if (!seen || !ln.noLeft) return ln;
  return LaneLines((d) => ln.l1(d) - laneW, ln.l1, ln.l2, ln.l3, ln.fromModel, noLeft: false, noRight: ln.noRight,
      edgeMixL: 0, edgeMixR: ln.edgeMixR, edgeL: ln.edgeL, edgeR: ln.edgeR, mergeR: ln.mergeR, oppositeL: true);
}

// ───────────────────────── 路口 / 轉彎（v2.0.13） ─────────────────────────

/// 路口顯示的車速上限（m/s，約 43 km/h）：高速時打方向燈是變換車道，不是轉彎
const junctionMaxSpeed = 12.0;
/// 方向燈關掉（或觸發條件消失）後保留多久、淡入淡出時間（秒）
const junctionHold = Duration(milliseconds: 1500);
const junctionFade = .5;

/// 模型路徑（相機座標 x 前、y 右）→ (d, y) 折線（d = x − 1.52，radarState 基準），只取沿路徑 [maxLen] 公尺內。
/// 急轉時 x 不再增加、y 一直變大，所以用折線而不是 y = f(x)
List<(double, double)> pathPolyline(List<double> xs, List<double> ys, {double maxLen = 60}) {
  final out = <(double, double)>[];
  var len = 0.0;
  for (var i = 0; i < xs.length && i < ys.length; i++) {
    if (!xs[i].isFinite || !ys[i].isFinite) break;
    final p = (xs[i] - radarToCamera, ys[i]);
    if (out.isNotEmpty) {
      len += math.sqrt(math.pow(p.$1 - out.last.$1, 2) + math.pow(p.$2 - out.last.$2, 2));
      if (len > maxLen) break;
    }
    out.add(p);
  }
  return out;
}

/// 路徑方向（相對本車正前方，rad，右正）第一次達到 [deg] 度的位置（前方距離 d）；沒有回傳 null。
/// [right]：true 只看右轉、false 只看左轉、null 兩邊都看。路徑點太密時（低速）每 1.5 m 取一段，避免雜訊
double? pathTurnPoint(List<(double, double)> pl, double deg, {bool? right, double maxD = 40}) {
  if (pl.length < 2) return null;
  final lim = deg * math.pi / 180;
  var a = pl.first;
  for (var i = 1; i < pl.length; i++) {
    final b = pl[i];
    final dd = b.$1 - a.$1, dy = b.$2 - a.$2;
    if (dd * dd + dy * dy < 1.5 * 1.5) continue;
    if (a.$1 > maxD) return null;
    final h = math.atan2(dy, dd);
    if ((right != false && h >= lim) || (right != true && h <= -lim)) return a.$1;
    a = b;
  }
  return null;
}

/// 路口中心距離：模型路徑轉 30° 的位置 [turnD] 推算（右側通行：右轉切進橫向道路近側車道、左轉切進遠側）。
/// 沒有轉彎點回傳 null
double? junctionCenter({required double? turnD, required bool right, required double width}) {
  if (turnD == null) return null;
  final c = right ? turnD + width / 2 - 3 : turnD + 1;
  return c.clamp(0.0, 40.0).toDouble();
}

/// 路口畫面資料
class JunctionView {
  /// 0–1 漸變
  final double alpha;
  /// true = 有橫向道路（打方向燈的路口）；false = 只有沿路徑的轉彎車道
  final bool cross;
  /// 轉彎方向（右轉）
  final bool right;
  /// 轉彎另一側也有道路（十字）；false = T 字
  final bool otherSide;
  /// 路口中心距離、橫向道路寬（m）、停止線距離（本車道線畫到這裡）
  final double dist, width, dStop;
  /// 模型路徑折線 (d, y)
  final List<(double, double)> path;
  const JunctionView({required this.alpha, required this.cross, required this.right, required this.otherSide,
    required this.dist, required this.width, required this.dStop, required this.path});
}

class _JunctionState {
  double alpha = 0;
  double? dist;
  bool cross = false, right = false, otherSide = true;
  DateTime? last, lastTrigger;
  /// 另一側路緣判斷和目前相反持續了多久（秒）
  double flipT = 0;
}

/// 路口另一側有沒有路（v2.0.13，依使用者建議用路緣判定）：在路口範圍（[d0]–[d1]）取樣模型路緣，
/// 路緣都貼著本方向道路（離本車道線不到一個車道寬 + 1 m）→ 那一側是連續的路緣，沒有路（T 字）；
/// 路緣離開、或標準差太大不可靠（路口處路緣通常會散開）→ 有路（十字）。[left]：判斷左側
bool junctionSideOpen(LaneLines ln, double laneW, double d0, double d1, {required bool left}) {
  final e = left ? ln.edgeL : ln.edgeR;
  if (e == null) return true;
  final a = math.max(d0, 3.0), b = math.max(d1, a + 4);
  var hug = 0, n = 0;
  for (var i = 0; i <= 4; i++) {
    final d = a + (b - a) * i / 4;
    final gap = left ? ln.l1(d) - e(d) : e(d) - ln.l2(d);
    if (!gap.isFinite) continue;
    n++;
    if (gap < laneW + 1.0) hug++;
  }
  return n == 0 || hug < n - 1; // 5 點裡至少 4 點貼著才算沒有路
}
var _junc = _JunctionState();

/// 路口 / 轉彎判斷（每次畫面更新呼叫一次；依實際經過時間漸變）。不用顯示時回傳 null。
///   ・打方向燈、車速 < 43 km/h，而且「本車道兩條線都看不到」或「模型路徑往方向燈那邊轉 30° 以上（35 m 內）」→ 路口
///     另一側：剛進入時那一側判斷「旁邊沒車道」（路緣貼著本車道）→ 沒有路（T 字），否則十字
///   ・沒打方向燈但模型路徑急轉 45° 以上（30 m 內）、低速 → 只畫沿路徑的轉彎車道（停車場、彎道）
JunctionView? updateJunction(UIState s, LaneLines ln, double laneW,
    {bool stale = false, bool signalAhead = false, DateTime? now}) {
  final t = now ?? DateTime.now();
  final dt = _junc.last == null ? 0.0 : (t.difference(_junc.last!).inMicroseconds / 1e6).clamp(0.0, .5).toDouble();
  _junc.last = t;
  final pl = !stale && s.pathX.length > 2 && s.pathY.length == s.pathX.length
      ? pathPolyline(s.pathX, s.pathY) : const <(double, double)>[];
  final blink = s.leftBlinker == s.rightBlinker ? 0 : s.rightBlinker ? 1 : -1; // 雙黃燈不算
  final slow = s.vEgo < junctionMaxSpeed;
  final turn30 = blink == 0 ? null : pathTurnPoint(pl, 30, right: blink > 0, maxD: 35);
  // 前方有號誌路口（2026-11-23）：一打方向燈就進入，不必等路徑轉 30°
  final trigCross = !stale && slow && blink != 0 && (!ln.fromModel || turn30 != null || signalAhead);
  final sharpR = pathTurnPoint(pl, 45, right: true, maxD: 30), sharpL = pathTurnPoint(pl, 45, right: false, maxD: 30);
  final trigTurn = !stale && slow && !trigCross && (sharpR != null || sharpL != null);
  if (trigCross) {
    if (!_junc.cross || _junc.alpha <= 0) {
      // 剛進入：有號誌先當十字路口；否則用「旁邊沒車道」的判斷（之後都依路緣修正）
      _junc.otherSide = signalAhead || !(blink > 0 ? ln.noLeft : ln.noRight);
      _junc.flipT = 0;
    }
    _junc.cross = true;
    _junc.right = blink > 0;
    _junc.lastTrigger = t;
  } else if (trigTurn) {
    if (_junc.alpha <= 0) {
      _junc.cross = false;
      _junc.right = sharpR != null && (sharpL == null || sharpR <= sharpL);
    }
    _junc.lastTrigger = t;
  }
  final active = _junc.lastTrigger != null && t.difference(_junc.lastTrigger!) < junctionHold;
  _junc.alpha = (_junc.alpha + (active ? dt : -dt) / junctionFade).clamp(0.0, 1.0).toDouble();
  if (active && _junc.alpha <= 0 && dt == 0) _junc.alpha = .01; // 第一幀（沒有 dt）也開始淡入
  if (_junc.alpha <= 0) {
    _junc.dist = null;
    _junc.cross = false;
    return null;
  }
  final w = (laneW * 4).clamp(10.0, 16.0).toDouble(); // 橫向道路：雙向各兩車道
  final tp = pathTurnPoint(pl, 30, right: _junc.right, maxD: 40);
  final est = _junc.cross ? junctionCenter(turnD: tp, right: _junc.right, width: w) : tp;
  final prev = _junc.dist;
  _junc.dist = prev == null ? (est ?? (_junc.cross ? 14.0 : 6.0))
      : est != null ? prev + (est - prev) * (1 - math.exp(-dt / .6))
      : prev - s.vEgo * dt; // 看不到轉彎點：照本車車速往前移
  final dist = _junc.dist = _junc.dist!.clamp(-10.0, 45.0).toDouble();
  // T 字 / 十字：路口範圍的另一側路緣（持續 0.8 秒才改，避免路緣抖動時來回跳）
  if (_junc.cross && !stale) {
    final open = junctionSideOpen(ln, laneW, dist - w / 2, dist + w / 2, left: _junc.right);
    _junc.flipT = open == _junc.otherSide ? 0 : _junc.flipT + dt;
    if (_junc.flipT >= .8) { _junc.otherSide = open; _junc.flipT = 0; }
  }
  return JunctionView(alpha: _junc.alpha, cross: _junc.cross, right: _junc.right, otherSide: _junc.otherSide,
      dist: dist, width: w, dStop: _junc.cross ? dist - w / 2 - 4.5 : dist - 2, path: pl);
}

// ── 轉彎車道（v2.0.13 第三版，2026-11-23，依使用者回報：轉彎時車道線還是亂畫）──
//
// 原因：openpilot 的車道線是「每個前方距離一個橫向位置」（固定 x 取樣），轉彎時車道線往側邊掃，
// opview 的二次曲線擬合（和時間平滑）會把它拉成橫躺、扭曲的線；而且擬合用到遠處的點，近處也跟著歪。
// 模型的行駛路徑（modelV2.position）是依時間取樣，轉超過 90° 也表達得出來。
// 作法：路徑開始轉彎時，車道改成「沿路徑、和路徑保持固定橫向距離」：
//   ・路徑座標 (s 弧長、o 往右的橫向距離) → 地面 (d, y)：路徑點 + o × 路徑法線（頂點法線內插，轉角處平順）
//   ・四條車道線在路徑座標是固定值：轉彎前（直行時）量到的「車道線 − 路徑」6 m 處的距離，
//     不合理（車道寬不在 2.4–4.6 m）時用預設（本車道 ± 半個車道寬、旁邊各一個車道寬）
//   ・（同日依使用者建議）要彎入的路車道數不知道：轉彎點（路徑偏 10°）之後 6 m 內收窄成只剩本車道（單線道），
//     轉入、路徑回直後再漸變回模型車道線資料（新那條路的實際車道數）
//   ・畫的時候用 [_PathCamera]：原本的路面、本車道、虛線、路緣、盲點、方向燈箭頭畫法全部沿用，所以車道會跟著路徑彎過去
//   ・啟用：路徑在 35 m 內轉到 15° 以上；關閉：12° 以下持續 1 秒。進出時 0.4 秒漸變
//     （漸變中車道 = α × 固定間距 + (1 − α) × 模型車道線，都在路徑座標）
//   ・打方向燈的路口畫面（[updateJunction]）停止線以內的車道也用這個畫法
const curveOnDeg = 15.0, curveOffDeg = 12.0, curveFade = .4, curveRef = 6.0;
/// 前方有號誌路口時的啟用角度
const curveOnSignalDeg = 10.0;
/// 轉彎點（路徑偏離正前方這個角度）之後 [curveNarrow] m 內收窄成單線道
const curveStartDeg = 10.0, curveNarrow = 6.0;
const curveOffHold = Duration(seconds: 1);

/// 沿模型路徑的座標系
class CurveFrame {
  final List<(double, double)> pts;
  /// 累積弧長（起點 = 第一點的 d，直行時 s ≈ d）
  final List<double> arc;
  /// 頂點法線（往右）
  final List<(double, double)> normals;
  CurveFrame._(this.pts, this.arc, this.normals);

  /// 路徑最小轉彎半徑（m，每 3 m 以上一段估一次）與轉向（右轉 > 0）；沒有彎回傳 (∞, 0)
  (double, int) minRadius() {
    var minR = double.infinity;
    var turn = 0.0;
    var i = 0;
    double? lastH;
    double lastS = arc[0];
    for (var j = 1; j < pts.length; j++) {
      if (arc[j] - arc[i] < 3 && j < pts.length - 1) continue;
      final h = math.atan2(pts[j].$2 - pts[i].$2, pts[j].$1 - pts[i].$1);
      final sMid = (arc[i] + arc[j]) / 2;
      if (lastH != null) {
        var dh = h - lastH;
        if (dh > math.pi) dh -= 2 * math.pi;
        if (dh < -math.pi) dh += 2 * math.pi;
        turn += dh;
        if (dh.abs() > 1e-3) minR = math.min(minR, (sMid - lastS) / dh.abs());
      }
      lastH = h;
      lastS = sMid;
      i = j;
    }
    return (minR, turn > .05 ? 1 : turn < -.05 ? -1 : 0);
  }

  /// 路徑折線 → 座標系；點太近（< 0.5 m）的先合併。少於 2 點回傳 null
  static CurveFrame? from(List<(double, double)> pl) {
    final pts = <(double, double)>[];
    for (final p in pl) {
      if (pts.isEmpty) { pts.add(p); continue; }
      final (ad, ay) = pts.last;
      if ((p.$1 - ad) * (p.$1 - ad) + (p.$2 - ay) * (p.$2 - ay) >= .25) pts.add(p);
    }
    if (pts.length < 2) return null;
    final arc = <double>[pts.first.$1];
    final segN = <(double, double)>[];
    for (var i = 1; i < pts.length; i++) {
      final dd = pts[i].$1 - pts[i - 1].$1, dy = pts[i].$2 - pts[i - 1].$2;
      final l = math.sqrt(dd * dd + dy * dy);
      arc.add(arc.last + l);
      segN.add((-dy / l, dd / l)); // 切線 (dd, dy) 的右側法線
    }
    final normals = <(double, double)>[];
    for (var i = 0; i < pts.length; i++) {
      final a = segN[math.max(0, i - 1)], b = segN[math.min(segN.length - 1, i)];
      var nd = a.$1 + b.$1, ny = a.$2 + b.$2;
      final l = math.sqrt(nd * nd + ny * ny);
      if (l < 1e-6) { nd = b.$1; ny = b.$2; } else { nd /= l; ny /= l; }
      normals.add((nd, ny));
    }
    return CurveFrame._(pts, arc, normals);
  }

  /// 路徑方向和起點方向相差 [rad] 的弧長；一直沒到回傳終點弧長
  double sAtTurn(double rad) {
    double? h0;
    var i = 0;
    for (var j = 1; j < pts.length; j++) {
      if (arc[j] - arc[i] < 1.5) continue;
      final h = math.atan2(pts[j].$2 - pts[i].$2, pts[j].$1 - pts[i].$1);
      h0 ??= h;
      var dh = (h - h0).abs();
      if (dh > math.pi) dh = 2 * math.pi - dh;
      if (dh >= rad) return arc[i];
      i = j;
    }
    return arc.last;
  }

  /// 路徑座標 (s, o) → 地面 (d, y)；超出路徑兩端沿頭尾線段延伸
  (double, double) map(double s, double o) {
    final n = pts.length;
    if (s <= arc[0] || s >= arc[n - 1]) {
      final first = s <= arc[0];
      final i0 = first ? 0 : n - 2;
      final (ad, ay) = pts[i0];
      final (bd, by) = pts[i0 + 1];
      final l = arc[i0 + 1] - arc[i0];
      final td = (bd - ad) / l, ty = (by - ay) / l;
      final base = first ? pts[0] : pts[n - 1];
      final ds = s - (first ? arc[0] : arc[n - 1]);
      return (base.$1 + td * ds - ty * o, base.$2 + ty * ds + td * o);
    }
    var i = 0;
    while (i < n - 2 && arc[i + 1] < s) {
      i++;
    }
    final t = (s - arc[i]) / (arc[i + 1] - arc[i]);
    final (ad, ay) = pts[i];
    final (bd, by) = pts[i + 1];
    final pd = ad + (bd - ad) * t, py = ay + (by - ay) * t;
    var nd = normals[i].$1 + (normals[i + 1].$1 - normals[i].$1) * t;
    var ny = normals[i].$2 + (normals[i + 1].$2 - normals[i].$2) * t;
    final l = math.sqrt(nd * nd + ny * ny);
    if (l > 1e-6) { nd /= l; ny /= l; }
    return (pd + o * nd, py + o * ny);
  }
}

/// 用路徑座標畫：(d, y) 當成 (弧長, 橫向距離)，換成地面點再投影
class _PathCamera extends LaneCamera {
  final CurveFrame frame;
  _PathCamera(LaneCamera c, this.frame) : super._(c.camBack, c.camHeight, c.pitch, c.f, c.cx, c.cy, c.yaw);
  @override
  Offset? project(double d, double y, double z) {
    final (gd, gy) = frame.map(d, y);
    return super.project(gd, gy, z);
  }
}

class CurveView {
  final CurveFrame frame;
  /// 路徑座標的車道線
  final LaneLines lanes;
  final double alpha;
  /// 車道畫到這個弧長（m）
  final double drawTo;
  /// 轉彎點（路徑偏 10° 的前方距離；路徑沒轉彎 = ∞）與轉向（右轉 1、左轉 −1、沒彎 0）
  final double turnAt;
  final int dir;
  const CurveView(this.frame, this.lanes, this.alpha, [this.drawTo = 50, this.turnAt = double.infinity, this.dir = 0]);
}

class _CurveState {
  double alpha = 0;
  bool on = false;
  DateTime? last, belowSince;
  /// 直行時量到的「車道線 − 路徑」距離（l0, l1, l2, l3）
  List<double>? offsets;
}

var _curve = _CurveState();

/// 「車道線 − 路徑」的固定距離是否合理：l0 < l1 < l2 < l3，車道寬 2.4–4.6 m，本車道包含路徑
bool _curveOffsetsOk(List<double> o) {
  bool w(double a, double b) => b - a >= 2.4 && b - a <= 4.6;
  return w(o[1], o[2]) && o[1] < .6 && o[2] > -.6 && (o[0] <= o[1]) && (o[3] >= o[2]); // 路緣合併時 l0 = l1
}

/// 每次畫面更新呼叫一次。路徑沒有轉彎（而且漸變結束）回傳 null（照原本畫法）
CurveView? updateCurve(UIState s, LaneLines ln, double laneW, double Function(double) center,
    {bool signalAhead = false, bool force = false, bool auto = true, bool smooth = false, DateTime? now}) {
  final t = now ?? DateTime.now();
  final dt = _curve.last == null ? 0.0 : (t.difference(_curve.last!).inMicroseconds / 1e6).clamp(0.0, .5).toDouble();
  _curve.last = t;
  final raw = s.pathX.length > 2 && s.pathY.length == s.pathX.length
      ? pathPolyline(s.pathX, s.pathY, maxLen: 90) : const <(double, double)>[];
  // 畫面用：路徑依時間平滑（[smoothPathWorld]，預測軌跡不再亂甩）
  final pl = smooth ? smoothPathShape(smoothPathWorld(raw)) : raw;
  // 前方有號誌路口（2026-11-23）：路徑轉 10° 就啟用（路口轉彎早一點切換，車道線比較不會先亂掉）
  // 路口畫面（打方向燈、低速，[updateJunction]）：直接啟用（[force]）
  // 沒打方向燈：只有低速（[curveAutoMaxSpeed] 以下，[auto]）才自動切換；一般道路的彎道照模型車道線畫（2026-11-24）
  final turning = force || (auto && pathTurnPoint(pl, signalAhead ? curveOnSignalDeg : curveOnDeg, maxD: 35) != null);
  final stillTurning = pathTurnPoint(pl, curveOffDeg, maxD: 35) != null;
  if (turning) {
    _curve.on = true;
    _curve.belowSince = null;
  } else if (_curve.on && !stillTurning) {
    _curve.belowSince ??= t;
    if (t.difference(_curve.belowSince!) >= curveOffHold) _curve.on = false;
  } else {
    _curve.belowSince = null;
  }
  // 還沒轉彎（α = 0）時持續量「車道線 − 路徑」的距離；轉彎中固定不動
  if (_curve.alpha <= 0 && !_curve.on) {
    final o = [for (final l in [ln.l0, ln.l1, ln.l2, ln.l3]) l(curveRef) - center(curveRef)];
    if (_curveOffsetsOk(o)) {
      final prev = _curve.offsets;
      _curve.offsets = prev == null ? o : [for (var i = 0; i < 4; i++) prev[i] + (o[i] - prev[i]) * .3];
    }
  }
  _curve.alpha = (_curve.alpha + (_curve.on ? dt : -dt) / curveFade).clamp(0.0, 1.0).toDouble();
  if (_curve.on && _curve.alpha <= 0 && dt == 0) _curve.alpha = .01; // 第一幀（沒有 dt）也開始
  if (_curve.alpha <= 0) return null;
  final frame = CurveFrame.from(pl);
  if (frame == null) return null;
  final fixed = [...(_curve.offsets ?? [-1.5 * laneW, -.5 * laneW, .5 * laneW, 1.5 * laneW])];
  // 急彎：內側的車道線離路徑不能超過最小轉彎半徑的 80%，否則會折回來（右轉內側是 +、左轉內側是 −）
  final (minR, dir) = frame.minRadius();
  if (dir != 0 && minR.isFinite) {
    final lim = math.max(1.0, minR * .8);
    for (var i = 0; i < 4; i++) {
      if (dir > 0 && fixed[i] > lim) fixed[i] = lim;
      if (dir < 0 && fixed[i] < -lim) fixed[i] = -lim;
    }
  }
  final a = _curve.alpha;
  // 轉彎點之後收窄成單線道：外側兩條線併到本車道線上
  // 路徑還沒轉彎（路口畫面強制啟用時）：不收窄
  final sT = pathTurnPoint(pl, curveStartDeg, maxD: 60) ?? double.infinity;
  double narrow(double s) => ((s - sT) / curveNarrow).clamp(0.0, 1.0).toDouble();
  double fixedAt(int i, double s) => switch (i) {
    0 => fixed[0] + (fixed[1] - fixed[0]) * narrow(s),
    3 => fixed[3] + (fixed[2] - fixed[3]) * narrow(s),
    _ => fixed[i],
  };
  double Function(double) lane(int i, double Function(double) l) =>
      a >= 1 ? (d) => fixedAt(i, d) : (d) => a * fixedAt(i, d) + (1 - a) * (l(d) - center(d));
  return CurveView(frame, LaneLines(lane(0, ln.l0), lane(1, ln.l1), lane(2, ln.l2), lane(3, ln.l3), ln.fromModel,
      noLeft: ln.noLeft, noRight: ln.noRight, edgeMixL: ln.edgeMixL, edgeMixR: ln.edgeMixR,
      mergeL: ln.mergeL, mergeR: ln.mergeR, oppositeL: ln.oppositeL,
      collapseAt: a >= 1 && sT.isFinite ? sT + curveNarrow : null), a,
      curveDrawTo(frame, sT), sT, dir);
}

/// 轉彎車道畫到多遠（路徑弧長，2026-11-23 依使用者：轉彎過度）：
/// 路徑終點、路徑轉到 [curveMaxTurnDeg] 的地方、轉彎點後 [curveAfterTurn] m 取最近的，至少 12 m、最多 50 m。
/// 追車視角下轉了 90° 的路會變成地平線上一條橫線（看起來像轉過頭），所以只畫到彎進去的那一段
const curveMaxTurnDeg = 70.0, curveAfterTurn = 22.0;
double curveDrawTo(CurveFrame f, double sT) {
  var to = math.min(50.0, f.arc.last);
  to = math.min(to, f.sAtTurn(curveMaxTurnDeg * math.pi / 180));
  if (sT.isFinite) to = math.min(to, sT + curveAfterTurn);
  return math.max(12.0, to);
}

// ── 轉彎動畫（2026-11-23 晚，依使用者：像特斯拉那樣滑順的轉彎動畫附車道線）──
//
// 特斯拉的做法是把看到的道路放在「世界座標」，本車轉彎時是車在地圖上轉、路不動，所以畫面上整條路平順地轉過去。
// opview 這樣做：
//   ・本車位置 / 方向用車速 + 轉向角速度（[UIState.egoYawRate]）每幀積分（[LanePose]）
//   ・路徑開始轉彎時，把「轉彎前的直向車道」（模型車道線，那時還可靠）取樣存起來，記下當時的位置（[LaneSnapshot]）
//   ・轉彎中直向車道一律畫這份存起來的（[_SnapCamera] 依本車現在的位置換算），不再用彎道中亂跳的模型車道線；
//     本車轉 90° 時，原本那條路在畫面上就跟著平順地轉到旁邊
//   ・要轉進去的路：沿模型路徑的單線道分支（[updateCurve]），轉完路徑回直後與模型車道線交叉淡入淡出

/// 本車在世界座標的位置（x 前、y 右，起點 = 開始積分時的本車）與方向（rad，右正）
class LanePose {
  double x, y, h;
  LanePose([this.x = 0, this.y = 0, this.h = 0]);
  LanePose copy() => LanePose(x, y, h);

  /// 本車座標 (d 前, y 右) → 世界
  (double, double) toWorld(double d, double yy) {
    final c = math.cos(h), s = math.sin(h);
    return (x + d * c - yy * s, y + d * s + yy * c);
  }

  /// 世界 → 本車座標
  (double, double) toLocal(double wx, double wy) {
    final c = math.cos(h), s = math.sin(h), dx = wx - x, dy = wy - y;
    return (dx * c + dy * s, -dx * s + dy * c);
  }

  /// 前進 [dt] 秒：車速 [v]（m/s）、轉向角速度 [w]（rad/s，右正）
  void step(double v, double w, double dt) {
    final hm = h + w * dt / 2; // 中點方向
    x += v * dt * math.cos(hm);
    y += v * dt * math.sin(hm);
    h += w * dt;
  }
}

/// 存起來的直向車道（取樣後的車道線，座標是存的時候的本車座標）
class LaneSnapshot {
  final LanePose pose;
  final LaneLines lanes;
  LaneSnapshot(this.pose, this.lanes);

  static const _d0 = -16.0, _step = 2.0, _n = 34; // -16 … 50 m

  /// 把 [ln]（會跟著每幀資料變的函式）取樣成固定的折線
  factory LaneSnapshot.capture(LanePose pose, LaneLines ln) {
    double Function(double) freeze(double Function(double) f) {
      final ys = [for (var i = 0; i < _n; i++) f(_d0 + i * _step)];
      return (d) {
        final t = ((d - _d0) / _step).clamp(0.0, _n - 1.0).toDouble();
        final i = math.min(t.floor(), _n - 2);
        return ys[i] + (ys[i + 1] - ys[i]) * (t - i);
      };
    }
    return LaneSnapshot(pose.copy(), LaneLines(freeze(ln.l0), freeze(ln.l1), freeze(ln.l2), freeze(ln.l3), ln.fromModel,
        noLeft: ln.noLeft, noRight: ln.noRight, edgeMixL: ln.edgeMixL, edgeMixR: ln.edgeMixR,
        mergeL: ln.mergeL, mergeR: ln.mergeR, oppositeL: ln.oppositeL));
  }
}

/// 存起來的車道座標 → 本車現在的座標，再投影
class _SnapCamera extends LaneCamera {
  final LanePose from, to;
  _SnapCamera(LaneCamera c, this.from, this.to) : super._(c.camBack, c.camHeight, c.pitch, c.f, c.cx, c.cy, c.yaw);
  @override
  Offset? project(double d, double y, double z) {
    final (wx, wy) = from.toWorld(d, y);
    final (ld, ly) = to.toLocal(wx, wy);
    return super.project(ld, ly, z);
  }
}

class _WorldState {
  final pose = LanePose();
  DateTime? last;
  LaneSnapshot? snap;
  /// 轉彎點（存的那份車道的座標）與轉向
  double cut = double.infinity;
  int dir = 0;
  /// 存起來的車道顯示比例：轉彎中 0.4 秒升到 1，路徑轉完（沒有轉彎點）0.4 秒降到 0、換回模型車道線
  double fade = 0;
  /// 這一幀的時間間隔（s）
  double dt = 0;
  /// 最後一次看得到本車道線時的車道（停等紅燈、路口模型車道線消失時接著畫這份，見 [laneHoldDist]）
  LaneSnapshot? good;
  /// 路口標示（停止線、斑馬線、橫向道路）的位置：停止線在這個位置、往前是路口（見 [updateJunctionMark]）
  LanePose? mark;
  DateTime? stoppedSince;
  /// 攝影機方向（世界座標，跟著本車方向但慢一點）
  double? camH;
  /// 平滑後的模型路徑（世界座標，每 1.5 m 一點，見 [smoothPathWorld]）
  List<(double, double)>? path;
  /// 變換車道動畫：車道整組的橫向偏移（m）與剩下的時間（見 [laneChangeSlide]）
  double slide = 0;
  double? egoCenter;
  /// 最後一次看得到本車道線的位置（沒有車道線時，[laneAssumeDist] 內照路徑畫一條假設的本車道）
  LanePose? lastLines;
  /// 停下來的時間（車速 < 0.5 m/s 開始）與「車道線消失後接著畫」的開關（見 [laneHoldStill]）
  DateTime? stillSince;
  bool holdLatch = false;
  /// 「車頭前方的路線」顯示比例（0 = 直向車道、1 = 只有路線），[routeFade] 秒內變過去
  double turnA = 0;
}

/// 直向車道 ↔ 車頭前方路線的切換時間（s）
const routeFade = .3;

/// 本車車尾的位置（m，車頭 = 0）；路線從這裡開始畫，經過車身底下接到車頭前方（2026-11-24）
const egoRearD = -4.4;

/// 車頭前方的路線（2026-11-24 第七版）：模型路徑（車頭之後的部分）形狀平滑（[smoothPathShape]）後，
/// 從車頭（d = 0）開始；起點方向對齊車頭，前 6 m 內把起點的方向偏差慢慢收掉（停車場低速時模型路徑起點常常斜一邊）
List<(double, double)> routeFrom(List<(double, double)> raw) {
  final sm = smoothPathShape([(0.0, 0.0), for (final p in raw) if (p.$1 > .5) p]);
  if (sm.length < 3) return sm;
  final h = <double>[];
  for (var i = 1; i < sm.length; i++) {
    final a = math.atan2(sm[i].$2 - sm[i - 1].$2, sm[i].$1 - sm[i - 1].$1);
    h.add(h.isEmpty ? a : h.last + wrapAngle(a - h.last));
  }
  final h0 = h.first;
  final out = <(double, double)>[(0.0, 0.0)];
  for (var i = 0; i < h.length; i++) {
    final x = math.min(1.0, i / 6);
    final a = h[i] - h0 * (1 - x * x * (3 - 2 * x));
    final (px, py) = out.last;
    out.add((px + math.cos(a), py + math.sin(a)));
  }
  return out;
}

/// 車道線消失後要停下來多久才接著畫最後看到的車道（有號誌路口時不用等）
const laneHoldStill = Duration(seconds: 1);

/// 攝影機落後本車方向的時間常數（s）與最大角度
const cameraLagTau = .45, cameraLagMax = 18 * math.pi / 180; // 2026-11-24：停車場迴轉時 30° 太誇張

/// 每幀更新攝影機方向，回傳落後角度（本車方向 − 攝影機方向，rad，右正）。資料延遲時慢慢回正
double updateCameraLag({bool stale = false}) {
  final w = _world;
  final h = w.pose.h;
  final dt = w.dt;
  final ch = w.camH ?? h;
  var lag = wrapAngle(h - ch);
  if (stale) lag *= .9;
  lag = (lag * math.exp(-dt / cameraLagTau)).clamp(-cameraLagMax, cameraLagMax).toDouble();
  w.camH = h - lag;
  return lag;
}

/// 模型路徑平滑（2026-11-24 依使用者：預測軌跡會亂甩）：路徑換到世界座標、依弧長每 1.5 m 取一點，
/// 和上一次平滑的路徑（從本車最近的點起算同樣的弧長）做時間平滑（τ 0.35 秒）；本車離上一次的路徑超過 5 m 就重來
const pathSmoothTau = .35;
List<(double, double)> smoothPathWorld(List<(double, double)> local, {double step = 1.5}) {
  final w = _world;
  final p = w.pose;
  if (local.length < 2) return local;
  List<(double, double)> resample(List<(double, double)> pts, int start) {
    final out = <(double, double)>[pts[start]];
    var (cx, cy) = pts[start];
    var i = start + 1;
    var need = step;
    while (i < pts.length) {
      final (bx, by) = pts[i];
      final l = math.sqrt((bx - cx) * (bx - cx) + (by - cy) * (by - cy));
      if (l >= need && l > 1e-9) {
        final t = need / l;
        cx += (bx - cx) * t;
        cy += (by - cy) * t;
        out.add((cx, cy));
        need = step;
      } else {
        need -= l;
        cx = bx;
        cy = by;
        i++;
      }
    }
    return out;
  }
  final nw = resample([for (final (d, y) in local) p.toWorld(d, y)], 0);
  final prev = w.path;
  var out = nw;
  if (prev != null && prev.length > 2 && w.dt > 0) {
    var bi = 0;
    var bd = double.infinity;
    for (var i = 0; i < prev.length; i++) {
      final dx = prev[i].$1 - nw.first.$1, dy = prev[i].$2 - nw.first.$2;
      final d2 = dx * dx + dy * dy;
      if (d2 < bd) { bd = d2; bi = i; }
    }
    if (bd < 25) {
      final q = resample(prev, bi);
      final a = 1 - math.exp(-w.dt / pathSmoothTau);
      out = [
        for (var k = 0; k < nw.length; k++)
          k < q.length ? (q[k].$1 + (nw[k].$1 - q[k].$1) * a, q[k].$2 + (nw[k].$2 - q[k].$2) * a) : nw[k],
      ];
      out[0] = nw[0];
    }
  }
  w.path = out;
  return [for (final (x, y) in out) p.toLocal(x, y)];
}

/// 路徑形狀平滑（2026-11-24 依使用者：轉彎時通道扭來扭去）：停車場、低速時模型路徑本身是 S 形抖動的。
/// 依弧長每 1 m 取點、算每段方向，方向做移動平均（前後各 [pathShapeWindow] m、兩次），再從起點照平滑後的方向
/// 重建折線：整體轉的角度不變，S 形小抖動消掉；曲率最大 1/4 m（迴轉半徑 4 m）
const pathShapeWindow = 4;
List<(double, double)> smoothPathShape(List<(double, double)> pts) {
  if (pts.length < 3) return pts;
  // 每 1 m 取點
  final rs = <(double, double)>[pts.first];
  var (cx, cy) = pts.first;
  var need = 1.0;
  for (var i = 1; i < pts.length;) {
    final (bx, by) = pts[i];
    final l = math.sqrt((bx - cx) * (bx - cx) + (by - cy) * (by - cy));
    if (l >= need && l > 1e-9) {
      cx += (bx - cx) * need / l;
      cy += (by - cy) * need / l;
      rs.add((cx, cy));
      need = 1;
    } else {
      need -= l;
      cx = bx;
      cy = by;
      i++;
    }
  }
  if (rs.length < 4) return pts;
  // 每段方向（連續展開，不跳 ±π）
  final h = <double>[];
  for (var i = 1; i < rs.length; i++) {
    final a = math.atan2(rs[i].$2 - rs[i - 1].$2, rs[i].$1 - rs[i - 1].$1);
    h.add(h.isEmpty ? a : h.last + wrapAngle(a - h.last));
  }
  var sm = h;
  for (var pass = 0; pass < 2; pass++) {
    sm = [
      for (var i = 0; i < sm.length; i++)
        () {
          final a = math.max(0, i - pathShapeWindow), b = math.min(sm.length - 1, i + pathShapeWindow);
          var sum = 0.0;
          for (var k = a; k <= b; k++) {
            sum += sm[k];
          }
          return sum / (b - a + 1);
        }(),
    ];
  }
  // 曲率限制：每 1 m 方向最多變 0.25 rad
  for (var i = 1; i < sm.length; i++) {
    sm[i] = sm[i - 1] + (sm[i] - sm[i - 1]).clamp(-.25, .25).toDouble();
  }
  final out = <(double, double)>[rs.first];
  for (final a in sm) {
    final (x, y) = out.last;
    out.add((x + math.cos(a), y + math.sin(a)));
  }
  return out;
}

/// 變換車道動畫（2026-11-24 依使用者：換車道時車道一下子從中間跳到旁邊，看不出來有沒有換過去）：
/// 模型的車道線換編號時本車道中央一幀跳了將近一個車道寬 → 車道整組先停在原本的位置，0.8 秒內平順滑到新位置，
/// 看起來就是本車開進旁邊的車道
const laneChangeSlideTime = .8;
LaneLines laneChangeSlide(LaneLines ln, double laneW) {
  final w = _world;
  if (!ln.fromModel) {
    w.egoCenter = null;
    w.slide = 0;
    return ln;
  }
  final c = (ln.l1(10) + ln.l2(10)) / 2;
  final prev = w.egoCenter;
  w.egoCenter = c;
  if (prev != null && (c - prev).abs() > laneW * .6 && (c - prev).abs() < laneW * 1.4) {
    w.slide += prev - c;
  }
  if (w.slide == 0) return ln;
  // 線性收回，0.8 秒收完一個車道寬
  final step = laneW * w.dt / laneChangeSlideTime;
  w.slide = w.slide.abs() <= step ? 0.0 : w.slide - w.slide.sign * step;
  final o = w.slide;
  if (o == 0) return ln;
  double Function(double) sh(double Function(double) f) => (d) => f(d) + o;
  double Function(double)? shn(double Function(double)? f) => f == null ? null : (d) => f(d) + o;
  return LaneLines(sh(ln.l0), sh(ln.l1), sh(ln.l2), sh(ln.l3), ln.fromModel, noLeft: ln.noLeft, noRight: ln.noRight,
      edgeMixL: ln.edgeMixL, edgeMixR: ln.edgeMixR, edgeL: shn(ln.edgeL), edgeR: shn(ln.edgeR),
      mergeL: ln.mergeL, mergeR: ln.mergeR, oppositeL: ln.oppositeL, collapseAt: ln.collapseAt);
}

/// 車道線消失後，照路徑畫一條「假設的本車道」的最遠距離（m，從最後看到車道線的位置算；
/// 轉完彎模型還沒看到車道線時不會整個空掉；停車場這種一直沒有車道線的地方不畫）
const laneAssumeDist = 120.0;

var _world = _WorldState();

/// 路口標示：停止線在本車車頭前幾 m（停在停止線前）；斑馬線、橫向道路的位置（從停止線算，台灣常見：
/// 停止線 → 機車待轉 / 停等區約 4–5 m → 斑馬線約 4 m → 路口），2026-11-24 對照重播影像調整
const junctionStopAhead = 1.0, junctionZebra = (5.0, 9.0), junctionCrossFrom = 10.5;

/// 車道線消失後，最後看到的車道最多接著畫多遠（本車開過的距離，m；停著不算）
const laneHoldDist = 45.0;
/// 自動（沒打方向燈）切換成轉彎畫法的最高車速（m/s，約 25 km/h）：一般道路的彎道照模型車道線畫（2026-11-24）
const curveAutoMaxSpeed = 7.0;

/// 目前位置離 [p] 多遠（m）
double poseDist(LanePose a, LanePose b) => math.sqrt((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y));

/// 路口標示（2026-11-24 依使用者：停等紅燈時沒有路口顯示）：前方有號誌路口、停下來 1 秒、前方 15 m 內沒有前車
/// （排在第一台）→ 停止線放在本車前 [junctionStopAhead]（世界座標，開動後固定在地上）；開過停止線 25 m 或開了 80 m 後消失
LanePose? updateJunctionMark(UIState s, {required bool signalAhead, bool stale = false, DateTime? now}) {
  final w = _world, t = now ?? DateTime.now();
  final m = w.mark;
  if (m != null) {
    final (ad, _) = m.toLocal(w.pose.x, w.pose.y);
    if (ad > 25 || poseDist(m, w.pose) > 80) w.mark = null;
    return w.mark;
  }
  final lead = s.leadOne;
  final leadNear = lead != null && leadPresent(lead) && ((lead['dRel'] as num?)?.toDouble() ?? 99) < 15;
  if (stale || !signalAhead || s.vEgo > .5 || leadNear) {
    w.stoppedSince = null;
    return null;
  }
  w.stoppedSince ??= t;
  if (t.difference(w.stoppedSince!) < const Duration(seconds: 1)) return null;
  final p = w.pose;
  w.mark = LanePose(p.x + junctionStopAhead * math.cos(p.h), p.y + junctionStopAhead * math.sin(p.h), p.h);
  return w.mark;
}

/// 車輛吸附車道（2026-11-24 依使用者：車子感覺在漂移）：同向 / 對向的汽車、貨車、大客車，
/// 離最近的車道中央 1.3 m 內 → 橫向放在車道中央、車頭順著車道方向
SceneObject snapToLane(SceneObject o, LaneLines ln, double laneW) {
  if (!ln.fromModel || o.d < -5 || o.d > 60) return o;
  if (o.cls != RoadClass.car && o.cls != RoadClass.truck && o.cls != RoadClass.bus && o.cls != RoadClass.unknown) return o;
  const lim = 25 * math.pi / 180;
  final y0 = wrapAngle(o.yaw);
  final same = y0.abs() <= lim, oncoming = (math.pi - y0.abs()) <= lim;
  if (!same && !oncoming) return o;
  double ego(double d) => (ln.l1(d) + ln.l2(d)) / 2;
  double left(double d) => ln.mergeL || ln.noLeft ? ego(d) - laneW : (ln.l0(d) + ln.l1(d)) / 2;
  double right(double d) => ln.mergeR || ln.noRight ? ego(d) + laneW : (ln.l2(d) + ln.l3(d)) / 2;
  final centers = <double Function(double)>[
    (d) => left(d) - laneW, left, ego, right, (d) => right(d) + laneW];
  double Function(double)? best;
  var bestDy = 1.3;
  for (final c in centers) {
    final dy = (c(o.d) - o.y).abs();
    if (dy <= bestDy) { bestDy = dy; best = c; }
  }
  if (best == null) return o;
  final c = best;
  final laneYaw = math.atan((c(o.d + 1) - c(o.d - 1)) / 2);
  return SceneObject(cls: o.cls, kind: o.kind, d: o.d, y: c(o.d), radar: o.radar, braking: o.braking,
      classified: o.classified, heading: o.heading, yaw: same ? laneYaw : wrapAngle(math.pi + laneYaw),
      predicted: o.predicted, locked: o.locked);
}

/// 每幀更新本車位置（資料延遲時不動）
void updateLanePose(UIState s, {bool stale = false, DateTime? now}) {
  final t = now ?? DateTime.now();
  final last = _world.last;
  _world.last = t;
  _world.dt = 0;
  if (last == null || stale) return;
  final dt = (t.difference(last).inMicroseconds / 1e6).clamp(0.0, .2).toDouble();
  _world.dt = dt;
  _world.pose.step(s.vEgo, s.egoYawRate ?? 0, dt);
  if (s.vEgo < .5) {
    _world.stillSince ??= t;
  } else {
    _world.stillSince = null;
  }
}

/// 車道寬（m）：左右車道線 10 m 處的間距，限制 2.8–4.2，平滑
double laneWidthFrom(UIState s) {
  var target = 3.6;
  if (s.laneLineProbs.length >= 3 && s.laneLineProbs[1] >= .4 && s.laneLineProbs[2] >= .4 &&
      s.laneLineX[1].isNotEmpty && s.laneLineX[2].isNotEmpty) {
    final w = _interp(10, s.laneLineX[2], s.laneLineY[2]) - _interp(10, s.laneLineX[1], s.laneLineY[1]);
    if (w.isFinite && w > 2 && w < 6) target = w.clamp(2.8, 4.2).toDouble();
  }
  _smoothLaneWidth += (target - _smoothLaneWidth) * .15;
  return _smoothLaneWidth;
}

// ───────────────────────── 畫面 ─────────────────────────

class _Label {
  final String text;
  final Offset at;
  final Color color;
  final bool lead;
  final int priority;
  const _Label(this.text, this.at, this.color, this.lead, this.priority);
}

class LaneModelPainter extends CustomPainter {
  final UIState state;
  final List<SceneObject> scene;
  final double odo;
  final bool stale, blinkOn;
  /// 動畫相位 0–1（4 秒一圈）：前車狙擊鏡外圈旋轉
  final double phase;
  /// 前方有號誌路口（2026-11-23，號誌框；燈色不顯示）
  final bool signalAhead;
  LaneModelPainter({required this.state, required this.scene, required this.odo, required this.stale,
    required this.blinkOn, this.phase = 0, this.signalAhead = false});

  /// 車道線畫到 50 m（2026-11-20：原本 90 m；追車視角不需要看太遠，遠處車道線也最不穩）
  static const _far = 50.0;
  /// 這一幀車道畫到多遠（直行 = [_far]；轉彎中依路徑縮短，見 [CurveView.drawTo]）
  double _farNow = _far;
  /// 目標顯示距離（v2.0.11 依使用者需求）：前車 L1 最遠 150 m（原本 80，曾改 90），其他周圍目標 50 m（同車道畫的範圍）。
  /// 150 m 經距離壓縮後約畫在 98 m 處：橫向 HUD 車寬約 34 px、直向約 19 px，仍在地平線下方
  static const leadMaxD = 150.0, aroundMaxD = 50.0;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.clipRect(Offset.zero & size);
    updateLanePose(state, stale: stale);
    // 攝影機落後本車車頭（轉彎時看得到車身側面）
    // 攝影機朝本車正前方（2026-11-24 第七版起不再落後本車方向；[updateCameraLag] 保留給測試 / 之後調整）
    final cam = LaneCamera(size);
    final accent = UiPalette.current.accent;
    final engaged = state.status == UIStatus.engaged;
    final laneW = laneWidthFrom(state);

    // 模型路徑（相機座標 x = d + 1.52）：只在 4 條車道線都看不到時當本車道中心
    final hasPath = state.pathX.length > 2 && state.pathY.length > 2 && !stale;
    double center(double d) => hasPath ? _interp(math.max(0, d + radarToCamera), state.pathX, state.pathY) : 0;
    // 車道線：照模型偵測到的實際位置（和目標同一個座標），見 laneLinesFrom
    final ln0 = laneLinesFrom(state, laneW, center, stale: stale, smooth: true);
    // 變換車道：車道整組平順滑到新位置（[laneChangeSlide]）
    final ln = stale ? ln0 : laneChangeSlide(applyOncomingLane(ln0, laneW, scene), laneW);

    _sky(canvas, size, cam, accent);

    // 取樣點（近密遠疏）
    final near = cam.near;

    // 路口（打方向燈、低速）：只當作「強制轉彎車道」的觸發（2026-11-23 起不畫橫向道路）
    final jn = updateJunction(state, ln, laneW, stale: stale, signalAhead: signalAhead);
    // 轉彎車道（v2.0.13 第三版）：模型路徑開始轉彎時，車道改成沿路徑平移的固定間距（[updateCurve]），
    // 用 [_PathCamera] 把「路徑座標」換成地面再投影，下面的路面、本車道、車道線、方向燈箭頭畫法全部沿用
    final cv = stale || !hasPath ? null
        : updateCurve(state, ln, laneW, center, signalAhead: signalAhead, force: jn != null,
            auto: state.vEgo < curveAutoMaxSpeed, smooth: true);
    // 車道線消失（停等紅燈、路口）：接著畫最後看到的車道（世界座標，跟著本車位置換算），開過 [laneHoldDist] 才放掉
    final wd = _world;
    if (!stale && ln.fromModel) {
      wd.good = LaneSnapshot.capture(wd.pose, ln);
      wd.lastLines = wd.pose.copy();
    }
    // 車道線消失、也超過 [laneHoldDist]（例如轉完彎模型還沒看到車道線）：照路徑畫一條假設的本車道
    final lastLines = wd.lastLines;
    // 車道線消失時要不要接著畫（2026-11-24 依使用者）：只有停下來超過 1 秒（停等）或前方有號誌路口時才接著畫，
    // 一旦開始接著畫就維持到模型再看到車道線（或超過距離）；行駛中車道線消失、又沒有號誌 → 不畫車道線
    if (ln.fromModel || stale) {
      wd.holdLatch = false;
    } else if (signalAhead || (wd.stillSince != null && DateTime.now().difference(wd.stillSince!) >= laneHoldStill)) {
      wd.holdLatch = true;
    }
    final assume = !stale && !ln.fromModel && wd.holdLatch && lastLines != null &&
        poseDist(lastLines, wd.pose) < laneAssumeDist;
    final good = wd.good;
    // 本車方向已經和存的時候差 0.5 rad 以上（轉過彎了）：那份車道在旁邊 / 後面，不再用
    final held = !stale && !ln.fromModel && wd.holdLatch && good != null &&
        poseDist(good.pose, wd.pose) < laneHoldDist && wrapAngle(wd.pose.h - good.pose.h).abs() < .5 ? good : null;
    // 路口標示（停止線、斑馬線、橫向道路）
    final mark = updateJunctionMark(state, signalAhead: signalAhead, stale: stale);
    // 2026-11-23 晚（依使用者）：前方一律照「現在的車道線」畫、延伸；轉彎時只多畫一條轉彎方向的單線道分支，
    // 從轉彎點由直向車道過渡出去（不再把整組車道沿路徑彎過去）
    _farNow = _far;
    final ds = <double>[for (var i = 0; i <= 44; i++) near + math.pow(i / 44, 1.5).toDouble() * (_far - near)];
    // 投影不到（在攝影機後面，轉彎動畫中會發生）的點略過
    List<Offset> edge(LaneCamera cam, double Function(double) y, [double off = 0, double to = _far]) => [
      for (final d in ds)
        if (cam.project(math.min(d, to), y(math.min(d, to)) + off, 0) case final p?) p];

    final egoColor = stale ? const Color(0xFF3A4350) : engaged ? accent : const Color(0xFF8A96A8);
    // 一般的車道畫法（路面、本車道、盲點、車道線、變換車道箭頭）。
    // [cutL]/[cutR]：轉彎那一側的車道線畫到轉彎點為止（分支從那裡出去）；[egoTo]：本車道底色畫到哪
    void drawLanes(LaneCamera cam, LaneLines ln, bool laneChangeArrows,
        {double cutL = _far, double cutR = _far, double egoTo = _far, double roadTo = _far, bool assume = false}) {
      // 路面（外側車道線再往外 0.8 m；沒車道那一側到路緣為止）。
      // 本車道線都看不到（停車場、沒畫線的路，2026-11-23 依使用者）：只畫本車道寬的路面，不畫車道線、路緣、鄰道
      final lines = ln.fromModel;
      final left = lines ? edge(cam, ln.l0, ln.noLeft ? 0 : -.8, roadTo) : edge(cam, ln.l1, -.6, roadTo);
      final right = lines ? edge(cam, ln.l3, ln.noRight ? 0 : .8, roadTo) : edge(cam, ln.l2, .6, roadTo);
      final road = Path()..addPolygon([...left, ...right.reversed], true);
      canvas.drawPath(road, Paint()..shader = ui.Gradient.linear(
        Offset(0, cam.horizonY), Offset(0, size.height),
        [const Color(0xFF141B26), const Color(0xFF26303E)]));

      // 本車道（啟用時主色，未啟用灰色）
      final egoL = edge(cam, ln.l1, 0, egoTo), egoR = edge(cam, ln.l2, 0, egoTo);
      final lanePath = Path()..addPolygon([...egoL, ...egoR.reversed], true);
      canvas.drawPath(lanePath, Paint()..shader = ui.Gradient.linear(
        Offset(0, size.height), Offset(0, cam.horizonY),
        [egoColor.withAlpha(0x66), egoColor.withAlpha(0x18), egoColor.withAlpha(0)], [0, .55, 1]));

      if (!lines) {
        // 假設的本車道（路徑 ± 半個車道寬）：兩條淡一點的實線
        if (assume) {
          _solidRange(canvas, cam, ln.l1, _withOpacity(_laneLineColor, .55), .14, cam.near, cutL);
          _solidRange(canvas, cam, ln.l2, _withOpacity(_laneLineColor, .55), .14, cam.near, cutR);
        }
        return;
      }
      // 盲點（相鄰車道本車旁）
      if (!stale && state.leftBlindspot && !ln.noLeft && !ln.oppositeL) {
        _laneTint(canvas, cam, ln.l0, ln.l1, const Color(0x70FF3B30));
      }
      if (!stale && state.rightBlindspot && !ln.noRight) _laneTint(canvas, cam, ln.l2, ln.l3, const Color(0x70FF3B30));

      // 車道線：外側實線、內側虛線（捲動）；旁邊沒車道時外側是紅色路緣，本車道那條線改實線
      // 外側：白色車道線 ↔ 紅色路緣漸變；內側：虛線 ↔ 實線漸變（旁邊沒車道時本車道線是實線）
      // 路緣緊貼本車道線（merge）：只畫一條（本車道線依路緣比例漸變成紅色）；左邊是對向車道：雙黃線
      if (ln.oppositeL) {
        _outerLine(canvas, cam, ln.l0, 0, cutL);
        for (final o in const [-.13, .13]) {
          _solidRange(canvas, cam, (d) => ln.l1(d) + o, _centerYellow, .1, cam.near, cutL);
        }
      } else if (ln.mergeL) {
        _outerLine(canvas, cam, ln.l1, ln.edgeMixL, cutL);
      } else {
        _outerLine(canvas, cam, ln.l0, ln.edgeMixL, cutL);
        _innerLine(canvas, cam, ln.l1, ln.edgeMixL, cutL);
      }
      if (ln.mergeR) {
        _outerLine(canvas, cam, ln.l2, ln.edgeMixR, cutR);
      } else {
        _outerLine(canvas, cam, ln.l3, ln.edgeMixR, cutR);
        _innerLine(canvas, cam, ln.l2, ln.edgeMixR, cutR);
      }

      // 方向燈：目標車道（相鄰車道中央）箭頭；那一側沒車道就不畫
      if (!stale && blinkOn && laneChangeArrows) {
        if (state.leftBlinker && !ln.noLeft && !ln.oppositeL) _chevrons(canvas, cam, (d) => (ln.l0(d) + ln.l1(d)) / 2);
        if (state.rightBlinker && !ln.noRight) _chevrons(canvas, cam, (d) => (ln.l2(d) + ln.l3(d)) / 2);
      }
    }

    // 轉彎分支：路徑轉彎（[updateCurve]）而且知道轉彎點和方向時才有
    final sT = cv?.turnAt ?? double.infinity;
    // 停車場（沒有車道線、也沒有接著畫的車道）：不畫轉彎通道，只畫一條本車寬的軌跡（見下面）
    final parking = !stale && !ln.fromModel && held == null && !assume;
    final bcv = !parking && cv != null && sT.isFinite && cv.dir != 0 ? cv : null;
    // 轉彎（2026-11-24 第七版，依使用者：只畫車頭前方的轉彎路線；交付前用重播資料離線模擬逐幀檢查過）：
    //   ・轉彎中（路徑有轉彎點，[updateCurve]）或停車場（沒有車道線、也沒有接著畫的車道）：
    //     直向車道 0.3 秒淡出，只畫一條「車頭前方的路線」——形狀平滑過的模型路徑，從車頭（d = 0）開始、
    //     起點方向對齊車頭（[routeFrom]），長度 10–30 m（依車速）。知道車道（有車道線 / 接著畫的車道）時寬一個車道、
    //     兩邊白線；停車場只有本車寬的淡色軌跡
    //   ・攝影機不再落後本車方向（車身和路線都朝正前方）
    wd.snap = null;
    final turnTarget = parking ? 1.0 : bcv?.alpha ?? 0.0;
    wd.turnA = wd.dt <= 0 ? turnTarget
        : wd.turnA + (turnTarget - wd.turnA).clamp(-wd.dt / routeFade, wd.dt / routeFade).toDouble();
    final ta = wd.turnA;

    // 畫一組直向車道；遠端在最後 14 m 依畫面高度淡出（直行時遠處車道不再平平切掉）
    void drawStraight(LaneCamera c, LaneLines l, bool arrows, {double alpha = 1, bool assume = false}) {
      if (alpha <= .02) return;
      final pFar = c.project(_far, 0, 0), pFade = c.project(_far - 14, 0, 0);
      final mask = pFar != null && pFade != null && pFade.dy - pFar.dy > 8;
      if (mask) canvas.saveLayer(Offset.zero & size, Paint());
      if (alpha < 1) canvas.saveLayer(Offset.zero & size, Paint()..color = Color.fromRGBO(0, 0, 0, alpha));
      drawLanes(c, l, arrows, assume: assume);
      if (alpha < 1) canvas.restore();
      if (mask) {
        canvas.drawRect(Offset.zero & size, Paint()
          ..blendMode = BlendMode.dstIn
          ..shader = ui.Gradient.linear(Offset(0, pFar.dy), Offset(0, pFade.dy),
              [const Color(0x00000000), const Color(0xFF000000)]));
        canvas.restore();
      }
    }

    // 直向車道：模型車道線（看不到時接著畫最後看到的）；轉彎中淡出，停車場不畫
    if (!parking && ta < .99) {
      if (held != null) {
        drawStraight(_SnapCamera(cam, held.pose, wd.pose), held.lanes, false, alpha: 1 - ta);
      } else {
        drawStraight(cam, ln, jn == null && ta <= .01, alpha: 1 - ta, assume: assume);
      }
    }
    // 路口標示：停止線、斑馬線、橫向道路（地面上）
    if (mark != null && !parking) {
      final lanes = held?.lanes ?? ln;
      final w = lanes.fromModel ? math.max(lanes.l0(3).abs(), lanes.l3(3).abs()) + .5 : laneW * 1.5;
      _junctionMark(canvas, _SnapCamera(cam, mark, wd.pose), w, laneW);
    }

    // 路線：從車尾開始（車身底下這段沿車頭方向直線延伸），接到車頭前方的轉彎路線
    _PathCamera? routeCam;
    if (ta > .01 && hasPath) {
      final fp = CurveFrame.from(routeFrom(pathPolyline(state.pathX, state.pathY, maxLen: 40)));
      if (fp != null) {
        final pc = routeCam = _PathCamera(cam, fp);
        final lanesKnown = (held?.lanes ?? ln).fromModel || assume;
        final hw = lanesKnown ? laneW / 2 : .95;
        final len = math.min(30.0, 10 + state.vEgo * 3);
        _farNow = len;
        if (ta < 1) canvas.saveLayer(Offset.zero & size, Paint()..color = Color.fromRGBO(0, 0, 0, ta));
        List<Offset> side(double off) => [
          for (var d = egoRearD; d <= len + 1e-6; d += .5)
            if (pc.project(d, off, 0) case final q?) q];
        final l = side(-hw), r = side(hw);
        if (l.length > 1 && r.length > 1) {
          final k = lanesKnown ? 1.0 : .6;
          canvas.drawPath(Path()..addPolygon([...l, ...r.reversed], true), Paint()..shader = ui.Gradient.linear(
            Offset(0, size.height), Offset(0, cam.horizonY),
            [egoColor.withAlpha((0x80 * k).round()), egoColor.withAlpha((0x30 * k).round()), egoColor.withAlpha(0)],
            [0, .55, 1]));
        }
        if (lanesKnown) {
          _solidRange(canvas, pc, (d) => -hw, _laneLineColor, .16, egoRearD, len);
          _solidRange(canvas, pc, (d) => hw, _laneLineColor, .16, egoRearD, len);
        }
        if (ta < 1) canvas.restore();
        _farNow = _far;
      }
    }
    // 打方向燈的路口：箭頭畫在路線上（轉彎中）或本車道
    if (jn != null && !stale && blinkOn) {
      final rc = routeCam;
      if (rc != null && ta > .5) {
        _chevrons(canvas, rc, (d) => 0.0);
      } else if (!parking) {
        _chevrons(canvas, cam, (d) => (ln.l1(d) + ln.l2(d)) / 2);
      }
    }

    // 目標（由遠到近），再畫本車，最後畫標籤（前車 L1 優先，其他重疊時往上移一格，仍重疊就不畫）
    final labels = <_Label>[];
    // 車輛吸附車道：只在照模型車道線畫的時候（轉彎動畫、接著畫舊車道時不吸附）
    final snapLanes = bcv == null && held == null && ln.fromModel;
    for (final o0 in scene) {
      final o = snapLanes ? snapToLane(o0, ln, laneW) : o0;
      if (o.d > (o.kind == SceneKind.lead1 ? leadMaxD : aroundMaxD) || o.d < -2) continue;
      final l = _object(canvas, cam, size, o, accent);
      if (l != null) labels.add(l);
    }
    // 本車車身：轉彎動畫中（世界座標，畫面已經跟著車頭轉）不再另外轉；平常最多 ±8°（2026-11-23 錄影：轉彎時車身轉 35° 很怪）
    const egoMaxYaw = 8 * math.pi / 180;
    // 攝影機落後時（轉彎中）車身已經跟著畫面轉，不再另外依方向盤轉
    final egoYaw = stale || _world.turnA > .05 ? 0.0
        : egoYawFromSteering(state.steeringAngleDeg).clamp(-egoMaxYaw, egoMaxYaw).toDouble();
    _egoCar(canvas, cam, egoYaw, _egoColor(accent, engaged));
    _labels(canvas, size, labels);

    if (stale) {
      canvas.drawRect(Offset.zero & size, Paint()..color = const Color(0x66000000));
    }
  }

  Color _egoColor(Color accent, bool engaged) =>
      stale ? const Color(0xFF59626E) : engaged ? accent : const Color(0xFFB8C4D4);

  void _sky(Canvas c, Size size, LaneCamera cam, Color accent) {
    final hy = cam.horizonY;
    c.drawRect(Offset.zero & size, Paint()..shader = ui.Gradient.linear(Offset.zero, Offset(0, size.height),
      [const Color(0xFF070B12), const Color(0xFF0E1622), const Color(0xFF0A0F17)],
      [0, (hy / size.height).clamp(0.0, 1.0), 1]));
    // 地平線光暈
    c.drawRect(Rect.fromLTRB(0, hy - size.height * .06, size.width, hy + size.height * .02),
      Paint()..shader = ui.Gradient.linear(Offset(0, hy - size.height * .06), Offset(0, hy + size.height * .02),
        [accent.withAlpha(0), accent.withAlpha(0x26), accent.withAlpha(0)], [0, .75, 1]));
  }

  /// 最後 12 m 淡出
  double _fade(double d) => (1 - (d - (_farNow - 12)) / 12).clamp(0.0, 1.0);

  void _strip(Canvas c, LaneCamera cam, double Function(double) line, double d0, double d1,
      double width, Color color) {
    final pts = <Offset>[], back = <Offset>[];
    const steps = 4;
    for (var i = 0; i <= steps; i++) {
      final d = d0 + (d1 - d0) * i / steps;
      final a = cam.project(d, line(d) - width / 2, 0), b = cam.project(d, line(d) + width / 2, 0);
      if (a == null || b == null) return;
      pts.add(a);
      back.add(b);
    }
    final alpha = _fade((d0 + d1) / 2);
    if (alpha <= 0) return;
    c.drawPath(Path()..addPolygon([...pts, ...back.reversed], true),
      Paint()..color = color.withAlpha((color.a * 255 * alpha).round().clamp(0, 255)));
  }

  static const _laneLineColor = Color(0xE6E9EEF5);

  /// 實線只畫 [from]–[to] 這一段（轉彎收窄用）
  void _solidRange(Canvas c, LaneCamera cam, double Function(double) line, Color color, double width,
      double from, double to) {
    final a = math.max(cam.near, from), b = math.min(_farNow, to);
    for (var d = a; d < b; d += 6) {
      _strip(c, cam, line, d, math.min(d + 6.2, b), width, color);
    }
  }

  void _dashedLine(Canvas c, LaneCamera cam, double Function(double) line, [double opacity = 1, double to = _far]) {
    final phase = odo % 10;
    final color = _withOpacity(const Color(0xCCE9EEF5), opacity);
    final end = math.min(_farNow, to);
    for (var s = cam.near - 10 - phase; s < end; s += 10) {
      final d0 = math.max(cam.near, s), d1 = math.min(s + 4, end);
      if (d1 <= d0) continue;
      _strip(c, cam, line, d0, d1, .15, color);
    }
  }

  static Color _withOpacity(Color c, double k) => c.withAlpha((c.a * 255 * k).round().clamp(0, 255));

  /// 外側線：[mix] 0 = 白色車道線、1 = 紅色路緣（寬 0.16 → 0.2 m），中間漸變
  void _outerLine(Canvas c, LaneCamera cam, double Function(double) line, double mix, [double to = _far]) =>
      _solidRange(c, cam, line, Color.lerp(_laneLineColor, _roadEdgeColor, mix)!, .16 + .04 * mix, cam.near, to);

  /// 本車道線：[mix] 0 = 虛線、1 = 實線（旁邊沒車道），中間兩種疊著漸變
  void _innerLine(Canvas c, LaneCamera cam, double Function(double) line, double mix, [double to = _far]) {
    if (mix < 1) _dashedLine(c, cam, line, 1 - mix, to);
    if (mix > 0) _solidRange(c, cam, line, _withOpacity(_laneLineColor, mix), .16, cam.near, to);
  }

  void _laneTint(Canvas c, LaneCamera cam, double Function(double) yl, double Function(double) yr, Color color) {
    final l = <Offset>[], r = <Offset>[];
    for (var d = -8.0; d <= 4; d += 2) {
      final a = cam.project(d, yl(d), 0), b = cam.project(d, yr(d), 0);
      if (a == null || b == null) return;
      l.add(a);
      r.add(b);
    }
    c.drawPath(Path()..addPolygon([...l, ...r.reversed], true), Paint()..color = color);
  }

  /// 方向燈：目標車道上三個往前的 V 形箭頭
  void _chevrons(Canvas c, LaneCamera cam, double Function(double) mid) {
    const amber = Color(0xFFFFB547);
    for (final d in [4.0, 10.0, 16.0]) {
      final y = mid(d);
      final pts = [cam.project(d, y - .9, 0), cam.project(d + 1.4, y, 0), cam.project(d, y + .9, 0),
        cam.project(d + .6, y + .9, 0), cam.project(d + 2.0, y, 0), cam.project(d + .6, y - .9, 0)];
      if (pts.any((e) => e == null)) continue;
      c.drawPath(Path()..addPolygon(pts.cast<Offset>(), true), Paint()..color = amber.withAlpha(0xD0));
    }
  }

  // ── 路口 / 轉彎（v2.0.13） ──
  // 2026-11-23（依使用者錄影：路口畫面像一塊浮起來的板子）：不再畫橫向道路，路口只用沿路徑的轉彎車道 + 方向燈箭頭

  static const _centerYellow = Color(0xE6FFC83D);

  /// 地面上的四邊形（d0–d1 × y0–y1）；投影不到就不畫
  void _quad(Canvas c, LaneCamera cam, double d0, double d1, double y0, double y1, Color color) {
    final pts = [cam.project(d0, y0, 0), cam.project(d0, y1, 0), cam.project(d1, y1, 0), cam.project(d1, y0, 0)];
    if (pts.any((e) => e == null)) return;
    c.drawPath(Path()..addPolygon(pts.cast<Offset>(), true), Paint()..color = color);
  }

  /// 路口標示（座標 d = 0 是停止線）：停止線、斑馬線、橫向道路（中線虛線），橫向道路兩端淡出
  void _junctionMark(Canvas c, LaneCamera cam, double halfW, double laneW) {
    const white = Color(0xE6E9EEF5), surface = Color(0xFF1F2733);
    // 橫向道路：停止線後 [junctionCrossFrom] 起，雙向各一線（寬 2 × 車道寬）
    const d0 = junctionCrossFrom;
    final d1 = d0 + laneW * 2;
    // 對面的斑馬線：橫向道路後 1–4 m
    final fz0 = d1 + 1, fz1 = d1 + 4;
    // 路口範圍（停止線到對面斑馬線）先鋪一層不透明的路面：蓋掉車道線與本車道底色（2026-11-24 依使用者）
    for (var d = .45; d < fz1 + .5; d += 2) {
      _quad(c, cam, d, math.min(d + 2.05, fz1 + .5), -halfW - .8, halfW + .8, surface);
    }
    // 橫向道路往兩側延伸（左右各 30 m，分段畫、兩端淡出），中線虛線、兩邊白色邊線
    for (var y = -30.0; y < 30; y += 3) {
      final a = (1 - (y.abs() + 1.5 - halfW).clamp(0.0, 24.0) / 24).toDouble();
      if (a <= 0) continue;
      final outside = y + 3 <= -halfW - .8 || y >= halfW + .8;
      if (outside) _quad(c, cam, d0, d1, y, y + 3.05, surface.withAlpha((0xF0 * a).round()));
      if (outside) {
        _quad(c, cam, d0 + .1, d0 + .25, y, y + 3.05, white.withAlpha((0x90 * a).round()));
        _quad(c, cam, d1 - .25, d1 - .1, y, y + 3.05, white.withAlpha((0x90 * a).round()));
      }
      if ((y / 3).round().isEven) {
        _quad(c, cam, (d0 + d1) / 2 - .08, (d0 + d1) / 2 + .08, y, y + 1.5, white.withAlpha((0xB0 * a).round()));
      }
    }
    // 斑馬線：寬 0.45 m、間隔 0.45 m，長 4 m（沿行駛方向），停止線這一側和對面各一條
    void zebra(double a, double b) {
      for (var y = -halfW + .1; y < halfW - .3; y += .9) {
        _quad(c, cam, a, b, y, y + .45, white);
      }
    }
    zebra(junctionZebra.$1, junctionZebra.$2);
    zebra(fz0, fz1);
    // 停止線
    _quad(c, cam, 0, .45, -halfW, halfW, white);
  }


  // ── 目標 ──

  static Color classColor(RoadClass c) => switch (c) {
    RoadClass.car => const Color(0xFFE4E9F0),
    RoadClass.truck => const Color(0xFFFFB547),
    RoadClass.bus => const Color(0xFFFFD84D),
    RoadClass.motorcycle => const Color(0xFF5FD3FF),
    RoadClass.bicycle => const Color(0xFF6BE38A),
    RoadClass.person => const Color(0xFFFF7AC8),
    RoadClass.unknown => unclassifiedColor, // 未分類：灰白色小客車
  };

  _Label? _object(Canvas c, LaneCamera cam, Size size, SceneObject o, Color accent) {
    // 鎖定條 / 狙擊鏡只給視覺信心度 ≥ 0.5 的前車 L1（[SceneObject.locked]）
    final lead = o.kind == SceneKind.lead1 && o.locked;
    final mark = lead ? (o.d < leadBoxRedDistance ? leadBoxRed : accent) : null;
    // 前車：車尾地面上的鎖定條
    if (mark != null) {
      final pts = [cam.project(o.d - .9, o.y - 1.2, 0), cam.project(o.d - .9, o.y + 1.2, 0),
        cam.project(o.d - .3, o.y + 1.2, 0), cam.project(o.d - .3, o.y - 1.2, 0)];
      if (pts.every((p) => p != null)) {
        c.drawPath(Path()..addPolygon(pts.cast<Offset>(), true), Paint()..color = mark.withAlpha(0xE0));
      }
    }
    final top = _model(c, cam, o.cls, o.d, o.y, classColor(o.cls), braking: o.braking, yaw: o.yaw, dim: o.predicted);
    if (top == null) return null;
    // 前車鎖定：狙擊鏡（v2.0.10）；距離標籤移到狙擊鏡上方
    var labelAt = top;
    if (mark != null) {
      final scopeTop = _scope(c, cam, size, o, top, mark);
      if (scopeTop != null && scopeTop < top.dy) labelAt = Offset(top.dx, scopeTop);
    }
    // 標籤：距離（+ 相機辨識的車種）
    final dist = '${o.d.round()} m';
    final cls = o.classified ? roadClassLabel(o.cls) : tr('未分類', 'Unclassified');
    final color = mark ?? (o.kind == SceneKind.lead2 ? const Color(0xFFFFB547) : const Color(0xFFE6ECF4));
    return _Label(cls.isEmpty ? dist : '$cls $dist', labelAt, color, lead,
      lead ? 0 : o.kind == SceneKind.lead2 ? 1 : 2);
  }

  /// 前車 L1 的狙擊鏡標示：圓框套在車尾中央，十字線（中央留空不擋車）、外圈四段弧線慢慢旋轉。
  /// 顏色同鎖定條（20 公尺內紅色，其他主色）。回傳狙擊鏡最上緣的 y（放距離標籤）
  double? _scope(Canvas c, LaneCamera cam, Size size, SceneObject o, Offset top, Color color) {
    final ground = cam.project(o.d, o.y, 0);
    final l = cam.project(o.d, o.y - 1.0, 0), r = cam.project(o.d, o.y + 1.0, 0);
    if (ground == null || l == null || r == null) return null;
    final center = Offset((ground.dx + top.dx) / 2, (ground.dy + top.dy) / 2);
    final rad = (math.max((ground.dy - top.dy).abs(), (r.dx - l.dx).abs()) * .78)
        .clamp(10.0, size.shortestSide * .3).toDouble();
    final sw = (rad * .055).clamp(1.2, 3.0).toDouble();
    final glow = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = sw * 3
      ..color = color.withAlpha(0x40)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3);
    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = sw
      ..strokeCap = StrokeCap.round
      ..color = color.withAlpha(0xE6);
    // 主圓框
    c.drawCircle(center, rad, glow);
    c.drawCircle(center, rad, line);
    // 十字線：穿出圓框外一點，中央留空（不擋住車尾）
    for (var i = 0; i < 4; i++) {
      final a = i * math.pi / 2;
      final dir = Offset(math.cos(a), math.sin(a));
      c.drawLine(center + dir * (rad * .45), center + dir * (rad * 1.18), line);
    }
    // 中央小點
    c.drawCircle(center, sw * .9, Paint()..color = color.withAlpha(0xE6));
    // 圓框上的刻度（每 30°，十字線處除外）
    for (var i = 0; i < 12; i++) {
      if (i % 3 == 0) continue;
      final a = i * math.pi / 6;
      final dir = Offset(math.cos(a), math.sin(a));
      c.drawLine(center + dir * (rad * .9), center + dir * rad, line..strokeWidth = sw * .7);
    }
    line.strokeWidth = sw;
    // 外圈四段弧線，慢慢旋轉
    final outer = Rect.fromCircle(center: center, radius: rad * 1.3);
    final arc = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = sw * 1.2
      ..strokeCap = StrokeCap.round
      ..color = color.withAlpha(0xB0);
    for (var i = 0; i < 4; i++) {
      c.drawArc(outer, phase * 2 * math.pi + i * math.pi / 2 + .25, math.pi / 2 - .5, false, arc);
    }
    return center.dy - rad * 1.32;
  }

  void _labels(Canvas c, Size size, List<_Label> labels) {
    labels.sort((a, b) => a.priority.compareTo(b.priority));
    final base = (size.height * .045).clamp(9.0, 22.0).toDouble();
    final placed = <Rect>[];
    for (final l in labels) {
      final fs = l.lead ? base : base * .82;
      final tp = TextPainter(text: TextSpan(text: l.text, style: TextStyle(fontSize: fs, color: l.color,
        fontWeight: l.lead ? FontWeight.w800 : FontWeight.w600, height: 1.2,
        shadows: const [Shadow(color: Color(0xCC000000), blurRadius: 4)])), textDirection: TextDirection.ltr)..layout();
      var box = Rect.fromLTWH(l.at.dx - tp.width / 2 - fs * .35, l.at.dy - tp.height - fs * .3 - fs * .18,
        tp.width + fs * .7, tp.height + fs * .36);
      if (placed.any((r) => r.overlaps(box))) {
        box = box.shift(Offset(0, -(box.height + 2)));
        if (!l.lead && placed.any((r) => r.overlaps(box))) continue;
      }
      placed.add(box);
      if (l.lead) {
        c.drawRRect(RRect.fromRectAndRadius(box, Radius.circular(fs * .4)), Paint()..color = const Color(0xB0101722));
      }
      tp.paint(c, Offset(box.left + fs * .35, box.top + fs * .18));
    }
  }

  /// 畫一個車種模型，回傳頂部中心的畫面座標（放標籤）。
  /// [yaw]（v2.0.13 連續車頭角度，rad，0 = 和本車同向＝車尾朝本車、右正、±π = 對向＝車頭朝本車）：
  /// 車身每一部分是沿車身方向旋轉的長方體（u = 沿車身位置，0 = 車尾），每一面依畫面上的繞行方向判斷看不看得到
  /// （同本車 [_egoCar] 的作法），同一層的部分由遠到近畫。[d] 一律是車身最靠近本車那一點的距離（同 radarState.dRel）。
  /// 行人不分方向（固定朝前）。
  Offset? _model(Canvas c, LaneCamera cam, RoadClass cls, double d, double y, Color color,
      {bool braking = false, bool dim = false, double yaw = 0}) {
    final base = dim ? color.withAlpha(0xB0) : color;
    final shadow = Paint()..color = Color(dim ? 0x50000000 : 0x80000000);
    const dark = Color(0xFF0B0F14);
    const glass = Color(0xFF1B2532);
    const headLight = Color(0xFFFFF1C2);
    final tail = braking ? const Color(0xFFFF3030) : const Color(0xFF9C1A1A);
    if (cls == RoadClass.person) {
      _box(c, cam, d, d + .3, y, .17, 0, .85, const Color(0xFF39404C));
      _box(c, cam, d - .02, d + .32, y, .23, .85, 1.45, base);
      _box(c, cam, d + .05, d + .27, y, .11, 1.47, 1.72, base);
      return cam.project(d + .15, y, 1.97);
    }
    final (len, wid) = vehicleSize(cls);
    final cs = math.cos(yaw), sn = math.sin(yaw);
    // 車身中心：最近點距離 + 車身在前後方向的半長（旋轉後）
    final cd = d + cs.abs() * len / 2 + sn.abs() * wid / 2;
    /// 車身座標（u 沿車身 0 = 車尾、t 往車身右側）→ (d, y)
    (double, double) world(double u, double t) {
      final s0 = u - len / 2;
      return (cd + s0 * cs - t * sn, y + s0 * sn + t * cs);
    }
    Offset? p(double u, double t, double z) { final (wd, wy) = world(u, t); return cam.project(wd, wy, z); }
    /// 面：依「從外面看」左下、右下、右上、左上的順序；畫面上順時針（螢幕座標面積 < 0）才是朝向攝影機
    bool facing(List<Offset> q) {
      var a = 0.0;
      for (var i = 0; i < q.length; i++) {
        final p0 = q[i], p1 = q[(i + 1) % q.length];
        a += p0.dx * p1.dy - p1.dx * p0.dy;
      }
      return a < 0;
    }
    // 地面陰影
    final sh = [p(-.2, -wid / 2 - .2, 0), p(len + .2, -wid / 2 - .2, 0), p(len + .2, wid / 2 + .2, 0),
      p(-.2, wid / 2 + .2, 0)];
    if (sh.every((e) => e != null)) c.drawPath(Path()..addPolygon(sh.cast<Offset>(), true), shadow);

    /// 一個長方體部分：u0–u1 沿車身、半寬 hw、高 z0–z1。[end] = 前後端面顏色、[side] = 側面；
    /// [sideBand] / [endBand]：側面 / 端面的車窗帶（高度範圍）
    void part(double u0, double u1, double hw, double z0, double z1, Color col,
        {Color? end, Color? side, (double, double)? sideBand, (double, double)? endBand}) =>
        _prism(c, p, cam.camHeight, u0, u1, hw, z0, z1, col, end: end, side: side, sideBand: sideBand, endBand: endBand);
    /// 燈：車尾畫尾燈（煞車亮）、車頭畫頭燈；看得到那一端才畫
    void lights(double hw, double z0, double z1, double front, {bool single = false}) {
      // 圓角（[_prism] 的倒角）以內
      final r = _prismCorner(hw, 99);
      final spans = single ? [(-.08, .08)] : [(-hw + r + .02, -hw + r + .3), (hw - r - .3, hw - r - .02)];
      for (final (a, b) in spans) {
        final rear = [p(-.02, a, z0), p(-.02, b, z0), p(-.02, b, z1), p(-.02, a, z1)];
        if (rear.every((e) => e != null) && facing(rear.cast<Offset>())) {
          final path = Path()..addPolygon(rear.cast<Offset>(), true);
          if (braking) {
            c.drawPath(path, Paint()..color = const Color(0x99FF2020)..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6));
          }
          c.drawPath(path, Paint()..color = tail);
        }
        final head = [p(front + .02, -a, z0), p(front + .02, -b, z0), p(front + .02, -b, z1), p(front + .02, -a, z1)];
        if (head.every((e) => e != null) && facing(head.cast<Offset>())) {
          c.drawPath(Path()..addPolygon(head.cast<Offset>(), true), Paint()..color = headLight);
        }
      }
    }
    /// 同一層的部分由遠到近畫（u 中心離攝影機遠的先）
    void layer(List<(double, void Function())> parts) {
      double dist(double u) {
        final (wd, wy) = world(u, 0);
        final x = laneCompress(wd) + cam.camBack;
        return x * x + wy * wy;
      }
      final sorted = [...parts]..sort((a, b) => dist(b.$1).compareTo(dist(a.$1)));
      for (final e in sorted) { e.$2(); }
    }
    double topZ;
    switch (cls) {
      case RoadClass.truck:
        part(.3, 5.7, 1.0, 0, .45, dark);
        layer([
          (5.15, () => part(4.3, 6.0, 1.05, .4, 2.1, base.withAlpha(dim ? 0xB0 : 0xFF), end: glass)),
          (2.1, () => part(0, 4.2, 1.1, .5, 2.45, base)),
        ]);
        lights(1.1, .6, .82, 6.0);
        topZ = 2.45;
      case RoadClass.bus:
        part(.4, 7.6, 1.0, 0, .32, dark);
        part(0, 8, 1.1, .3, 2.75, base, sideBand: (1.55, 2.35), endBand: (1.5, 2.4));
        lights(1.1, .55, .85, 8.0);
        topZ = 2.75;
      case RoadClass.motorcycle:
        part(0, 1.9, .2, .2, .85, const Color(0xFF2A3340));
        part(.65, 1.25, .25, .85, 1.5, base);
        part(.8, 1.12, .15, 1.5, 1.78, base);
        lights(.12, .6, .74, 1.9, single: true);
        topZ = 1.78;
      case RoadClass.bicycle:
        part(0, 1.7, .06, .3, .9, const Color(0xFF3A4452));
        part(.55, 1.05, .2, .9, 1.55, base);
        part(.68, .92, .12, 1.55, 1.8, base);
        topZ = 1.8;
      case RoadClass.person:
      case RoadClass.car:
      case RoadClass.unknown:
        part(.3, 4.1, .82, 0, .3, dark);
        part(0, 4.4, .9, .28, .9, base);
        part(1.0, 3.2, .74, .9, 1.42, base, end: glass, side: glass);
        lights(.9, .62, .8, 4.4);
        topZ = 1.42;
    }
    return cam.project(cd, y, topZ + .25);
  }

  /// 本車（v2.0.11）：小客車造型，車頭依前輪轉角 [yaw]（rad，右正）繞後軸轉向。
  /// 每一面依外法線是否朝向攝影機決定畫不畫（轉彎時看得到側面）；凸的長方體看得到的面互不重疊，不用排序
  void _egoCar(Canvas c, LaneCamera cam, double yaw, Color color) {
    const rear = egoRearD, pivot = egoRearD + 1.0; // 車尾、後軸（車尾前 1 m）
    final cs = math.cos(yaw), sn = math.sin(yaw);
    // 本車座標（u 沿車身往前、v 往右）→ 畫面
    (double, double) world(double u, double v) { final du = u - pivot; return (pivot + du * cs - v * sn, du * sn + v * cs); }
    Offset? p(double u, double v, double z) { final (d, y) = world(u, v); return cam.project(d, y, z); }
    final camD = -cam.camBack;
    // 外法線（本車座標 nu, nv）朝向攝影機：法線 · (攝影機 − 面中心) > 0
    bool facing(double nu, double nv, double cu, double cv) {
      final (wd, wy) = world(cu, cv);
      final nd = nu * cs - nv * sn, ny = nu * sn + nv * cs;
      return nd * (camD - wd) + ny * (0 - wy) > 0;
    }
    void face(List<Offset?> pts, Color col) {
      if (pts.any((e) => e == null)) return;
      final path = Path()..addPolygon(pts.cast<Offset>(), true);
      c.drawPath(path, Paint()..color = col);
      c.drawPath(path, Paint()..color = const Color(0x40000000)..style = PaintingStyle.stroke..strokeWidth = .8);
    }
    void box(double u0, double u1, double hw, double z0, double z1, Color col, {Color? glass}) =>
        _prism(c, p, cam.camHeight, u0, u1, hw, z0, z1, col, end: glass, side: glass);
    // 地面陰影
    final sh = [p(rear - .2, -1.1, 0), p(rear - .2, 1.1, 0), p(rear + 4.6, 1.1, 0), p(rear + 4.6, -1.1, 0)];
    if (sh.every((e) => e != null)) c.drawPath(Path()..addPolygon(sh.cast<Offset>(), true), Paint()..color = const Color(0x80000000));
    box(rear + .3, rear + 4.1, .82, 0, .3, const Color(0xFF0B0F14));
    box(rear, rear + 4.4, .9, .28, .9, color);
    box(rear + 1.0, rear + 3.2, .74, .9, 1.42, color, glass: const Color(0xFF1B2532));
    // 尾燈（車尾看得到才畫）
    if (facing(-1, 0, rear, 0)) {
      final r = _prismCorner(.9, 4.4);
      for (final (a, b) in [(-.9 + r + .02, -.9 + r + .3), (.9 - r - .3, .9 - r - .02)]) {
        face([p(rear - .01, a, .62), p(rear - .01, b, .62), p(rear - .01, b, .8), p(rear - .01, a, .8)],
            const Color(0xFFB02020));
      }
    }
  }

  /// 車身圓角（2026-11-24 依使用者：原本的車型、稍微圓角就好）：俯視四個角小倒角的半徑（m）
  static double _prismCorner(double hw, double len) => math.min(.12, math.min(hw * .2, len * .1));

  /// 車身：原本的方塊車型，俯視四個角小倒角（[_prismCorner]，最多 0.12 m）、邊線圓角接頭。
  /// [p]：車身座標（u 沿車身往前、t 往右、z 高）→ 畫面。面的順序：從外面看左下、右下、右上、左上，
  /// 畫面上順時針才是朝向攝影機（凸多面體，看得到的側面互不重疊；斜面、頂面最後畫）
  void _prism(Canvas c, Offset? Function(double, double, double) p, double camHeight,
      double u0, double u1, double hw, double z0, double z1, Color col,
      {Color? end, Color? side, (double, double)? sideBand, (double, double)? endBand}) {
    const glass = Color(0xFF1B2532);
    final r = _prismCorner(hw, u1 - u0);
    final f = <(double, double)>[
      (u0, -hw + r), (u0, hw - r), (u0 + r, hw), (u1 - r, hw),
      (u1, hw - r), (u1, -hw + r), (u1 - r, -hw), (u0 + r, -hw)];
    final sideCol = _shade(side ?? col, .62), endCol = _shade(end ?? col, .84);
    final edgePaint = Paint()
      ..color = const Color(0x40000000)
      ..style = PaintingStyle.stroke
      ..strokeWidth = .8
      ..strokeJoin = StrokeJoin.round;
    bool facing(List<Offset> q) {
      var a = 0.0;
      for (var i = 0; i < q.length; i++) {
        final p0 = q[i], p1 = q[(i + 1) % q.length];
        a += p0.dx * p1.dy - p1.dx * p0.dy;
      }
      return a < 0;
    }
    bool face(List<Offset?> pts, Color col, {bool cull = true, bool edge = true}) {
      if (pts.any((e) => e == null)) return false;
      final q = pts.cast<Offset>();
      if (cull && !facing(q)) return false;
      final path = Path()..addPolygon(q, true);
      c.drawPath(path, Paint()..color = col);
      if (edge) c.drawPath(path, edgePaint);
      return true;
    }
    for (var i = 0; i < 8; i++) {
      final a = f[i], b = f[(i + 1) % 8];
      final isEnd = i == 0 || i == 4;
      // 倒角那一小面：側面與端面的中間色
      final colFace = isEnd ? endCol : i.isOdd ? Color.lerp(sideCol, endCol, .5)! : sideCol;
      final ok = face([p(a.$1, a.$2, z0), p(b.$1, b.$2, z0), p(b.$1, b.$2, z1), p(a.$1, a.$2, z1)], colFace);
      if (!ok) continue;
      // 車窗帶（同原本的位置）：前後端面、左右側面
      if (isEnd && endBand != null) {
        final o = i == 0 ? -.01 : .01, sg = i == 0 ? 1.0 : -1.0;
        face([p(a.$1 + o, -sg * (hw - .15), endBand.$1), p(a.$1 + o, sg * (hw - .15), endBand.$1),
          p(a.$1 + o, sg * (hw - .15), endBand.$2), p(a.$1 + o, -sg * (hw - .15), endBand.$2)], glass, edge: false);
      }
      if ((i == 2 || i == 6) && sideBand != null) {
        final o = i == 2 ? .01 : -.01, s0 = i == 2 ? u0 + .4 : u1 - .4, s1 = i == 2 ? u1 - .4 : u0 + .4;
        face([p(s0, a.$2 + o, sideBand.$1), p(s1, a.$2 + o, sideBand.$1), p(s1, a.$2 + o, sideBand.$2),
          p(s0, a.$2 + o, sideBand.$2)], glass, edge: false);
      }
    }
    if (z1 < camHeight) {
      face([for (final q in f) p(q.$1, q.$2, z1)], _shade(col, 1.12), cull: false);
    }
  }

  /// 長方體：d0（車尾，靠近攝影機）→ d1，橫向 y ± hw，高度 z0 → z1。看得到的面：車尾、頂、靠攝影機那側
  void _box(Canvas c, LaneCamera cam, double d0, double d1, double y, double hw, double z0, double z1, Color color,
      {Color? rear, Color? side, (double, double)? sideBand, (double, double)? rearBand}) {
    Offset? p(double d, double yy, double z) => cam.project(d, yy, z);
    void face(List<Offset?> pts, Color col) {
      if (pts.any((e) => e == null)) return;
      final path = Path()..addPolygon(pts.cast<Offset>(), true);
      c.drawPath(path, Paint()..color = col);
      c.drawPath(path, Paint()..color = const Color(0x40000000)..style = PaintingStyle.stroke..strokeWidth = .8);
    }
    final y0 = y - hw, y1 = y + hw;
    // 側面（目標在右邊看得到左側面，反之亦然）
    if (y0 > 0) {
      face([p(d0, y0, z0), p(d1, y0, z0), p(d1, y0, z1), p(d0, y0, z1)], _shade(side ?? color, .62));
      if (sideBand != null) {
        face([p(d0 + .4, y0, sideBand.$1), p(d1 - .4, y0, sideBand.$1), p(d1 - .4, y0, sideBand.$2),
          p(d0 + .4, y0, sideBand.$2)], const Color(0xFF1B2532));
      }
    } else if (y1 < 0) {
      face([p(d0, y1, z0), p(d1, y1, z0), p(d1, y1, z1), p(d0, y1, z1)], _shade(side ?? color, .62));
      if (sideBand != null) {
        face([p(d0 + .4, y1, sideBand.$1), p(d1 - .4, y1, sideBand.$1), p(d1 - .4, y1, sideBand.$2),
          p(d0 + .4, y1, sideBand.$2)], const Color(0xFF1B2532));
      }
    }
    // 頂面
    if (z1 < cam.camHeight) {
      face([p(d0, y0, z1), p(d0, y1, z1), p(d1, y1, z1), p(d1, y0, z1)], _shade(color, 1.12));
    }
    // 車尾
    face([p(d0, y0, z0), p(d0, y1, z0), p(d0, y1, z1), p(d0, y0, z1)], _shade(rear ?? color, .84));
    if (rearBand != null) {
      face([p(d0, y0 + .15, rearBand.$1), p(d0, y1 - .15, rearBand.$1), p(d0, y1 - .15, rearBand.$2),
        p(d0, y0 + .15, rearBand.$2)], const Color(0xFF1B2532));
    }
  }

  static Color _shade(Color c, double k) {
    int ch(double v) => (v * 255 * k).round().clamp(0, 255);
    return Color.fromARGB((c.a * 255).round(), ch(c.r), ch(c.g), ch(c.b));
  }

  @override
  bool shouldRepaint(LaneModelPainter old) => true;
}
