// v2.0.13（2026-11-23）：追蹤器升級（扣本車轉向、預測、內插）、連續車頭角度、紅綠燈燈色、轉彎車道（沿模型路徑）
import 'dart:math' as math;
import 'package:flutter_test/flutter_test.dart';
import 'package:opview/selfdrive/ui/onroad/lane_model_view.dart';
import 'package:opview/selfdrive/ui/ui_state.dart';
import 'package:opview/services/object_detection.dart';
import 'package:opview/services/proximity_alert.dart' show radarToCamera;
import 'package:opview/services/traffic_signal.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(resetLaneEdgeState);

  group('tracker upgrade', () {
    test('ego rotation is removed from a stationary target\'s velocity', () {
      // 本車原地右轉 0.3 rad/s，前方 20 m 的靜止目標在畫面上往左移
      List<double> run(double? yawRate) {
        final tr = ObjectTracker()..ttl = const Duration(seconds: 3);
        final t0 = DateTime(2026, 11, 23);
        for (var k = 0; k < 5; k++) {
          final th = .3 * k * .25;
          tr.update([(RoadClass.car, .6, 20 * math.cos(th), -20 * math.sin(th))],
              t0.add(Duration(milliseconds: 250 * k)), yawRate: yawRate);
        }
        final o = tr.tracks.single;
        return [o.vd, o.vy];
      }
      final comp = run(.3), raw = run(null);
      expect(comp[1].abs(), lessThan(1.0));
      expect(raw[1], lessThan(-5)); // 不扣的話看起來像在往左開
    });

    test('a missed detection keeps the track as predicted (coasting)', () {
      final tr = ObjectTracker()..ttl = const Duration(seconds: 2);
      final t0 = DateTime(2026, 11, 23);
      tr.update([(RoadClass.car, .6, 30.0, 0.0)], t0);
      tr.update([(RoadClass.car, .6, 29.0, 0.0)], t0.add(const Duration(milliseconds: 300)));
      expect(tr.tracks.single.coasting, isFalse);
      tr.update([], t0.add(const Duration(milliseconds: 600)));
      expect(tr.tracks.single.coasting, isTrue);
      tr.update([(RoadClass.car, .6, 28.0, 0.0)], t0.add(const Duration(milliseconds: 900)));
      expect(tr.tracks.single.coasting, isFalse);
    });

    test('assignment is one-to-one by smallest cost (crossing pair keeps ids)', () {
      final tr = ObjectTracker();
      final t0 = DateTime(2026, 11, 23);
      tr.update([(RoadClass.car, .6, 20.0, -1.0), (RoadClass.car, .5, 20.0, 1.0)], t0);
      final ids = {for (final t in tr.tracks) (t.y < 0 ? 'L' : 'R'): t.id};
      // 分數高的那個稍微往右移（仍比較靠近原本左邊那台）
      tr.update([(RoadClass.car, .9, 20.0, -.4), (RoadClass.car, .3, 20.0, 1.1)], t0.add(const Duration(milliseconds: 200)));
      expect(tr.tracks.length, 2);
      final byId = {for (final t in tr.tracks) t.id: t};
      expect(byId[ids['L']]!.y, lessThan(0));
      expect(byId[ids['R']]!.y, greaterThan(0));
    });

    test('display position is interpolated between detections', () {
      final t0 = DateTime(2026, 11, 23);
      final o = CameraObject(1, RoadClass.car, 20, 0, .6, t0)
        ..vd = -10
        ..velN = 3;
      final (d0, _) = o.display(t0);
      expect(d0, 20);
      // 0.1 秒後：預測 19 m，平滑後介於中間
      final (d1, _) = o.display(t0.add(const Duration(milliseconds: 100)));
      expect(d1, lessThan(20));
      expect(d1, greaterThan(19));
      // 預測最多往前推 0.7 秒
      final (pd, _) = o.predict(t0.add(const Duration(seconds: 3)));
      expect(pd, closeTo(13, 1e-9));
    });
  });

  group('continuous heading', () {
    test('angle helpers', () {
      expect(wrapAngle(3 * math.pi / 2), closeTo(-math.pi / 2, 1e-9));
      expect(quantizeHeading(.3), VehicleHeading.same);
      expect(quantizeHeading(math.pi * .9), VehicleHeading.oncoming);
      expect(quantizeHeading(-math.pi / 2), VehicleHeading.crossLeft);
      expect(headingYaw(VehicleHeading.crossRight), math.pi / 2);
    });

    test('yaw is smoothed and rate limited', () {
      final t0 = DateTime(2026, 11, 23);
      final o = CameraObject(1, RoadClass.car, 20, 0, .6, t0);
      o.settleYaw(0, t0);
      o.settleYaw(math.pi / 2, t0.add(const Duration(milliseconds: 100)));
      expect(o.yaw, greaterThan(0));
      expect(o.yaw, lessThanOrEqualTo(yawMaxRate * .1 + 1e-9));
      // 跨過 ±π 走短的那邊
      o.yaw = math.pi * .95;
      o.settleYaw(-math.pi * .95, t0.add(const Duration(milliseconds: 1100)));
      expect(o.yaw.abs(), greaterThan(math.pi * .9));
    });

    test('a car crossing in front gets a crossing angle from its velocity', () {
      final now = DateTime.now();
      final s = UIState()
        ..lastModelAt = now
        ..vEgo = 0
        ..steeringAngleDeg = 0;
      // 前方 15 m 往右開 8 m/s（相對速度已扣本車轉向；本車停著）
      // 追蹤 8 次以上才算確定在橫越（2026-11-23：夜間單相機的橫向速度雜訊大）
      final o = CameraObject(1, RoadClass.car, 15, 0, .7, now)
        ..hits = 8
        ..velN = 8
        ..vy = 8
        ..vd = 0;
      final scene = buildLaneScene(s, [o], now: now);
      expect(scene.single.yaw, closeTo(math.atan2(8 - yawLateralDeadband, 0), 1e-6));
      expect(scene.single.heading, VehicleHeading.crossRight);
      // 只追蹤 4 次：畫面上最多偏 20°（不畫側面）
      final o2 = CameraObject(2, RoadClass.car, 15, 0, .7, now)
        ..hits = 4
        ..velN = 4
        ..vy = 8
        ..vd = 0;
      expect(buildLaneScene(s, [o2], now: now).single.yaw, closeTo(20 * math.pi / 180, 1e-6));
    });

    test('parked car (camera only, slow relative to the road) keeps its previous angle', () {
      final now = DateTime.now();
      final s = UIState()
        ..lastModelAt = now
        ..vEgo = 10
        ..steeringAngleDeg = 0;
      // 相機算出絕對速度 1.5 m/s（雜訊等級）：不拿來算角度
      final o = CameraObject(1, RoadClass.car, 20, 3.5, .7, now)
        ..hits = 4
        ..velN = 4
        ..vd = -8.5;
      expect(buildLaneScene(s, [o], now: now).single.yaw, 0);
    });

    test('yaw rate: model orientationRate first, steering fallback', () {
      final s = UIState()..vEgo = 10..steeringAngleDeg = -150; // 方向盤右轉 150°
      expect(s.egoYawRate!, greaterThan(0)); // 右轉為正
      expect(s.egoYawRateSource, 'steering');
      s.applyModelV2({'orientationRate': {'z': [0.12, 0.2]}});
      expect(s.egoYawRate, closeTo(.12, 1e-9));
      expect(s.egoYawRateSource, 'model');
      expect(UIState().egoYawRate, isNull);
    });
  });

  group('curve lanes', () {
    // 直行 12 m 後半徑 12 m 左轉 90°
    List<(double, double)> leftTurn() {
      final pts = <(double, double)>[for (var d = -1.0; d <= 12; d += 1) (d, 0.0)];
      for (var k = 1; k <= 30; k++) {
        final th = k / 30 * math.pi / 2;
        pts.add((12 + 12 * math.sin(th), -12 * (1 - math.cos(th))));
      }
      for (var k = 1; k < 20; k++) { pts.add((24, -12 - k * 2.0)); }
      return pts;
    }

    test('frame maps path coordinates onto the ground', () {
      final f = CurveFrame.from(leftTurn())!;
      // 直行段：s ≈ d、橫向照原樣
      final (d0, y0) = f.map(5, 1.8);
      expect(d0, closeTo(5, 1e-6));
      expect(y0, closeTo(1.8, 1e-6));
      // 轉完 90° 之後：往左（−y）走，右側 1.8 m 變成前方 +d
      final arcEnd = 12 + 12 * math.pi / 2;
      final (d1, y1) = f.map(arcEnd + 4, 1.8);
      expect(d1, closeTo(24 + 1.8, .05));
      expect(y1, closeTo(-16, .05));
      // 路徑之後沿最後一段延伸
      final (d2, y2) = f.map(arcEnd + 60, 0);
      expect(d2, closeTo(24, 1e-6));
      expect(y2, lessThan(-60));
    });

    test('curve mode turns on with the path, keeps lane spacing, fades out after', () {
      resetLaneEdgeState();
      final s = UIState()..vEgo = 6;
      final ln = LaneLines((d) => -5.4, (d) => -1.8, (d) => 1.8, (d) => 5.4, true);
      final t0 = DateTime(2026, 11, 23);
      // 直行：不啟用，但量到車道間距
      s.pathX..clear()..addAll([for (var i = 0; i < 20; i++) i * 3.0 + radarToCamera]);
      s.pathY..clear()..addAll(List.filled(20, 0.0));
      expect(updateCurve(s, ln, 3.6, (d) => 0, now: t0), isNull);
      // 開始左轉
      final turn = leftTurn();
      s.pathX..clear()..addAll([for (final (d, _) in turn) d + radarToCamera]);
      s.pathY..clear()..addAll([for (final (_, y) in turn) y]);
      CurveView? cv;
      for (var i = 1; i <= 10; i++) {
        cv = updateCurve(s, ln, 3.6, (d) => 0, now: t0.add(Duration(milliseconds: 100 * i)));
      }
      expect(cv, isNotNull);
      expect(cv!.alpha, 1);
      expect(cv.lanes.l1(40), closeTo(-1.8, 1e-6)); // 路徑座標：固定間距
      expect(cv.lanes.l3(5), closeTo(5.4, 1e-6)); // 轉彎點前：照原本的車道
      // 轉彎點（路徑偏 10°，約 14 m）之後 6 m 內收窄成單線道：外側線併到本車道線
      expect(cv.lanes.l3(40), closeTo(1.8, 1e-6));
      expect(cv.lanes.l0(40), closeTo(-1.8, 1e-6));
      // 回到直行：1 秒後關閉，再 0.4 秒淡出
      s.pathX..clear()..addAll([for (var i = 0; i < 20; i++) i * 3.0 + radarToCamera]);
      s.pathY..clear()..addAll(List.filled(20, 0.0));
      var t = t0.add(const Duration(seconds: 1));
      for (var i = 0; i < 20; i++) {
        t = t.add(const Duration(milliseconds: 100));
        cv = updateCurve(s, ln, 3.6, (d) => 0, now: t);
      }
      expect(cv, isNull);
    });

    test('draw range stops where the path has turned ~70° (no sweep across the horizon)', () {
      final f = CurveFrame.from(leftTurn())!;
      final to = curveDrawTo(f, 14);
      expect(to, inInclusiveRange(24.0, 29.0)); // 12 m 直行 + 半徑 12 m 轉 70° ≈ 26.7 m
      // 直線：畫到 50 m
      final straight = CurveFrame.from([for (var d = 0.0; d <= 80; d += 2) (d, 0.0)])!;
      expect(curveDrawTo(straight, double.infinity), 50);
    });

    test('forced (junction) on a straight path: no collapse', () {
      resetLaneEdgeState();
      final s = UIState()..vEgo = 5;
      final ln = LaneLines((d) => -5.4, (d) => -1.8, (d) => 1.8, (d) => 5.4, true);
      s.pathX..clear()..addAll([for (var i = 0; i < 20; i++) i * 3.0 + radarToCamera]);
      s.pathY..clear()..addAll(List.filled(20, 0.0));
      final t0 = DateTime(2026, 11, 23);
      CurveView? cv;
      for (var i = 0; i < 8; i++) {
        cv = updateCurve(s, ln, 3.6, (d) => 0, force: true, now: t0.add(Duration(milliseconds: 100 * i)));
      }
      expect(cv, isNotNull);
      expect(cv!.lanes.collapseAt, isNull);
      expect(cv.lanes.l3(30), closeTo(5.4, 1e-6));
    });

    test('unreasonable lane spacing falls back to standard widths', () {
      resetLaneEdgeState();
      final s = UIState()..vEgo = 6;
      final bad = LaneLines((d) => -20, (d) => -9, (d) => 9, (d) => 20, true); // 本車道 18 m 寬：不合理
      final turn = leftTurn();
      s.pathX..clear()..addAll([for (final (d, _) in turn) d + radarToCamera]);
      s.pathY..clear()..addAll([for (final (_, y) in turn) y]);
      final t0 = DateTime(2026, 11, 23);
      CurveView? cv;
      for (var i = 0; i < 8; i++) {
        cv = updateCurve(s, bad, 3.6, (d) => 0, now: t0.add(Duration(milliseconds: 100 * i)));
      }
      expect(cv!.lanes.l1(30), closeTo(-1.8, 1e-6));
      expect(cv.lanes.l2(30), closeTo(1.8, 1e-6));
    });
  });

  group('intersection cue (signal boxes)', () {
    test('ahead box filter', () {
      expect(IntersectionCue.aheadBox(.6, .48, .2, .52, .25), isTrue);
      expect(IntersectionCue.aheadBox(.3, .48, .2, .52, .25), isFalse); // 分數低
      expect(IntersectionCue.aheadBox(.6, .9, .2, .95, .25), isFalse); // 太偏
      expect(IntersectionCue.aheadBox(.6, .48, .7, .52, .75), isFalse); // 畫面下方
      expect(IntersectionCue.aheadBox(.6, .5, .2, .505, .205), isFalse); // 太小
    });

    test('needs two sightings, expires after 50 m, holds while stopped', () {
      final c = IntersectionCue();
      final t0 = DateTime(2026, 11, 23);
      c.observe(true, t0);
      expect(c.active, isFalse);
      c.observe(true, t0.add(const Duration(milliseconds: 400)));
      expect(c.active, isTrue);
      // 停等：不前進，不失效
      var t = t0.add(const Duration(milliseconds: 400));
      c.tick(t, 0);
      for (var i = 0; i < 100; i++) { t = t.add(const Duration(milliseconds: 100)); c.tick(t, 0); }
      expect(c.active, isTrue);
      // 10 m/s 開 6 秒 = 60 m → 失效
      for (var i = 0; i < 60; i++) { t = t.add(const Duration(milliseconds: 100)); c.tick(t, 10); }
      expect(c.active, isFalse);
    });

    test('two sightings too far apart do not count', () {
      final c = IntersectionCue();
      final t0 = DateTime(2026, 11, 23);
      c.observe(true, t0);
      c.observe(true, t0.add(const Duration(seconds: 3)));
      expect(c.active, isFalse);
    });
  });

  group('turn animation (world pose)', () {
    test('pose round trip and a 90° left turn', () {
      final p = LanePose();
      // 半徑 10 m 左轉 90°：v = 5 m/s、ω = −0.5 rad/s，π 秒
      for (var i = 0; i < 1000; i++) { p.step(5, -.5, math.pi / 1000); }
      expect(p.h, closeTo(-math.pi / 2, 1e-6));
      expect(p.x, closeTo(10, .01));
      expect(p.y, closeTo(-10, .01));
      final (wx, wy) = p.toWorld(3, 1);
      final (d, y) = p.toLocal(wx, wy);
      expect(d, closeTo(3, 1e-9));
      expect(y, closeTo(1, 1e-9));
      // 轉完：原本正前方 20 m 的點，現在在本車右邊 10 m、後面 10 m
      final (d2, y2) = p.toLocal(20, 0);
      expect(d2, closeTo(-10, .01));
      expect(y2, closeTo(10, .01));
    });

    test('snapshot freezes lane lines', () {
      var off = 1.8;
      final ln = LaneLines((d) => -5.4, (d) => -off, (d) => off + d * .01, (d) => 5.4, true);
      final snap = LaneSnapshot.capture(LanePose(), ln);
      off = 9;
      expect(snap.lanes.l1(10), closeTo(-1.8, 1e-9));
      expect(snap.lanes.l2(25), closeTo(2.05, 1e-9));
    });
  });
}
