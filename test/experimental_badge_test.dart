// 實驗模式圖示（openpilot HUD 圖案）：直向、橫向都在道路畫面右上角；關閉時不顯示
// 看 comma 回報的 selfdriveState.experimentalMode（UIState.e2eBadge）
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:opview/selfdrive/ui/onroad/augmented_road_view.dart';
import 'package:opview/selfdrive/ui/onroad/experimental_badge.dart';
import 'package:opview/selfdrive/ui/onroad/event_marquee.dart';
import 'package:opview/selfdrive/ui/ui_state.dart';
import 'golden/mock_ui_state.dart';

Future<void> _pump(WidgetTester tester, UIState state, {bool? exp}) async {
  if (exp != null) state.experimentalMode = exp;
  await tester.pumpWidget(MaterialApp(theme: ThemeData.dark(),
    home: AugmentedRoadView(uiState: state, onExit: () {})));
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final size in [const Size(844, 390), const Size(390, 844)]) {
    testWidgets('experimental badge at the top-right of the road view $size', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(() { tester.view.resetPhysicalSize(); tester.view.resetDevicePixelRatio(); });
      final state = createMockUIState()..modernOverlay = true;
      await _pump(tester, state, exp: true);
      expect(tester.takeException(), isNull);
      expect(find.byType(ExperimentalBadge), findsOneWidget);
      final r = tester.getRect(find.byType(ExperimentalBadge));
      // 直向、橫向都在右上角（同 openpilot HUD）
      expect(size.width - r.right, inInclusiveRange(0, 30), reason: '靠右');
      expect(r.top, lessThan(size.height > size.width ? 60 : 40), reason: '上方');
      // openpilot HUD 的實驗模式圖案
      expect(find.byWidgetPredicate((w) => w is Image && w.image is AssetImage &&
          (w.image as AssetImage).assetName == experimentalIconAsset), findsOneWidget);

      state.experimentalMode = false;
      await _pump(tester, state);
      expect(find.byType(ExperimentalBadge), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      state.dispose();
    });

    testWidgets('badge follows comma experimentalMode $size', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(() { tester.view.resetPhysicalSize(); tester.view.resetDevicePixelRatio(); });
      final state = createMockUIState()..modernOverlay = true;
      await _pump(tester, state);
      expect(find.byType(ExperimentalBadge), findsNothing);
      // comma 進入實驗模式 → 出現
      state.experimentalMode = true;
      await _pump(tester, state);
      expect(find.byType(ExperimentalBadge), findsOneWidget);
      // comma 離開實驗模式 → 消失
      state.experimentalMode = false;
      await _pump(tester, state);
      expect(find.byType(ExperimentalBadge), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      state.dispose();
    });
  }

  // 直向：符號和上方跑馬燈警示列同一列；符號亮著時警示列畫到符號左邊就停，不覆蓋；符號沒亮時警示列照舊全寬
  testWidgets('portrait banner stops left of the badge and is full width without it', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(() { tester.view.resetPhysicalSize(); tester.view.resetDevicePixelRatio(); });
    final state = createMockUIState()..modernOverlay = true
      ..isConnected = true..disengageAlert = true;
    // 「巡航解除」警示列
    state.applySelfdriveState({'enabled': true});
    state.applySelfdriveState({'enabled': false});
    // 沒亮：警示列全寬（左右各 12 + 外框 6）
    await _pump(tester, state);
    expect(tester.takeException(), isNull);
    expect(find.byType(ExperimentalBadge), findsNothing);
    final full = tester.getRect(find.byType(EventMarquee));
    expect(390 - full.right, closeTo(12 + 6, 1));
    // 亮：符號不往下排，和警示列同一列；警示列右緣在符號左邊
    await _pump(tester, state, exp: true);
    expect(tester.takeException(), isNull);
    final badge = tester.getRect(find.byType(ExperimentalBadge));
    final bar = tester.getRect(find.byType(EventMarquee));
    expect(390 - badge.right, closeTo(12 + 6, 1));
    expect(badge.top, lessThan(30), reason: '不往下排');
    expect(badge.center.dy, closeTo(bar.center.dy, 2), reason: '和警示列垂直置中');
    expect(bar.right, lessThanOrEqualTo(badge.left - 4), reason: '警示列不覆蓋符號');
    expect(bar.left, closeTo(full.left, 1));
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
  });

  testWidgets('portrait badge top-right margin (no event banner)', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(() { tester.view.resetPhysicalSize(); tester.view.resetDevicePixelRatio(); });
    final state = createMockUIState()..modernOverlay = true;
    await _pump(tester, state, exp: true);
    final r = tester.getRect(find.byType(ExperimentalBadge));
    expect(r.top, closeTo(6 + 8 + (16 * 2.2 - 34) / 2, 1)); // 外框 6 dp + 和警示列（上緣 8）垂直置中
    expect(390 - r.right, closeTo(12 + 6, 8));
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
  });
}
