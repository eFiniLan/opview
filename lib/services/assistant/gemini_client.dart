// Gemini API 用戶端（文字模式 + 函式呼叫）
// REST：POST https://generativelanguage.googleapis.com/v1beta/models/{model}:generateContent
// 金鑰放在 x-goog-api-key 標頭（不放網址，log 不會出現）。
// 第二輪（回傳函式結果）時，把模型第一輪回的 content 原封不動送回去（Gemini 3 的 thoughtSignature 在裡面）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:opview/common/i18n.dart';

class GeminiCall {
  final String name;
  final Map<String, dynamic> args;
  const GeminiCall(this.name, this.args);
  @override
  String toString() => '$name($args)';
}

class GeminiReply {
  /// 模型回的文字（不含 thought）
  final String text;
  final List<GeminiCall> calls;
  /// 模型這一輪的 content（第二輪要原封不動送回）
  final Map<String, dynamic>? modelContent;
  const GeminiReply(this.text, this.calls, this.modelContent);
}

/// [kind]：quota（每日額度用完）/ rate（每分鐘請求太多）/ key / model / network / timeout /
/// server（Google 伺服器忙碌，免費方案常見的 503）/ blocked / empty / bad_response
class GeminiException implements Exception {
  final String kind;
  final String detail;
  /// 429 回應建議的等待秒數（RetryInfo.retryDelay）；沒有為 null
  final int? retryAfterSec;
  const GeminiException(this.kind, [this.detail = '', this.retryAfterSec]);

  /// 換一個模型可能就會成功的錯誤（每個模型的免費額度分開算；伺服器忙碌通常只有某個模型）
  bool get modelSpecific => kind == 'quota' || kind == 'rate' || kind == 'server' || kind == 'model' || kind == 'timeout';

  /// 開車時念給使用者聽的一句話
  String get spoken => switch (kind) {
        'quota' => tr('今天的 AI 額度用完了', 'Today\'s AI quota is used up'),
        'rate' => tr('問得太頻繁，請等${retryAfterSec != null && retryAfterSec! <= 90 ? tr(' $retryAfterSec 秒', '$retryAfterSec seconds') : tr('一下', 'a moment')}再問', 'Too many requests, please wait ${retryAfterSec != null && retryAfterSec! <= 90 ? tr(' $retryAfterSec 秒', '$retryAfterSec seconds') : tr('一下', 'a moment')} and ask again'),
        'server' => tr('Gemini 伺服器忙碌，請再說一次', 'The Gemini server is busy, please say it again'),
        'key' => tr('Gemini 金鑰無效，請到設定檢查', 'The Gemini key is invalid, please check settings'),
        'model' => tr('找不到這個 Gemini 模型，請到設定換一個', 'This Gemini model was not found, please choose another in settings'),
        'network' => tr('目前沒有網路', 'No network right now'),
        'timeout' => tr('Gemini 回應太慢，請再說一次', 'Gemini took too long, please say it again'),
        'blocked' => tr('這個問題 Gemini 不回答', 'Gemini won\'t answer this question'),
        'empty' => tr('Gemini 沒有回答', 'Gemini did not answer'),
        _ => tr('Gemini 暫時無法使用', 'Gemini is unavailable right now'),
      };

  @override
  String toString() => 'GeminiException($kind${detail.isEmpty ? '' : ': $detail'})';
}

/// 函式宣告（型別用 proto 的大寫名稱；沒有參數的函式不放 parameters：空的 OBJECT 會被 API 拒絕）。
/// 只有道路截圖 / 錄影（只存在手機）與唯讀車況。
/// 會影響車輛控制的動作（接管、巡航速度、實驗模式、comma 參數）一律不宣告，模型叫不到。
List<Map<String, dynamic>> get assistantFunctionDeclarations => <Map<String, dynamic>>[
  {
    'name': 'take_screenshot',
    'description': tr('擷取目前的道路畫面（comma 前鏡頭，不含 opview 介面）存到手機相簿。'
        '使用者說截圖、拍照、拍一張、記錄畫面時使用。', 'Capture the current road view (comma front camera, without the opview UI) and save it to the phone gallery. Use when the user asks for a screenshot, a picture or to capture the view.'),
    'parameters': {
      'type': 'OBJECT',
      'properties': {
        'note': {'type': 'STRING', 'description': tr('使用者說的原因或備註（例如「剛剛誤煞」），沒有就省略', 'The reason or note given by the user (e.g. "it braked for nothing"); omit if none')},
      },
    },
  },
  {
    'name': 'start_recording',
    'description': tr('開始錄下道路畫面（comma 前鏡頭，無聲音），存到手機相簿。'
        '使用者說錄影、開始錄、錄一段時使用。', 'Start recording the road view (comma front camera, no audio) and save it to the phone gallery. Use when the user asks to record.'),
    'parameters': {
      'type': 'OBJECT',
      'properties': {
        'seconds': {
          'type': 'INTEGER',
          'description': tr('錄多久（秒）。使用者有說時間才填，例如「錄 30 秒」= 30、「錄兩分鐘」= 120；沒說就省略', 'How long to record in seconds. Only when the user gives a length, e.g. "record 30 seconds" = 30, "record two minutes" = 120; otherwise omit'),
        },
        'note': {'type': 'STRING', 'description': tr('使用者說的原因或備註，沒有就省略', 'The reason or note given by the user; omit if none')},
      },
    },
  },
  {
    'name': 'stop_recording',
    'description': tr('停止目前的道路錄影並存到相簿。使用者說停止錄影、結束錄影、不要錄了時使用。', 'Stop the current road recording and save it to the gallery. Use when the user asks to stop recording.'),
  },
  {
    'name': 'get_vehicle_status',
    'description': tr('讀取目前車況：本車車速、檔位、巡航設定車速、openpilot 是否啟用、E2E 模式（舊稱實驗模式；關閉為輕鬆模式）、跟車個性、'
        '目前警示、前車距離與相對速度、是否正在錄影。問車速、前車、警示時呼叫，不可以猜。', 'Read the vehicle status: speed, gear, cruise set speed, whether openpilot is engaged, E2E mode (also called experimental mode; off means chill mode), following personality, current alert, lead car distance and relative speed, and whether a recording is running. Call it for questions about speed, the lead car or alerts. Never guess.'),
  },
  {
    'name': 'get_current_road',
    'description': tr('讀取目前所在道路（手機定位）：手機地圖的路名、縣市、行駛方向。問現在在哪條路、在哪裡、這是什麼路時呼叫。', 'Read the current road (phone location): road name from the phone\'s map, city or county, and heading. Call it when the user asks which road this is or where they are.'),
  },
  {
    'name': 'search_nearby_places',
    'description': tr('打開 Google 地圖 App 搜尋附近的地點（停車場、加油站、充電站、早餐店、拉麵、咖啡、廁所、醫院、景點、老街…），結果顯示在地圖上。'
        '使用者問附近有什麼店、哪裡可以吃、哪裡加油時呼叫。你沒有地圖資料，不要自己列店名。', 'Open the Google Maps app and search for nearby places (parking, gas stations, charging stations, restaurants, coffee, restrooms, hospitals, attractions…). Results show on the map. Call it when the user asks for nearby places. You have no map data, so never list place names yourself.'),
    'parameters': {
      'type': 'OBJECT',
      'properties': {
        'query': {'type': 'STRING', 'description': tr('搜尋關鍵字（繁體中文）。照使用者要的種類越具體越好，'
            '例如「早餐店」「牛肉麵」「火鍋」「飲料店」「加油站」「電動車充電站」「老街」「溫泉」「麥當勞」；使用者沒講吃什麼才用「餐廳」', 'Search keyword in English. Be as specific as the user, e.g. "breakfast", "ramen", "gas station", "EV charging station", "hot springs", "McDonald\'s"; use "restaurant" only when the user did not say what to eat')},
      },
    },
  },
  {
    'name': 'get_weather',
    'description': tr('查天氣（Open-Meteo）：現在天氣、氣溫、體感溫度、濕度、風速、未來三小時降雨機率、'
        '今天與明天的天氣、最高最低溫、降雨機率。問天氣、會不會下雨、幾度、要不要帶傘時呼叫。', 'Weather (Open-Meteo): current conditions, temperature, feels-like, humidity, wind, chance of rain in the next three hours, and today\'s and tomorrow\'s conditions, highs, lows and chance of rain. Call it for questions about weather, rain, temperature or umbrellas.'),
    'parameters': {
      'type': 'OBJECT',
      'properties': {
        'place': {
          'type': 'STRING',
          'description': tr('使用者指定的地名（例如「台中」「墾丁」）；問目前所在地或沒說地點就省略', 'The place named by the user (e.g. "Taipei", "San Diego"); omit for the current location'),
        },
      },
    },
  },
];

String get assistantSystemPrompt => tr('你是 opview 的開車語音助理，使用者正在開車，用繁體中文（台灣用語）回答。\n'
    '規則：\n'
    '1. 回答一到兩句話，不要用條列、表情符號、Markdown，直接講結果；數字直接講（例如「時速 62 公里」）。\n'
    '2. 截圖、錄影、停止錄影要呼叫對應的函式，不要只用文字說已經做了。\n'
    '3. 車速、前車、警示先呼叫 get_vehicle_status；天氣、下雨、氣溫先呼叫 get_weather。依結果回答，資料裡沒有就照實說，不可以猜。'
    '你沒有前方路況（塞車、事故、施工）資料，被問到時直接說明沒有。\n'
    '   附近的店家 / 地點（停車場、加油站、餐廳、廁所…）呼叫 search_nearby_places 打開 Google 地圖，不要自己編店名；\n'
    '   所在道路先呼叫 get_current_road；天氣講現在天氣、氣溫和會不會下雨，溫度用「度」。\n'
    '4. 你不能控制車輛：接管、解除、巡航速度、E2E 模式、openpilot 設定都不能改，被要求時說明做不到。\n'
    '5. 其他一般問題簡短回答。\n'
    '6. 使用者是台灣人，可能說台灣國語或台語。語音辨識會把台語寫成台語漢字或諧音，要照台語意思理解，例如：'
    '落雨＝下雨、風颱＝颱風、窒車＝塞車、車真濟＝車很多、好行 / 歹行＝好走 / 難走、出代誌＝出事、頭前＝前面、'
    '佗位＝哪裡、啥物＝什麼、偌緊＝多快、駛車＝開車、翕相＝拍照、毋免 / 免＝不用、毋通 / 母湯＝不行、嘿 / 著＝對、欲＝要、'
    '今仔日＝今天、明仔載＝明天、拍謝＝不好意思。回答一律用台灣華語。', 'You are the in-car voice assistant of opview. The user is driving. Answer in English.\n'
        'Rules:\n'
        '1. Answer in one or two sentences. No lists, emoji or Markdown. Give the result directly, with plain numbers (e.g. "62 kilometers per hour").\n'
        '2. For screenshots and for starting or stopping a recording you must call the matching function. Never just say it was done.\n'
        '3. For speed, the lead car or alerts, call get_vehicle_status first. For weather, rain or temperature, call get_weather first. Answer from the result; if the data is not there, say so and never guess. You have no traffic data (congestion, accidents, road works), so say that when asked.\n'
        '   For nearby shops or places (parking, gas stations, restaurants, restrooms…) call search_nearby_places to open Google Maps. Never make up place names.\n'
        '   For the current road call get_current_road. For weather give the current conditions, the temperature in degrees Celsius and whether it will rain.\n'
        '4. You cannot control the car. Engaging, disengaging, cruise speed, E2E mode and openpilot settings can\'t be changed; say so when asked.\n'
        '5. Keep answers to other general questions short.');

class GeminiClient {
  GeminiClient({http.Client? httpClient}) : _http = httpClient ?? http.Client();
  final http.Client _http;
  static const timeout = Duration(seconds: 20);

  static Uri endpoint(String model) => Uri.parse(
      'https://generativelanguage.googleapis.com/v1beta/models/${Uri.encodeComponent(model)}:generateContent');

  static Map<String, dynamic> userText(String text) => {
        'role': 'user',
        'parts': [
          {'text': text}
        ],
      };

  static Map<String, dynamic> functionResponses(List<({String name, Map<String, dynamic> result})> rs) => {
        'role': 'user',
        'parts': [
          for (final r in rs)
            {
              'functionResponse': {'name': r.name, 'response': r.result}
            }
        ],
      };

  /// 系統提示最後附上手機目前時間（Gemini 自己不知道現在幾點；「現在幾點然後…」這種長句才會交給 Gemini）
  static String nowLine(DateTime now) {
    const week = ['一', '二', '三', '四', '五', '六', '日'];
    String two(int v) => v.toString().padLeft(2, '0');
    return tr('\n現在時間（手機時間）：${now.year}-${two(now.month)}-${two(now.day)} 星期${week[now.weekday - 1]} '
        '${two(now.hour)}:${two(now.minute)}', '\nCurrent time (phone clock): ${now.year}-${two(now.month)}-${two(now.day)} ${two(now.hour)}:${two(now.minute)}');
  }

  static Map<String, dynamic> requestBody(List<Map<String, dynamic>> contents, {bool tools = true, DateTime? now}) => {
        'systemInstruction': {
          'parts': [
            {'text': assistantSystemPrompt + (now == null ? '' : nowLine(now))}
          ]
        },
        'contents': contents,
        if (tools) 'tools': [
          {'functionDeclarations': assistantFunctionDeclarations}
        ],
        if (tools) 'toolConfig': {
          'functionCallingConfig': {'mode': 'AUTO'}
        },
        'generationConfig': {'temperature': 0.3},
      };

  Future<GeminiReply> generate({
    required String apiKey,
    required String model,
    required List<Map<String, dynamic>> contents,
    bool tools = true,
  }) async {
    http.Response res;
    try {
      res = await _http
          .post(endpoint(model),
              headers: {'Content-Type': 'application/json', 'x-goog-api-key': apiKey},
              body: jsonEncode(requestBody(contents, tools: tools, now: DateTime.now())))
          .timeout(timeout);
    } on TimeoutException {
      throw const GeminiException('timeout');
    } on SocketException catch (e) {
      throw GeminiException('network', e.osError?.message ?? e.message);
    } on http.ClientException catch (e) {
      throw GeminiException('network', e.message);
    }
    return parseResponse(res.statusCode, utf8.decode(res.bodyBytes));
  }

  /// 解析回應（拆出來方便測試）
  static GeminiReply parseResponse(int status, String body) {
    Map<String, dynamic>? data;
    try {
      final d = jsonDecode(body);
      if (d is Map<String, dynamic>) data = d;
    } catch (_) {}
    if (status != 200) {
      final err = data?['error'];
      final msg = err is Map ? '${err['status'] ?? ''} ${err['message'] ?? ''}'.trim() : '';
      final short = msg.length > 160 ? '${msg.substring(0, 160)}…' : msg;
      final detail = 'HTTP $status${short.isEmpty ? '' : ' $short'}';
      if (status == 429 || msg.contains('RESOURCE_EXHAUSTED')) {
        // 每日額度（quotaId 含 PerDay）和每分鐘限制分開：每分鐘的等幾十秒就好，不是「今天用完」
        final daily = body.contains('PerDay');
        final m = RegExp(r'"retryDelay"\s*:\s*"(\d+)(?:\.\d+)?s"').firstMatch(body);
        final quotaId = RegExp(r'"quotaId"\s*:\s*"([^"]+)"').firstMatch(body)?.group(1);
        throw GeminiException(daily ? 'quota' : 'rate',
            '$detail${quotaId == null ? '' : '（$quotaId）'}', m == null ? null : int.tryParse(m.group(1)!));
      }
      if (msg.contains('API_KEY_INVALID') || msg.contains('API key not valid') ||
          status == 401 || status == 403) {
        throw GeminiException('key', detail);
      }
      if (status == 404) throw GeminiException('model', detail);
      throw GeminiException(status >= 500 ? 'server' : 'bad_response', detail);
    }
    if (data == null) throw const GeminiException('bad_response', '回應不是 JSON');
    final block = (data['promptFeedback'] as Map?)?['blockReason'];
    final cands = data['candidates'];
    if (cands is! List || cands.isEmpty) {
      throw GeminiException(block != null ? 'blocked' : 'empty', block?.toString() ?? '');
    }
    final c0 = cands.first as Map;
    final content = c0['content'];
    if (content is! Map) throw GeminiException('empty', '${c0['finishReason'] ?? ''}');
    final text = StringBuffer();
    final calls = <GeminiCall>[];
    for (final p in (content['parts'] as List? ?? const [])) {
      if (p is! Map) continue;
      if (p['thought'] == true) continue;
      final fc = p['functionCall'];
      if (fc is Map && fc['name'] is String) {
        final args = fc['args'];
        calls.add(GeminiCall(fc['name'] as String,
            args is Map ? Map<String, dynamic>.from(args) : const <String, dynamic>{}));
      } else if (p['text'] is String) {
        text.write(p['text']);
      }
    }
    return GeminiReply(text.toString().trim(), calls, Map<String, dynamic>.from(content));
  }
}
