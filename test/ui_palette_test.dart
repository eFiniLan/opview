// 介面配色（2026-11-16）：預設等於改版前色碼、設定保存與套用、主畫面配色選擇、快取面板重畫、20 m 內鎖定框亮紅
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:opview/selfdrive/ui/onroad/dashboard_hud.dart';
import 'package:opview/selfdrive/ui/onroad/throttled_hud.dart';
import 'package:opview/selfdrive/ui/onroad/model_renderer.dart';
import 'package:opview/selfdrive/ui/settings/palette_picker.dart';
import 'package:opview/selfdrive/ui/settings/viewer_settings_dialog.dart';
import 'package:opview/selfdrive/ui/ui_palette.dart';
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
    UiPalette.apply('teal'); // 其他測試（含 golden）依賴預設配色
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  });

  test('default palette keeps the pre-palette colors', () {
    final p = opPalettes.first;
    expect(p.id, 'teal');
    expect(p.accent, const Color(0xFF61E3D4));
    expect(p.home, const Color(0xFF48D1CC));
    expect(p.card, const Color(0xFF0D151B));
    expect(p.raised, const Color(0xFF182127));
    expect(p.panel, const Color(0xFF10191D));
    expect(p.panelFill, const Color(0xDC0D171C));
    expect(p.panelBorder, const Color(0x335DE3D4));
    expect(p.path, const Color(0xFF2CD4C3));
    expect(p.gaugeTrack, const Color(0xFF35484D));
    expect(UiPalette.current.id, 'teal');
    expect(dashboardTeal, const Color(0xFF61E3D4));
    expect(opviewPanelFill, const Color(0xDC0D171C));
  });

  test('candy palette is multi-colour; single palettes fall back to the accent', () {
    final teal = opPaletteById('teal');
    expect(teal.multi(0), isNull);
    expect(teal.swatch, [teal.accent]);
    // 路徑：近 50% → 遠 5%（2026-11-17 起；色相仍為改版前的 0x2CD4C3）
    expect(teal.pathGradient, const [Color(0x802CD4C3), Color(0x3B2CD4C3), Color(0x0D2CD4C3)]);
    final candy = opPaletteById('candy');
    expect(candy.name, '糖果色');
    expect(candy.swatch.length, 5);
    expect(candy.multi(0), candy.multiColors![0]);
    expect(candy.multi(6), candy.multiColors![1]); // 輪流
    expect(candy.pathGradient.map((c) => c.withAlpha(255)).toSet().length, 3); // 三種不同顏色
    // 主畫面：單色配色維持黑底 + 原卡片色；糖果色較淡的底、每張卡片各染一色
    expect(teal.homeBg, isNull);
    expect(teal.homeTile(0), teal.card);
    expect(candy.homeBg, isNotNull);
    expect(candy.homeTile(0), isNot(candy.card));
    expect({for (var i = 0; i < 5; i++) candy.homeTile(i)}.length, 5);
  });

  test('palette ids are unique and unknown ids fall back to default', () {
    expect(opPalettes.map((p) => p.id).toSet().length, opPalettes.length);
    expect(opPaletteById('nope').id, 'teal');
    expect(opPaletteById(null).id, 'teal');
  });

  test('setPalette applies, persists and reloads', () async {
    final s = ViewerSettings();
    await s.load();
    final v = UiPalette.version;
    s.setPalette('blue');
    expect(UiPalette.current.id, 'blue');
    expect(UiPalette.version, v + 1);
    expect(dashboardTeal, opPaletteById('blue').accent);
    s.dispose();

    UiPalette.apply('teal');
    final again = ViewerSettings();
    await again.load();
    expect(again.palette, 'blue');
    expect(UiPalette.current.id, 'blue');
    again.dispose();
  });

  testWidgets('palette picker lists every palette and selects one', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(() { tester.view.resetPhysicalSize(); tester.view.resetDevicePixelRatio(); });
    final settings = ViewerSettings();
    await settings.load();
    await tester.pumpWidget(MaterialApp(theme: ThemeData.dark(), home: Scaffold(body: Builder(
        builder: (context) => TextButton(onPressed: () => showLayoutPicker(context, settings),
            child: const Text('open'))))));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('版面設定'), findsOneWidget);
    for (final p in opPalettes) {
      expect(find.text(p.name), findsOneWidget, reason: p.name);
    }
    // 選取前後每個色塊的位置與大小都不變（排版不跳動）
    Map<String, Rect> rects() => {for (final p in opPalettes) p.name: tester.getRect(find.text(p.name).last)};
    final before = rects();
    final chipBefore = tester.getRect(find.ancestor(of: find.text('星空紫'), matching: find.byType(PaletteChip)));
    await tester.tap(find.text('星空紫'));
    await tester.pumpAndSettle();
    expect(settings.palette, 'purple');
    expect(UiPalette.current.id, 'purple');
    expect(find.descendant(of: find.byType(PaletteChip),
        matching: find.byWidgetPredicate((w) => w is Visibility && w.visible && w.child is Icon)), findsOneWidget);
    expect(rects(), before);
    expect(tester.getRect(find.ancestor(of: find.text('星空紫'), matching: find.byType(PaletteChip))), chipBefore);
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(find.text('星空紫'), findsNothing);
    settings.dispose();
  });

  testWidgets('palette option is no longer in the display settings', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(() { tester.view.resetPhysicalSize(); tester.view.resetDevicePixelRatio(); });
    final settings = ViewerSettings();
    await settings.load();
    await tester.pumpWidget(MaterialApp(theme: ThemeData.dark(),
        home: Scaffold(body: ViewerSettingsDialog(settings: settings))));
    await tester.pump();
    expect(find.text('介面配色'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    settings.dispose();
    system.brightnessSupported.value = false;
  });

  test('lead box turns bright red below 20 m regardless of palette', () {
    expect(ModelRendererPainter.leadBoxColor(19.9), leadBoxRed);
    expect(ModelRendererPainter.leadBoxColor(20), UiPalette.current.accent);
    expect(ModelRendererPainter.leadBoxColor(double.nan), UiPalette.current.accent);
    UiPalette.apply('blue');
    expect(ModelRendererPainter.leadBoxColor(5), leadBoxRed);
    expect(ModelRendererPainter.leadBoxColor(35), opPaletteById('blue').accent);
  });

  testWidgets('cached HUD rebuilds when the palette changes', (tester) async {
    var builds = 0;
    Future<void> frame(int version) => tester.pumpWidget(
      MaterialApp(home: ThrottledHud(version: version, every: 4, invalidateKey: 'k',
        builder: () { builds++; return Text('$version'); })),
    );
    await frame(0);
    await frame(1);
    expect(builds, 1);
    UiPalette.apply('gold');
    await frame(2);
    expect(builds, 2);
  });
}
