// 介面語言（dp1.0）：自動 / 手動、切換後立即換字、英文介面不溢出、英文語音指令
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:opview/common/i18n.dart';
import 'package:opview/selfdrive/ui/home/home_page.dart';
import 'package:opview/selfdrive/ui/onroad/augmented_road_view.dart';
import 'package:opview/selfdrive/ui/settings/viewer_settings_dialog.dart';
import 'package:opview/services/assistant/gemini_client.dart';
import 'package:opview/services/assistant/local_commands.dart';
import 'package:opview/services/assistant/voice_assistant.dart';
import 'package:opview/services/viewer_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'golden/mock_ui_state.dart';

final _han = RegExp(r'[\u4e00-\u9fff]');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('org.dragonpilot.opview/system');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final sent = <Object?>[];
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    sent.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'setLanguage') sent.add(call.arguments);
      return null;
    });
  });
  tearDown(() {
    AppLang.instance.debugSet(LangMode.zh);
    messenger.setMockMethodCallHandler(channel, null);
  });

  void phone(WidgetTester tester, Size size) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(() { tester.view.resetPhysicalSize(); tester.view.resetDevicePixelRatio(); });
  }

  /// 畫面上還有沒有中文（語言名稱「繁體中文」除外）
  List<String> hanTexts(WidgetTester tester) => [
    for (final t in tester.widgetList<Text>(find.byType(Text)))
      if ((t.data ?? t.textSpan?.toPlainText() ?? '') case final s
          when _han.hasMatch(s.replaceAll('繁體中文', '').replaceAll('語言', ''))) s,
  ];

  test('auto follows the system language; manual wins', () {
    expect(AppLang.resolveEn(LangMode.auto, const Locale('zh', 'TW')), isFalse);
    expect(AppLang.resolveEn(LangMode.auto, const Locale('zh', 'CN')), isFalse);
    expect(AppLang.resolveEn(LangMode.auto, const Locale('en', 'US')), isTrue);
    expect(AppLang.resolveEn(LangMode.auto, const Locale('ja')), isTrue);
    expect(AppLang.resolveEn(LangMode.zh, const Locale('en')), isFalse);
    expect(AppLang.resolveEn(LangMode.en, const Locale('zh', 'TW')), isTrue);
  });

  test('choice is saved, reloaded and sent to Android', () async {
    await AppLang.instance.setMode(LangMode.en);
    expect(AppLang.isEn, isTrue);
    expect(tr('退出', 'Exit'), 'Exit');
    expect(AppLang.speechLocale, 'en-US');
    expect(sent.last, 'en');
    AppLang.instance.debugSet(LangMode.zh);
    await AppLang.instance.load();
    expect(AppLang.instance.mode, LangMode.en);
    expect(AppLang.isEn, isTrue);
    await AppLang.instance.setMode(LangMode.zh);
    expect(sent.last, 'zh');
  });

  for (final (name, size) in [('small portrait', const Size(360, 740)), ('portrait', const Size(390, 844)), ('landscape', const Size(844, 390))]) {
    for (final style in ['quality', 'simple']) {
      testWidgets('English home and settings: no Chinese, no overflow ($name, $style)', (tester) async {
        AppLang.instance.debugSet(LangMode.en);
        phone(tester, size);
        final settings = ViewerSettings();
        await settings.load();
        settings.setUiStyle(style);
        settings.setTestMode(true);
        settings.setDebugMode(true);
        settings.setFloatWindow(true);
        await tester.pumpWidget(MaterialApp(theme: ThemeData.dark(), home: HomePage(
            settings: settings, hostGetter: () => null, onEnterOpview: () {})));
        await tester.pump();
        expect(tester.takeException(), isNull, reason: 'home');
        expect(hanTexts(tester), isEmpty, reason: 'home');
        for (final p in SettingsPage.values) {
          await tester.pumpWidget(MaterialApp(theme: ThemeData.dark(), home: Scaffold(body: ViewerSettingsDialog(
              key: ValueKey(p), settings: settings, opHost: () => '192.168.1.10', initialPage: p))));
          await tester.pump();
          expect(tester.takeException(), isNull, reason: p.name);
          expect(hanTexts(tester), isEmpty, reason: p.name);
        }
        await tester.pumpWidget(const SizedBox.shrink());
        settings.setUiStyle('quality');
        settings.dispose();
      });
    }

    testWidgets('English driving view: no Chinese, no overflow ($name)', (tester) async {
      AppLang.instance.debugSet(LangMode.en);
      phone(tester, size);
      final settings = ViewerSettings();
      final state = createMockUIState()..modernOverlay = true
        ..isConnected = true..enabled = false..vEgo = 0
        ..alertSize = 0..alertText1 = ''..alertText2 = '';
      await tester.pumpWidget(MaterialApp(theme: ThemeData.dark(),
          home: AugmentedRoadView(uiState: state, settings: settings, onExit: () {})));
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.takeException(), isNull);
      expect(hanTexts(tester), isEmpty);
      expect(find.text('Exit'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      settings.dispose();
      state.dispose();
    });
  }

  testWidgets('language button on the home page switches the language', (tester) async {
    phone(tester, const Size(390, 844));
    final settings = ViewerSettings();
    await tester.pumpWidget(ListenableBuilder(listenable: AppLang.instance, builder: (_, __) => MaterialApp(
        key: ValueKey(AppLang.isEn), theme: ThemeData.dark(), home: HomePage(
            settings: settings, hostGetter: () => null, onEnterOpview: () {}))));
    await tester.pump();
    expect(find.text('進入 opview'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.language));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('lang-en')));
    await tester.pumpAndSettle();
    expect(find.text('Enter opview'), findsOneWidget);
    expect(find.text('進入 opview'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    settings.dispose();
  });

  group('English voice commands', () {
    test('screenshot and recording', () {
      expect(parseLocalCommand('Take a screenshot'), const LocalCommand(LocalAction.screenshot));
      expect(parseLocalCommand('take a picture'), const LocalCommand(LocalAction.screenshot));
      expect(parseLocalCommand('Start recording'), const LocalCommand(LocalAction.startRecording));
      expect(parseLocalCommand('record 30 seconds'), const LocalCommand(LocalAction.startRecording, seconds: 30));
      expect(parseLocalCommand('record for two minutes'), const LocalCommand(LocalAction.startRecording, seconds: 120));
      expect(parseLocalCommand('stop recording'), const LocalCommand(LocalAction.stopRecording));
      expect(parseLocalCommand('Stop'), const LocalCommand(LocalAction.stopRecording));
      expect(parseLocalCommand('are you recording'), const LocalCommand(LocalAction.recordingStatus));
      expect(parseLocalCommand('tell me a joke'), isNull);
    });
    test('questions', () {
      for (final (q, intent) in [
        ("What's the weather", QueryIntent.weather), ('will it rain tomorrow', QueryIntent.weather),
        ('how fast am I going', QueryIntent.speed), ('how far is the car in front', QueryIntent.speed),
        ('what road is this', QueryIntent.road), ('where am I', QueryIntent.road),
        ('what time is it', QueryIntent.time), ("what's the date", QueryIntent.time),
        ('find a gas station', QueryIntent.poi), ('nearest parking', QueryIntent.poi),
        ('where can I park', QueryIntent.poi), ('I need a restroom', QueryIntent.poi),
        ('is there traffic ahead', null), ('tell me a joke', null),
      ]) {
        expect(parseQueryIntent(q), intent, reason: q);
      }
      expect(parsePoi('where is the nearest gas station')?.query, 'gas station');
      expect(parsePoi('find the nearest hardware store')?.query, 'hardware store');
      expect(weatherPlace('weather in Taipei tomorrow'), 'Taipei');
      expect(weatherPlace("what's the weather"), isNull);
      expect(asksTomorrow('will it rain tomorrow'), isTrue);
    });
    test('spoken answers', () {
      AppLang.instance.debugSet(LangMode.en);
      expect(spokenTime(DateTime(2026, 11, 24, 18, 32), 'what time is it'), "It's 6:32 PM");
      expect(spokenTime(DateTime(2026, 11, 24, 18, 32), "what's the date"), 'Today is Tuesday, November 24');
      expect(VoiceAssistant.spokenRoad({'available': true, 'street_from_map': 'Main St', 'city': 'Taipei'}),
          'You are on Main St, Taipei');
      final b = GeminiClient.requestBody([GeminiClient.userText('x')], now: DateTime(2026, 11, 24, 18, 32));
      expect('$b', isNot(matches(_han)));
    });
  });
}
