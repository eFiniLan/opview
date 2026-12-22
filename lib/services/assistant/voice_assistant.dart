// Gemini 語音助理（2026-11-24：文字模式 + 現有 Google 語音）
// 流程：按語音按鈕 → Android 語音辨識（語言跟 App 介面，一句）→
//   1. 簡單指令（截圖、開始 / 停止錄影、錄影狀態）直接在手機執行（local_commands.dart）
//   2. 其他交給 Gemini（函式呼叫：take_screenshot / start_recording / stop_recording / get_vehicle_status /
//      get_current_road（所在道路）/ get_weather（Open-Meteo 天氣）/ search_nearby_places（Google 地圖搜尋））
//   3. 沒有金鑰、或 Gemini 失敗（額度用完 / 沒網路 / 逾時）時，天氣 / 車速問題改用手機直接組一句回答
// → 用 opview 現有的 Google 語音（語言跟 App 介面）念出結果。
// log 只記流程（走本機 / Gemini、呼叫了哪些函式、耗時、錯誤），不記辨識文字與回答內容、不記金鑰。
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' show MediaStreamTrack;
import 'package:url_launcher/url_launcher.dart';

import 'package:opview/common/i18n.dart';
import 'package:opview/selfdrive/ui/ui_state.dart';
import 'package:opview/services/viewer_system.dart' as system;
import 'gemini_client.dart';
import 'gemini_config.dart';
import 'local_commands.dart';
import 'road_capture.dart';
import 'weather_service.dart';

enum AssistantPhase { idle, listening, thinking, speaking }

const _assistantChannel = MethodChannel('org.dragonpilot.opview/assistant');
const _systemChannel = MethodChannel('org.dragonpilot.opview/system');

class _ExecResult {
  final String spoken;
  final Map<String, dynamic> result;
  /// 查詢類（要把結果交回 Gemini 組成回答）；動作類直接念 [spoken]
  final bool query;
  const _ExecResult(this.spoken, this.result, {this.query = false});
}

class VoiceAssistant {
  VoiceAssistant._();
  static final instance = VoiceAssistant._();

  final phase = ValueNotifier<AssistantPhase>(AssistantPhase.idle);
  /// 說話中按鈕上顯示的短結果（「已截圖」「開始錄影」、錯誤原因）；Gemini 的一般回答不顯示文字（null）
  final label = ValueNotifier<String?>(null);
  String? _actionLabel;
  /// 這次說完後要不要自動接著聽（回答是問句，例如 Gemini 反問）
  bool _listenAfter = false;
  int _speakSeq = 0;
  UIState? _state;
  GeminiClient client = GeminiClient();
  int _session = 0;
  Timer? _speakTimer;
  StreamSubscription<CaptureResult>? _autoSub;

  bool get busy => phase.value != AssistantPhase.idle;

  void attach({required UIState state, required MediaStreamTrack? Function() track}) {
    _state = state;
    RoadCapture.instance.attach(track);
    _autoSub ??= RoadCapture.instance.autoStopped.listen((r) => speak(r.spoken, label: r.spoken));
    system.onAssistantSpeakDone = _onSpeakDone;
    unawaited(GeminiConfig.instance.load());
  }

  /// 語音按鈕：閒置 → 開始聽；聽的時候再按 → 取消；說話中再按 → 停止說話並重新聽；思考中再按 → 取消
  Future<void> trigger() async {
    switch (phase.value) {
      case AssistantPhase.listening:
        _session++;
        phase.value = AssistantPhase.idle;
        await _invoke(_assistantChannel, 'cancel');
        return;
      case AssistantPhase.thinking:
        _session++;
        phase.value = AssistantPhase.idle;
        debugPrint('[opview] 語音助理：使用者取消');
        return;
      case AssistantPhase.speaking:
        await stopSpeaking();
        break;
      case AssistantPhase.idle:
        break;
    }
    final s = ++_session;
    _listenAfter = false;
    label.value = null;
    phase.value = AssistantPhase.listening;
    Map<String, dynamic>? r;
    try {
      r = await _assistantChannel.invokeMapMethod<String, dynamic>('listen', {'lang': AppLang.speechLocale});
    } on MissingPluginException {
      r = {'error': 'unavailable'};
    } on PlatformException catch (e) {
      r = {'error': 'platform', 'detail': e.message ?? ''};
    }
    if (s != _session) return;
    final text = (r?['text'] as String?)?.trim();
    if (text == null || text.isEmpty) {
      final err = r?['error'] as String? ?? 'no_match';
      debugPrint('[opview] 語音助理：語音辨識沒有結果（$err${r?['detail'] != null ? ' ${r!['detail']}' : ''}）');
      final msg = switch (err) {
        'cancelled' => null,
        'no_match' || 'timeout' => tr('沒聽清楚，請再按一次', 'I didn\'t catch that, please tap again'),
        'permission' => tr('需要麥克風權限才能用語音，請到系統設定允許 opview 使用麥克風', 'Voice needs the microphone permission. Please allow it for opview in system settings'),
        'unavailable' => tr('這支手機沒有語音辨識服務，請安裝或更新 Google App', 'This phone has no speech recognition service. Please install or update the Google app'),
        'network' => tr('語音辨識需要網路', 'Speech recognition needs a network connection'),
        'busy' => tr('語音辨識忙碌中，請再按一次', 'Speech recognition is busy, please tap again'),
        _ => tr('語音辨識失敗', 'Speech recognition failed'),
      };
      if (msg == null) {
        phase.value = AssistantPhase.idle;
      } else {
        speak(msg, label: err == 'no_match' || err == 'timeout' ? tr('沒聽清楚', 'Didn\'t catch that') : tr('語音辨識失敗', 'Speech recognition failed'));
      }
      return;
    }
    await handleText(text, session: s);
  }

  /// 處理一句話（語音辨識結果；設定頁的測試也走這裡）
  Future<void> handleText(String text, {int? session}) async {
    final s = session ?? ++_session;
    final cfg = GeminiConfig.instance;
    final gemini = cfg.hasKey;
    final local = parseLocalCommand(text, strict: gemini);
    if (local != null) {
      phase.value = AssistantPhase.thinking;
      debugPrint('[opview] 語音助理：本機指令 ${local.action.name}${local.seconds == null ? '' : ' ${local.seconds} 秒'}');
      final msg = await _runLocal(local);
      if (s != _session) return;
      speak(msg, label: msg);
      return;
    }
    final intent = parseQueryIntent(text);
    // 查詢類問題本機優先（2026-11-24，預設、不設開關）：有金鑰也先用手機回答；
    // 要解釋 / 一句問好幾件事 / 句子太長才交給 Gemini（沒金鑰時一律本機）
    // 附近地點（停車場、加油站、餐廳、廁所…）：一律在手機處理，打開 Google 地圖搜尋（Gemini 沒有位置也沒有地圖資料）
    if (intent == QueryIntent.poi) {
      final poi = parsePoi(text)!;
      phase.value = AssistantPhase.thinking;
      debugPrint('[opview] 語音助理：本機指令 附近地點（${poi.label}）');
      final msg = await openMapsSearch(poi.query, label: poi.label);
      if (s != _session) return;
      _saveHistory([GeminiClient.userText(text)], null, msg);
      speak(msg, label: msg);
      return;
    }
    if (intent != null && (!gemini || localQueryFirst(text))) {
      phase.value = AssistantPhase.thinking;
      debugPrint('[opview] 語音助理：本機回答 ${intent.name}${gemini ? '' : '（沒有 Gemini 金鑰）'}');
      final msg = await _answerLocally(intent, text);
      if (s != _session) return;
      _saveHistory([GeminiClient.userText(text)], null, msg); // 之後追問 Gemini 接得上
      speak(msg, label: switch (intent) {
        QueryIntent.weather => tr('天氣', 'Weather'),
        QueryIntent.speed => tr('車況', 'Vehicle'),
        QueryIntent.road => tr('所在道路', 'Current road'),
        QueryIntent.time => msg,
        QueryIntent.poi => msg,
      });
      return;
    }
    if (!gemini) {
      debugPrint('[opview] 語音助理：沒有 Gemini 金鑰，非簡單指令略過');
      speak(tr('還沒設定 Gemini 金鑰，目前只能說截圖、錄影、天氣、車速、在哪條路、附近地點', 'The Gemini key is not set. For now you can ask for screenshots, recording, weather, speed, the current road and nearby places'), label: tr('未設定 Gemini 金鑰', 'Gemini key not set'));
      return;
    }
    phase.value = AssistantPhase.thinking;
    final t0 = DateTime.now();
    try {
      final msg = await _askGemini(text, s);
      if (s != _session) return;
      debugPrint('[opview] 語音助理：Gemini 回答（${cfg.model}，${DateTime.now().difference(t0).inMilliseconds} ms）');
      speak(msg.isEmpty ? tr('好', 'OK') : msg, label: _actionLabel);
    } on GeminiException catch (e) {
      if (s != _session) return;
      debugPrint('[opview] 語音助理：Gemini 失敗 ${e.kind} ${e.detail}（${cfg.model}，'
          '${DateTime.now().difference(t0).inMilliseconds} ms）');
      // 天氣 / 車速：Gemini 不能用時改用手機直接回答（先說原因）
      if (intent != null && e.kind != 'blocked') {
        final msg = await _answerLocally(intent, text);
        if (s != _session) return;
        debugPrint('[opview] 語音助理：改用本機回答 ${intent.name}');
        speak(tr('${e.spoken}。$msg', '${e.spoken}. $msg'), label: e.spoken);
        return;
      }
      speak(e.spoken, label: e.spoken);
    } catch (e) {
      if (s != _session) return;
      debugPrint('[opview] 語音助理：Gemini 失敗 ${e.runtimeType}');
      speak(tr('Gemini 暫時無法使用', 'Gemini is unavailable right now'), label: tr('Gemini 暫時無法使用', 'Gemini is unavailable right now'));
    }
  }

  Future<String> _runLocal(LocalCommand c) async {
    final cap = RoadCapture.instance;
    switch (c.action) {
      case LocalAction.screenshot:
        return (await cap.screenshot()).spoken;
      case LocalAction.startRecording:
        return (await cap.startRecording(seconds: c.seconds, limitSec: GeminiConfig.instance.recordLimitSec)).spoken;
      case LocalAction.stopRecording:
        return (await cap.stopRecording()).spoken;
      case LocalAction.recordingStatus:
        return cap.isRecording ? tr('正在錄影，已錄 ${spokenDuration(cap.elapsed.value)}', 'Recording, ${spokenDuration(cap.elapsed.value)} so far') : tr('目前沒有在錄影', 'Not recording right now');
    }
  }

  Future<String> _askGemini(String text, int s) async {
    _actionLabel = null;
    // 對話記憶（2026-11-24）：2 分鐘內的前幾輪一起送，追問才接得上
    final contents = <Map<String, dynamic>>[..._recentHistory(), GeminiClient.userText(text)];
    final turnStart = contents.length - 1;
    final (reply, model) = await _generate(contents, fallback: true);
    if (reply.calls.isEmpty) {
      if (reply.text.isEmpty) throw const GeminiException('empty');
      _saveHistory(contents.sublist(turnStart), reply.modelContent, reply.text);
      return reply.text;
    }
    if (s != _session) return '';
    debugPrint('[opview] 語音助理：Gemini 呼叫 ${reply.calls.map((c) => c.name).join('、')}');
    final spoken = <String>[];
    final responses = <({String name, Map<String, dynamic> result})>[];
    var followUp = false;
    for (final c in reply.calls) {
      final r = await _execute(c);
      responses.add((name: c.name, result: r.result));
      if (r.query) {
        followUp = true;
      } else {
        spoken.add(r.spoken);
      }
    }
    if (reply.modelContent != null) {
      contents
        ..add(reply.modelContent!)
        ..add(GeminiClient.functionResponses(responses));
    }
    if (!followUp || s != _session || reply.modelContent == null) {
      _actionLabel = spoken.join(tr('，', ', '));
      _saveHistory(contents.sublist(turnStart), null, _actionLabel!);
      return _actionLabel!;
    }
    // 第二輪：把函式結果交回去，讓 Gemini 組成一句回答。第二輪要求的函式照樣執行，
    // 但不再跑第三輪：查詢類的結果不會再交回去
    // 第二輪用第一輪成功的那個模型（Gemini 3 的 thoughtSignature 只認同一個模型），只重試、不換模型
    final (r2, _) = await _generate(contents, model: model, fallback: false);
    if (r2.calls.isNotEmpty) debugPrint('[opview] 語音助理：Gemini 第二輪呼叫 ${r2.calls.map((c) => c.name).join('、')}');
    for (final c in r2.calls) {
      final r = await _execute(c);
      if (!r.query) spoken.add(r.spoken);
    }
    if (r2.text.isNotEmpty) spoken.add(r2.text);
    final answer = spoken.join(tr('。', '. '));
    // 第二輪有函式呼叫時不存它的 content（函式結果沒交回去，下一輪送出會缺 functionResponse）
    _saveHistory(contents.sublist(turnStart), r2.calls.isEmpty ? r2.modelContent : null, answer);
    return answer;
  }

  /// 送一次 Gemini 請求，失敗時：
  ///   伺服器忙碌（5xx）/ 逾時 → 0.8 秒後同一個模型重試一次
  ///   每分鐘限制（429，建議等 5 秒內）→ 等建議的時間再試一次
  ///   還是失敗、且是換模型可能會好的錯誤（額度 / 忙碌 / 找不到模型）→ 依序換模型清單裡的其他模型（最多 2 個）
  /// 回傳（回應, 成功的模型）
  Future<(GeminiReply, String)> _generate(List<Map<String, dynamic>> contents,
      {String? model, bool fallback = true, bool tools = true}) async {
    final cfg = GeminiConfig.instance;
    final first = model ?? cfg.model;
    var models = [
      first,
      if (fallback && cfg.autoFallback)
        ...geminiModelChoices.where((m) => m != first).take(2),
    ];
    // 剛失敗過的模型（每日額度用完到太平洋時間午夜、每分鐘限制 / 忙碌 1 分鐘）排到後面，少等一輪失敗
    if (models.length > 1) {
      final now = DateTime.now();
      bool avoid(String m) => (_avoidUntil[m]?.isAfter(now) ?? false);
      models = [...models.where((m) => !avoid(m)), ...models.where(avoid)];
    }
    GeminiException? last;
    for (var i = 0; i < models.length; i++) {
      final m = models[i];
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          cfg.countRequest(m);
          final r = await client.generate(apiKey: cfg.apiKey, model: m, contents: contents, tools: tools);
          if (i > 0) debugPrint('[opview] 語音助理：${models.first} 失敗（${last?.kind}），改用 $m 成功');
          return (r, m);
        } on GeminiException catch (e) {
          last = e;
          debugPrint('[opview] 語音助理：Gemini $m 失敗 ${e.kind} ${e.detail}');
          if (e.modelSpecific) {
            _avoidUntil[m] = DateTime.now().add(e.kind == 'quota' ? const Duration(hours: 1)
                : e.kind == 'model' ? const Duration(hours: 6) : Duration(seconds: (e.retryAfterSec ?? 60).clamp(30, 300).toInt()));
          }
          final retry = (e.kind == 'server' || e.kind == 'timeout') ||
              (e.kind == 'rate' && (e.retryAfterSec ?? 99) <= 5);
          if (attempt == 0 && retry) {
            await Future<void>.delayed(e.kind == 'rate'
                ? Duration(seconds: e.retryAfterSec ?? 1) : const Duration(milliseconds: 800));
            continue;
          }
          if (!e.modelSpecific) rethrow; // 金鑰錯、沒網路、被擋：換模型也沒用
          break;
        }
      }
    }
    throw last ?? const GeminiException('empty');
  }

  final _avoidUntil = <String, DateTime>{};

  // ---- 對話記憶 ----
  static const historyKeep = Duration(minutes: 2);
  static const historyMaxTurns = 3;
  final List<List<Map<String, dynamic>>> _history = [];
  DateTime? _historyAt;

  List<Map<String, dynamic>> _recentHistory() {
    final at = _historyAt;
    if (at == null || DateTime.now().difference(at) > historyKeep) {
      _history.clear();
      return const [];
    }
    return [for (final t in _history) ...t];
  }

  /// 存一輪：使用者那句＋（函式呼叫與結果）＋模型最後的回答。
  /// 最後一定以 model 的文字結尾，下一輪的 user 才不會接在 user 後面
  void _saveHistory(List<Map<String, dynamic>> turn, Map<String, dynamic>? modelContent, String answer) {
    final t = [...turn];
    if (modelContent != null) {
      t.add(modelContent);
    } else {
      t.add({
        'role': 'model',
        'parts': [
          {'text': answer.isEmpty ? tr('好', 'OK') : answer}
        ],
      });
    }
    _history.add(t);
    while (_history.length > historyMaxTurns) {
      _history.removeAt(0);
    }
    _historyAt = DateTime.now();
  }

  Future<_ExecResult> _execute(GeminiCall c) async {
    final cap = RoadCapture.instance;
    final note = (c.args['note'] as String?)?.trim() ?? '';
    switch (c.name) {
      case 'take_screenshot':
        final r = await cap.screenshot(note: note);
        return _ExecResult(r.spoken, {'ok': r.ok, 'message': r.spoken});
      case 'start_recording':
        final r = await cap.startRecording(
            seconds: (c.args['seconds'] as num?)?.round(), note: note, limitSec: GeminiConfig.instance.recordLimitSec);
        return _ExecResult(r.spoken, {'ok': r.ok, 'message': r.spoken});
      case 'stop_recording':
        final r = await cap.stopRecording();
        return _ExecResult(r.spoken, {'ok': r.ok, 'message': r.spoken});
      case 'get_vehicle_status':
        return _ExecResult('', vehicleStatus(), query: true);
      case 'get_weather':
        return _weather((c.args['place'] as String?)?.trim());
      case 'get_current_road':
        return _ExecResult('', await currentRoad(), query: true);
      case 'search_nearby_places':
        final q = (c.args['query'] as String?)?.trim() ?? '';
        if (q.isEmpty) return _ExecResult(tr('請說要找什麼地方', 'Please say what place to look for'), {'ok': false});
        final msg = await openMapsSearch(q);
        return _ExecResult(msg, {'message': msg});
      default:
        return _ExecResult('', {'error': tr('沒有這個功能：${c.name}', 'No such function: ${c.name}')}, query: true);
    }
  }

  /// 附近地點（2026-11-25，方案 B）：打開 Google 地圖 App 搜尋 [query]，結果在地圖上看、點一下導航。
  /// 有定位時用 geo:緯度,經度?q=關鍵字（以目前位置為中心搜尋）；沒有定位用 Google 地圖網址（App 會以目前位置搜尋）。
  /// 不用金鑰、不耗任何額度；opview 會切到背景（開背景執行才保留連線）。
  Future<String> openMapsSearch(String query, {String? label}) async {
    final name = label ?? query;
    final pos = await WeatherService.instance.lastKnown();
    final uris = <Uri>[
      if (pos != null) Uri.parse('geo:${pos.lat.toStringAsFixed(6)},${pos.lon.toStringAsFixed(6)}?q=${Uri.encodeComponent(query)}'),
      Uri.https('www.google.com', '/maps/search/', {'api': '1', 'query': query}),
    ];
    for (final u in uris) {
      try {
        if (await launchUrl(u, mode: LaunchMode.externalApplication)) {
          debugPrint('[opview] 語音助理：打開地圖搜尋（${u.scheme}，$name）');
          // 廁所：地圖上的公廁不一定多，提醒超商、加油站通常可以借
          return name == '廁所' || name == 'restrooms'
              ? tr('幫你打開 Google 地圖，找附近的廁所。便利商店和加油站通常也可以借', 'Opening Google Maps to find restrooms nearby. Convenience stores and gas stations often have one too')
              : tr('幫你打開 Google 地圖，找附近的$name', 'Opening Google Maps to find $name nearby');
        }
      } catch (_) {}
    }
    return tr('無法開啟 Google 地圖', 'Can\'t open Google Maps');
  }

  Future<_ExecResult> _weather(String? place) async {
    try {
      return _ExecResult('', await WeatherService.instance.query(place: place), query: true);
    } on WeatherException catch (e) {
      debugPrint('[opview] 語音助理：天氣查詢失敗 ${e.spoken} ${e.detail}');
      return _ExecResult('', {'error': e.spoken}, query: true);
    }
  }

  /// 沒有 Gemini 時直接念的一句話
  Future<String> _answerLocally(QueryIntent intent, [String text = '']) async {
    switch (intent) {
      case QueryIntent.weather:
        try {
          final w = await WeatherService.instance.query(place: weatherPlace(text));
          return WeatherService.spokenSummary(w, tomorrow: asksTomorrow(text));
        } on WeatherException catch (e) {
          return e.spoken;
        }
      case QueryIntent.road:
        return spokenRoad(await currentRoad());
      case QueryIntent.time:
        return spokenTime(DateTime.now(), text);
      case QueryIntent.poi:
        final poi = parsePoi(text);
        if (poi == null) return tr('請說要找什麼地方', 'Please say what place to look for');
        return openMapsSearch(poi.query, label: poi.label);
      case QueryIntent.speed:
        final v = vehicleStatus();
        if (v['connected_to_comma'] != true) return tr('目前沒有連上 comma', 'Not connected to comma right now');
        final lead = v['lead_car'];
        final leadText = lead is Map ? tr('，前車 ${lead['distance_m']} 公尺', ', lead car ${lead['distance_m']} meters ahead') : tr('，沒有偵測到前車', ', no lead car detected');
        return tr('時速 ${v['speed']} 公里$leadText', '${v['speed']} kilometers per hour$leadText');
    }
  }

  /// get_current_road 的內容：手機定位一次，再用手機系統的地理編碼查路名與縣市
  Future<Map<String, dynamic>> currentRoad() async {
    try {
      final w = await WeatherService.instance.locate();
      if (w.street.isEmpty && w.city == null) return {'available': false, 'reason': tr('目前查不到所在道路', 'Can\'t find the current road right now')};
      return {
        'available': true,
        if (w.street.isNotEmpty) 'street_from_map': w.street,
        if (w.city != null) 'city': w.city,
        if (w.heading != null) 'heading': compassText(w.heading!),
      };
    } on WeatherException catch (e) {
      return {'available': false, 'reason': e.spoken};
    }
  }

  /// 0–360 度 → 「往北」「往東南」/ heading north
  static String compassText(double deg) {
    final names = [tr('北', 'north'), tr('東北', 'northeast'), tr('東', 'east'), tr('東南', 'southeast'), tr('南', 'south'), tr('西南', 'southwest'), tr('西', 'west'), tr('西北', 'northwest')];
    return tr('往${names[((deg % 360) / 45).round() % 8]}', 'heading ${names[((deg % 360) / 45).round() % 8]}');
  }

  /// get_current_road 結果 → 一句話
  static String spokenRoad(Map<String, dynamic> r) {
    if (r['available'] != true) return '${r['reason'] ?? tr('目前查不到所在道路', 'Can\'t find the current road right now')}';
    final name = r['street_from_map'] ?? tr('不明道路', 'an unknown road');
    final city = r['city'] ?? '';
    final heading = r['heading'] == null ? '' : tr('，${r['heading']}', ', ${r['heading']}');
    return tr('目前在$city$name$heading', 'You are on $name, $city$heading');
  }

  /// get_vehicle_status 的內容（只讀 UIState，不碰 comma）
  Map<String, dynamic> vehicleStatus() {
    final s = _state;
    final cap = RoadCapture.instance;
    final rec = cap.isRecording ? {'recording': true, 'recorded_seconds': cap.elapsed.value} : {'recording': false};
    if (s == null || !s.isConnected) return {'connected_to_comma': false, ...rec};
    const unit = 'km/h'; // 單位固定公制（2026-12-17 英制 mph 移除）
    double conv(double ms) => ms * 3.6;
    final lead = s.leadDistance;
    final vRel = (s.leadOne?['vRel'] as num?)?.toDouble();
    final headway = s.leadHeadway;
    final alert = [s.alertText1, s.alertText2].where((t) => t.trim().isNotEmpty).join(tr('，', ', '));
    return {
      'connected_to_comma': true,
      'speed': conv(s.vEgo).round(),
      'speed_unit': unit,
      'gear': s.gearShifter,
      'openpilot_engaged': s.enabled,
      'experimental_mode': s.experimentalMode,
      if (s.personality.isNotEmpty) 'following_personality': s.personality,
      if (s.isCruiseSet) 'set_speed': s.setSpeed.round(),
      'current_alert': alert.isEmpty ? tr('沒有', 'none') : alert,
      'lead_car': lead == null
          ? tr('沒有偵測到前車', 'no lead car detected')
          : {
              'distance_m': lead.round(),
              if (vRel != null) 'relative_speed': conv(vRel).round(),
              if (headway != null) 'headway_seconds': double.parse(headway.toStringAsFixed(1)),
            },
      ...rec,
    };
  }

  /// 念一句話（Google 語音），狀態顯示「說話中」到大約念完；[label] 是按鈕上顯示的短結果
  void speak(String text, {String? label}) {
    final t = text.trim();
    if (t.isEmpty) {
      phase.value = AssistantPhase.idle;
      return;
    }
    this.label.value = label;
    phase.value = AssistantPhase.speaking;
    final seq = ++_speakSeq;
    // 回答是問句：念完自動接著聽一次，不用再按按鈕
    _listenAfter = GeminiConfig.instance.enabled && RegExp(r'(嗎|呢|？|\?)\s*$').hasMatch(t);
    final rate = GeminiConfig.instance.speechRate;
    unawaited(_systemChannel.invokeMethod<String>('assistantSpeak', t).then((r) {
      if (r != null && !r.startsWith('語音播放中') && !r.startsWith('Speaking')) debugPrint('[opview] 語音助理：$r');
    }).catchError((Object e) {
      debugPrint('[opview] 語音助理：語音播放失敗 ${e.runtimeType}');
      return null;
    }));
    // Google 台灣中文 1.4 倍速大約每字 0.2 秒（其他語速依比例）
    _speakTimer?.cancel();
    // 沒收到念完通知時的備援（第一次初始化語音引擎時用的是起步提醒的 utterance，不會通知）：只回到待命，不自動聆聽
    _speakTimer = Timer(Duration(milliseconds: 1500 + (t.length * (hasHan(t) ? 250 : 75) * 1.4 / rate).round()), () {
      if (seq != _speakSeq) return;
      _listenAfter = false;
      if (phase.value == AssistantPhase.speaking) phase.value = AssistantPhase.idle;
    });
  }

  /// Android 文字轉語音念完（MainActivity → viewer_system → 這裡）。
  /// 被新的語音 QUEUE_FLUSH 蓋掉的那一句不會呼叫（Android 改呼叫 onStop）
  void _onSpeakDone() {
    _speakTimer?.cancel();
    final again = _listenAfter && (phase.value == AssistantPhase.speaking || phase.value == AssistantPhase.idle);
    _listenAfter = false;
    if (phase.value == AssistantPhase.speaking) phase.value = AssistantPhase.idle;
    if (again) {
      debugPrint('[opview] 語音助理：回答是問句，自動接著聆聽');
      // 稍等一下，避免收到自己聲音的尾巴
      Timer(const Duration(milliseconds: 250), () {
        if (phase.value == AssistantPhase.idle) unawaited(trigger());
      });
    }
  }

  Future<void> stopSpeaking() async {
    _listenAfter = false;
    _speakTimer?.cancel();
    if (phase.value == AssistantPhase.speaking) phase.value = AssistantPhase.idle;
    await _invoke(_systemChannel, 'assistantStopSpeak');
  }

  static Future<void> _invoke(MethodChannel ch, String method) async {
    try {
      await ch.invokeMethod<void>(method);
    } on MissingPluginException {
      // 測試 / 非 Android
    } on PlatformException {
      // best-effort
    }
  }
}
