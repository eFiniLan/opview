// 背景執行（v2.0.14，2026-11-24 依使用者：語音都必須能在背景使用）：
// 任何一項會發出聲音的提醒開啟，離開 App 就保持連線（app.dart _wantBackground → 前景服務）。
import 'package:flutter_test/flutter_test.dart';
import 'package:opview/services/alert_sound.dart';
import 'package:opview/services/viewer_settings.dart';

void main() {
  ViewerSettings quiet() => ViewerSettings()
    ..greenLightAlert = false
    ..leadDepartAlert = false
    ..alertSound = AlertSoundMode.mute
    ..proximityAlert = false
    ..disengageAlert = false;

  test('全部關閉：不需要背景執行', () {
    expect(backgroundSoundWanted(quiet()), isFalse);
  });

  test('起步提醒要有聲音才算', () {
    final s = quiet()..leadDepartAlert = true;
    expect(backgroundSoundWanted(s), isFalse);
    s.alertSound = AlertSoundMode.voice;
    expect(backgroundSoundList(s), ['起步提醒']);
  });

  test('近距離警示、巡航解除', () {
    expect(backgroundSoundList(quiet()..proximityAlert = true), ['近距離警示']);
    expect(backgroundSoundList(quiet()..disengageAlert = true), ['巡航解除']);
  });
}
