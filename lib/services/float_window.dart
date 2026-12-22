// 懸浮窗（狙擊鏡，2026-12-10）— Dart 端
//
// 離開 opview 畫面（切到導航等其他 App）時，Android 端（OpviewFloatWindow.kt）在所有 App 上層畫一顆狙擊鏡。
// 這裡負責：
//   ・設定（floatConfig）：要不要顯示（設定開啟且在 opview 畫面）、大小、不透明度、介面主色、停等起步開關、
//     瞄準鏡圖示（原本小車 / 豬 / 羊 / 雞）
//   ・狀態（floatState）：每 100 ms 從 UIState 算一次，有變化才送
//       lead  0 未鎖定（白色、沒有小車）/ 1 已鎖定（介面主色＋白色小車）/ 2 車距 < 20 m（紅色，寫死）
//       dist  車距文字（狙擊鏡正下方），沒有前車為「-- m」
//       alert 前車起步 / 綠燈起步（3 秒，與道路畫面的起步提醒同一個事件）
//       standstill 停等計時 m:ss（不看「車輛停等計時」開關；起步提醒出現時由提醒取代）
//   ・權限：「顯示在其他應用程式上層」
// 懸浮窗開啟時，離開 App 也保持連線（app.dart _wantBackground → 前景服務），否則沒有資料可顯示。

import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:opview/selfdrive/ui/ui_state.dart';
import 'package:opview/selfdrive/ui/ui_palette.dart';
import 'package:opview/services/stop_go_alerts.dart';
import 'package:opview/services/viewer_settings.dart';
import 'package:opview/common/i18n.dart';

const _channel = MethodChannel('org.dragonpilot.opview/system');

/// 車距小於這個值狙擊鏡改紅色（m，寫死）
const floatCloseDist = 20.0;

/// 大小（狙擊鏡直徑 dp）：小 / 中 / 大
const floatSizes = [56.0, 68.0, 84.0];
List<String> get floatSizeLabels => AppLang.isEn ? const ['S', 'M', 'L'] : const ['小', '中', '大'];

/// 瞄準鏡中間的圖示（鎖定前車時顯示）：id、名稱
///   car 原本白色小車 / pig 豬 / sheep 羊 / chicken 雞（卡通大頭，自行繪製）
/// 圖片在 android/app/src/main/res/drawable-nodpi/（float_pig.png、float_sheep.png、float_chicken.png）
List<(String, String)> get floatIcons => <(String, String)>[
  ('car', tr('原本小車', 'Original car')), ('pig', tr('豬', 'Pig')), ('sheep', tr('羊', 'Sheep')), ('chicken', tr('雞', 'Chicken')),
];

/// 懸浮窗狀態（純資料，方便測試）
@immutable
class FloatState {
  final int lead;
  final String dist;
  final String? alert;
  final String? standstill;
  const FloatState({required this.lead, required this.dist, this.alert, this.standstill});

  Map<String, Object?> toMap() =>
      {'lead': lead, 'dist': dist, 'alert': alert, 'standstill': standstill};

  @override
  bool operator ==(Object other) => other is FloatState && other.lead == lead && other.dist == dist &&
      other.alert == alert && other.standstill == standstill;
  @override
  int get hashCode => Object.hash(lead, dist, alert, standstill);
  @override
  String toString() => 'FloatState(${toMap()})';
}

/// 前車狀態：0 未鎖定 / 1 已鎖定 / 2 車距 < 20 m
int floatLeadLevel(double? d) => d == null || !d.isFinite ? 0 : d < floatCloseDist ? 2 : 1;

/// 車距文字（m，四捨五入到整數；沒有前車為「-- m」）
String floatDistText(double? d) => d == null || !d.isFinite ? '-- m' : '${d < 0 ? 0 : d.round()} m';

/// 從 UIState 算懸浮窗狀態
FloatState floatStateOf(UIState s, {StopGoAlerts? alerts}) {
  final a = alerts ?? StopGoAlerts.instance;
  final connected = s.isConnected;
  final d = connected ? s.leadDistance : null;
  final kind = connected ? a.activeAlert : null;
  final sec = connected && kind == null ? a.standstillSecondsAny : null;
  return FloatState(
    lead: floatLeadLevel(d),
    dist: floatDistText(d),
    alert: kind == null ? null : kind == StopGoKind.greenLight ? 'green' : 'lead',
    standstill: sec == null ? null : formatStandstill(sec),
  );
}

class FloatWindow {
  FloatWindow._();
  static final FloatWindow instance = FloatWindow._();

  /// 是否已允許「顯示在其他應用程式上層」（設定畫面顯示狀態用）。
  /// null = 還沒查（剛打開 App）：設定畫面不顯示「尚未允許」，避免查詢結果回來前誤報（2026-12-10）
  final permitted = ValueNotifier<bool?>(null);

  Timer? _timer;
  UIState? _state;
  FloatState? _sent;
  Map<String, Object?>? _sentConfig;

  /// 設定 / 畫面變更（app.dart）：[wanted] = 設定開啟且在 opview 畫面
  void configure(ViewerSettings st, {required bool wanted, required UIState state}) {
    _state = state;
    final cfg = <String, Object?>{
      'wanted': wanted,
      'size': floatSizes[st.floatSize.clamp(0, 2)],
      'opacity': st.floatOpacity,
      'accent': UiPalette.current.accent.toARGB32(),
      'stopGo': st.floatStopGo,
      'icon': st.floatIcon,
    };
    if (!mapEquals(cfg, _sentConfig)) {
      _sentConfig = cfg;
      unawaited(_invoke('floatConfig', cfg));
    }
    if (wanted) {
      _timer ??= Timer.periodic(const Duration(milliseconds: 100), (_) => _push());
      _push();
      unawaited(refreshPermission());
    } else {
      _timer?.cancel();
      _timer = null;
      _sent = null;
    }
  }

  void _push() {
    final s = _state;
    if (s == null) return;
    final f = floatStateOf(s);
    if (f == _sent) return;
    _sent = f;
    unawaited(_invoke('floatState', f.toMap()));
  }

  /// 向 Android 查詢權限。查詢失敗（通道錯誤）時保留原本的值，不當成「未允許」
  Future<bool> refreshPermission() async {
    try {
      final v = await _channel.invokeMethod<bool>('floatCanDraw');
      if (v != null) permitted.value = v;
    } on PlatformException {
      // 保留原值
    } on MissingPluginException {
      // 測試 / 非 Android
    }
    return permitted.value ?? false;
  }

  Future<void> openPermission() => _invoke('floatOpenPermission', null);

  /// 打開「啟用懸浮窗」時呼叫：重新向 Android 查詢，**確定未允許**才跳到系統設定頁；
  /// 已允許、或查詢失敗（不知道）都不跳（2026-12-10 依使用者：已開啟權限就不用跳轉）
  Future<void> requestIfNeeded() async {
    bool? v;
    try {
      v = await _channel.invokeMethod<bool>('floatCanDraw');
    } on PlatformException {
      v = null;
    } on MissingPluginException {
      v = null;
    }
    if (v != null) permitted.value = v;
    if (v == false) await openPermission();
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
    unawaited(_invoke('floatConfig', {'wanted': false}));
    _sentConfig = null;
  }

  Future<void> _invoke(String method, Object? args) async {
    try {
      await _channel.invokeMethod(method, args);
    } on PlatformException {
      // best-effort
    } on MissingPluginException {
      // 測試 / 非 Android
    }
  }
}
