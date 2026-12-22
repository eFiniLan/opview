// 顯示設定（2026-11-14 重新整理；2026-12-10 改版：主頁＋子頁、長按看說明、值靠右）
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:opview/selfdrive/ui/settings/viewer_settings_dialog.dart';
import 'package:opview/services/viewer_settings.dart';
import 'package:opview/services/viewer_system.dart' as system;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('org.dragonpilot.opview/system');
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => null);
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    system.brightnessSupported.value = false;
  });

  Future<ViewerSettings> open(WidgetTester tester, Size size, {SettingsPage? page, ViewerSettings? use}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(() { tester.view.resetPhysicalSize(); tester.view.resetDevicePixelRatio(); });
    final settings = use ?? ViewerSettings();
    if (use == null) await settings.load();
    system.brightnessSupported.value = true;
    await tester.pumpWidget(MaterialApp(theme: ThemeData.dark(),
        home: Scaffold(body: ViewerSettingsDialog(key: ValueKey(page), settings: settings, opHost: () => '192.168.1.10',
            initialPage: page))));
    await tester.pump();
    return settings;
  }

  for (final (name, size) in [('portrait', const Size(390, 844)), ('landscape', const Size(844, 390))]) {
    testWidgets('main page: categories only (no quick toggles), no overflow ($name)', (tester) async {
      final settings = await open(tester, size);
      expect(tester.takeException(), isNull);
      // 2026-12-11：快速開關與「常用」標籤拿掉
      expect(find.text('3D 畫面'), findsNothing);
      for (final p in SettingsPage.values) {
        // 用分類列的 key 找（橫向時下面的分類還沒建立，要先捲動）
        final row = find.byKey(ValueKey('settings-cat-${p.name}'));
        await tester.scrollUntilVisible(row, 80, scrollable: find.byType(Scrollable).first);
        expect(row, findsOneWidget, reason: p.title);
        expect(find.descendant(of: row, matching: find.text(p.title)), findsOneWidget, reason: p.title);
      }
      // 長說明不直接列在清單上
      expect(find.textContaining('模型信心度'), findsNothing);
      expect(find.textContaining('省電策略'), findsNothing);
      // 沒有 ⓘ 按鈕
      expect(find.byIcon(Icons.info_outline), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      settings.dispose();
    });

    testWidgets('every sub-page renders without overflow ($name)', (tester) async {
      final settings = ViewerSettings();
      await settings.load();
      settings.setTestMode(true); // 顯示全部選項
      for (final p in SettingsPage.values) {
        await open(tester, size, page: p, use: settings);
        expect(tester.takeException(), isNull, reason: p.title);
        expect(find.text(p.title), findsOneWidget, reason: p.title); // 標題列
      }
      await tester.pumpWidget(const SizedBox.shrink());
      settings.dispose();
    });
  }

  testWidgets('tap a category opens the sub-page; back returns to the main page', (tester) async {
    final settings = await open(tester, const Size(390, 844));
    await tester.tap(find.text('行車提醒'));
    await tester.pump();
    expect(find.text('近距離警示'), findsOneWidget);
    await tester.tap(find.byTooltip('返回'));
    await tester.pump();
    expect(find.text('近距離警示'), findsNothing);
    expect(find.byKey(const ValueKey('settings-cat-alerts')), findsOneWidget); // 回到主頁
    expect(find.text('常用（點一下切換）'), findsNothing); // 2026-12-11 拿掉標籤
    await tester.pumpWidget(const SizedBox.shrink());
    settings.dispose();
  });

  testWidgets('long-press shows the description; row tap toggles the switch', (tester) async {
    final settings = await open(tester, const Size(390, 844), page: SettingsPage.alerts);
    await tester.longPress(find.text('近距離警示'));
    await tester.pumpAndSettle();
    // 說明一行一個 Text；12-01 加了低速條件，「模型信心度」出現在一般與低速兩行
    expect(find.textContaining('模型信心度 0.2 以上'), findsOneWidget);
    expect(find.textContaining('模型信心度 0.5 以上'), findsOneWidget);
    await tester.tap(find.text('知道了'));
    await tester.pumpAndSettle();
    expect(find.textContaining('模型信心度'), findsNothing);

    expect(settings.proximityAlert, isFalse);
    await tester.tap(find.text('近距離警示'));
    await tester.pump();
    expect(settings.proximityAlert, isTrue);

    expect(settings.disengageAlert, isFalse); // 預設關閉
    await tester.tap(find.text('巡航解除提示'));
    await tester.pump();
    expect(settings.disengageAlert, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    settings.dispose();
  });

  testWidgets('page help (?) lists the items of the page', (tester) async {
    final settings = await open(tester, const Size(390, 844), page: SettingsPage.alerts);
    await tester.tap(find.byTooltip('本頁說明'));
    await tester.pumpAndSettle();
    expect(find.textContaining('長按任何一項'), findsOneWidget);
    expect(find.text('近距離警示'), findsWidgets);
    await tester.tap(find.text('知道了'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    settings.dispose();
  });

  testWidgets('choice rows show the value on the right and pick from a list', (tester) async {
    final settings = await open(tester, const Size(390, 844), page: SettingsPage.display);
    expect(find.text('儀表介面'), findsOneWidget);
    await tester.tap(find.text('介面樣式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('原版介面'));
    await tester.pumpAndSettle();
    expect(settings.layout, ViewerLayout.classic);
    await tester.pumpWidget(const SizedBox.shrink());
    settings.dispose();
  });

  testWidgets('open and leave are one page: open on top, leave below', (tester) async {
    final settings = await open(tester, const Size(390, 844), page: SettingsPage.openLeave);
    double y(String text) => tester.getTopLeft(find.text(text)).dy;
    expect(y('開啟 APP 時'), lessThan(y('自動進入 opview')));
    expect(y('自動進入 opview'), lessThan(y('自動進入全螢幕')));
    expect(y('自動進入全螢幕'), lessThan(y('離開 APP 時')));
    expect(y('離開 APP 時'), lessThan(y('背景執行')));
    expect(y('背景執行'), lessThan(y('啟用懸浮窗')));
    await tester.pumpWidget(const SizedBox.shrink());
    settings.dispose();
  });

  testWidgets('voice assistant page has no "試說一句"; speech rate moved to alerts', (tester) async {
    final settings = await open(tester, const Size(390, 844), page: SettingsPage.assistant);
    expect(find.text('試說一句'), findsNothing);
    expect(find.text('說話速度'), findsNothing);
    await open(tester, const Size(390, 844), page: SettingsPage.alerts, use: settings);
    await tester.scrollUntilVisible(find.text('說話速度'), 80, scrollable: find.byType(Scrollable).first);
    expect(find.text('說話速度'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    settings.dispose();
  });
}
