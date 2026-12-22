import 'package:flutter/services.dart';

/// 狀態列顯示 / 隱藏（app.dart 的 _SystemUiSync 用）。
bool? _applied;
Future<void>? _pending;
bool _wanted = false;

Future<void> setAppStatusBarVisible(bool show) {
  _wanted = show;
  return _pending ??= _apply().whenComplete(() => _pending = null);
}

Future<void> _apply() async {
  try {
    while (_applied != _wanted) {
      final target = _wanted;
      await SystemChrome.setEnabledSystemUIMode(
        target ? SystemUiMode.manual : SystemUiMode.immersiveSticky,
        overlays: target ? const [SystemUiOverlay.top] : const [],
      );
      if (target) {
        SystemChrome.setSystemUIOverlayStyle(SystemUiOverlayStyle.light);
      }
      _applied = target;
    }
  } on PlatformException {
    _applied = null;
  } on MissingPluginException {
    _applied = null;
  }
}
