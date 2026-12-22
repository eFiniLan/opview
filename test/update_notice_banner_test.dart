// 有新版提醒（v2.0.16）：停車時顯示、行車中隱藏、略過 / 稍後
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:opview/services/app_update.dart';
import 'package:opview/selfdrive/ui/update_notice_banner.dart';

const _sha = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
final _info = UpdateInfo.fromJson({
  'versionName': '9.9.9', 'versionCode': 999, 'sha256': _sha, 'notes': '- 新功能一\n- 新功能二',
  'url': 'https://github.com/$updateReleasesRepo/releases/download/v9.9.9/opview-9.9.9.apk',
})!;

Widget _app(ValueNotifier<double> speed) => MaterialApp(
      // 和 app.dart 一樣放在 builder（Navigator 上面）
      builder: (context, child) => Stack(fit: StackFit.expand, children: [child!, UpdateNoticeBanner(speed: speed)]),
      home: const Scaffold(body: SizedBox.expand()),
    );

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    AppUpdater.instance.state.value = const UpdateState(UpdatePhase.idle);
  });
  tearDown(() => AppUpdater.instance.notice.value = null);

  testWidgets('沒有新版不顯示；有新版停車時顯示，行車中隱藏', (tester) async {
    final speed = ValueNotifier<double>(0);
    await tester.pumpWidget(_app(speed));
    expect(find.byKey(const ValueKey('update-notice-banner')), findsNothing);
    AppUpdater.instance.notice.value = _info;
    await tester.pump();
    expect(find.text('有新版 opview v9.9.9'), findsOneWidget);
    expect(find.textContaining('新功能一'), findsOneWidget); // 更新說明第一行（去掉「- 」）
    speed.value = 30 / 3.6;
    await tester.pump();
    expect(find.byKey(const ValueKey('update-notice-banner')), findsNothing);
    speed.value = 0;
    await tester.pump();
    expect(find.byKey(const ValueKey('update-notice-banner')), findsOneWidget);
  });

  testWidgets('× = 稍後、略過此版：提醒消失', (tester) async {
    final speed = ValueNotifier<double>(0);
    await tester.pumpWidget(_app(speed));
    AppUpdater.instance.notice.value = _info;
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('update-notice-later')));
    await tester.pump();
    expect(find.byKey(const ValueKey('update-notice-banner')), findsNothing);
    AppUpdater.instance.notice.value = _info;
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('update-notice-skip')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('update-notice-banner')), findsNothing);
    expect((await SharedPreferences.getInstance()).getInt('update_skip_version_code'), 999);
  });
}
