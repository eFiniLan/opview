// 吉米三線道模型 + 車種辨識（v2.0.9）：地面投影、追蹤、雷達融合、畫面
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:opview/common/transformations.dart';
import 'package:opview/selfdrive/ui/onroad/lane_model_view.dart';
import 'package:opview/selfdrive/ui/ui_state.dart';
import 'package:opview/services/object_detection.dart';
import 'golden/mock_ui_state.dart';

Map<String, dynamic> _lead(double d, double yRel, {double prob = .9, double a = 0}) =>
    {'present': true, 'dRel': d, 'yRel': yRel, 'vRel': 0.0, 'vLead': 20.0, 'aLeadK': a, 'modelProb': prob,
      'radar': true};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 車道 / 前車信心度平滑是全域狀態：每個測試從頭開始（前一個測試的 leadTwo 0.45 不能帶到下一個）
  setUp(resetLaneEdgeState);

  test('groundPoint inverts the camera projection (flat ground, calibrated)', () {
    const cam = CameraConfig(1928, 1208, 2648.0);
    final view = matmul3x3(viewFrameFromDeviceFrame, rotFromEuler([0.0, 0.02, -0.01]));
    for (final (x, y) in [(10.0, 0.0), (30.0, -3.5), (60.0, 3.2)]) {
      // 地面點（z 向下 = 相機高度）投影到影像
      final p = matvec3(view, [x, y, heightInit]);
      final u = (cam.focalLength * p[0] / p[2] + cam.width / 2) / cam.width;
      final v = (cam.focalLength * p[1] / p[2] + cam.height / 2) / cam.height;
      final g = groundPoint(u, v, cam: cam, viewFromCalib: view, height: heightInit)!;
      expect(g.$1, closeTo(x, 1e-6));
      expect(g.$2, closeTo(y, 1e-6));
    }
    // 地平線以上沒有地面點
    expect(groundPoint(.5, .1, cam: cam, viewFromCalib: viewFrameFromDeviceFrame, height: heightInit), isNull);
  });

  test('tracker confirms after 2 hits, keeps class, expires after 1.2 s', () {
    final tr = ObjectTracker();
    final t0 = DateTime(2026, 11, 19, 12);
    tr.update([(RoadClass.truck, .6, 30.0, 3.4)], t0);
    expect(tr.alive(t0), isEmpty); // 只看到一次
    tr.update([(RoadClass.truck, .55, 31.0, 3.3), (RoadClass.car, .5, 31.0, 3.3)], t0.add(const Duration(milliseconds: 400)));
    final alive = tr.alive(t0.add(const Duration(milliseconds: 400)));
    expect(alive.length, 1);
    expect(alive.first.cls, RoadClass.truck);
    expect(alive.first.d, closeTo(30.5, 1e-9));
    expect(tr.tracks.length, 2); // 小車是新的追蹤（類別不同不配對）
    expect(tr.alive(t0.add(const Duration(milliseconds: 1700))), isEmpty);
  });

  test('tracker keeps one track when the class flickers and shows the class seen most', () {
    final tr = ObjectTracker();
    final t0 = DateTime(2026, 11, 20, 8);
    var t = t0;
    // 同一台車：小車、偶爾被認成貨車
    for (final c in [RoadClass.car, RoadClass.truck, RoadClass.car, RoadClass.car, RoadClass.truck]) {
      tr.update([(c, .6, 25.0, 0.2)], t);
      t = t.add(const Duration(milliseconds: 200));
    }
    expect(tr.tracks.length, 1);
    expect(tr.tracks.first.cls, RoadClass.car);
    // 行人不會配到車輛的追蹤
    tr.update([(RoadClass.person, .6, 25.0, 0.2)], t);
    expect(tr.tracks.length, 2);
  });

  test('vanishing point centers the medium-mode crop on the road ahead', () {
    final s = UIState();
    expect(vanishingPointX(s), .5); // 沒有校正資料：畫面正中央
    s
      ..calStatus = 'calibrated'
      ..rpyCalib.addAll([0.0, 0.0, 0.05]);
    final right = vanishingPointX(s);
    s.rpyCalib..clear()..addAll([0.0, 0.0, -0.05]);
    final left = vanishingPointX(s);
    // comma 朝左 / 右偏 0.05 rad：消失點偏離中央約 f·tan(0.05) / 寬 ≈ 6.9%，兩邊對稱
    expect((right - .5).abs(), closeTo(2648 * math.tan(.05) / 1928, .01));
    expect(right + left, closeTo(1.0, 1e-9));
  });

  test('longer TTL keeps a car through one missed detection', () {
    final tr = ObjectTracker()..ttl = const Duration(milliseconds: 1500); // 間隔 0.6 秒 × 2.5
    final t0 = DateTime(2026, 11, 20, 17);
    tr.update([(RoadClass.car, .6, 30.0, 3.4)], t0);
    tr.update([(RoadClass.car, .6, 29.0, 3.5)], t0.add(const Duration(milliseconds: 600)));
    tr.update([], t0.add(const Duration(milliseconds: 1200))); // 這張漏抓
    final t3 = t0.add(const Duration(milliseconds: 1800));
    expect(tr.alive(t3.subtract(const Duration(milliseconds: 1))).length, 1);
    // 遠處橫向門檻放寬：40 m 外橫向差 1.8 m 仍算同一台（0.05 × 40 = 2 m）
    tr.update([(RoadClass.car, .6, 40.0, 5.3)], t3);
    tr.update([(RoadClass.car, .6, 40.5, 3.5)], t3.add(const Duration(milliseconds: 600)));
    expect(tr.tracks.where((t) => t.d > 35).length, 1);
  });

  test('four detector modes: tiles, interval cap, TTL and downgrade chain', () {
    expect([for (final m in ['ultra', 'high', 'mid', 'low']) detectorModeParams(m).tiles], [2, 2, 1, 1]);
    // 降級順序：最高 → 高 → 中 → 低 → 關閉
    expect(detectorModeParams('ultra').next, 'high');
    expect(detectorModeParams('high').next, 'mid');
    expect(detectorModeParams('mid').next, 'low');
    expect(detectorModeParams('low').next, isNull);
    expect(detectorModeParams('unknown').label, '中');
    // 最高：每張 0.2 秒 → 間隔 0.3 秒、存活 0.9 秒；上限 0.45 秒
    var (iv, ttl) = detectorTiming('ultra', 200);
    expect(iv.inMilliseconds, 300);
    expect(ttl.inMilliseconds, 900);
    (iv, ttl) = detectorTiming('ultra', 400);
    expect(iv.inMilliseconds, 450);
    expect(ttl.inMilliseconds, 1125);
    // 中：每張 0.4 秒 → 間隔 0.8 秒、存活 2 秒（漏抓一張仍在）
    (iv, ttl) = detectorTiming('mid', 400);
    expect(iv.inMilliseconds, 800);
    expect(ttl.inMilliseconds, 2000);
    // 低：上限 1.5 秒、存活 3.75 秒；最快 0.25 秒
    (iv, ttl) = detectorTiming('low', 1200);
    expect(iv.inMilliseconds, 1500);
    expect(ttl.inMilliseconds, 3750);
    expect(detectorTiming('low', 50).$1.inMilliseconds, 250);
    // 每一種的存活時間都至少是間隔的 2 倍（漏抓一張不會消失）
    for (final m in ['ultra', 'high', 'mid', 'low']) {
      for (final ms in [50, 200, 400, 800, 2000]) {
        final (i, t) = detectorTiming(m, ms);
        expect(t.inMilliseconds, greaterThanOrEqualTo(i.inMilliseconds * 2), reason: '$m $ms');
      }
    }
  });

  test('score threshold follows the sun: day 0.3, night 0.2, twilight in between', () {
    // 台北 2026-11-20：日出約 06:14、日落約 17:05（UTC+8）
    DateTime tpe(int h, int m) => DateTime.utc(2026, 11, 20, h, m).subtract(const Duration(hours: 8));
    double el(int h, int m) => solarElevationDeg(tpe(h, m), 25.04, 121.56);
    expect(el(12, 0), inInclusiveRange(43, 47));
    expect(el(6, 14), inInclusiveRange(-1.5, 0)); // 日出（−0.83°）附近
    expect(el(17, 5), inInclusiveRange(-1.5, 0)); // 日落附近
    expect(el(21, 30), lessThan(-30));
    expect(dayNightMinScore(el(12, 0)), dayMinScore);
    expect(dayNightMinScore(el(21, 30)), nightMinScore);
    final dusk = dayNightMinScore(el(17, 5)); // 黃昏：介於兩者之間
    expect(dusk, greaterThan(nightMinScore));
    expect(dusk, lessThan(dayMinScore));
    expect(dayMinScore, .3);
    expect(dayNightMinScore(0), closeTo(.25, 1e-9)); // 仰角 0°：正中間
    // 季節：夏至（6/21）台北 18:30 太陽還在地平線上（白天門檻），冬天（11/20）同一時間已是晚上
    final summer = solarElevationDeg(DateTime.utc(2026, 6, 21, 10, 30), 25.04, 121.56); // 台北 18:30
    final winter = solarElevationDeg(DateTime.utc(2026, 11, 20, 10, 30), 25.04, 121.56);
    expect(summer, greaterThan(0));
    expect(winter, lessThan(-6));
    expect(dayNightMinScore(winter), nightMinScore);
    expect(dayNightMinScore(summer), greaterThan(dayNightMinScore(winter)));
  });

  test('class is corrected by estimated real height', () {
    expect(correctClassByHeight(RoadClass.truck, 1.7), RoadClass.car);   // 休旅車 / 皮卡被認成貨車
    expect(correctClassByHeight(RoadClass.bus, 2.2), RoadClass.truck);   // 廂型車被認成大客車
    expect(correctClassByHeight(RoadClass.bus, 3.1), RoadClass.bus);
    expect(correctClassByHeight(RoadClass.car, 3.2), RoadClass.truck);
    expect(correctClassByHeight(RoadClass.truck, 1.7, truncated: true), RoadClass.truck); // 框被畫面頂端截斷不修正
    expect(correctClassByHeight(RoadClass.motorcycle, 1.2), RoadClass.motorcycle);
  });

  test('radar lead takes the camera class when positions match; unmatched low-confidence target is not drawn', () {
    final now = DateTime.now();
    final s = UIState()
      ..lastRadarAt = now
      ..lastModelAt = now
      ..leadOne = _lead(40, 0.3, a: -2)       // 雷達前車（煞車中）
      ..leadTwo = _lead(25, -3.6, prob: .45); // 右側車道（yRel 左正），沒有相機配對、視覺信心度 < 0.5
    final cam = [
      CameraObject(1, RoadClass.bus, 43, -0.5, .7, now)..hits = 3,  // 與 leadOne 相符（40 m 門檻 10 m）
      CameraObject(2, RoadClass.person, 12, 4.0, .6, now)..hits = 2, // 行人：不融合，單獨顯示
    ];
    final scene = buildLaneScene(s, cam, now: now);
    expect(scene.map((o) => o.d).toList(), [40, 12]); // 由遠到近；leadTwo 相機沒辨識、信心度 < 0.5 → 不畫
    final lead = scene.firstWhere((o) => o.kind == SceneKind.lead1);
    expect(lead.cls, RoadClass.bus);
    expect(lead.classified, isTrue);
    expect(lead.braking, isTrue);
    expect(lead.y, -0.3); // 雷達位置（yRel 左正 → 右正）
    expect(scene.where((o) => o.kind == SceneKind.lead2), isEmpty);
    expect(scene.firstWhere((o) => o.kind == SceneKind.camera).cls, RoadClass.person);
  });

  test('unclassified: openpilot vision prob >= 0.5 without a camera match is drawn as a grey passenger car', () {
    final now = DateTime.now();
    final s = UIState()
      ..lastRadarAt = now
      ..lastModelAt = now
      ..leadOne = _lead(22, 0.2, prob: .8)     // 前車：相機沒辨識（例如「中」只辨識正中央、或分數未達門檻）
      ..leadTwo = _lead(30, -3.5, prob: .55);  // 右側車道
    s.visionLeads
      ..add(const VisionLead(41.5, -3.6, .6))  // 切入預測（左側）：信心度 0.6
      ..add(const VisionLead(60, 3.5, .45));   // 信心度 0.45 → 不畫
    final scene = buildLaneScene(s, const [], now: now);
    // 22 m 前車、30 m leadTwo、40 m 切入（41.5 − 1.52）；0.45 的不畫
    expect(scene.map((o) => o.d.round()).toList(), [40, 30, 22]);
    expect(scene.every((o) => o.cls == RoadClass.unknown && !o.classified), isTrue);
    expect(LaneModelPainter.classColor(RoadClass.unknown), unclassifiedColor);
    // 雷達前車 modelProb < 0.5、相機沒辨識：50 m 內不畫（v2.0.13）
    s.leadOne = _lead(45, 0.2, prob: .3);
    s.leadTwo = null;
    s.visionLeads.clear();
    expect(buildLaneScene(s, const [], now: now), isEmpty);
    // 50 m 外、雷達確認也不畫（2026-11-23 依使用者：一律要視覺信心度 ≥ 0.5）
    s.leadOne = _lead(60, 0.2, prob: .3);
    expect(buildLaneScene(s, const [], now: now), isEmpty);
  });

  test('lead lock needs vision prob >= 0.5 (smoothed): single-frame spikes and camera-only matches do not lock', () {
    resetLaneEdgeState();
    var t = DateTime(2026, 11, 23, 22);
    final s = UIState()
      ..lastRadarAt = t
      ..lastModelAt = t
      ..leadOne = _lead(20, 0.0, prob: 0);
    expect(buildLaneScene(s, const [], now: t), isEmpty);
    // 夜間雜訊：單幀跳到 0.55（20 Hz）→ 平滑後不到 0.5，不畫
    t = t.add(const Duration(milliseconds: 50));
    s..lastRadarAt = t..lastModelAt = t..leadOne = _lead(20, 0.0, prob: .55);
    expect(buildLaneScene(s, const [], now: t), isEmpty);
    // 持續 0.8：約 0.3 秒後超過 0.5 → 畫、鎖定
    SceneObject? lead;
    for (var i = 0; i < 10; i++) {
      t = t.add(const Duration(milliseconds: 50));
      s..lastRadarAt = t..lastModelAt = t..leadOne = _lead(20, 0.0, prob: .8);
      final sc = buildLaneScene(s, const [], now: t);
      lead = sc.isEmpty ? null : sc.single;
    }
    expect(lead, isNotNull);
    expect(lead!.locked, isTrue);
    // 相機辨識出車種但視覺信心度低：畫車、不鎖定
    resetLaneEdgeState();
    final cam = [CameraObject(1, RoadClass.car, 20.5, 0.0, .7, t)..hits = 3];
    s.leadOne = _lead(20, 0.0, prob: .2);
    final sc = buildLaneScene(s, cam, now: t);
    expect(sc.single.classified, isTrue);
    expect(sc.single.locked, isFalse);
  });

  test('camera-only cars very close (hood reflections at night) are not drawn', () {
    final now = DateTime.now();
    final s = UIState()..lastModelAt = now;
    final cam = [CameraObject(1, RoadClass.car, 4, 0.0, .7, now)..hits = 3,
      CameraObject(2, RoadClass.car, 15, 0.0, .7, now)..hits = 3];
    final sc = buildLaneScene(s, cam, now: now);
    expect(sc.map((o) => o.d.round()).toList(), [15]);
  });

  test('display yaw: no side view unless crossing is confirmed', () {
    double deg(double r) => r * 180 / math.pi;
    expect(deg(displayYaw(math.pi / 2, crossing: false)), closeTo(20, 1e-6));
    expect(deg(displayYaw(-math.pi / 2, crossing: false)), closeTo(-20, 1e-6));
    expect(deg(displayYaw(.1, crossing: false)), closeTo(deg(.1), 1e-6));
    expect(deg(displayYaw(math.pi * .8, crossing: false)).abs(), closeTo(160, 1e-6));
    expect(displayYaw(math.pi / 2, crossing: true), math.pi / 2);
  });

  test('camera vehicles snap to radar points within 40 m; radar-only points are not drawn', () {
    final now = DateTime.now();
    final s = UIState()
      ..lastRadarAt = now
      ..lastModelAt = now
      ..vEgo = 10;
    s.applyRadarState({
      'leadOne': null,
      'opviewTracks': [
        [7, 31.0, -3.4, -2.0],  // 右車道（yRel 左正）
        [9, 18.0, 3.5, 3.0],    // 左車道，往前開（絕對速度 13 m/s）
        [11, 12.0, 6.5, -10.0], // 左側路邊靜止物（絕對速度 0、超出 ±6 m）→ 不畫
      ],
    });
    expect(s.radarPointsSeen, isTrue);
    expect(s.radarPoints.first.y, 3.4); // 取負號 → 右正
    final cam = [CameraObject(1, RoadClass.truck, 28.5, 2.6, .6, now)..hits = 2]; // 相機估 28.5 m（門檻 3.42 m）
    final scene = buildLaneScene(s, cam, now: now);
    final truck = scene.firstWhere((o) => o.cls == RoadClass.truck);
    expect(truck.d, 31.0);
    expect(truck.y, 3.4);
    expect(truck.radar, isTrue);
    // 左車道往前開的雷達點（18 m）相機沒辨識 → 不畫；只剩配到雷達點的貨車
    expect(scene.length, 1);
    expect(scene.where((o) => o.kind == SceneKind.radar || o.cls == RoadClass.unknown), isEmpty);
  });

  test('lanes follow the model lane lines, not the planned path', () {
    final s = UIState();
    final xs = [for (var i = 0; i <= 20; i++) i * 5.0];
    // 本車偏右 0.6 m：左線 -2.4、右線 +1.2；左外線 -6.0；右外線機率太低 → 用右線 + 車道寬補
    final ys = [-6.0, -2.4, 1.2, 9.0];
    for (var i = 0; i < 4; i++) {
      s.laneLineX[i]..clear()..addAll(xs);
      s.laneLineY[i]..clear()..addAll([for (final _ in xs) ys[i]]);
    }
    s.laneLineProbs.setAll(0, [.8, .9, .9, .1]);
    double path(double d) => 1.5; // 規劃路徑偏到右邊（例如準備變換車道）：車道不能跟著位移
    final ln = laneLinesFrom(s, 3.6, path);
    expect(ln.fromModel, isTrue);
    expect(ln.l1(20), closeTo(-2.4, 1e-9));
    expect(ln.l2(20), closeTo(1.2, 1e-9));
    expect(ln.l0(20), closeTo(-6.0, 1e-9));
    expect(ln.l3(20), closeTo(1.2 + 3.6, 1e-9));
    // 右側車道中央（y ≈ 3.0）的車要落在右線和右外線之間
    expect(3.0 > ln.l2(20) && 3.0 < ln.l3(20), isTrue);
    // 外側線寬度不合理（左外線離左線 0.5 m）→ 改用車道寬
    s.laneLineY[0]..clear()..addAll([for (final _ in xs) -2.9]);
    expect(laneLinesFrom(s, 3.6, path).l0(20), closeTo(-2.4 - 3.6, 1e-9));
    // 4 條都看不到 → 退回模型路徑 ± 半個車道寬
    s.laneLineProbs.setAll(0, [0, 0, 0, 0]);
    final fb = laneLinesFrom(s, 3.6, path);
    expect(fb.fromModel, isFalse);
    expect(fb.l1(20), closeTo(1.5 - 1.8, 1e-9));
    expect(fb.l2(20), closeTo(1.5 + 1.8, 1e-9));
  });

  test('side without a lane draws the road edge instead of a made-up lane', () {
    resetLaneEdgeState();
    final s = UIState();
    final xs = [for (var i = 0; i <= 20; i++) i * 5.0];
    final ys = [-5.4, -1.8, 1.8, 5.4];
    for (var i = 0; i < 4; i++) {
      s.laneLineX[i]..clear()..addAll(xs);
      s.laneLineY[i]..clear()..addAll([for (final _ in xs) ys[i]]);
    }
    s.laneLineProbs.setAll(0, [.1, .9, .9, .8]);
    void edges(double left, double right) {
      for (final (i, y) in [(0, left), (1, right)]) {
        s.roadEdgeX[i]..clear()..addAll(xs);
        s.roadEdgeY[i]..clear()..addAll([for (final _ in xs) y]);
      }
      s.roadEdgeStds.setAll(0, [.3, .3]);
    }
    double path(double d) => 0;
    // 左路緣離左線 1.0 m：左邊沒車道 → l0 是路緣；右路緣在右外線外 → 右邊照常有車道
    edges(-2.8, 7.5);
    var ln = laneLinesFrom(s, 3.6, path);
    expect(ln.noLeft, isTrue);
    expect(ln.l0(20), closeTo(-2.8, 1e-9));
    expect(ln.noRight, isFalse);
    expect(ln.l3(20), closeTo(5.4, 1e-9));
    // 遲滯：路緣退到 2.8 m（介於 2.6 與 3.0）仍判定沒車道
    edges(-4.6, 7.5);
    ln = laneLinesFrom(s, 3.6, path);
    expect(ln.noLeft, isTrue);
    // 退到 3.4 m → 有車道（左外線機率低，用左線 − 車道寬補）
    edges(-5.2, 7.5);
    ln = laneLinesFrom(s, 3.6, path);
    expect(ln.noLeft, isFalse);
    expect(ln.l0(20), closeTo(-1.8 - 3.6, 1e-9));
    // 路緣不可靠（標準差 ≥ 1）不用
    resetLaneEdgeState();
    edges(-2.8, 2.5);
    s.roadEdgeStds.setAll(0, [1.2, .3]);
    ln = laneLinesFrom(s, 3.6, path);
    expect(ln.noLeft, isFalse);
    expect(ln.noRight, isTrue);
    // 右路緣離右線只有 0.7 m（< 0.8）：合併成一條，l3 就是本車道右線（v2.0.13）
    expect(ln.mergeR, isTrue);
    expect(ln.l3(20), closeTo(1.8, 1e-9));
    // 1.0 m（遲滯 1.1 m 內）：仍合併；1.2 m：分開，l3 = 路緣
    edges(-2.8, 2.8);
    expect(laneLinesFrom(s, 3.6, path).mergeR, isTrue);
    edges(-2.8, 3.0);
    ln = laneLinesFrom(s, 3.6, path);
    expect(ln.mergeR, isFalse);
    expect(ln.l3(20), closeTo(3.0, 1e-9));
    // 路緣比本車道線還靠內（模型誤差）→ 合併（本車道線就是路緣）
    edges(-2.8, 1.6);
    expect(laneLinesFrom(s, 3.6, path).l3(20), closeTo(1.8, 1e-9));
    resetLaneEdgeState();
  });

  test('far road edge runs parallel to the lane line (no wobble beyond 30 m)', () {
    resetLaneEdgeState();
    final s = UIState();
    final xs = [for (var i = 0; i <= 20; i++) i * 5.0];
    final ys = [-5.4, -1.8, 1.8, 5.4];
    for (var i = 0; i < 4; i++) {
      s.laneLineX[i]..clear()..addAll(xs);
      s.laneLineY[i]..clear()..addAll([for (final _ in xs) ys[i]]);
    }
    s.laneLineProbs.setAll(0, [.1, .9, .9, .1]);
    // 右路緣近處 2 m 外、遠處往外甩（模型抖動）
    s.roadEdgeX[1]..clear()..addAll(xs);
    s.roadEdgeY[1]..clear()..addAll([for (final x in xs) 3.8 + (x > 30 ? (x - 30) * .3 : 0)]);
    s.roadEdgeX[0]..clear()..addAll(xs);
    s.roadEdgeY[0]..clear()..addAll([for (final _ in xs) -9.0]);
    s.roadEdgeStds.setAll(0, [.3, .3]);
    final ln = laneLinesFrom(s, 3.6, (d) => 0);
    expect(ln.noRight, isTrue);
    expect(ln.mergeR, isFalse);
    final e30 = ln.l3(30);
    expect(ln.l3(45), closeTo(e30, 1e-6)); // 30 m 外和本車道右線平行（右線是直的）
    resetLaneEdgeState();
  });

  test('oncoming car on the left turns a road-edge left side into an opposite lane', () {
    resetLaneEdgeState();
    final ln = LaneLines((d) => -2.0, (d) => -1.8, (d) => 1.8, (d) => 5.4, true, noLeft: true, mergeL: true);
    final t0 = DateTime(2026, 11, 23);
    // 沒看到對向車：照原樣
    expect(applyOncomingLane(ln, 3.6, const [], now: t0).oppositeL, isFalse);
    const car = SceneObject(cls: RoadClass.car, kind: SceneKind.camera, d: 25, y: -3.6, heading: VehicleHeading.oncoming);
    final o = applyOncomingLane(ln, 3.6, const [car], now: t0);
    expect(o.oppositeL, isTrue);
    expect(o.noLeft, isFalse);
    expect(o.l0(10), closeTo(-1.8 - 3.6, 1e-9));
    // 15 秒內持續有效、之後恢復
    expect(applyOncomingLane(ln, 3.6, const [], now: t0.add(const Duration(seconds: 10))).oppositeL, isTrue);
    expect(applyOncomingLane(ln, 3.6, const [], now: t0.add(const Duration(seconds: 16))).oppositeL, isFalse);
    // 同向車不算
    resetLaneEdgeState();
    const same = SceneObject(cls: RoadClass.car, kind: SceneKind.camera, d: 25, y: -3.6);
    expect(applyOncomingLane(ln, 3.6, const [same], now: t0).oppositeL, isFalse);
    resetLaneEdgeState();
  });

  test('on screen (smooth): road edge and lane count hold while stopped and do not flip instantly while driving', () {
    resetLaneEdgeState();
    final s = UIState();
    final xs = [for (var i = 0; i <= 20; i++) i * 5.0];
    final ys = [-5.4, -1.8, 1.8, 5.4];
    for (var i = 0; i < 4; i++) {
      s.laneLineX[i]..clear()..addAll(xs);
      s.laneLineY[i]..clear()..addAll([for (final _ in xs) ys[i]]);
    }
    s.laneLineProbs.setAll(0, [.1, .9, .9, .8]);
    void edges(double left, double right) {
      for (final (i, y) in [(0, left), (1, right)]) {
        s.roadEdgeX[i]..clear()..addAll(xs);
        s.roadEdgeY[i]..clear()..addAll([for (final _ in xs) y]);
      }
      s.roadEdgeStds.setAll(0, [.3, .3]);
    }
    double path(double d) => 0;
    s.vEgo = 0;
    // 第一次：照當下判斷（左邊路緣很近 → 沒車道），顏色直接是路緣
    edges(-2.8, 7.5);
    var ln = laneLinesFrom(s, 3.6, path, smooth: true);
    expect(ln.noLeft, isTrue);
    expect(ln.edgeMixL, 1.0);
    expect(ln.noRight, isFalse);
    expect(ln.edgeMixR, 0.0);
    // 停車：路緣退開、左外線機率變高 → 不切換
    edges(-5.2, 7.5);
    s.laneLineProbs.setAll(0, [.9, .9, .9, .8]);
    ln = laneLinesFrom(s, 3.6, path, smooth: true);
    expect(ln.noLeft, isTrue);
    // 停車：右外線機率掉到 0 → 右外線照舊用量到的那條（車道數不變）
    s.laneLineProbs.setAll(0, [.9, .9, .9, 0]);
    ln = laneLinesFrom(s, 3.6, path, smooth: true);
    expect(ln.l3(20), closeTo(5.4, .01));
    // 開始行駛：條件改變要連續 1.5 秒才切換，不會馬上跳
    s.vEgo = 10;
    ln = laneLinesFrom(s, 3.6, path, smooth: true);
    expect(ln.noLeft, isTrue);
    resetLaneEdgeState();
  });

  test('distance compression is smooth (no kink) and lane lines are fitted curves', () {
    // 近處幾乎不壓縮、遠處約 0.6 倍、全程遞增且斜率連續（原本 18 m 處折角）
    expect((laneCompress(10) - 10).abs(), lessThan(.2));
    double slope(double d) => (laneCompress(d + .05) - laneCompress(d - .05)) / .1;
    expect(slope(50), inInclusiveRange(.58, .62));
    for (var d = 0.0; d < 80; d += .5) {
      expect(slope(d), greaterThan(.5));
      expect((slope(d + .5) - slope(d)).abs(), lessThan(.03), reason: 'kink at $d m');
    }
    // 車道線：模型點有雜訊時擬合成平滑曲線（不再逐點折線）
    resetLaneEdgeState();
    final st = UIState();
    final xs = [for (var i = 0; i <= 20; i++) i * 5.0];
    for (var i = 0; i < 4; i++) {
      st.laneLineX[i]..clear()..addAll(xs);
      st.laneLineY[i]..clear()..addAll([for (final x in xs) -5.4 + i * 3.6 + .001 * x * x + (x == 45 ? .6 : 0)]);
    }
    st.laneLineProbs.setAll(0, [.9, .9, .9, .9]);
    final ln = laneLinesFrom(st, 3.6, (d) => 0);
    double second(double d) => ln.l1(d + 2) - 2 * ln.l1(d) + ln.l1(d - 2);
    final s2 = [for (var d = 10.0; d <= 45; d += 1) second(d)];
    expect(s2.every((v) => (v - s2.first).abs() < 1e-6), isTrue); // 二次曲線：二階差分處處相同
  });

  test('ego heading follows the steering wheel (wheel angle = steering / 15, right positive)', () {
    double deg(double rad) => rad * 180 / math.pi;
    expect(egoYawFromSteering(null), 0);
    expect(egoYawFromSteering(0), 0);
    expect(deg(egoYawFromSteering(90)), closeTo(-6, 1e-9));   // 方向盤左轉 90°（openpilot 左正）→ 車頭往左 6°
    expect(deg(egoYawFromSteering(-45)), closeTo(3, 1e-9));   // 右轉 45° → 往右 3°
    expect(deg(egoYawFromSteering(-720)), closeTo(35, 1e-9)); // 限制在前輪最大轉角 ±35°
    expect(egoYawFromSteering(double.nan), 0);
  });

  test('lane camera puts the horizon high and the ego car near the bottom', () {
    final cam = LaneCamera(const Size(500, 300));
    expect(cam.horizonY, closeTo(300 * .17, 1));
    final egoRear = cam.project(-4.4, 0, 0)!;
    expect(egoRear.dy, closeTo(300 * .90, 2));
    expect(cam.project(-40, 0, 0), isNull); // 攝影機後方
    // 右側目標畫在中線右邊、遠的比近的高
    final near = cam.project(10, 3.6, 0)!, far = cam.project(60, 3.6, 0)!;
    expect(near.dx, greaterThan(250));
    expect(far.dy, lessThan(near.dy));
    // 直向另一組視角：本車車尾約在 85% 以下（橫向參數只到約 60%）
    final p = LaneCamera(const Size(400, 780));
    expect(p.camBack, LaneCamera.portrait.back);
    expect(p.project(-4.4, 0, 0)!.dy, greaterThan(780 * .8));
    expect(p.horizonY, closeTo(780 * .18, 1));
  });

  testWidgets('locked lead draws the scope without exceptions', (tester) async {
    final state = createMockUIState()
      ..lastRadarAt = DateTime.now()
      ..lastModelAt = DateTime.now()
      ..leadOne = _lead(18, 0);
    final now = DateTime.now();
    // 相機辨識到的小車和雷達前車位置相符 → 前車 L1 畫出來（含狙擊鏡）；14 m 時紅色
    final objs = [CameraObject(1, RoadClass.car, 18.5, 0, .7, now)..hits = 2];
    final scene = buildLaneScene(state, objs, now: now);
    expect(scene.where((o) => o.kind == SceneKind.lead1).length, 1);
    for (final d in [18.0, 14.0, 60.0]) {
      state.leadOne = _lead(d, 0);
      final o2 = [CameraObject(1, RoadClass.car, d + .5, 0, .7, now)..hits = 2];
      await tester.pumpWidget(MaterialApp(home: Center(child: SizedBox(width: 420, height: 300,
        child: LaneModelView(state: state, stale: false, cameraObjects: () => o2)))));
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.takeException(), isNull, reason: 'lead at $d m');
    }
    state.dispose();
  });

  testWidgets('lane model renders every class without exceptions', (tester) async {
    final state = createMockUIState()
      ..lastRadarAt = DateTime.now()
      ..lastModelAt = DateTime.now()
      ..leadOne = _lead(18, 0, a: -2)
      ..leftBlinker = true
      ..rightBlindspot = true;
    final now = DateTime.now();
    final objs = [
      for (final (i, c) in RoadClass.values.where((c) => c != RoadClass.unknown).indexed)
        CameraObject(i + 1, c, 25.0 + i * 8, i.isEven ? -3.6 : 3.6, .6, now)..hits = 2,
    ];
    await tester.pumpWidget(MaterialApp(home: Center(child: SizedBox(width: 420, height: 300,
      child: LaneModelView(state: state, stale: false, cameraObjects: () => objs)))));
    await tester.pump(const Duration(milliseconds: 50));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(MaterialApp(home: SizedBox(width: 420, height: 300,
      child: LaneModelView(state: state, stale: true, cameraObjects: () => objs))));
    expect(tester.takeException(), isNull);
    state.dispose();
  });

  test('vehicles snap to the nearest lane centre and follow the lane direction', () {
    // 本車道 −1.8…1.8，左右各一線；車道往右彎（每 10 m 往右 0.5 m）
    double bend(double d) => .05 * d;
    final ln = LaneLines((d) => -5.4 + bend(d), (d) => -1.8 + bend(d), (d) => 1.8 + bend(d), (d) => 5.4 + bend(d), true);
    SceneObject car(double y, double yaw, [RoadClass cls = RoadClass.car]) =>
        SceneObject(cls: cls, kind: SceneKind.camera, d: 20, y: y, yaw: yaw, classified: true);
    // 右車道（中央 3.6 + 1.0）附近 0.8 m：吸到中央，車頭順著車道
    final a = snapToLane(car(3.8, .1), ln, 3.6);
    expect(a.y, closeTo(4.6, 1e-9));
    expect(a.yaw, closeTo(math.atan(.05), 1e-9));
    // 對向
    final b = snapToLane(car(-3.0, math.pi - .1), ln, 3.6);
    expect(b.y, closeTo(-2.6, 1e-9));
    expect(b.yaw.abs(), closeTo(math.pi - math.atan(.05), 1e-9));
    // 離車道中央太遠、橫越、機車：不動
    expect(snapToLane(car(2.6, 0), ln, 3.6).y, 2.6);
    expect(snapToLane(car(1.0, math.pi / 2), ln, 3.6).y, 1.0);
    expect(snapToLane(car(1.4, 0, RoadClass.motorcycle), ln, 3.6).y, 1.4);
  });

  test('junction mark: first in line at a signal, stopped 1 s → stop line just ahead', () {
    final t0 = DateTime(2026, 11, 24);
    final s = UIState()..vEgo = 0;
    expect(updateJunctionMark(s, signalAhead: true, now: t0), isNull);
    final m = updateJunctionMark(s, signalAhead: true, now: t0.add(const Duration(milliseconds: 1100)));
    expect(m, isNotNull);
    expect(m!.x, closeTo(junctionStopAhead, 1e-9));
    // 前方 10 m 有前車：不是第一台
    resetLaneEdgeState();
    s.leadOne = _lead(10, 0, prob: .9);
    updateJunctionMark(s, signalAhead: true, now: t0);
    expect(updateJunctionMark(s, signalAhead: true, now: t0.add(const Duration(seconds: 2))), isNull);
  });

  test('stopped: a vision-only lead (radar did not confirm) is not drawn; radar-confirmed is', () {
    final now = DateTime.now();
    final s = UIState()
      ..lastRadarAt = now
      ..lastModelAt = now
      ..vEgo = 0
      ..leadOne = {..._lead(31, 0.2, prob: .86), 'radar': false};
    expect(buildLaneScene(s, const [], now: now), isEmpty);
    s.leadOne = _lead(31, 0.2, prob: .86);
    expect(buildLaneScene(s, const [], now: now).single.locked, isTrue);
  });

  test('camera-only car in the lead lane (behind or in front of the radar lead) is a duplicate and not drawn', () {
    final now = DateTime.now();
    final s = UIState()
      ..lastRadarAt = now
      ..lastModelAt = now
      ..vEgo = 5
      ..leadOne = _lead(8, 0, prob: 1);
    final cam = [CameraObject(1, RoadClass.car, 20, 0.3, .7, now)..hits = 3,   // 同車道 20 m：重複
      CameraObject(2, RoadClass.car, 20, 3.6, .7, now)..hits = 3];             // 右車道：照畫
    final sc = buildLaneScene(s, cam, now: now);
    expect(sc.where((o) => o.kind == SceneKind.camera).map((o) => o.y.round()).toList(), [4]);
  });

  test('lane change: lanes stay where they were and slide one lane width in 0.8 s', () {
    final t0 = DateTime(2026, 11, 24);
    final s = UIState();
    updateLanePose(s, now: t0);
    updateLanePose(s, now: t0.add(const Duration(milliseconds: 50)));
    final a = LaneLines((d) => -5.4, (d) => -1.8, (d) => 1.8, (d) => 5.4, true);
    expect(laneChangeSlide(a, 3.6).l1(10), -1.8);
    // 換到右車道：模型車道線整組往左跳 3.6 m
    final b = LaneLines((d) => -9.0, (d) => -5.4, (d) => -1.8, (d) => 1.8, true);
    final r = laneChangeSlide(b, 3.6);
    expect(r.l1(10), closeTo(-5.4 + 3.6 - 3.6 * .05 / .8, 1e-9)); // 還在原本的位置附近
    // 0.8 秒後回到新位置
    var t = t0.add(const Duration(milliseconds: 50));
    LaneLines? last;
    for (var k = 0; k < 20; k++) {
      t = t.add(const Duration(milliseconds: 50));
      updateLanePose(s, now: t);
      last = laneChangeSlide(b, 3.6);
    }
    expect(last!.l1(10), -5.4);
  });

  test('camera lags the ego heading in a turn (car side visible), max 18°', () {
    final t0 = DateTime(2026, 11, 24);
    final s = UIState()..vEgo = 10..steeringAngleDeg = 150; // 左轉
    updateLanePose(s, now: t0);
    expect(updateCameraLag(), 0);
    updateLanePose(s, now: t0.add(const Duration(milliseconds: 100)));
    final lag = updateCameraLag();
    expect(lag, lessThan(0)); // 左轉：本車在攝影機的左邊
    final cam = LaneCamera(const Size(400, 780)).withYaw(lag);
    // 正前方 20 m 的點在畫面中央的左邊
    expect(cam.project(20, 0, 0)!.dx, lessThan(200));
  });

  test('path smoothing: a one-frame jump of the model path is damped', () {
    final t0 = DateTime(2026, 11, 24);
    final s = UIState()..vEgo = 0;
    updateLanePose(s, now: t0);
    updateLanePose(s, now: t0.add(const Duration(milliseconds: 50)));
    final straight = [for (var d = 0.0; d <= 30; d += 1) (d, 0.0)];
    smoothPathWorld(straight);
    updateLanePose(s, now: t0.add(const Duration(milliseconds: 100)));
    final jumped = smoothPathWorld([for (var d = 0.0; d <= 30; d += 1) (d, d * .2)]);
    // 20 m 處：原始跳到 4 m，平滑後只動了一小部分（τ 0.35 s、50 ms → 13%）
    final p20 = jumped.firstWhere((p) => p.$1 >= 19.5);
    expect(p20.$2, inInclusiveRange(.3, 1.0));
  });

  test('path shape smoothing removes S wiggles but keeps the overall turn', () {
    // 往左轉 90°（半徑 10 m）加上 ±0.6 m 的 S 形抖動
    final pts = <(double, double)>[
      for (var k = 0; k <= 40; k++)
        () {
          final th = k / 40 * math.pi / 2;
          final w = .6 * math.sin(k * 1.3);
          return (10 * math.sin(th) + w * math.sin(th), -10 * (1 - math.cos(th)) + w * math.cos(th));
        }(),
    ];
    final sm = smoothPathShape(pts);
    // 方向變化：每 1 m 之間的方向差都不大（沒有 S 形）
    var maxTurn = 0.0;
    for (var i = 2; i < sm.length; i++) {
      final a = math.atan2(sm[i].$2 - sm[i - 1].$2, sm[i].$1 - sm[i - 1].$1);
      final b = math.atan2(sm[i - 1].$2 - sm[i - 2].$2, sm[i - 1].$1 - sm[i - 2].$1);
      maxTurn = math.max(maxTurn, wrapAngle(a - b).abs());
    }
    expect(maxTurn, lessThan(.26));
    // 終點附近的方向仍接近往左（−90°）
    final n = sm.length;
    final endH = math.atan2(sm[n - 1].$2 - sm[n - 6].$2, sm[n - 1].$1 - sm[n - 6].$1);
    expect(endH, lessThan(-1.0));
  });
}
