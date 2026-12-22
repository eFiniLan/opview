// 起步提醒聲音（前車起步 / 綠燈起步）：靜音（預設）/ Google 語音 / 嗶嗶聲
//   Google 語音：手機 Google 文字轉語音（台灣中文預設聲音）；沒有中文語音資料或引擎失敗時改播嗶嗶聲
//   嗶嗶聲：播放 App 內建的 assets/sounds/beep.wav，失敗時改用程式產生的短音
// 直向、橫向都會播放（畫面提示也是直向、橫向都有）。
// Android：MainActivity 的 "alertSound"
//   voice → TextToSpeech（優先使用 Google 文字轉語音引擎，台灣中文），音訊用途為導航語音，會壓低音樂音量
//   beep  → ToneGenerator 雙短音

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'stop_go_alerts.dart';
import 'package:opview/common/i18n.dart';

enum AlertSoundMode { mute, voice, beep }

const _channel = MethodChannel('org.dragonpilot.opview/system');

String alertSoundLabel(AlertSoundMode m) => switch (m) {
  AlertSoundMode.mute => tr('靜音', 'Off'),
  AlertSoundMode.voice => tr('Google 語音', 'Google voice'),
  AlertSoundMode.beep => tr('嗶嗶聲', 'Beep'),
};

/// 嗶嗶聲的音檔（Flutter asset）
const beepSoundAsset = 'assets/sounds/beep.wav';

String stopGoSpeech(StopGoKind k) => switch (k) {
  StopGoKind.greenLight => tr('綠燈了，請注意起步', 'Green light, please check before you go'),
  StopGoKind.leadDepart => tr('前車已起步', 'The car ahead has moved'),
};

/// 近距離警示低速（1–19 km/h）的語音（2026-12-01）
String get collisionSpeech => tr('注意碰撞', 'Collision warning');

/// 切換介面語言（dp1.0）：下次 prepare… 用新語言的文字重新合成
void resetPreparedSounds() {
  _prepared = null;
}

/// 最近一次播放的結果（顯示設定的試聽按鈕下方顯示；也寫入 log）
final lastAlertSoundStatus = ValueNotifier<String?>(null);

AlertSoundMode? _prepared;

/// 預先準備提醒聲音（App 啟動、設定變更時呼叫）：Android 端把嗶嗶聲載入 SoundPool、
/// 把兩句 Google 語音先合成成 WAV，觸發時直接播放，減少延遲。
Future<void> prepareStopGoSounds(AlertSoundMode mode) async {
  if (mode == _prepared) return;
  _prepared = mode;
  try {
    // 2026-12-01：近距離警示低速語音「注意碰撞」只要開了近距離警示就一定播，不看起步提醒的聲音設定，
    //   所以一律以 voice 準備（初始化文字轉語音、預先合成；嗶嗶聲也照樣載入）。起步提醒實際播什麼仍依 [mode]。
    //   語速與起步提醒、語音助理共用（顯示設定「說話速度」）；改語速時 Android 端會用新語速重新合成。
    await _channel.invokeMethod('alertSoundPrepare', {
      'mode': 'voice',
      'texts': [for (final k in StopGoKind.values) stopGoSpeech(k), collisionSpeech],
    });
  } on PlatformException catch (e) {
    debugPrint('[opview] 提醒聲音準備失敗：${e.message}');
  } on MissingPluginException {
    // 測試 / 非 Android
  }
}

Future<void> playStopGoSound(StopGoKind kind, AlertSoundMode mode) async {
  if (mode == AlertSoundMode.mute) return;
  final sw = Stopwatch()..start();
  String status;
  try {
    final r = await _channel.invokeMethod<Object?>('alertSound', {
      'mode': mode == AlertSoundMode.voice ? 'voice' : 'beep',
      'text': stopGoSpeech(kind),
      if (mode == AlertSoundMode.beep) 'asset': beepSoundAsset,
    });
    status = r is String ? r : tr('已送出', 'Sent');
  } on PlatformException catch (e) {
    status = tr('播放失敗：${e.message}', 'Playback failed: ${e.message}');
  } on MissingPluginException {
    return; // 測試 / 非 Android
  }
  // 送出 N ms：從 Dart 呼叫到 Android 開始播放（不含偵測本身與藍牙輸出延遲）
  debugPrint('[opview] 提醒聲音（${alertSoundLabel(mode)}「${stopGoSpeech(kind)}」）：$status；送出 ${sw.elapsedMilliseconds} ms');
  lastAlertSoundStatus.value = status;
}

/// 巡航解除：滴滴兩聲（Android 端程式產生 2.0 kHz、80 ms ×2，類似豐田解除定速；不受起步提醒聲音設定影響）
Future<void> playDisengageBeep() async {
  String status;
  try {
    final r = await _channel.invokeMethod<Object?>('disengageBeep');
    status = r is String ? r : tr('已送出', 'Sent');
  } on PlatformException catch (e) {
    status = tr('播放失敗：${e.message}', 'Playback failed: ${e.message}');
  } on MissingPluginException {
    return; // 測試 / 非 Android
  }
  debugPrint('[opview] 巡航解除提醒聲：$status');
}

/// 近距離警示：單聲嗶（Android 端程式產生 1.6 kHz、180 ms，與起步提醒的雙聲嗶區隔）
Future<void> playProximityBeep() async {
  String status;
  try {
    final r = await _channel.invokeMethod<Object?>('proximityBeep');
    status = r is String ? r : tr('已送出', 'Sent');
  } on PlatformException catch (e) {
    status = tr('播放失敗：${e.message}', 'Playback failed: ${e.message}');
  } on MissingPluginException {
    return; // 測試 / 非 Android
  }
  debugPrint('[opview] 近距離警示聲：$status');
}

/// 近距離警示（低速 1–19 km/h）：Google 語音「注意碰撞」。開了近距離警示就一定播，不看起步提醒的聲音設定；
/// 語速、聲音與起步提醒相同（同一個語音引擎、同一個「說話速度」設定）。沒有中文語音時 Android 端改播嗶聲。
Future<void> playCollisionVoice() async {
  String status;
  try {
    final r = await _channel.invokeMethod<Object?>('alertSound', {'mode': 'voice', 'text': collisionSpeech});
    status = r is String ? r : tr('已送出', 'Sent');
  } on PlatformException catch (e) {
    status = tr('播放失敗：${e.message}', 'Playback failed: ${e.message}');
  } on MissingPluginException {
    return; // 測試 / 非 Android
  }
  debugPrint('[opview] 近距離警示語音「$collisionSpeech」：$status');
}
