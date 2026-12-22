// comma 車型選擇（dragonpilot dashy serverd，port 5088）
//
// 對照 dp0111pre dragonpilot/dashy/serverd.py：
//   GET  /api/models          → {"model_list": {品牌: [車型, …]}, "selected_model": "TOYOTA_COROLLA_TSS2" | ""}
//   POST /api/models/select   body {"selected_model": "<車型>" | "[AUTO]"}；"[AUTO]" 或空字串 = 清除（自動偵測）
// 寫入的是 comma 參數 dp_dev_model_selected；launch_chffrplus.sh 的 set_model_fingerprint 在開機啟動時讀取，
// 設定 FINGERPRINT / SKIP_FW_QUERY → **comma 重新開機後才生效**。
// serverd 是 always_run，offroad 也能用。
//
// sunnypilot：opviewd（同樣 port 5088，開啟 OpviewEnabled 後 offroad 也執行）提供相同的兩個端點，
// 寫入 CarPlatformBundle，下次發動生效（不需重開機）；回應多帶 "apply_hint"（何時生效），opview 直接顯示。

import 'dart:convert';
import 'package:http/http.dart' as http;

import 'comma_host.dart';
import 'package:opview/common/i18n.dart';

const commaSettingsPort = 5088;
const autoModel = '[AUTO]';
String get defaultApplyHint => tr('comma 重新開機後生效', 'Takes effect after comma restarts');

class CommaModels {
  final Map<String, List<String>> byBrand; // 品牌 → 車型（已排序）
  final String selected;                   // 空字串 = 自動偵測
  final String? applyHint;                 // 變更後何時生效（sp opviewd 提供；dp 沒有 → 用預設文字）
  const CommaModels(this.byBrand, this.selected, {this.applyHint});

  /// 變更車型後的生效說明
  String get applyText => applyHint ?? defaultApplyHint;

  /// 已選車型所屬品牌；找不到（或自動偵測）回傳 null
  String? brandOf(String model) {
    for (final e in byBrand.entries) {
      if (e.value.contains(model)) return e.key;
    }
    return null;
  }
}

class CommaApiException implements Exception {
  final String message;
  CommaApiException(this.message);
  @override
  String toString() => message;
}

CommaModels parseModels(Map<String, dynamic> json) {
  final raw = json['model_list'];
  final out = <String, List<String>>{};
  if (raw is Map) {
    raw.forEach((k, v) {
      if (v is List) {
        final models = v.map((e) => e.toString()).where((e) => e.isNotEmpty).toList()..sort();
        if (models.isNotEmpty) out[k.toString()] = models;
      }
    });
  }
  final sorted = Map.fromEntries(out.entries.toList()..sort((a, b) => a.key.compareTo(b.key)));
  final hint = json['apply_hint'];
  return CommaModels(sorted, (json['selected_model'] ?? '').toString(),
      applyHint: hint is String && hint.isNotEmpty ? hint : null);
}

// 註：URL 一律用 Uri(host: …) 組，IPv6（含 link-local 的 %wlan0）會自動加中括號與編碼；
// IPv6 連不到時改試已知的 IPv4（withCommaHost，見 comma_host.dart）；
// 之前用字串 'http://$host:5088' 遇到 fe80::…%wlan0 會 FormatException。

/// 讀車型失敗的簡短原因（主畫面只顯示這一句，完整錯誤寫 log）
String shortCommaError(Object e) {
  final t = e.toString();
  if (e is CommaApiException) return t;
  if (t.contains('TimeoutException')) return tr('comma 沒有回應', 'comma did not respond');
  if (t.contains('Connection refused')) return tr('comma 設定服務未啟動', 'The comma settings service is not running');
  if (t.contains('No route to host') || t.contains('Network is unreachable')) return tr('連不到 comma', 'Can\'t reach comma');
  if (t.contains('FormatException')) return tr('comma 位址格式錯誤', 'Invalid comma address');
  return tr('連不到 comma', 'Can\'t reach comma');
}

Future<CommaModels> fetchCommaModels(String host) => withCommaHost(host, _fetchCommaModels);

Future<CommaModels> _fetchCommaModels(String host) async {
  final r = await http
      .get(Uri(scheme: 'http', host: host, port: commaSettingsPort, path: '/api/models'))
      .timeout(const Duration(seconds: 5));
  if (r.statusCode != 200) throw CommaApiException(tr('comma 回應 ${r.statusCode}', 'comma returned ${r.statusCode}'));
  final body = jsonDecode(utf8.decode(r.bodyBytes));
  if (body is! Map<String, dynamic>) throw CommaApiException(tr('車型清單格式不正確', 'Invalid car model list'));
  return parseModels(body);
}

/// model：車型字串；null / [autoModel] = 自動偵測
Future<void> selectCommaModel(String host, String? model) => withCommaHost(host, (h) => _selectCommaModel(h, model));

Future<void> _selectCommaModel(String host, String? model) async {
  final r = await http
      .post(Uri(scheme: 'http', host: host, port: commaSettingsPort, path: '/api/models/select'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({'selected_model': model ?? autoModel}))
      .timeout(const Duration(seconds: 5));
  if (r.statusCode != 200) throw CommaApiException(tr('儲存失敗（${r.statusCode}）', 'Save failed (${r.statusCode})'));
}
