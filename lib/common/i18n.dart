// 介面語言（dp1.0）：繁體中文 / English，自動（跟隨手機系統語言）或手動指定
//
//   tr('中文', 'English')  依目前語言回傳其中一個；兩個字串都寫在使用的地方，方便對照
//   自動：手機系統語言是中文（zh-*）→ 繁體中文，其他語言 → English。系統語言在 App 執行中改變也會跟著換
//   手動：顯示設定「語言、帳號與工具 → 語言」或主畫面「版面設定」旁的語言按鈕
//
// 切換後 App 不用重開：app.dart 監聽 [AppLang.instance] 後重建整個畫面樹，並通知 Android 端
// （原生文字、通知、語音合成與語音辨識的語言，見 setLanguage）。log（debugPrint）固定中文，給開發者看。
import 'dart:ui' show Locale, PlatformDispatcher;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum LangMode { auto, zh, en }

class AppLang extends ChangeNotifier {
  AppLang._();
  static final instance = AppLang._();
  static const prefKey = 'viewer_language';
  static const _channel = MethodChannel('org.dragonpilot.opview/system');

  LangMode _mode = LangMode.auto;
  LangMode get mode => _mode;

  // 還沒讀設定前（以及單元測試）是中文
  bool _en = false;

  /// 目前介面是不是英文
  static bool get isEn => instance._en;

  /// 語音辨識 / 語音合成用的語言代碼
  static String get speechLocale => isEn ? 'en-US' : 'zh-TW';

  /// 自動模式：系統語言是中文就用中文，其他一律英文
  static bool resolveEn(LangMode mode, Locale system) => switch (mode) {
    LangMode.zh => false,
    LangMode.en => true,
    LangMode.auto => system.languageCode != 'zh',
  };

  /// App 啟動時呼叫（runApp 之前）
  Future<void> load() async {
    try {
      final p = await SharedPreferences.getInstance();
      final name = p.getString(prefKey);
      _mode = LangMode.values.firstWhere((m) => m.name == name, orElse: () => LangMode.auto);
    } catch (e) {
      debugPrint('[opview] 語言設定讀取失敗：${e.runtimeType}');
    }
    _apply(force: true);
  }

  Future<void> setMode(LangMode mode) async {
    _mode = mode;
    _apply(force: true);
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString(prefKey, mode.name);
    } catch (e) {
      debugPrint('[opview] 語言設定儲存失敗：${e.runtimeType}');
    }
  }

  /// 系統語言改變（app.dart didChangeLocales）
  void systemLocaleChanged() => _apply();

  void _apply({bool force = false}) {
    final en = resolveEn(_mode, PlatformDispatcher.instance.locale);
    if (!force && en == _en) return;
    _en = en;
    debugPrint('[opview] 介面語言：${en ? 'English' : '繁體中文'}（${_mode.name}）');
    _channel.invokeMethod<void>('setLanguage', en ? 'en' : 'zh').catchError((Object _) {});
    notifyListeners();
  }

  /// 測試用：直接指定語言
  @visibleForTesting
  void debugSet(LangMode mode) {
    _mode = mode;
    _en = mode == LangMode.en;
    notifyListeners();
  }
}

/// 依目前語言選字串
String tr(String zh, String en) => AppLang.isEn ? en : zh;

final _han = RegExp(r'[\u3400-\u9fff\uf900-\ufaff]|[\ud840-\ud87f][\udc00-\udfff]');

/// 字串裡有沒有漢字（語音辨識結果是中文還是英文）
bool hasHan(String s) => _han.hasMatch(s);

/// 標題字距：中文拉開 [zh]，英文字母不拉開（拉開會太寬、不好讀）
double cjkSpacing(double zh) => AppLang.isEn ? .2 : zh;
