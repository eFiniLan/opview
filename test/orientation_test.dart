// 直向 / 橫向排版：opview 畫面（直向操作列在下方）與主畫面（直向按鈕 2×2）
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:opview/selfdrive/ui/home/home_page.dart';
import 'package:opview/selfdrive/ui/onroad/augmented_road_view.dart';
import 'package:opview/selfdrive/ui/onroad/dashboard_hud.dart';
import 'package:opview/selfdrive/ui/onroad/portrait_panel.dart';
import 'package:opview/services/viewer_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'golden/mock_ui_state.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  void setSize(WidgetTester tester, Size size) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(() { tester.view.resetPhysicalSize(); tester.view.resetDevicePixelRatio(); });
  }

  testWidgets('opview portrait: controls move to a bottom bar, nothing overflows', (tester) async {
    setSize(tester, const Size(390, 844));
    final settings = ViewerSettings();
    final state = createMockUIState(experimentalMode: true)..modernOverlay = true
      ..leftBlinker = true..rightBlinker = true;
    await tester.pumpWidget(MaterialApp(theme: ThemeData.dark(),
      home: AugmentedRoadView(uiState: state, settings: settings, onExit: () {})));
    await tester.pump();
    expect(tester.takeException(), isNull);

    // 操作列在畫面下方、全部在畫面內
    // 2026-12-10：實驗模式開關已拿掉
    for (final label in ['顯示設定', '全螢幕', '退出']) {
      // 只找操作列按鈕（InkWell 內）：儀表卡片的速度單位也叫 km/h
      final r = tester.getRect(find.descendant(of: find.byType(InkWell), matching: find.text(label)));
      expect(r.top, greaterThan(844 * .8), reason: '$label 應在下方操作列');
      expect(r.bottom, lessThanOrEqualTo(844), reason: label);
      expect(r.left, greaterThanOrEqualTo(0), reason: label);
      expect(r.right, lessThanOrEqualTo(390), reason: label);
    }

    // 方案 B：影像依相機比例（1928×1208）完整顯示在上方，儀表卡片在影像下方、不蓋影像
    expect(find.byType(DashboardHud), findsNothing);
    expect(find.byType(PortraitPanel), findsOneWidget);
    final videoH = 390 * 1208 / 1928;
    final panel = tester.getRect(find.byType(PortraitPanel));
    expect(panel.top, closeTo(videoH, 1));
    final card = tester.getRect(find.textContaining('TELEMETRY').first);
    expect(card.top, greaterThan(videoH));
    expect(card.center.dx, closeTo(195, 30));
    final cardRect = tester.getRect(find.byType(DashboardCard));
    expect(cardRect.width, greaterThan(390 * .6));
    // 方向燈在儀表卡片左右兩側（與橫向相同），不在影像上
    final arrows = find.byType(BlinkerArrow);
    expect(arrows, findsNWidgets(2));
    final rects = arrows.evaluate().map((e) => tester.getRect(find.byWidget(e.widget))).toList()
      ..sort((a, b) => a.left.compareTo(b.left));
    expect(rects[0].right, lessThanOrEqualTo(cardRect.left + 1));
    expect(rects[1].left, greaterThanOrEqualTo(cardRect.right - 1));
    for (final r in rects) {
      expect(r.top, greaterThan(videoH));
      expect(r.center.dy, closeTo(cardRect.center.dy, 2));
      expect(r.left, greaterThanOrEqualTo(0));
      expect(r.right, lessThanOrEqualTo(390));
    }

    // 全螢幕：操作列收起、右上角出現叫回按鈕
    await tester.tap(find.text('全螢幕'));
    await tester.pump();
    expect(find.text('退出'), findsNothing);
    expect(find.byIcon(Icons.fullscreen_exit), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    settings.dispose();
    state.dispose();
  });

  testWidgets('opview portrait: comma alert at video bottom', (tester) async {
    setSize(tester, const Size(390, 844));
    final state = createMockUIState()..modernOverlay = true;
    state.alertSize = 1; state.alertStatus = 1; state.alertText1 = '請握住方向盤';
    await tester.pumpWidget(MaterialApp(theme: ThemeData.dark(),
      home: AugmentedRoadView(uiState: state, onExit: () {})));
    await tester.pump();
    expect(tester.takeException(), isNull);
    final videoH = 390 * 1208 / 1928;
    // comma 事件（alert）貼在道路畫面底部，不在下方資訊區
    final alert = tester.getRect(find.text('請握住方向盤'));
    expect(alert.bottom, lessThanOrEqualTo(videoH));
    expect(alert.top, greaterThan(videoH / 2));
    expect(tester.widget<Text>(find.text('請握住方向盤')).style!.fontSize, greaterThan(14)); // 直向字級不會太小
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
  });

  testWidgets('opview landscape keeps the left rail', (tester) async {
    setSize(tester, const Size(844, 390));
    final state = createMockUIState()..modernOverlay = true;
    await tester.pumpWidget(MaterialApp(theme: ThemeData.dark(),
      home: AugmentedRoadView(uiState: state, onExit: () {})));
    await tester.pump();
    final exit = tester.getRect(find.text('退出'));
    expect(exit.left, lessThan(100)); // 左側側欄
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
  });

  testWidgets('home portrait: hero, primary button, panel rows stacked; model dropdowns stacked', (tester) async {
    setSize(tester, const Size(390, 844));
    final settings = ViewerSettings();
    await tester.pumpWidget(MaterialApp(theme: ThemeData.dark(), home: HomePage(
      settings: settings, hostGetter: () => null, onEnterOpview: () {})));
    await tester.pump();
    expect(tester.takeException(), isNull);
    // 主按鈕在面板清單上方；清單列由上而下、左緣對齊
    final enter = tester.getRect(find.text('進入 opview'));
    final rows = ['車型', '尋找愛車', '顯示設定', '裝置設定']
        .map((t) => tester.getRect(find.text(t))).toList();
    expect(enter.bottom, lessThan(rows.first.top));
    for (var i = 1; i < rows.length; i++) {
      expect(rows[i].top, greaterThan(rows[i - 1].bottom - 1)); // 上下排，不重疊
      expect(rows[i].left, closeTo(rows[0].left, 1));           // 同一欄
    }
    // 離開程式在面板下方，而且整頁一屏內看得到（不用捲動）
    final exit = tester.getRect(find.text('離開程式'));
    expect(exit.top, greaterThan(rows.last.bottom));
    expect(exit.bottom, lessThanOrEqualTo(844));
    // 車型列點開後，品牌 / 車型下拉上下排（直向）
    await tester.ensureVisible(find.text('車型'));
    await tester.pump();
    await tester.tap(find.text('車型'));
    await tester.pump();
    final dropdowns = find.byWidgetPredicate((w) => w is DropdownButton);
    expect(dropdowns, findsNWidgets(2));
    final rects = dropdowns.evaluate().map((e) => tester.getRect(find.byWidget(e.widget))).toList()
      ..sort((x, y) => x.top.compareTo(y.top));
    expect(rects[1].top, greaterThanOrEqualTo(rects[0].bottom - 1));  // 上下排，不是左右並排
    expect(rects[0].width, closeTo(rects[1].width, 1));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    settings.dispose();
  });
}
