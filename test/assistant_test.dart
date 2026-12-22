// Gemini 語音助理：本機簡單指令判斷、Gemini 回應解析（2026-11-24）
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:opview/services/assistant/gemini_client.dart';
import 'package:opview/services/assistant/local_commands.dart';
import 'package:opview/services/assistant/voice_assistant.dart';
import 'package:opview/services/assistant/weather_service.dart';
import 'package:opview/services/assistant/gemini_config.dart';

void main() {
  group('本機指令', () {
    LocalCommand? p(String s, {bool strict = true}) => parseLocalCommand(s, strict: strict);

    test('截圖', () {
      for (final s in ['截圖', '幫我截圖', '拍一張', '拍照。', '截 個 圖']) {
        expect(p(s), const LocalCommand(LocalAction.screenshot), reason: s);
      }
    });
    test('開始錄影與秒數', () {
      expect(p('開始錄影'), const LocalCommand(LocalAction.startRecording));
      expect(p('錄影'), const LocalCommand(LocalAction.startRecording));
      expect(p('錄30秒'), const LocalCommand(LocalAction.startRecording, seconds: 30));
      expect(p('錄影三十秒'), const LocalCommand(LocalAction.startRecording, seconds: 30));
      expect(p('錄兩分鐘'), const LocalCommand(LocalAction.startRecording, seconds: 120));
      expect(p('錄一分半'), const LocalCommand(LocalAction.startRecording, seconds: 90));
      expect(p('錄半分鐘'), const LocalCommand(LocalAction.startRecording, seconds: 30));
    });
    test('停止錄影', () {
      for (final s in ['停止錄影', '結束錄影', '不要錄了', '停止', '錄好了']) {
        expect(p(s), const LocalCommand(LocalAction.stopRecording), reason: s);
      }
    });
    test('錄影狀態', () {
      expect(p('有在錄影嗎'), const LocalCommand(LocalAction.recordingStatus));
      expect(p('還在錄嗎'), const LocalCommand(LocalAction.recordingStatus));
    });
    test('其他問題不在本機處理', () {
      expect(p('現在車速多少'), isNull);
      expect(p('前車多遠'), isNull);
    });
    test('長句交給 Gemini；沒有 Gemini 時盡量判斷', () {
      const long = '幫我把前面那台亂切的車子截圖下來好嗎';
      expect(p(long), isNull);
      expect(p(long, strict: false), const LocalCommand(LocalAction.screenshot));
    });
    test('中文數字', () {
      expect(parseChineseNumber('十'), 10);
      expect(parseChineseNumber('二十五'), 25);
      expect(parseChineseNumber('一百二十'), 120);
      expect(parseChineseNumber('兩'), 2);
      expect(parseChineseNumber('abc'), isNull);
    });
  });

  group('Gemini 回應', () {
    test('函式呼叫', () {
      final body = jsonEncode({
        'candidates': [
          {
            'content': {
              'role': 'model',
              'parts': [
                {'text': '思考', 'thought': true},
                {
                  'functionCall': {'name': 'start_recording', 'args': {'seconds': 30}},
                  'thoughtSignature': 'abc'
                },
              ]
            }
          }
        ]
      });
      final r = GeminiClient.parseResponse(200, body);
      expect(r.calls.single.name, 'start_recording');
      expect(r.calls.single.args['seconds'], 30);
      expect(r.text, '');
      // 第二輪要原封不動送回（含 thoughtSignature）
      expect((r.modelContent!['parts'] as List)[1]['thoughtSignature'], 'abc');
    });
    test('文字回答', () {
      final r = GeminiClient.parseResponse(200, jsonEncode({
        'candidates': [
          {
            'content': {
              'parts': [
                {'text': '時速 62 公里'}
              ]
            }
          }
        ]
      }));
      expect(r.text, '時速 62 公里');
      expect(r.calls, isEmpty);
    });
    test('錯誤對應', () {
      GeminiException err(int status, Map<String, dynamic> body) {
        try {
          GeminiClient.parseResponse(status, jsonEncode(body));
        } on GeminiException catch (e) {
          return e;
        }
        fail('應該丟出例外');
      }

      // 每分鐘限制 vs 每日額度（quotaId 含 PerDay）
      final rate = err(429, {'error': {'status': 'RESOURCE_EXHAUSTED', 'message': 'quota', 'details': [
        {'@type': 'type.googleapis.com/google.rpc.QuotaFailure', 'violations': [
          {'quotaId': 'GenerateRequestsPerMinutePerProjectPerModel-FreeTier'}]},
        {'@type': 'type.googleapis.com/google.rpc.RetryInfo', 'retryDelay': '23s'},
      ]}});
      expect(rate.kind, 'rate');
      expect(rate.retryAfterSec, 23);
      expect(rate.spoken, '問得太頻繁，請等 23 秒再問');
      expect(err(429, {'error': {'status': 'RESOURCE_EXHAUSTED', 'message': 'quota', 'details': [
        {'violations': [{'quotaId': 'GenerateRequestsPerDayPerProjectPerModel-FreeTier'}]}]}}).kind, 'quota');
      expect(err(400, {'error': {'status': 'INVALID_ARGUMENT', 'message': 'API key not valid. Please pass a valid API key.'}}).kind, 'key');
      expect(err(404, {'error': {'status': 'NOT_FOUND', 'message': 'models/x is not found'}}).kind, 'model');
      expect(err(503, {'error': {'status': 'UNAVAILABLE'}}).kind, 'server');
      expect(err(200, {'promptFeedback': {'blockReason': 'SAFETY'}}).kind, 'blocked');
    });
    test('請求內容：沒有參數的函式不帶 parameters、不帶控制車輛的函式', () {
      final b = GeminiClient.requestBody([GeminiClient.userText('截圖')]);
      final decls = ((b['tools'] as List).single as Map)['functionDeclarations'] as List;
      final names = decls.map((d) => (d as Map)['name']).toSet();
      expect(names, {'take_screenshot', 'start_recording', 'stop_recording', 'get_vehicle_status',
          'get_weather', 'get_current_road', 'search_nearby_places'});
      for (final d in decls.cast<Map>()) {
        final params = d['parameters'] as Map?;
        if (params != null) expect((params['properties'] as Map).isNotEmpty, isTrue, reason: '${d['name']}');
      }
      expect(GeminiClient.requestBody([], tools: false).containsKey('tools'), isFalse);
    });
  });

  group('天氣 / 車速（沒有 Gemini 時本機回答）', () {
    test('問題種類', () {
      expect(parseQueryIntent('今天天氣怎樣'), QueryIntent.weather);
      expect(parseQueryIntent('等一下會下雨嗎'), QueryIntent.weather);
      expect(parseQueryIntent('前方路況'), isNull);
      expect(parseQueryIntent('前面塞不塞車'), isNull);
      expect(parseQueryIntent('前方車速多少'), isNull);
      expect(parseQueryIntent('現在車速多少'), QueryIntent.speed);
      expect(parseQueryIntent('講個笑話'), isNull);
      expect(parseQueryIntent('我現在在哪條路'), QueryIntent.road);
      expect(parseQueryIntent('這是什麼路'), QueryIntent.road);
      expect(parseQueryIntent('附近有停車場嗎'), QueryIntent.poi);
      expect(parseQueryIntent('停車場在哪'), QueryIntent.poi);
      expect(parseQueryIntent('哪裡塞車'), isNull);
    });
    test('天氣摘要', () {
      final w = WeatherService.summarize({
        'current': {'temperature_2m': 22.4, 'apparent_temperature': 21.6, 'relative_humidity_2m': 80,
            'precipitation': 0.0, 'weather_code': 3, 'wind_speed_10m': 9.3},
        'hourly': {
          'time': ['2026-11-24T16:00', '2026-11-24T17:00', '2026-11-24T18:00', '2026-11-24T19:00'],
          'precipitation_probability': [10, 40, 60, 90],
          'weather_code': [3, 61, 61, 63],
        },
        'daily': {
          'time': ['2026-11-24', '2026-11-25'],
          'weather_code': [61, 1],
          'temperature_2m_max': [24.1, 25.0],
          'temperature_2m_min': [18.2, 17.9],
          'precipitation_probability_max': [90, 10],
        },
      }, place: '台中市西屯區', now: DateTime(2026, 11, 24, 16, 30));
      expect((w['now'] as Map)['weather'], '陰');
      expect((w['now'] as Map)['temperature_c'], 22);
      // 16、17、18 點三個小時（19 點不算）
      expect((w['next_3_hours'] as Map)['max_rain_probability_percent'], 60);
      expect((w['tomorrow'] as Map)['max_c'], 25);
      expect(WeatherService.spokenSummary(w), '台中市西屯區現在陰，22度，今天18到24度，未來三小時降雨機率60%');
    });
  });

  group('所在道路', () {
    test('方向', () {
      expect(VoiceAssistant.compassText(0), '往北');
      expect(VoiceAssistant.compassText(178), '往南');
      expect(VoiceAssistant.compassText(350), '往北');
      expect(VoiceAssistant.compassText(95), '往東');
    });
    test('道路一句話', () {
      expect(VoiceAssistant.spokenRoad({'available': true, 'street_from_map': '中山路', 'city': '新北市', 'heading': '往南'}),
          '目前在新北市中山路，往南');
      expect(VoiceAssistant.spokenRoad({'available': true, 'street_from_map': '台灣大道', 'city': '臺中市'}),
          '目前在臺中市台灣大道');
    });
  });

  group('停車場改用 Google 地圖搜尋', () {
    test('各種問法', () {
      for (final q in ['附近有停車場嗎', '停車場在哪', '請幫我導航到最近的停車場', '附近佗位通停', '哪裡可以停車']) {
        expect(parseQueryIntent(q), QueryIntent.poi, reason: q);
        expect(parsePoi(q)?.query, '停車場', reason: q);
      }
    });
  });

  test('太平洋時間日期（每日額度重置）', () {
    // 台灣 2026-11-24 15:30（UTC 07:30）= 太平洋 11-23 23:30（冬令 UTC−8）
    expect(GeminiConfig.pacificDay(DateTime.utc(2026, 11, 24, 7, 30)), '2026-11-23');
    // 台灣 16:30（UTC 08:30）= 太平洋 11-24 00:30 → 已重置
    expect(GeminiConfig.pacificDay(DateTime.utc(2026, 11, 24, 8, 30)), '2026-11-24');
    // 夏令（UTC−7）：UTC 07:30 = 太平洋 00:30
    expect(GeminiConfig.pacificDay(DateTime.utc(2026, 7, 1, 7, 30)), '2026-07-01');
  });

  group('查詢類問題本機優先', () {
    test('哪些交給 Gemini', () {
      expect(localQueryFirst('前方路況'), isTrue);
      expect(localQueryFirst('現在車速多少'), isTrue);
      expect(localQueryFirst('台中明天會下雨嗎'), isTrue);
      expect(localQueryFirst('前車為什麼一直煞車'), isFalse);
      expect(localQueryFirst('截圖然後告訴我車速'), isFalse);
      expect(localQueryFirst('明天要出門要不要帶傘比較好'), isFalse);
    });
    test('天氣地名', () {
      expect(weatherPlace('今天天氣怎樣'), isNull);
      expect(weatherPlace('等一下會下雨嗎'), isNull);
      expect(weatherPlace('我這邊會下雨嗎'), isNull);
      expect(weatherPlace('台中天氣'), '台中');
      expect(weatherPlace('墾丁明天會下雨嗎'), '墾丁');
      expect(weatherPlace('高雄現在幾度'), '高雄');
      expect(asksTomorrow('墾丁明天會下雨嗎'), isTrue);
    });
    test('明天天氣一句話', () {
      final w = {'place': '墾丁', 'now': {'weather': '晴'}, 'tomorrow': {'weather': '短暫陣雨', 'min_c': 22, 'max_c': 28,
          'rain_probability_percent': 70}};
      expect(WeatherService.spokenSummary(w, tomorrow: true), '墾丁明天短暫陣雨，22到28度，降雨機率70%');
    });
  });

  group('台灣口語 / 台語', () {
    test('截圖 / 錄影', () {
      expect(parseLocalCommand('擷圖'), const LocalCommand(LocalAction.screenshot));
      expect(parseLocalCommand('幫我翕相'), const LocalCommand(LocalAction.screenshot));
      expect(parseLocalCommand('拍謝'), isNull);
      expect(parseLocalCommand('可以開始錄影嗎'), const LocalCommand(LocalAction.startRecording));
      expect(parseLocalCommand('有咧錄無'), const LocalCommand(LocalAction.recordingStatus));
      expect(parseLocalCommand('免錄矣'), const LocalCommand(LocalAction.stopRecording));
      expect(parseLocalCommand('停掉'), const LocalCommand(LocalAction.stopRecording));
    });
    test('查詢種類', () {
      expect(parseQueryIntent('今仔日會落雨無'), QueryIntent.weather);
      expect(parseQueryIntent('明仔載風颱會來無'), QueryIntent.weather);
      expect(parseQueryIntent('頭前有窒車無'), isNull);
      expect(parseQueryIntent('前面好不好走'), isNull);
      expect(parseQueryIntent('前面怎麼了'), isNull);
      expect(parseQueryIntent('這馬駛偌緊'), QueryIntent.speed);
      expect(parseQueryIntent('阮這馬佇佗位'), QueryIntent.road);
      expect(parseQueryIntent('這是國道幾號'), QueryIntent.road);
      expect(parseQueryIntent('附近佗位通停'), QueryIntent.poi);
      expect(parseQueryIntent('附近哪裡有加油站'), QueryIntent.poi);
      expect(asksTomorrow('明仔載會落雨無'), isTrue);
      expect(weatherPlace('台南明仔載會落雨無'), '台南');
    });
  });

  group('本機報時（國台語）', () {
    final now = DateTime(2026, 11, 24, 18, 32); // 星期二
    test('問法', () {
      expect(parseQueryIntent('現在幾點'), QueryIntent.time);
      expect(parseQueryIntent('這馬幾點矣'), QueryIntent.time);
      expect(parseQueryIntent('今天幾號'), QueryIntent.time);
      expect(parseQueryIntent('今仔日禮拜幾'), QueryIntent.time);
      expect(parseQueryIntent('明仔載拜幾'), QueryIntent.time);
      expect(parseQueryIntent('這是國道幾號'), QueryIntent.road);
      expect(parseQueryIntent('明天幾點會下雨'), QueryIntent.weather);
      expect(parseQueryIntent('超商幾點關門'), QueryIntent.poi); // 打開地圖找超商
    });
    test('回答', () {
      expect(spokenTime(now, '現在幾點'), '現在是晚上 6 點 32 分');
      expect(spokenTime(now, '這馬幾點矣'), '現在是晚上 6 點 32 分');
      expect(spokenTime(now, '今天幾號'), '今天是 11 月 24 日，星期二');
      expect(spokenTime(now, '明仔載拜幾'), '明天是 11 月 25 日，星期三');
      expect(spokenTime(now, '今天幾號現在幾點'), '現在是晚上 6 點 32 分，今天是 11 月 24 日，星期二');
      expect(spokenTime(DateTime(2026, 11, 24, 12, 0), '幾點了'), '現在是中午 12 點整');
      expect(spokenTime(DateTime(2026, 11, 24, 0, 5), '幾點'), '現在是凌晨 12 點 5 分');
      expect(spokenTime(DateTime(2026, 12, 31, 9, 15), '明天幾號'), '明天是 1 月 1 日，星期五');
    });
    test('Gemini 系統提示附上手機時間', () {
      final b = GeminiClient.requestBody([GeminiClient.userText('x')], now: now);
      final text = ((b['systemInstruction'] as Map)['parts'] as List).first['text'] as String;
      expect(text.endsWith('2026-11-24 星期二 18:32'), isTrue);
    });
  });

  group('附近地點（打開 Google 地圖，國台語）', () {
    test('種類與品牌', () {
      for (final (q, label) in [
        ('附近哪裡有加油站', '加油站'), ('快沒油了', '加油站'), ('佗位有油站', '加油站'), ('欲加油', '加油站'),
        ('附近有沒有麥當勞', '麥當勞'), ('附近有7-11嗎', '7-ELEVEN'), ('附近的中油', '中油加油站'),
        ('我想上廁所', '廁所'), ('欲放尿', '廁所'), ('便所佇佗', '廁所'),
        ('附近有什麼好吃的', '餐廳'), ('前面有什麼好吃的', '餐廳'), ('腹肚枵矣', '餐廳'), ('欲食晝', '餐廳'),
        ('附近有咖啡店嗎', '咖啡店'), ('最近的休息站', '休息站'),
      ]) {
        expect(parseQueryIntent(q), QueryIntent.poi, reason: q);
        expect(parsePoi(q)?.label, label, reason: q);
      }
    });
    test('吃什麼、加油充電、景點要分清楚（早餐店不能變成餐廳）', () {
      for (final (q, query) in [
        ('附近的早餐店', '早餐店'), ('我想吃早餐', '早餐店'), ('欲食早頓', '早餐店'), ('附近有早午餐嗎', '早午餐'),
        ('附近的牛肉麵', '牛肉麵'), ('想吃火鍋', '火鍋'), ('哪裡有雞排', '雞排'), ('想喝珍奶', '手搖飲'),
        ('附近的飲料店', '飲料店'), ('宵夜要吃什麼', '宵夜'), ('附近有素食嗎', '素食'), ('附近有pizza嗎', '披薩'),
        ('附近有沒有五金行', '五金行'), ('最近的眼鏡行在哪', '眼鏡行'), ('附近的義式餐廳', '義式餐廳'),
        ('附近有寵物醫院嗎', '動物醫院'), ('附近有什麼好吃的', '餐廳'),
        // 廁所（最重要）：加油站 / 超商的廁所也是找廁所
        ('加油站的廁所', '廁所'), ('超商有廁所嗎', '廁所'), ('我好想尿尿', '廁所'), ('我快忍不住了', '廁所'),
        ('肚子痛想上大號', '廁所'), ('附近有公廁嗎', '廁所'), ('哪裡有洗手間', '廁所'), ('我尿急', '廁所'),
        ('我拉肚子', '廁所'), ('附近有WC嗎', '廁所'), ('欲放尿', '廁所'), ('腹肚痛', '廁所'), ('便所佇佗', '廁所'),
        // 廁所優先於品牌
        ('全家有廁所嗎', '廁所'), ('中油的洗手間', '廁所'),
        // 飲料店品牌（國字數字、大小寫、Mr.Wish 標點）
        ('附近有50嵐嗎', '50嵐'), ('五十嵐在哪', '50嵐'), ('附近的清心', '清心福全'), ('想喝coco', 'CoCo都可'),
        ('附近有迷客夏嗎', '迷客夏'), ('可不可熟成在哪', '可不可熟成紅茶'), ('附近有得正嗎', '得正'), ('附近有麻古嗎', '麻古茶坊'),
        ('附近有茶湯會嗎', '茶湯會'), ('Mr.Wish在哪', 'Mr. Wish 鮮果茶玩家'), ('附近的comebuy', 'COMEBUY'),
        ('想喝奶茶', '手搖飲'), ('附近有果汁店嗎', '果汁店'), ('附近有伯朗咖啡嗎', '伯朗咖啡'),
        // 加油站 / 充電站的各種說法
        ('我要加95', '加油站'), ('油燈亮了', '加油站'), ('欲入油', '加油站'), ('附近的山隆', '山隆加油站'),
        ('附近有充電站嗎', '電動車充電站'), ('我的車要充電', '電動車充電站'), ('哪裡有超充', '電動車充電站'),
        ('附近有特斯拉超充嗎', 'Tesla 超級充電站'), ('附近有U-POWER嗎', 'U-POWER 充電站'), ('哪裡可以換電池', 'Gogoro 換電站'),
        // 景點
        ('附近有什麼景點', '景點'), ('附近有什麼好玩的', '景點'), ('附近有老街嗎', '老街'), ('想去泡湯', '溫泉'),
        ('附近有步道嗎', '步道'), ('欲去𨑨迌', '景點'), ('哪裡可以露營', '露營區'), ('附近有海邊嗎', '海灘'),
      ]) {
        expect(parseQueryIntent(q), QueryIntent.poi, reason: q);
        expect(parsePoi(q)?.query, query, reason: q);
      }
      for (final q in ['哪裡有車禍', '我在哪個區', '我現在在哪裡', '最近的交流道', '手機要充電', '油量還剩多少',
          '前面走走停停', '湖口交流道塞嗎', '加油', '可不可以導航', '去哪都可以', '這樣說得正確嗎']) {
        expect(parsePoi(q), isNull, reason: q);
      }
    });
    test('不是問地點', () {
      expect(parsePoi('前面有警察嗎'), isNull); // 問測速，不是找派出所
      expect(parsePoi('手機沒電了'), isNull);
      expect(parseQueryIntent('前面怎麼了'), isNull);
      expect(parseQueryIntent('附近停車場'), QueryIntent.poi);
    });
    test('Gemini 函式宣告有 search_nearby_places', () {
      final b = GeminiClient.requestBody([GeminiClient.userText('x')]);
      final decls = ((b['tools'] as List).single as Map)['functionDeclarations'] as List;
      expect(decls.map((d) => (d as Map)['name']), contains('search_nearby_places'));
    });
  });
}
