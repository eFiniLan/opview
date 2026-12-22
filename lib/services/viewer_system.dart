// Selected PiP / window-brightness functionality from opview-rivian-support.
// No APK installer, remote commands, or extra Android permissions.
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

const _channel = MethodChannel('org.dragonpilot.opview/system');
final pipMode = ValueNotifier<bool>(false);
/// Gemini 語音助理的回答念完（2026-11-24，MainActivity 的 TTS onDone → 這裡 → VoiceAssistant）
void Function()? onAssistantSpeakDone;
final pipSupported = ValueNotifier<bool>(false);
final brightnessSupported = ValueNotifier<bool>(false);

void listenForPip() {
  _channel.setMethodCallHandler((call) async {
    if (call.method == 'pipChanged') pipMode.value = call.arguments == true;
    // Android 端的狀態訊息（背景執行服務啟動 / 停止 / 失敗），寫進 opview log
    if (call.method == 'nativeLog') debugPrint('[opview] ${call.arguments}');
    if (call.method == 'assistantSpeakDone') onAssistantSpeakDone?.call();
  });
}
void stopListeningForPip() {
  _channel.setMethodCallHandler(null);
  pipMode.value = false;
}
Future<void> setAppBrightness(double? value) async {
  try {
    await _channel.invokeMethod('setBrightness', value ?? -1.0);
    brightnessSupported.value = true;
  } on PlatformException { brightnessSupported.value = false; }
  on MissingPluginException { brightnessSupported.value = false; }
}
Future<void> setPipEnabled(bool enabled) async {
  try {
    pipSupported.value = await _channel.invokeMethod<bool>('setPipEnabled', enabled) ?? false;
  } on PlatformException { pipSupported.value = false; }
  on MissingPluginException { pipSupported.value = false; }
}
/// 背景執行：告訴 Android 端離開 App 時要不要啟動前景服務（保持連線、播放起步語音）
Future<void> setBackgroundKeepAlive(bool want) async {
  try {
    await _channel.invokeMethod('setBackgroundKeepAlive', want);
  } on PlatformException {
    // best-effort
  } on MissingPluginException {
    // 測試 / 非 Android
  }
}
Future<bool> isInPip() async {
  try { return await _channel.invokeMethod<bool>('isInPip') ?? false; }
  on PlatformException { return false; }
  on MissingPluginException { return false; }
}
// 狀態列（電量、訊號、時間）的顯示 / 隱藏由 app.dart 的 _SystemUiSync 呼叫
// system_ui.dart 的 setAppStatusBarVisible()（2026-12-17：這裡原本那份沒人呼叫的 setStatusBarVisible 已移除）。

/// 進全螢幕時重新套用 immersive（系統列被手勢或對話框叫出後有時不會自動收回）
Future<void> reapplyImmersive() async {
  try {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  } on PlatformException { /* best-effort */ }
  on MissingPluginException { /* best-effort */ }
}
/// 以系統瀏覽器開啟網址（OP 設定網頁）
Future<bool> openUrl(String url) async {
  try { return await _channel.invokeMethod<bool>('openUrl', url) ?? false; }
  on PlatformException { return false; }
  on MissingPluginException { return false; }
}
Future<bool> enterPip() async {
  try {
    final entered = await _channel.invokeMethod<bool>('enterPip') ?? false;
    if (!entered) pipSupported.value = false;
    return entered;
  } on PlatformException { pipSupported.value = false; return false; }
  on MissingPluginException { pipSupported.value = false; return false; }
}

/// 點「全螢幕」時鎖定橫向；退出全螢幕 / 離開 opview 畫面時恢復（直向 + 兩個橫向，同 main.dart）
Future<void> setLandscapeOnly(bool on) async {
  try {
    await SystemChrome.setPreferredOrientations(on
        ? const [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]
        : const [DeviceOrientation.portraitUp, DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]);
  } on PlatformException { /* best-effort */ }
  on MissingPluginException { /* best-effort */ }
}
