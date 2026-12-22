// Gemini 語音助理設定（2026-11-24）
// 開關、模型、錄影上限存在 SharedPreferences；API 金鑰存在 flutter_secure_storage（不寫進 log）。
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:opview/common/i18n.dart';

/// 設定頁的模型選項（免費方案可用、延遲低的優先）。名稱可能隨 Google 更新而變，可在設定頁自行輸入。
const geminiModelChoices = <String>[
  'gemini-3.1-flash-lite',
  'gemini-3.5-flash-lite',
  'gemini-3.5-flash',
  'gemini-2.5-flash',
];
const geminiDefaultModel = 'gemini-3.1-flash-lite';

/// 錄影上限（秒）：說「開始錄影」沒講秒數時，到這個時間自動停止
const recordLimitChoices = <int>[60, 180, 300, 600];
const recordDefaultLimit = 300;

/// 說話速度（倍率）：語音助理、起步提醒共用（2026-11-24 依使用者）。原本固定 1.4 太快，預設改 1.25
const speechRateChoices = <double>[0.9, 1.0, 1.1, 1.25, 1.4];
const speechRateDefault = 1.25;
String speechRateLabel(double r) => switch (r) {
      0.9 => tr('很慢（0.9 倍）', 'Very slow (0.9×)'),
      1.0 => tr('慢（1.0 倍）', 'Slow (1.0×)'),
      1.1 => tr('稍慢（1.1 倍）', 'Slightly slow (1.1×)'),
      1.25 => tr('中等（1.25 倍，預設）', 'Medium (1.25×, default)'),
      _ => tr('快（${r.toStringAsFixed(1)} 倍）', 'Fast (${r.toStringAsFixed(1)}×)'),
    };

class GeminiConfig extends ChangeNotifier {
  GeminiConfig._();
  static final instance = GeminiConfig._();
  static const _storage = FlutterSecureStorage();
  static const _keyName = 'opview_gemini_api_key_v1';

  /// 顯示語音按鈕（關閉時截圖 / 錄影也不能用語音觸發）
  bool enabled = false;
  String model = geminiDefaultModel;
  int recordLimitSec = recordDefaultLimit;
  double speechRate = speechRateDefault;
  /// 失敗時自動換模型（每個模型的免費額度分開算；伺服器忙碌通常只有某個模型）
  bool autoFallback = true;

  // ---- 今天的請求次數（太平洋時間午夜重置，同 Google 的每日額度；只是手機自己算的參考值）----
  String _usageDay = '';
  int requestsToday = 0;
  Map<String, int> requestsByModel = {};
  String _apiKey = '';
  bool loaded = false;

  bool get hasKey => _apiKey.trim().isNotEmpty;
  String get apiKey => _apiKey.trim();

  SharedPreferences? _prefs;
  Future<void>? _loading;
  Future<void> load() => _loading ??= _load();

  Future<void> _load() async {
    try {
      final p = await SharedPreferences.getInstance();
      _prefs = p;
      enabled = p.getBool('gemini_enabled') ?? false;
      final m = p.getString('gemini_model');
      model = (m == null || m.trim().isEmpty) ? geminiDefaultModel : m.trim();
      final lim = p.getInt('gemini_record_limit');
      recordLimitSec = lim != null && recordLimitChoices.contains(lim) ? lim : recordDefaultLimit;
      final rate = p.getDouble('gemini_speech_rate');
      speechRate = rate != null && speechRateChoices.contains(rate) ? rate : speechRateDefault;
      _sendSpeechRate();
      autoFallback = p.getBool('gemini_auto_fallback') ?? true;
      _usageDay = p.getString('gemini_usage_day') ?? '';
      requestsToday = p.getInt('gemini_usage_total') ?? 0;
      requestsByModel = {
        for (final e in (p.getStringList('gemini_usage_models') ?? const <String>[]))
          if (e.contains('=')) e.split('=').first: int.tryParse(e.split('=').last) ?? 0,
      };
      _rollUsageDay();
      _apiKey = await _storage.read(key: _keyName) ?? '';
    } catch (e) {
      debugPrint('[opview] Gemini 設定讀取失敗：${e.runtimeType}');
    }
    loaded = true;
    notifyListeners();
  }

  void setEnabled(bool v) {
    enabled = v;
    _prefs?.setBool('gemini_enabled', v);
    notifyListeners();
  }

  void setModel(String v) {
    final m = v.trim();
    model = m.isEmpty ? geminiDefaultModel : m;
    _prefs?.setString('gemini_model', model);
    notifyListeners();
  }

  void setRecordLimit(int sec) {
    if (!recordLimitChoices.contains(sec)) return;
    recordLimitSec = sec;
    _prefs?.setInt('gemini_record_limit', sec);
    notifyListeners();
  }

  void setAutoFallback(bool v) {
    autoFallback = v;
    _prefs?.setBool('gemini_auto_fallback', v);
    notifyListeners();
  }

  /// 太平洋時間的日期（美國夏令時間：3 月第二個星期日 ~ 11 月第一個星期日為 UTC−7，其他 UTC−8）
  static String pacificDay(DateTime nowUtc) {
    final u = nowUtc.toUtc();
    DateTime nthSunday(int year, int month, int n) {
      var d = DateTime.utc(year, month, 1);
      while (d.weekday != DateTime.sunday) {
        d = d.add(const Duration(days: 1));
      }
      return d.add(Duration(days: 7 * (n - 1)));
    }
    // 切換時刻：當地 02:00（夏令開始 = UTC 10:00，結束 = UTC 09:00）
    final dstStart = nthSunday(u.year, 3, 2).add(const Duration(hours: 10));
    final dstEnd = nthSunday(u.year, 11, 1).add(const Duration(hours: 9));
    final off = !u.isBefore(dstStart) && u.isBefore(dstEnd) ? 7 : 8;
    final p = u.subtract(Duration(hours: off));
    return '${p.year}-${p.month.toString().padLeft(2, '0')}-${p.day.toString().padLeft(2, '0')}';
  }

  void _rollUsageDay() {
    final today = pacificDay(DateTime.now());
    if (_usageDay == today) return;
    _usageDay = today;
    requestsToday = 0;
    requestsByModel = {};
  }

  /// 每送一次 Gemini 請求呼叫一次（成功或失敗都算：失敗的請求通常也算進每分鐘限制）
  void countRequest(String m) {
    _rollUsageDay();
    requestsToday++;
    requestsByModel[m] = (requestsByModel[m] ?? 0) + 1;
    final p = _prefs;
    if (p != null) {
      p.setString('gemini_usage_day', _usageDay);
      p.setInt('gemini_usage_total', requestsToday);
      p.setStringList('gemini_usage_models', [for (final e in requestsByModel.entries) '${e.key}=${e.value}']);
    }
    notifyListeners();
  }

  String get usageText {
    _rollUsageDay();
    if (requestsToday == 0) return tr('今天還沒有請求', 'No requests today');
    final per = requestsByModel.entries.map((e) => '${e.key} ${e.value}').join(tr('、', ', '));
    return tr('今天約 $requestsToday 次請求（$per）', 'About $requestsToday requests today ($per)');
  }

  void setSpeechRate(double r) {
    if (!speechRateChoices.contains(r)) return;
    speechRate = r;
    _prefs?.setDouble('gemini_speech_rate', r);
    _sendSpeechRate();
    notifyListeners();
  }

  /// 告訴 Android 端（語音引擎與預先合成用；語速變了才會重新合成）
  void _sendSpeechRate() {
    const MethodChannel('org.dragonpilot.opview/system')
        .invokeMethod<String>('setSpeechRate', speechRate)
        .then((r) { if (r != null && !r.contains('沒有變')) debugPrint('[opview] $r'); })
        .catchError((Object _) => null);
  }

  Future<void> setApiKey(String key) async {
    _apiKey = key.trim();
    if (_apiKey.isEmpty) {
      await _storage.delete(key: _keyName);
    } else {
      await _storage.write(key: _keyName, value: _apiKey);
    }
    notifyListeners();
  }
}
