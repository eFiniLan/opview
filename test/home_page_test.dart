import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:opview/selfdrive/ui/home/home_page.dart';
import 'package:opview/services/comma_models_api.dart';
import 'package:opview/services/viewer_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('home page shows hero, primary button and menu panel on a landscape phone', (tester) async {
    tester.view.physicalSize = const Size(844, 390);
    tester.view.devicePixelRatio = 1;
    addTearDown(() { tester.view.resetPhysicalSize(); tester.view.resetDevicePixelRatio(); });
    var entered = 0;
    final settings = ViewerSettings();
    await tester.pumpWidget(MaterialApp(theme: ThemeData.dark(), home: HomePage(
      settings: settings, hostGetter: () => null, onEnterOpview: () => entered++)));
    await tester.pump();
    expect(find.text('等待連線'), findsOneWidget); // 主視覺狀態（尚未找到 comma）
    expect(find.text('版面設定'), findsOneWidget);
    for (final t in ['車型', '尋找愛車', '進入 opview', '顯示設定', '裝置設定', '離開程式']) {
      expect(find.text(t), findsOneWidget, reason: t);
    }
    // 離開程式：放大到 20、半粗（2026-12-13）
    final exitStyle = tester.widget<Text>(find.text('離開程式')).style;
    expect(exitStyle?.fontSize, 20);
    expect(exitStyle?.fontWeight, FontWeight.w600);
    expect(find.textContaining('尋找 comma'), findsWidgets);
    expect(find.text('尚未記錄（P 檔自動記錄）'), findsOneWidget);
    expect(tester.takeException(), isNull);
    // 車型列點開：品牌 / 車型選擇 + 確認按鈕（尚未讀到車型：按鈕停用）
    await tester.ensureVisible(find.text('車型'));
    await tester.pump();
    await tester.tap(find.text('車型'));
    await tester.pump();
    expect(find.text('確認變更'), findsOneWidget);
    expect(find.textContaining('目前車型'), findsOneWidget);
    await tester.tap(find.text('車型')); // 收合
    await tester.pump();
    // 尋找愛車沒有記錄：連點只留一則提示，不排隊
    await tester.ensureVisible(find.byIcon(Icons.location_on_outlined));
    await tester.pump();
    for (var i = 0; i < 5; i++) {
      await tester.tap(find.byIcon(Icons.location_on_outlined));
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.textContaining('尚未記錄停車位置'), findsOneWidget);
    ScaffoldMessenger.of(tester.element(find.text('尋找愛車'))).clearSnackBars();
    // 收起動畫跑完後要再一幀才會從畫面移除（主畫面有 3 秒輪詢，不用 pumpAndSettle）
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(find.textContaining('尚未記錄停車位置'), findsNothing);
    await tester.ensureVisible(find.text('進入 opview'));
    await tester.pump();
    await tester.tap(find.text('進入 opview'));
    expect(entered, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    settings.dispose();
  });

  test('parse model list from serverd /api/models', () {
    final m = parseModels({
      'model_list': {'Toyota': ['TOYOTA_RAV4_TSS2', 'TOYOTA_COROLLA_TSS2'], 'Honda': ['HONDA_CIVIC'], 'Empty': []},
      'selected_model': 'TOYOTA_COROLLA_TSS2',
    });
    expect(m.byBrand.keys.toList(), ['Honda', 'Toyota']); // 空品牌去掉、依名稱排序
    expect(m.byBrand['Toyota'], ['TOYOTA_COROLLA_TSS2', 'TOYOTA_RAV4_TSS2']);
    expect(m.brandOf('TOYOTA_COROLLA_TSS2'), 'Toyota');
    expect(parseModels({'model_list': {}, 'selected_model': ''}).selected, '');
    // dp 沒有 apply_hint → 預設「重新開機後生效」；sp opviewd 帶 apply_hint → 直接顯示
    expect(parseModels({'model_list': {}, 'selected_model': ''}).applyText, defaultApplyHint);
    expect(parseModels({'model_list': {}, 'selected_model': '', 'apply_hint': '下次發動時生效'}).applyText, '下次發動時生效');
  });

  test('auto-enter-opview toggle persists', () async {
    final a = ViewerSettings();
    await a.load();
    expect(a.autoEnterOpview, isFalse);
    a.setAutoEnterOpview(true);
    final b = ViewerSettings();
    await b.load();
    expect(b.autoEnterOpview, isTrue);
    a.dispose();
    b.dispose();
  });
}
