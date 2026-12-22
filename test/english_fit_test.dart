// 英文字數比中文多：手機字體放大時，按鈕 / 欄位的文字不可被切掉、不可貼到或超出邊緣
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:opview/common/i18n.dart';
import 'package:opview/selfdrive/ui/home/home_page.dart';
import 'package:opview/selfdrive/ui/onroad/assistant_overlay.dart';
import 'package:opview/selfdrive/ui/onroad/augmented_road_view.dart';
import 'package:opview/selfdrive/ui/settings/palette_picker.dart';
import 'package:opview/selfdrive/ui/settings/viewer_settings_dialog.dart';
import 'package:opview/services/viewer_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'golden/mock_ui_state.dart';

Rect _global(RenderBox b) => MatrixUtils.transformRect(b.getTransformTo(null), Offset.zero & b.size);

/// 有問題的文字：clipped = 高度不夠被切掉；edge = 離按鈕邊緣不到 4 dp；ellipsis = 截斷（只列出，不算錯）
List<String> _problems(WidgetTester tester, {List<String>? ellipsis}) {
  final out = <String>[];
  for (final e in find.byType(RichText).evaluate()) {
    final p = e.renderObject;
    if (p is! RenderParagraph || !p.hasSize) continue;
    final text = p.text.toPlainText();
    if (text.trim().isEmpty || text.runes.every((c) => c >= 0xe000)) continue; // 圖示字型
    if (p.getMaxIntrinsicHeight(p.size.width) > p.size.height + 1) out.add('clipped: $text');
    if (p.didExceedMaxLines) ellipsis?.add(text);
    RenderBox? button;
    var dropdown = false;
    e.visitAncestorElements((a) => !(dropdown = a.widget is DropdownButton));
    e.visitAncestorElements((a) {
      final w = a.widget;
      if (w is InkWell || w is ButtonStyleButton || w is DropdownButton) {
        button = a.renderObject as RenderBox?;
        return false;
      }
      return true;
    });
    if (button == null) continue;
    final r = _global(p), b = _global(button!);
    // 下拉欄位、設定頁的整列本身沒有內距（外框另外留白），只檢查不超出
    final pad = dropdown || b.width > 280 ? 0.0 : 4.0;
    if (b.width > 60 && (r.left < b.left + pad - .5 || r.right > b.right - pad + .5)) {
      out.add('edge: $text  text=${r.left.round()}..${r.right.round()} button=${b.left.round()}..${b.right.round()}');
    }
  }
  return out;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    // 用真的英文字型量寬度（測試預設字型每個字都是方塊，太寬）
    final loader = FontLoader('Outfit');
    for (final w in [400, 500, 600, 700]) {
      final bytes = File('assets/fonts/Outfit-$w.ttf').readAsBytesSync();
      loader.addFont(Future.value(ByteData.sublistView(bytes)));
    }
    await loader.load();
  });
  const channel = MethodChannel('org.dragonpilot.opview/system');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  setUp(() {
    messenger.setMockMethodCallHandler(channel, (_) async => null); // 沒接的話 await 永遠不回來
    SharedPreferences.setMockInitialValues({});
    AppLang.instance.debugSet(LangMode.en);
  });
  tearDown(() {
    AppLang.instance.debugSet(LangMode.zh);
    messenger.setMockMethodCallHandler(channel, null);
  });

  final theme = ThemeData(brightness: Brightness.dark, fontFamily: 'Outfit');
  for (final (name, size) in [('360x740', const Size(360, 740)), ('396x858', const Size(396, 858)), ('740x360', const Size(740, 360))]) {
    for (final scale in [1.0, 1.3, 1.5]) {
      for (final style in ['quality', 'simple']) {
        testWidgets('$name x$scale $style', (tester) async {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1;
          tester.platformDispatcher.textScaleFactorTestValue = scale;
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
            tester.platformDispatcher.clearTextScaleFactorTestValue();
          });
          final settings = ViewerSettings();
          await settings.load();
          settings.setUiStyle(style);
          settings.setTestMode(true);
          settings.setDebugMode(true);
          settings.setFloatWindow(true);
          final bad = <String>[], cut = <String>{};
          Future<void> check(String where, Widget w) async {
            await tester.pumpWidget(MaterialApp(theme: theme, home: w));
            await tester.pump();
            final err = tester.takeException();
            if (err != null) bad.add('$where: ${'$err'.split('\n').first}');
            final ell = <String>[];
            bad.addAll(_problems(tester, ellipsis: ell).map((s) => '$where: $s'));
            cut.addAll(ell.map((s) => '$where: $s'));
          }

          await check('home', HomePage(key: const ValueKey('h'), settings: settings, hostGetter: () => null, onEnterOpview: () {}));
          final car = find.text('Car model');
          if (style == 'quality' && car.evaluate().isNotEmpty) { // 展開車型欄位
            await tester.tap(car.first, warnIfMissed: false);
            await tester.pump(const Duration(milliseconds: 300));
            bad.addAll(_problems(tester).map((s) => 'home model editor: $s'));
          }
          for (final p in SettingsPage.values) {
            await check(p.name, Scaffold(body: ViewerSettingsDialog(key: ValueKey(p), settings: settings,
                opHost: () => '192.168.1.10', initialPage: p)));
          }
          await check('settings main', Scaffold(body: ViewerSettingsDialog(key: const ValueKey('main'), settings: settings,
              opHost: () => '192.168.1.10')));
          await check('layout picker', Builder(key: const ValueKey('lp'), builder: (c) => Scaffold(body: TextButton(
              onPressed: () => showLayoutPicker(c, settings), child: const Text('open')))));
          await tester.tap(find.text('open'));
          await tester.pump(const Duration(milliseconds: 300));
          bad.addAll(_problems(tester).map((s) => 'layout picker: $s'));
          Navigator.of(tester.element(find.text('Done'))).pop();
          await tester.pump(const Duration(milliseconds: 300));
          settings.setDebugMode(false);
          final state = createMockUIState()..modernOverlay = true;
          await check('driving', AugmentedRoadView(key: const ValueKey('d'), uiState: state, settings: settings, onExit: () {}));
          await check('voice button', const Scaffold(body: Center(child: SizedBox(height: VoiceAssistantButton.height, child: VoiceAssistantButton()))));
          await tester.pumpWidget(const SizedBox.shrink());
          if (cut.isNotEmpty) debugPrint('CUT $name x$scale $style\n  ${cut.join('\n  ')}');
          settings.setUiStyle('quality');
          settings.dispose();
          state.dispose();
          expect(bad, isEmpty, reason: bad.join('\n'));
        }, timeout: const Timeout(Duration(seconds: 60)));
      }
    }
  }
}
