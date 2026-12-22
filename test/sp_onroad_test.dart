// 專業除錯模式道路畫面（lib/selfdrive/ui/onroad/sp_onroad.dart）：與 Candy0707 sunnypilot onroad 相同的規則
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:opview/selfdrive/ui/onroad/sp_onroad.dart';
import 'package:opview/selfdrive/ui/ui_state.dart';
import 'package:opview/services/debug_link.dart';

void main() {
  test('雷達點顏色：radar_point_color', () {
    // 遠、偏 → 綠，透明度 40%
    final far = SpRadarLeadPainter.radarPointColor(80, 5);
    expect((far.r * 255).round(), 0);
    expect((far.g * 255).round(), 255);
    expect((far.a * 255).round(), (255 * 0.4).toInt());
    // 近 → 紅，透明度 80%
    final near = SpRadarLeadPainter.radarPointColor(0, 0.5);
    expect((near.r * 255).round(), 255);
    expect((near.g * 255).round(), 0);
    expect((near.a * 255).round(), (255 * 0.8).toInt());
    // 遠、在車道內（t = 0.33）→ 偏黃綠
    final mid = SpRadarLeadPainter.radarPointColor(60, 1);
    expect((mid.r * 255).round(), (255 * 0.66).toInt());
  });

  test('前車目標：信心度顏色與 1×1 m 去重', () {
    expect(SpRadarLeadPainter.leadColor(.8), const Color(0xFF00FF00));
    expect((SpRadarLeadPainter.leadColor(.4).r * 255).round(), (255 * .5).toInt());
    expect((SpRadarLeadPainter.leadColor(.15).g * 255).round(), (255 * .5).toInt());
    final out = SpRadarLeadPainter.dedupLeads(const [
      VisionLead(20, 0.1, .9, index: 0),
      VisionLead(20.3, 0.4, .8, index: 1), // 與 0 號在 0.5 m 內 → 去掉
      VisionLead(35, -3, .5, index: 2),
      VisionLead(50, 0, .005, index: 3), // 信心度 < 1% → 去掉
    ]);
    expect(out.map((e) => e.index), [0, 2]);
  });

  test('方向燈閃爍亮度：週期開始 255，衰減到 20%', () {
    expect(SpTurnSignals.blinkAlpha(0), 255);
    expect(SpTurnSignals.blinkAlpha(5), closeTo(51, 1));
    expect(SpTurnSignals.blinkAlpha(.3), lessThan(255));
    expect(SpTurnSignals.blinkPeriod, closeTo(.75, 1e-9));
  });

  test('右側欄位：依控制類型顯示 DESIRED，顏色同 get_lat_color', () {
    const torque = DebugLat(12.3, false, true, 'torque', null, .41, .52);
    final t = SpLateralPanel.elements(torque);
    expect(t.map((e) => e.$2), ['REAL STEER', 'DESIRED L.A.', 'ACTUAL L.A.']);
    expect(t[0].$1, '12.3°');
    expect(t[1].$1, '0.52');
    expect(t[0].$4, const Color(0xFF00FF00));
    const angle = DebugLat(-120, true, true, 'angle', -118.5, .2, .3);
    final a = SpLateralPanel.elements(angle);
    expect(a.map((e) => e.$2), ['REAL STEER', 'DESIRED STEER', 'ACTUAL L.A.']);
    expect(a[0].$4, const Color(0xFFFFBC00)); // > 90°：橘
    expect(a[1].$1, '-118.5°');
    expect(a[2].$4, const Color(0xFF919B95)); // 介入（steeringPressed）：灰
    const off = DebugLat(5, false, false, 'pid', 6, .1, .1);
    expect(SpLateralPanel.elements(off)[1].$1, '-'); // 未啟用不顯示目標
    expect(SpLateralPanel.elements(null), isEmpty);
  });

  test('onroadEvents：警示框狀態與最嚴重的事件', () {
    expect(SpOnroadEvents.label('L'), '介入·橫向');
    expect(SpOnroadEvents.label('wn'), '無法啟用·警告');
    expect(SpOnroadEvents.status('si'), 2);
    expect(SpOnroadEvents.status('w'), 1);
    expect(SpOnroadEvents.status('L'), 0);
    expect(SpOnroadEvents.alertColors[2], const Color(0xF1C92231));
    final p = SpOnroadEvents.pick(const [
      OnroadEventItem('steerOverride', 'L'),
      OnroadEventItem('steerTempUnavailable', 'ws'),
      OnroadEventItem('preDriverDistracted', 'w'),
    ])!;
    expect(p.$1.name, 'steerTempUnavailable');
    expect(p.$2.map((e) => e.name), ['preDriverDistracted', 'steerOverride']);
    expect(SpOnroadEvents.pick(const []), isNull);
  });

  test('HUD：MAX 顏色依狀態（hud_renderer.py _draw_set_speed）', () {
    expect(SpHud.maxColor(false, UIStatus.engaged), SpHud.grey);
    expect(SpHud.maxColor(true, UIStatus.engaged), SpHud.engaged);
    expect(SpHud.maxColor(true, UIStatus.disengaged), SpHud.disengaged);
    expect(SpHud.maxColor(true, UIStatus.override_), SpHud.override_);
  });

  testWidgets('HUD：車速、單位、MAX 與設定車速', (tester) async {
    final s = UIState()
      ..applyCarState({'vEgo': 65 / 3.6, 'vCruiseCluster': 100.0})
      ..applySelfdriveState({'enabled': true, 'engageable': true});
    await tester.pumpWidget(MaterialApp(home: Center(child: SizedBox(width: 720, height: 405,
        child: SpHud(state: s, width: 720)))));
    expect(find.text('65'), findsOneWidget);
    expect(find.text('km/h'), findsOneWidget);
    expect(find.text('MAX'), findsOneWidget);
    expect(find.text('100'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
