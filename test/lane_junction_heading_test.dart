// 3D 道路畫面（v2.0.13，2026-11-23）：車頭方向（同向 / 對向 / 橫放）、路口 / 轉彎顯示、T 字 / 十字路緣判定
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:opview/selfdrive/ui/onroad/lane_model_view.dart';
import 'package:opview/selfdrive/ui/ui_state.dart';
import 'package:opview/services/object_detection.dart';
import 'package:opview/services/proximity_alert.dart' show radarToCamera;
import 'golden/mock_ui_state.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(resetLaneEdgeState);

  group('estimateHeading', () {
    test('rear view of a car straight ahead stays "same"', () {
      expect(estimateHeading(cls: RoadClass.car, d: 20, y: 0, widthM: 1.9), VehicleHeading.same);
    });

    test('adjacent-lane car seen at an angle is not mistaken for a crossing car', () {
      // 右車道 10 m：框會包到側面（約 2.6–3 m），門檻依橫向位置加寬
      expect(estimateHeading(cls: RoadClass.car, d: 10, y: 3.5, widthM: 3.0), VehicleHeading.same);
    });

    test('a box much wider than the car rear means the car is side-on', () {
      expect(estimateHeading(cls: RoadClass.car, d: 15, y: 0, widthM: 4.5), VehicleHeading.crossRight);
      // 橫向速度看得出往左開
      expect(estimateHeading(cls: RoadClass.car, d: 15, y: 0, widthM: 4.5, vy: -2), VehicleHeading.crossLeft);
      // 貨車要更寬才算
      expect(estimateHeading(cls: RoadClass.truck, d: 15, y: 0, widthM: 4.5), VehicleHeading.same);
      expect(estimateHeading(cls: RoadClass.truck, d: 15, y: 0, widthM: 7.0), VehicleHeading.crossRight);
    });

    test('closing faster than the ego car means oncoming', () {
      expect(estimateHeading(cls: RoadClass.car, d: 30, y: -3.5, vAbs: -8), VehicleHeading.oncoming);
      expect(estimateHeading(cls: RoadClass.car, d: 30, y: -3.5, vAbs: 10), VehicleHeading.same);
    });

    test('lateral motion means crossing, but not while the ego car is turning', () {
      expect(estimateHeading(cls: RoadClass.car, d: 20, y: 2, vy: 5, vAbs: 0), VehicleHeading.crossRight);
      // 本車轉彎中：橫向速度不採用，又沒有框寬 → 判斷不出來（維持原本的方向）
      expect(estimateHeading(cls: RoadClass.car, d: 20, y: 2, vy: 5, vAbs: 0, turning: true), isNull);
    });

    test('no information keeps the previous heading; pedestrians are always "same"', () {
      expect(estimateHeading(cls: RoadClass.car, d: 20, y: 0), isNull);
      expect(estimateHeading(cls: RoadClass.person, d: 20, y: 0, widthM: 9), VehicleHeading.same);
    });

    test('a new heading must persist before the track switches', () {
      final t0 = DateTime(2026, 11, 23);
      final o = CameraObject(1, RoadClass.car, 20, 0, .6, t0);
      o.settleHeading(VehicleHeading.oncoming, t0);
      expect(o.heading, VehicleHeading.same);
      o.settleHeading(VehicleHeading.oncoming, t0.add(const Duration(milliseconds: 500)));
      expect(o.heading, VehicleHeading.same);
      o.settleHeading(VehicleHeading.oncoming, t0.add(headingHold));
      expect(o.heading, VehicleHeading.oncoming);
    });
  });

  test('tracker keeps ground width and relative speed per track', () {
    final t0 = DateTime(2026, 11, 23);
    final tr = ObjectTracker();
    // 每 0.5 秒近 2–3 m（追蹤器配對門檻 |Δd| ≤ max(3, 0.15·d)，一次跳太多會變成新目標）
    tr.update([(RoadClass.car, .6, 30.0, -3.5)], t0, widths: [1.9]);
    tr.update([(RoadClass.car, .6, 28.0, -3.5)], t0.add(const Duration(milliseconds: 500)), widths: [null]);
    tr.update([(RoadClass.car, .6, 26.0, -3.5)], t0.add(const Duration(milliseconds: 1000)), widths: [2.1]);
    final o = tr.tracks.single;
    expect(o.widthM, closeTo(1.9 * .6 + 2.1 * .4, 1e-9)); // 截斷的那一次（null）不更新
    expect(o.velN, 2);
    // 第一次 (28 − 30) / 0.5 = −4（位置平滑成 29）；第二次 α-β（v2.0.13 追蹤器升級）：預測 29 − 4 × 0.5 = 27，
    // 殘差 26 − 27 = −1 → 速度 −4 + 0.3 × (−1) / 0.5 = −4.6
    expect(o.vd, closeTo(-4.6, 1e-9));
    // 舊的呼叫方式（沒有寬度）照常運作
    tr.update([(RoadClass.car, .6, 25.0, -3.5)], t0.add(const Duration(milliseconds: 1500)));
    expect(tr.tracks.single.widthM, isNotNull);
  });

  test('scene: radar says the lead is coming towards us → oncoming; camera width → side-on', () {
    final now = DateTime.now();
    final s = UIState()
      ..lastRadarAt = now
      ..lastModelAt = now
      ..vEgo = 10
      ..leadOne = {'present': true, 'dRel': 40.0, 'yRel': 0.0, 'vRel': -18.0, 'vLead': -8.0, 'aLeadK': 0.0,
        'modelProb': .9, 'radar': true};
    final scene = buildLaneScene(s, const [], now: now);
    expect(scene.single.heading, VehicleHeading.oncoming);
    // 相機目標：框寬 4.6 m（橫放）→ 持續 0.8 秒後畫成橫放
    s.leadOne = null;
    final cam = [CameraObject(1, RoadClass.car, 15, 0, .7, now)..hits = 3..widthM = 4.6];
    buildLaneScene(s, cam, now: now);
    final later = buildLaneScene(s, cam, now: now.add(headingHold));
    expect(later.single.heading, VehicleHeading.crossRight);
  });

  group('junction geometry', () {
    // 右轉路徑：前 10 m 直走，之後以半徑 8 m 右轉 90°
    List<double> xs = [], ys = [];
    setUp(() {
      xs = [];
      ys = [];
      for (var x = 0.0; x <= 10; x += 1) { xs.add(x + radarToCamera); ys.add(0); }
      for (var a = 0.1; a <= 1.57; a += .1) {
        xs.add(10 + 8 * _sin(a) + radarToCamera);
        ys.add(8 - 8 * _cos(a));
      }
    });

    test('polyline keeps the turning part (not a y = f(x) curve)', () {
      final pl = pathPolyline(xs, ys);
      expect(pl.first.$1, closeTo(0, 1e-9));
      expect(pl.last.$2, greaterThan(6)); // 轉過去之後橫向一直變大
    });

    test('turn point is found only in the turning direction', () {
      final pl = pathPolyline(xs, ys);
      final r = pathTurnPoint(pl, 30, right: true);
      expect(r, isNotNull);
      expect(r!, inInclusiveRange(10, 16));
      expect(pathTurnPoint(pl, 30, right: false), isNull);
      expect(pathTurnPoint(pathPolyline([for (var i = 0; i < 20; i++) i * 3.0], List.filled(20, 0.0)), 30), isNull);
    });

    test('junction centre: right turns go into the near half, left turns into the far half', () {
      expect(junctionCenter(turnD: null, right: true, width: 14), isNull);
      final r = junctionCenter(turnD: 12, right: true, width: 14)!;
      final l = junctionCenter(turnD: 12, right: false, width: 14)!;
      expect(r, 16);
      expect(l, 13);
    });
  });

  group('T / cross junction from road edges', () {
    LaneLines lines({double? edgeL, double? edgeR}) => LaneLines(
        (d) => -5.4, (d) => -1.8, (d) => 1.8, (d) => 5.4, true,
        edgeL: edgeL == null ? null : (d) => edgeL, edgeR: edgeR == null ? null : (d) => edgeR);

    test('edge hugging the road through the junction → closed side (T)', () {
      expect(junctionSideOpen(lines(edgeL: -3.0), 3.6, 8, 22, left: true), isFalse);
    });

    test('edge far away or unreliable → open side (cross)', () {
      expect(junctionSideOpen(lines(edgeL: -12.0), 3.6, 8, 22, left: true), isTrue);
      expect(junctionSideOpen(lines(), 3.6, 8, 22, left: true), isTrue);
      expect(junctionSideOpen(lines(edgeR: 3.0), 3.6, 8, 22, left: false), isFalse);
    });
  });

  test('right blinker at low speed with a turning path opens a junction view', () {
    final s = UIState()
      ..vEgo = 4
      ..rightBlinker = true;
    final xs = <double>[], ys = <double>[];
    for (var x = 0.0; x <= 8; x += 1) { xs.add(x + radarToCamera); ys.add(0); }
    for (var a = 0.1; a <= 1.57; a += .1) { xs.add(8 + 7 * _sin(a) + radarToCamera); ys.add(7 - 7 * _cos(a)); }
    s.pathX..clear()..addAll(xs);
    s.pathY..clear()..addAll(ys);
    final ln = LaneLines((d) => -5.4, (d) => -1.8, (d) => 1.8, (d) => 5.4, false);
    final t0 = DateTime(2026, 11, 23);
    final first = updateJunction(s, ln, 3.6, now: t0);
    expect(first, isNotNull);
    final j = updateJunction(s, ln, 3.6, now: t0.add(const Duration(milliseconds: 600)))!;
    expect(j.alpha, 1);
    expect(j.cross, isTrue);
    expect(j.right, isTrue);
    expect(j.dStop, lessThan(j.dist - j.width / 2));
    // 方向燈關掉、路徑也拉直：保留 1.5 秒後淡出
    s.rightBlinker = false;
    s.pathX..clear()..addAll([for (var i = 0; i < 20; i++) i * 3.0]);
    s.pathY..clear()..addAll(List.filled(20, 0.0));
    expect(updateJunction(s, ln, 3.6, now: t0.add(const Duration(milliseconds: 1500))), isNotNull);
    expect(updateJunction(s, ln, 3.6, now: t0.add(const Duration(milliseconds: 2200)))?.alpha ?? 0, lessThan(1));
    var t = t0.add(const Duration(milliseconds: 2200));
    JunctionView? v;
    for (var i = 0; i < 10; i++) { t = t.add(const Duration(milliseconds: 200)); v = updateJunction(s, ln, 3.6, now: t); }
    expect(v, isNull);
    // 高速打方向燈是變換車道，不畫路口
    resetLaneEdgeState();
    s..vEgo = 25..rightBlinker = true;
    expect(updateJunction(s, ln, 3.6, now: t0), isNull);
  });

  test('signalized intersection: blinker alone opens a cross junction (no path turn yet)', () {
    final s = UIState()
      ..vEgo = 6
      ..leftBlinker = true;
    s.pathX..clear()..addAll([for (var i = 0; i < 20; i++) i * 3.0 + radarToCamera]);
    s.pathY..clear()..addAll(List.filled(20, 0.0));
    // 左邊沒車道（路緣貼著）：沒有號誌時剛進入會當 T 字，但直線路徑本來就不會觸發
    final ln = LaneLines((d) => -2.2, (d) => -1.8, (d) => 1.8, (d) => 5.4, true, noLeft: true);
    final t0 = DateTime(2026, 11, 23);
    expect(updateJunction(s, ln, 3.6, now: t0), isNull);
    resetLaneEdgeState();
    final j = updateJunction(s, ln, 3.6, signalAhead: true, now: t0);
    expect(j, isNotNull);
    expect(j!.cross, isTrue);
    expect(j.right, isFalse);
    expect(j.otherSide, isTrue);
  });

  testWidgets('junction and every heading render without exceptions', (tester) async {
    final state = createMockUIState()
      ..lastRadarAt = DateTime.now()
      ..lastModelAt = DateTime.now()
      ..vEgo = 3
      ..leftBlinker = true;
    // 左轉路徑
    final xs = <double>[], ys = <double>[];
    for (var x = 0.0; x <= 6; x += 1) { xs.add(x + radarToCamera); ys.add(0); }
    for (var a = 0.1; a <= 1.57; a += .1) { xs.add(6 + 9 * _sin(a) + radarToCamera); ys.add(-(9 - 9 * _cos(a))); }
    state.pathX..clear()..addAll(xs);
    state.pathY..clear()..addAll(ys);
    final now = DateTime.now();
    final objs = <CameraObject>[];
    var id = 1;
    for (final h in VehicleHeading.values) {
      for (final c in [RoadClass.car, RoadClass.truck, RoadClass.bus, RoadClass.motorcycle, RoadClass.bicycle]) {
        objs.add(CameraObject(id, c, 8.0 + id * 2, id.isEven ? -6.0 : 6.0, .6, now)
          ..hits = 3
          ..heading = h);
        id++;
      }
    }
    for (var i = 0; i < 3; i++) {
      await tester.pumpWidget(MaterialApp(home: Center(child: SizedBox(width: 420, height: 300,
        child: LaneModelView(state: state, stale: false, cameraObjects: () => objs)))));
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
    }
    state.dispose();
  });
}

double _sin(double a) => math.sin(a);
double _cos(double a) => math.cos(a);
