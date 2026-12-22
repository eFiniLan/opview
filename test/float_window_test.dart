// 懸浮窗（狙擊鏡，2026-12-10）：前車分級、車距文字、狀態計算
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:opview/selfdrive/ui/ui_state.dart';
import 'package:opview/services/float_window.dart';
import 'package:opview/services/stop_go_alerts.dart';
import 'package:opview/services/viewer_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('前車分級：沒有前車 0、鎖定 1、20 m 內 2（寫死）', () {
    expect(floatLeadLevel(null), 0);
    expect(floatLeadLevel(double.nan), 0);
    expect(floatLeadLevel(42), 1);
    expect(floatLeadLevel(20), 1);
    expect(floatLeadLevel(19.9), 2);
    expect(floatLeadLevel(3), 2);
  });

  test('車距文字', () {
    expect(floatDistText(null), '-- m');
    expect(floatDistText(41.6), '42 m');
    expect(floatDistText(6.2), '6 m');
  });

  test('狀態：未連線一律白色、沒有計時與事件', () {
    final s = UIState()..isConnected = false
      ..leadOne = {'status': true, 'dRel': 10.0};
    final f = floatStateOf(s, alerts: StopGoAlerts());
    expect(f, const FloatState(lead: 0, dist: '-- m'));
  });

  test('狀態：鎖定前車 / 20 m 內', () {
    final s = UIState()..isConnected = true
      ..leadOne = {'status': true, 'dRel': 35.4};
    expect(floatStateOf(s, alerts: StopGoAlerts()).lead, 1);
    expect(floatStateOf(s, alerts: StopGoAlerts()).dist, '35 m');
    s.leadOne = {'present': true, 'dRel': 12.0};
    expect(floatStateOf(s, alerts: StopGoAlerts()).lead, 2);
    s.leadOne = {'present': false, 'dRel': 12.0};
    expect(floatStateOf(s, alerts: StopGoAlerts()).lead, 0);
  });

  test('停等計時不看「車輛停等計時」開關', () {
    final a = StopGoAlerts()..configure(greenLight: false, leadDepart: false, standstillTimer: false);
    final s = UIState()..isConnected = true..standstill = true..vEgo = 0;
    a.update(s);
    expect(a.standstillSeconds, isNull);
    expect(a.standstillSecondsAny, isNotNull);
    expect(floatStateOf(s, alerts: a).standstill, '0:00');
  });

  test('狀態相等：沒變化就不重送', () {
    const a = FloatState(lead: 1, dist: '30 m');
    const b = FloatState(lead: 1, dist: '30 m');
    expect(a, b);
    expect(a == const FloatState(lead: 2, dist: '30 m'), isFalse);
  });

  group('瞄準鏡圖示（小車 / 豬 / 羊 / 雞）', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('預設原本小車，選了會記住，不認得的值退回小車', () async {
      final s = ViewerSettings();
      await s.load();
      expect(s.floatIcon, 'car');
      s.setFloatIcon('sheep');
      expect(s.floatIcon, 'sheep');
      s.setFloatIcon('chicken');
      final again = ViewerSettings();
      await again.load();
      expect(again.floatIcon, 'chicken');
      again.setFloatIcon('unknown');
      expect(again.floatIcon, 'car');
      expect([for (final o in floatIcons) o.$2], ['原本小車', '豬', '羊', '雞']);
      s.dispose(); again.dispose();
    });

    test('設定送到 Android 時帶 icon，換圖示會重送', () async {
      final sent = <Map>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('org.dragonpilot.opview/system'), (call) async {
        if (call.method == 'floatConfig') sent.add(call.arguments as Map);
        return call.method == 'floatCanDraw' ? true : null;
      });
      addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('org.dragonpilot.opview/system'), null));
      final st = ViewerSettings();
      await st.load();
      final ui = UIState();
      FloatWindow.instance.configure(st, wanted: false, state: ui);
      st.setFloatIcon('pig');
      FloatWindow.instance.configure(st, wanted: false, state: ui);
      await Future<void>.delayed(Duration.zero);
      expect(sent.last['icon'], 'pig');
      expect(sent.length, greaterThanOrEqualTo(1));
      st.dispose();
    });

    test('Android 圖片都在（豬、羊、雞）', () {
      const dir = 'android/app/src/main/res/drawable-nodpi';
      expect(File('$dir/float_pig.png').lengthSync(), greaterThan(1000));
      expect(File('$dir/float_sheep.png').lengthSync(), greaterThan(1000));
      expect(File('$dir/float_chicken.png').lengthSync(), greaterThan(1000));
      final kt = File('android/app/src/main/kotlin/org/dragonpilot/opview/OpviewFloatWindow.kt').readAsStringSync();
      expect(kt, contains('R.drawable.float_pig'));
      expect(kt, contains('R.drawable.float_chicken'));
      expect(kt, contains('R.drawable.float_sheep'));
    });
  });
}
