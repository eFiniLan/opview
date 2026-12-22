// opview app shell
// 主畫面（車型選擇 / 進入 opview / 顯示設定 / 裝置設定 / 離開）⇄ opview 畫面
// 顯示設定「打開 App 自動進入 opview」開啟時直接進 opview 畫面；opview 畫面「退出」或 Android 返回鍵回主畫面。
// 主畫面只搜尋 comma、讀寫車型（:5088），不建立 WebRTC；進入 opview 畫面才連 webrtcd（ConnectionManager.setStreaming）。

import 'dart:async';
import 'package:flutter/material.dart';

import 'package:opview/services/system_ui.dart';

import 'package:opview/selfdrive/ui/ui_state.dart';
import 'package:opview/selfdrive/ui/onroad/augmented_road_view.dart';
import 'package:opview/services/parked_car.dart';
import 'package:opview/services/debug_link.dart';
import 'package:opview/selfdrive/ui/home/home_page.dart';
import 'package:opview/services/connection_manager.dart';
import 'package:opview/services/viewer_settings.dart';
import 'package:opview/selfdrive/ui/ui_palette.dart';
import 'package:opview/services/stop_go_alerts.dart';
import 'package:opview/services/float_window.dart';
import 'package:opview/services/proximity_alert.dart';
import 'package:opview/services/alert_sound.dart';
import 'package:opview/services/app_log.dart';
import 'package:opview/services/viewer_system.dart' as system;
import 'package:opview/services/assistant/gemini_config.dart';
import 'package:opview/services/assistant/road_capture.dart';
import 'package:opview/services/assistant/voice_assistant.dart';
import 'package:opview/selfdrive/ui/update_notice_banner.dart';
import 'package:opview/services/app_update.dart';
import 'package:opview/selfdrive/ui/settings/op_settings_link.dart'
    show opSettingsGuardState;
import 'package:opview/common/i18n.dart';

class OpviewApp extends StatefulWidget {
  const OpviewApp({super.key});

  @override
  State<OpviewApp> createState() => _OpviewAppState();
}

class _OpviewAppState extends State<OpviewApp> with WidgetsBindingObserver {
  late final UIState _uiState;
  late final ConnectionManager _connectionManager;
  final _settings = ViewerSettings();
  bool _ready = false;
  bool _onHome = true;
  bool _streamPaused = false;
  bool? _pipOffered;
  StreamSubscription<StopGoKind>? _stopGoSub;
  StreamSubscription<void>? _parkSub; // 尋找愛車：打 P 檔記錄停車位置
  StreamSubscription<ProximityTarget>? _proximitySub;
  StreamSubscription<void>? _disengageSub;
  /// 有新版提醒（v2.0.16）：行車中不顯示。只在「停 / 動」改變時更新，避免每幀重建
  final _noticeSpeed = ValueNotifier<double>(0);
  Timer? _autoUpdateTimer;
  void _syncNoticeSpeed() {
    final v = _uiState.started ? _uiState.vEgo : 0.0;
    final moving = v > updateNoticeMaxSpeed;
    if (moving != (_noticeSpeed.value > updateNoticeMaxSpeed)) _noticeSpeed.value = moving ? v : 0;
  }
  int _lifecycleEpoch = 0;
  AppLifecycleState _lifecycle = AppLifecycleState.resumed;
  bool _inBackground = false; // 背景執行中（保持連線、播放起步語音）
  bool? _bgWishSent;

  void _updatePipOffer() {
    // 主畫面不提供子母畫面（只在 opview 畫面）
    final want =
        !_onHome &&
        _uiState.isConnected &&
        _settings.pictureInPicture && // v23：PiP 已取消，load() 一律為 false

        !_streamPaused;
    if (want == _pipOffered) return;
    _pipOffered = want;
    system.setPipEnabled(want);
  }

  int _paletteVersion = UiPalette.version;

  void _settingsChanged() {
    // 介面配色改變：重建 MaterialApp（主題主色、主畫面）
    if (_paletteVersion != UiPalette.version) setState(() => _paletteVersion = UiPalette.version);
    _uiState.modernOverlay = _settings.layout != ViewerLayout.classic;
    _uiState.rainbowPath = _settings.rainbowPath;
    _uiState.hideHudCard = _settings.hideHudCard;
    _uiState.disengageAlert = _settings.disengageAlert;
    _connectionManager.debugMode = _settings.debugMode; // 專業除錯模式：開 / 關除錯通道
    DebugLink.instance.radarFilter = _settings.proRadarFilter; // 專業模式：雷達點只顯示動態 / 靜態 / 全部
    ProximityAlert.instance.configure(enabled: _settings.proximityAlert);
    StopGoAlerts.instance.configure(greenLight: _settings.greenLightAlert,
        leadDepart: _settings.leadDepartAlert, standstillTimer: _settings.standstillTimer);
    _syncBackgroundWish();
    _syncFloat();
    prepareStopGoSounds(_settings.alertSound);
    _uiState.notifyNow();
    _updatePipOffer();
  }

  /// 系統語言改變：介面語言「自動」時跟著換
  @override
  void didChangeLocales(List<Locale>? locales) => AppLang.instance.systemLocaleChanged();

  /// 切換介面語言：語音用新語言重新準備，並重建整個畫面樹。
  /// 文字由 tr() 在 build 時決定，const 元件與已開啟的對話框不會因為父層 setState 重建，所以逐一標記；
  /// 不換 key，設定頁停在原本的位置
  void _languageChanged() {
    resetPreparedSounds();
    UiPalette.version++; // 儀表快取（ThrottledHud）重畫
    _settingsChanged();
    if (!mounted) return;
    void rebuild(Element e) {
      e.markNeedsBuild();
      e.visitChildren(rebuild);
    }
    (context as Element).visitChildren(rebuild);
  }

  void _pipChanged() {
    // Closing a floating window may not emit another paused lifecycle event.
    if (!system.pipMode.value && _lifecycle == AppLifecycleState.paused) {
      final epoch = _lifecycleEpoch;
      // Expansion can report PiP=false just before resumed. Give that transition
      // time to complete instead of tearing down a healthy connection.
      Future<void>.delayed(const Duration(milliseconds: 250), () {
        if (mounted &&
            epoch == _lifecycleEpoch &&
            !system.pipMode.value &&
            _lifecycle == AppLifecycleState.paused) {
          if (!_inBackground) _pauseStream();
        }
      });
    }
  }

  // ---- 背景執行（保留所有語音 / 提示音）----
  // 條件：顯示設定「背景執行」開啟、在 opview 畫面、至少一項會發出聲音的提醒開啟（[backgroundSoundWanted]）。
  // 符合時離開 App 不中斷連線（不呼叫 _pauseStream），Android 端啟動前景服務避免被系統凍結；
  // 不符合時維持原行為：離開 App 就暫停串流，回來再重連。
  // 2026-11-24（v2.0.14，依使用者：語音都必須能在背景使用）：原本只看起步提醒，
  // 只開近距離警示 / 巡航解除時，離開 App 就斷線、不會響。
  // 懸浮窗（2026-12-10）開啟時也保持連線：離開 App 後狙擊鏡要有前車 / 停等資料
  bool get _wantBackground => !_onHome &&
      ((_settings.backgroundRun && backgroundSoundWanted(_settings)) || _settings.floatWindow);

  /// 背景保持連線的原因（log 用）
  List<String> get _backgroundReasons => [
    if (_settings.backgroundRun) ...backgroundSoundList(_settings),
    if (_settings.floatWindow) '懸浮窗',
  ];

  /// 懸浮窗：設定開啟且在 opview 畫面才要求 Android 端在離開 App 時顯示（見 float_window.dart）
  void _syncFloat() => FloatWindow.instance
      .configure(_settings, wanted: _ready && _settings.floatWindow && !_onHome, state: _uiState);

  void _syncBackgroundWish() {
    final want = _wantBackground;
    if (want == _bgWishSent) return;
    _bgWishSent = want;
    system.setBackgroundKeepAlive(want);
  }

  void _enterBackground() {
    if (_inBackground) return;
    _inBackground = true;
    _connectionManager.backgroundMode = true;
    debugPrint('[opview] 背景執行：保持連線（${_backgroundReasons.join('、')}）');
  }

  void _leaveBackground() {
    if (!_inBackground) return;
    _inBackground = false;
    _connectionManager.backgroundMode = false;
    debugPrint('[opview] 背景執行結束：回到前景');
  }

  void _pauseStream() {
    if (_streamPaused) return;
    _streamPaused = true;
    _connectionManager.pause();
    _updatePipOffer();
  }

  void _goHome() {
    if (_onHome) return;
    debugPrint('[opview] → home');
    setState(() => _onHome = true);
    _connectionManager.setStreaming(false);
    _syncBackgroundWish();
    _syncFloat();
    _updatePipOffer();
  }

  void _enterOpview() {
    if (!_onHome) return;
    debugPrint('[opview] → opview view');
    setState(() => _onHome = false);
    _connectionManager.setStreaming(true);
    _syncBackgroundWish();
    _syncFloat();
    _updatePipOffer();
  }

  Future<void> _loadSettings() async {
    await _settings.load();
    _onHome = !_settings.autoEnterOpview;
    _connectionManager.setStreaming(!_onHome);
    _syncBackgroundWish();
    if (mounted) setState(() => _ready = true);
    _syncFloat();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _uiState = UIState();
    opSettingsGuardState = _uiState; // 裝置設定只允許 offroad 或 P 檔
    _connectionManager = ConnectionManager(_uiState);
    AppLang.instance.addListener(_languageChanged);
    system.listenForPip();
    system.pipMode.addListener(_pipChanged);
    _settings.addListener(_settingsChanged);
    _uiState.addListener(_updatePipOffer);
    _updatePipOffer();
    _loadSettings();
    // 懸浮窗權限：一打開 App 就查（設定畫面顯示狀態用；之前只在需要顯示時才查，剛開 App 會誤報「尚未允許」）
    unawaited(FloatWindow.instance.refreshPermission());
    _connectionManager.start();
    // 前車起步 / 綠燈起步：聲音在直向、橫向都播放
    _stopGoSub = StopGoAlerts.instance.events.listen((k) {
      playStopGoSound(k, _settings.alertSound);
    });
    // 近距離警示：20–70 km/h 嗶一聲；低速（1–19 km/h）語音「注意碰撞」（語速同起步提醒）。都不看起步提醒的聲音開關
    _proximitySub = ProximityAlert.instance.events.listen((t) {
      if (t.low) {
        playCollisionVoice();
      } else {
        playProximityBeep();
      }
    });
    // 巡航解除：滴滴兩聲（開關在顯示設定；關閉時畫面也不顯示，見 UIState.disengageAlert）
    _disengageSub = _uiState.disengageEvents.listen((_) {
      if (!_settings.disengageAlert) return;
      playDisengageBeep();
    });
    // Gemini 語音助理（2026-11-24）：截圖 / 錄影用目前的 comma 影像軌
    VoiceAssistant.instance.attach(state: _uiState, track: () {
      final tracks = _connectionManager.videoRenderer?.srcObject?.getVideoTracks();
      return tracks == null || tracks.isEmpty ? null : tracks.first;
    });
    // 尋找愛車（2026-12-02）：打 P 檔時用手機 GPS 記錄停車位置；主畫面按鈕開 Google Maps 標點
    unawaited(ParkedCar.instance.load());
    _parkSub = _uiState.parkEvents.listen((_) => unawaited(ParkedCar.instance.record()));
    // 自動檢查更新（v2.0.16）：打開 App 10 秒後（先讓連線 comma 跑起來）；之後每次回到前景再檢查（至少隔 6 小時）
    _uiState.addListener(_syncNoticeSpeed);
    unawaited(AppUpdater.instance.loadPrefs()); // 設定畫面的「自動檢查更新」開關
    _autoUpdateTimer = Timer(const Duration(seconds: 10), () {
      unawaited(AppUpdater.instance.autoCheck());
    });
  }

  @override
  void dispose() {
    _stopGoSub?.cancel();
    _parkSub?.cancel();
    _proximitySub?.cancel();
    _disengageSub?.cancel();
    _autoUpdateTimer?.cancel();
    _uiState.removeListener(_syncNoticeSpeed);
    _noticeSpeed.dispose();
    if (RoadCapture.instance.isRecording) unawaited(RoadCapture.instance.stopRecording(reason: 'App 結束'));
    system.setBackgroundKeepAlive(false);
    FloatWindow.instance.dispose();
    WidgetsBinding.instance.removeObserver(this);
    _lifecycleEpoch++;
    _uiState.removeListener(_updatePipOffer);
    _settings.removeListener(_settingsChanged);
    AppLang.instance.removeListener(_languageChanged);
    system.pipMode.removeListener(_pipChanged);
    system.setPipEnabled(false);
    system.stopListeningForPip();
    _settings.dispose();
    // async cleanup — best-effort, State.dispose() is sync
    _connectionManager.dispose();
    _uiState.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    debugPrint('[opview] lifecycle ${state.name}');
    // log 有緩衝（AppLog.flushDelay）：離開前景時先寫進檔案，避免被系統結束時遺失最後幾行
    if (state == AppLifecycleState.paused || state == AppLifecycleState.detached) {
      unawaited(AppLog.instance.flush());
    }
    if (state == AppLifecycleState.resumed) {
      // 懸浮窗：從系統「顯示在其他應用程式上層」設定頁回來時更新權限狀態
      unawaited(FloatWindow.instance.refreshPermission());
      if (_autoUpdateTimer?.isActive != true) {
        unawaited(AppUpdater.instance.autoCheck());
      }
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
    }
    _lifecycle = state;
    final epoch = ++_lifecycleEpoch;
    if (state == AppLifecycleState.resumed) _leaveBackground();
    if (state == AppLifecycleState.resumed && _streamPaused) {
      _streamPaused = false;
      _connectionManager.reconnect(automatic: true);
      _updatePipOffer();
    } else if (state == AppLifecycleState.paused) {
      if (_wantBackground) {
        _enterBackground();
        return;
      }
      // Query native state to avoid racing the PiP callback while entering PiP.
      system.isInPip().then((pip) {
        if (!mounted || epoch != _lifecycleEpoch) return;
        if (!pip) _pauseStream();
      });
    }
  }

  /// 主題：深色 Material 3，主色（設定標題、開關、按鈕）跟隨「介面配色」
  ThemeData _theme() {
    final base = ThemeData.dark(useMaterial3: true);
    final accent = UiPalette.current.accent;
    return base.copyWith(
      scaffoldBackgroundColor: Colors.black,
      colorScheme: base.colorScheme.copyWith(primary: accent, onPrimary: Colors.black),
    );
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'opview',
      debugShowCheckedModeBanner: false,
      // 主畫面、直向 opview 畫面顯示狀態列（電量 / 訊號 / 時間）；橫向、全螢幕、子母畫面隱藏
      builder: (context, child) => ValueListenableBuilder<bool>(
        valueListenable: system.pipMode,
        builder: (context, pip, _) =>
            _SystemUiSync(onHome: _onHome, pip: pip,
                child: Stack(fit: StackFit.expand, children: [
                  child!,
                  // 有新版提醒（v2.0.16）：行車中不顯示
                  if (!pip) UpdateNoticeBanner(speed: _noticeSpeed),
                ])),
      ),
      theme: _theme(),
      home: !_ready
          ? const Scaffold(body: Center(child: CircularProgressIndicator()))
          : _onHome
          ? HomePage(
              settings: _settings,
              hostGetter: () => _connectionManager.commaApiHost,
              onHostUnreachable: _connectionManager.refreshHost,
              onEnterOpview: _enterOpview,
            )
          // opview 畫面：Android 返回鍵回主畫面（不直接關 App）
          : PopScope(
              canPop: false,
              onPopInvokedWithResult: (didPop, _) {
                if (!didPop) _goHome();
              },
              child: ListenableBuilder(
                listenable: Listenable.merge([
                  _uiState,
                  _settings,
                  system.pipMode,
                  system.pipSupported,
                  _connectionManager.rendererChanges,
                  // Gemini 語音助理：直向語音按鈕 / 橫向全螢幕麥克風鈕的出現與消失（狀態動畫由按鈕自己更新）
                  GeminiConfig.instance,
                ]),
                builder: (context, _) => AugmentedRoadView(
                  settings: _settings,
                  pip: system.pipMode.value,
                  uiState: _uiState,
                  videoRenderer: _connectionManager.videoRenderer,
                  opHost: () => _connectionManager.commaApiHost,
                  onExit: _goHome,
                  onReconnect: () => _connectionManager.reconnect(),
                ),
              ),
            ),
    );
  }
}

/// 依目前畫面決定是否顯示狀態列：主畫面一律顯示；opview 畫面只有直向顯示
/// （點「全螢幕」會鎖定橫向，所以全螢幕時自然隱藏）；子母畫面隱藏。
class _SystemUiSync extends StatelessWidget {
  final bool onHome, pip;
  final Widget child;
  const _SystemUiSync({
    required this.onHome,
    required this.pip,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final portrait = size.height > size.width;
    final show = !pip && (onHome || portrait);
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => setAppStatusBarVisible(show),
    );
    return child;
  }
}
