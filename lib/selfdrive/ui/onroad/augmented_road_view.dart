// augmented road view — the main onroad screen
// ported from openpilot selfdrive/ui/onroad/augmented_road_view.py
// + dashy augmented_road_view.js for video-scale-aware calibration
//
// layer stack (matches stock render order):
//   0. RTCVideoView (BoxFit.cover)
//   1. ClipRect -> ModelRenderer + HudRenderer + AlertRenderer
//   2. EngagementBorder (on top of everything)

import 'dart:math';
import 'dart:async';
import 'dashboard_hud.dart';
import 'portrait_panel.dart';
import 'compact_hud.dart';
import 'throttled_hud.dart';
import 'event_marquee.dart';
import 'stop_go_overlay.dart';
import 'experimental_badge.dart';
import 'package:opview/services/stop_go_alerts.dart';
import 'blindspot_glow.dart';
import 'vehicle_details.dart';
import 'cluster_hud.dart';
import 'assistant_overlay.dart';
import 'package:opview/services/assistant/gemini_config.dart';
import '../settings/viewer_settings_dialog.dart';
import 'package:opview/services/viewer_settings.dart';
import 'package:opview/services/float_window.dart';
import 'package:opview/services/object_detection.dart';
import 'lane_model_view.dart' show LaneModelView;
import 'package:opview/services/viewer_system.dart' as system;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:opview/common/transformations.dart';
import 'package:opview/selfdrive/ui/ui_state.dart';
import 'package:opview/selfdrive/ui/ui_palette.dart';
import 'package:opview/selfdrive/ui/op_look.dart';
import 'package:opview/selfdrive/ui/onroad/model_renderer.dart';
import 'package:opview/selfdrive/ui/onroad/hud_renderer.dart';
import 'package:opview/selfdrive/ui/onroad/alert_renderer.dart';
import 'package:opview/selfdrive/ui/onroad/debug_overlay.dart' show AccelTrendChart;
import 'package:opview/selfdrive/ui/onroad/sp_onroad.dart';
import 'package:opview/services/debug_link.dart';
import 'package:opview/common/i18n.dart';

// -- border colors (augmented_road_view.py:23-27) --

const borderColors = {
  UIStatus.disengaged: Color(0xFF122839),
  UIStatus.override_: Color(0xFF89928D),
  UIStatus.engaged: Color(0xFF167F40),
};

class AugmentedRoadView extends StatefulWidget {
  final UIState uiState;
  final RTCVideoRenderer? videoRenderer;
  final bool initialRailVisible;
  final bool showControls;
  final ViewerSettings? settings;
  final bool pip;
  /// 取得 comma IP（傳給顯示設定的「OP 設定網頁」）
  final String? Function()? opHost;
  /// 退出到主畫面；null = 不顯示「退出」
  final VoidCallback? onExit;
  final VoidCallback? onReconnect;

  const AugmentedRoadView({
    super.key,
    required this.uiState,
    this.videoRenderer,
    this.initialRailVisible = true,
    this.showControls = true,
    this.settings,
    this.pip = false,
    this.opHost,
    this.onExit,
    this.onReconnect,
  });

  @override
  State<AugmentedRoadView> createState() => _AugmentedRoadViewState();
}

class _AugmentedRoadViewState extends State<AugmentedRoadView> {
  late bool _showRail;
  bool _showDetails = false;
  Timer? _freshnessTimer;
  // -- 自動進入全螢幕（顯示設定）--
  // 連線（false→true）或剛開啟此設定時排程；畫面資料開始更新後倒數 3 秒收起側欄。
  // 使用者在倒數期間點了側欄任何按鈕就取消；手動叫回側欄後不再自動收起，直到下次連線。
  static const autoFullscreenDelay = Duration(seconds: 3);
  Timer? _autoFsTimer;
  bool _autoFsArmed = false;
  bool _wasConnected = false;
  bool _wasAutoFs = false;

  bool get _autoFsSetting => widget.settings?.autoFullscreen == true;

  void _checkAutoFullscreen() {
    final connected = widget.uiState.isConnected;
    final enabled = _autoFsSetting && widget.showControls && !widget.pip;
    if (!connected || !enabled) {
      _cancelAutoFullscreen();
    } else if (!_wasConnected || !_wasAutoFs) {
      _autoFsArmed = true;  // 新連線或剛打開設定
    }
    _wasConnected = connected;
    _wasAutoFs = enabled;
    // 等到真的有畫面資料（非 stale）才開始倒數，避免還在 Connecting 就收起
    if (_autoFsArmed && _autoFsTimer == null && !_stale && _showRail) {
      _autoFsTimer = Timer(autoFullscreenDelay, _autoFullscreenFire);
    }
  }

  void _autoFullscreenFire() {
    _autoFsTimer = null;
    if (!mounted || !_autoFsArmed) return;
    if (!widget.uiState.isConnected || !_autoFsSetting || !_showRail) { _autoFsArmed = false; return; }
    // 顯示設定對話框還開著 → 等關掉再重新倒數
    if (ModalRoute.of(context)?.isCurrent == false) {
      _autoFsTimer = Timer(autoFullscreenDelay, _autoFullscreenFire);
      return;
    }
    _autoFsArmed = false;
    _enterFullscreen(landscape: true);
  }

  void _cancelAutoFullscreen() {
    _autoFsTimer?.cancel();
    _autoFsTimer = null;
    _autoFsArmed = false;
  }

  @override
  void didUpdateWidget(AugmentedRoadView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _checkAutoFullscreen();
    // 子母畫面切換時跟著註冊 / 取消（2026-11-20 修正：原本每次 didUpdateWidget 都 addListener，
    // 監聽會一直重複累加，而且第一次建立時沒有註冊）
    if (oldWidget.pip != widget.pip) {
      if (widget.pip) { _removeDetectListeners(); } else { _addDetectListeners(); }
    }
  }

  void _addDetectListeners() {
    ObjectDetectionService.instance.fallback.addListener(_onDetectFallback);
    ObjectDetectionService.instance.downgrade.addListener(_onDetectDowngrade);
  }

  void _removeDetectListeners() {
    ObjectDetectionService.instance.fallback.removeListener(_onDetectFallback);
    ObjectDetectionService.instance.downgrade.removeListener(_onDetectDowngrade);
  }

  /// 辨識性能太慢：自動降一級（最高 → 高 → 中 → 低）並提示
  void _onDetectDowngrade() {
    final svc = ObjectDetectionService.instance;
    final reason = svc.downgradeReason;
    if (!mounted || reason == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      widget.settings?.setDetectorMode(svc.mode);
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(tr('$reason，3D 道路畫面已改用辨識性能「${detectorModeParams(svc.mode).label}」', '$reason. 3D road view switched to "${detectorModeParams(svc.mode).label}" detection')),
          duration: const Duration(seconds: 6)));
    });
  }

  /// 3D 道路畫面判定性能不足：關閉設定（恢復相機道路畫面）並提示原因
  void _onDetectFallback() {
    final reason = ObjectDetectionService.instance.fallbackReason;
    if (!mounted || reason == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      widget.settings?.setObjectDetection(false);
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(tr('$reason，已關閉 3D 道路畫面並切回道路畫面', '$reason. 3D road view is off, back to the camera view')),
          duration: const Duration(seconds: 6)));
    });
  }
  bool get _stale => !widget.uiState.isConnected || widget.uiState.dataLagging ||
      (widget.uiState.lastModelAt == null || DateTime.now()
        .difference(widget.uiState.lastModelAt!).inMilliseconds > 2000);

  @override
  void initState() {
    super.initState();
    _showRail = widget.initialRailVisible;
    // Watchdog runs on the phone, with no polling or network requests.
    _freshnessTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _stale) setState(() {});
    });
    _checkAutoFullscreen();
    if (!widget.pip) _addDetectListeners();
  }

  @override
  void dispose() {
    _freshnessTimer?.cancel();
    _autoFsTimer?.cancel();
    _releaseLandscape(); // 離開 opview 畫面（回主畫面）時恢復可直向
    if (!widget.pip) {
      _removeDetectListeners();
      ObjectDetectionService.instance.ensure(false); // 停止車型辨識
      ObjectDetectionService.instance.monitor3d(false);
    }
    super.dispose();
  }

  Future<void> _openSettings() async {
    if (widget.uiState.alertSize != 0) return;
    BuildContext? dialogContext;
    bool closing = false;
    void checkAlert() {
      if ((widget.uiState.alertSize == 0 && !system.pipMode.value) || closing || dialogContext == null) return;
      closing = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final ctx = dialogContext;
        if (ctx != null && ctx.mounted) Navigator.of(ctx).pop();
      });
    }
    widget.uiState.addListener(checkAlert);
    system.pipMode.addListener(checkAlert);
    unawaited(FloatWindow.instance.refreshPermission()); // 懸浮窗權限狀態：開設定時重新查（2026-12-10）
    try {
      await showDialog<void>(context: context, builder: (ctx) {
        dialogContext = ctx;
        return ViewerSettingsDialog(settings: widget.settings!, opHost: widget.opHost);
      });
    } finally {
      dialogContext = null;
      widget.uiState.removeListener(checkAlert);
      system.pipMode.removeListener(checkAlert);
    }
  }

  // -- 側欄尺寸 --
  // 內容區寬度固定；左側瀏海 / 挖孔安全區另外加寬，不再從內容寬度裡扣
  static const double _railContentWidth = 96;
  // 按鈕高度依側欄可用高度自動分配：所有按鈕盡量一屏放下不用捲動。
  // 圖示 / 字級隨按鈕高度在 min~max 之間等比縮放；低於最小可點高度才改為捲動。
  // v21：移除 km/h 按鈕後，其餘按鈕放大（高度上限 62 → 78、圖示 24 → 32、字級 13 → 15）
  static const double _railBtnMaxH = 78, _railBtnMinH = 48;
  static const double _railIconMax = 32, _railIconMin = 22;
  static const double _railFontMax = 15, _railFontMin = 12;
  static const double _railBtnGapV = 2;          // 按鈕上下間距（各邊）
  static const double _railHeaderH = 30;         // 頂部 LIVE / OFFLINE 區
  static const double _railFooterH = 6;

  // 單行；FittedBox 只當極端情況的保險，正常字級下不會縮
  static Widget _railLabel(String text, TextStyle style) => FittedBox(
    fit: BoxFit.scaleDown,
    child: Text(text, maxLines: 1, softWrap: false, style: style));

  Widget _railButton(_RailItem item, double height, double t, [int index = 0]) {
    final iconSize = _railIconMin + (_railIconMax - _railIconMin) * t;
    final fontSize = _railFontMin + (_railFontMax - _railFontMin) * t;
    return Padding(padding: const EdgeInsets.symmetric(vertical: _railBtnGapV, horizontal: 6),
      child: SizedBox(height: height, child: OpStyle.isSimple
          ? _simpleButton(item, index, iconSize, fontSize, 12 + 2 * t, 2 + 2 * t)
          : _chromeButton(item, index, iconSize, fontSize, 12 + 2 * t)));
  }

  /// 簡約樣式的側欄 / 操作列按鈕（newset 原樣）：純色底、圖示主色（糖果色 = 每顆不同顏色）
  Widget _simpleButton(_RailItem item, int index, double iconSize, double fontSize, double radius, double gap) =>
      Material(
        // 2026-12-13 跟簡約主畫面一致：主畫面按鈕同款底色（糖果色 = 各染一色）、圓角 16
        color: UiPalette.current.homeTile(index), borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        // 點任何側欄按鈕都視為使用者在操作，取消這次的自動全螢幕
        child: InkWell(onTap: () { _cancelAutoFullscreen(); item.onTap(); },
          child: Padding(padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
              Icon(item.icon, color: UiPalette.current.multi(index) ?? dashboardTeal, size: iconSize),
              SizedBox(height: gap),
              _railLabel(item.label, TextStyle(fontSize: fontSize, height: 1.15, color: Colors.white70)),
            ]))),
      );

  /// 簡約樣式的 LIVE / OFFLINE（newset 原樣）
  Widget _simpleLiveLabel(double size) => _railLabel(
      widget.uiState.isConnected ? '● LIVE' : '○ OFFLINE',
      TextStyle(color: dashboardTeal, fontSize: size, fontWeight: FontWeight.bold));

  /// 側欄 / 操作列按鈕（2026-12-13 跟主畫面一致）：主畫面面板同款漸層底＋上緣較亮的細邊框，
  /// 圖示用主畫面的方塊圖示色（糖果色 = 每顆不同顏色），文字字距拉開
  Widget _chromeButton(_RailItem item, int index, double iconSize, double fontSize, double radius) {
    final l = OpLook.of(UiPalette.current);
    final fills = l.tileFills;
    final iconColor = fills != null ? fills[index % fills.length].first : l.tileIcon;
    final r = BorderRadius.circular(radius);
    return DecoratedBox(
      decoration: BoxDecoration(borderRadius: r,
        gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter,
            colors: [l.panelBorderTop, l.panelBorder])),
      child: Padding(padding: const EdgeInsets.all(1), child: Material(
        borderRadius: BorderRadius.circular(radius - 1), clipBehavior: Clip.antiAlias,
        color: Colors.transparent,
        child: Ink(
          decoration: BoxDecoration(gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight,
              colors: [l.panelTop, l.panelBottom])),
          // 點任何側欄按鈕都視為使用者在操作，取消這次的自動全螢幕
          child: InkWell(onTap: () { _cancelAutoFullscreen(); item.onTap(); },
            child: Padding(padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                Icon(item.icon, color: iconColor, size: iconSize),
                SizedBox(height: 4 * (iconSize / 28)),
                _railLabel(item.label, TextStyle(fontSize: fontSize, height: 1.15, letterSpacing: 1.5,
                    fontWeight: FontWeight.w500, color: const Color(0xD9FFFFFF))),
              ]))),
        ),
      )),
    );
  }

  /// LIVE / OFFLINE：主畫面的狀態圓點＋ Outfit 字
  Widget _liveLabel(double size) {
    final l = OpLook.of(UiPalette.current);
    final on = widget.uiState.isConnected;
    final c = on ? l.statusDot : Colors.white54;
    return FittedBox(fit: BoxFit.scaleDown, child: Row(mainAxisSize: MainAxisSize.min, children: [
      Container(width: size * .65, height: size * .65, decoration: BoxDecoration(color: on ? c : null,
          shape: BoxShape.circle, border: on ? null : Border.all(color: c),
          boxShadow: on ? [BoxShadow(color: c.withValues(alpha: .8), blurRadius: 6)] : null)),
      SizedBox(width: size * .5),
      Text(on ? 'LIVE' : 'OFFLINE', style: TextStyle(fontFamily: OpType.latin, color: c, fontSize: size,
          fontWeight: FontWeight.w600, letterSpacing: 2.5)),
    ]));
  }

  // 點「全螢幕」或自動全螢幕（顯示設定）：收起操作列並鎖定橫向（直向時會轉成橫向）；
  // 退出全螢幕 / 離開畫面時解除鎖定。
  bool _forcedLandscape = false;

  void _enterFullscreen({bool landscape = false}) {
    setState(() { _showRail = false; _showDetails = false; });
    // 系統列可能被手勢叫出後未收回，進全螢幕時重新套用 immersive
    system.reapplyImmersive();
    if (landscape && !_forcedLandscape) {
      _forcedLandscape = true;
      system.setLandscapeOnly(true);
    }
  }

  void _exitFullscreen() {
    _cancelAutoFullscreen();
    setState(() => _showRail = true);
    _releaseLandscape();
  }

  void _releaseLandscape() {
    if (!_forcedLandscape) return;
    _forcedLandscape = false;
    system.setLandscapeOnly(false);
  }

  /// 橫向 HUD 切換（側欄按鈕、雙擊 HUD 畫面）
  void _cycleLandscapeHud() {
    final s = widget.settings;
    if (s == null) return;
    final next = s.cycleLandscapeHud();
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(tr('橫向 HUD：${landscapeHudLabel(next)}', 'Landscape HUD: ${landscapeHudLabel(next)}')),
          duration: const Duration(milliseconds: 1200)));
    setState(() {});
  }

  /// 目前要用的橫向 HUD 樣式：直向、子母畫面一律不套用
  LandscapeHud _clusterStyle(bool portrait) {
    final s = widget.settings;
    if (portrait || widget.pip || s == null) return LandscapeHud.off;
    return s.landscapeHud;
  }

  /// 「3D 道路畫面」：開啟 + 有畫面資料時執行辨識（所有道路畫面），其他情況停止
  /// 3D 道路畫面：顯示設定開啟、辨識沒有失敗；專業除錯模式一律不使用（直向、橫向都是，2026-11-27 依使用者）
  bool get _model3d => (widget.settings?.objectDetection ?? false) && !(widget.settings?.debugMode ?? false) &&
      !ObjectDetectionService.instance.failed;

  /// opview 畫面看得到（前景，或只是被通知欄 / 對話框暫時蓋住）；切到其他 App、關螢幕為 false
  bool get _appVisible {
    final st = WidgetsBinding.instance.lifecycleState;
    return st == null || st == AppLifecycleState.resumed || st == AppLifecycleState.inactive;
  }

  void _syncDetection(LandscapeHud style) {
    final s = widget.settings;
    // 背景：看不到 3D 畫面，3D 辨識不跑
    final model3d = _model3d && _appVisible;
    final want = model3d && s != null && !_stale && widget.videoRenderer != null;
    final svc = ObjectDetectionService.instance;
    svc.ensure(want, enabled: s?.objectDetection ?? false, state: widget.uiState, track: _videoTrack,
        accel: s?.detectorAccel, mode: s?.detectorMode, model: s?.detectorModel, signals: true); // 紅綠燈路口偵測：一律開啟（2026-11-24 依使用者，不再有顯示設定）
    svc.monitor3d(model3d); // 3D 畫面顯示中：監看每格繪製時間
  }

  MediaStreamTrack? _videoTrack() {
    final tracks = widget.videoRenderer?.srcObject?.getVideoTracks();
    return tracks == null || tracks.isEmpty ? null : tracks.first;
  }

  /// 橫向 HUD 畫面（吉米 / 樣式2 / 樣式1 / 樣式3）：取代原本的道路畫面堆疊。
  /// 中央相機區內疊：碰撞注意 / 巡航解除警示列、comma 警示（AlertRenderer）、起步提醒；
  /// 外層疊：盲點光暈、Connecting 遮罩、重新連線、退出全螢幕。雙擊 HUD 切換下一個樣式。
  Widget _clusterStack(LandscapeHud style, double screenW, double screenH, double scale) {
    final st = widget.uiState;
    final stopGo = !_stale && (StopGoAlerts.instance.greenLightEnabled ||
        StopGoAlerts.instance.leadDepartEnabled || StopGoAlerts.instance.standstillTimerEnabled);
    return MediaQuery(
      data: MediaQuery.of(context).copyWith(textScaler: TextScaler.noScaling),
      child: Stack(fit: StackFit.expand, children: [
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onDoubleTap: _cycleLandscapeHud,
          child: ClusterHudView(
            state: st,
            style: style,
            video: _videoLayer(),
            stale: _stale,
            hudEvery: widget.settings?.hudEvery ?? 4,
            transformFor: _getTransform,
            laneModel: _model3d,
            cameraObjects: () => ObjectDetectionService.instance.objects(),
            overlays: (cam) => [
              _clusterBanner(style, cam),
              AlertRenderer(uiState: st, scale: scale, compact: true),
              if (stopGo) Positioned.fill(child: StopGoOverlay(state: st, screenH: cam.height)),
            ],
          ),
        ),
        if (!_stale && st.leftBlindspot)
          Positioned(left: 0, top: 0, bottom: 0, child: IgnorePointer(child: BlindspotGlow(left: true,
            fastBlink: st.leftBlinker, width: screenW * .06))),
        if (!_stale && st.rightBlindspot)
          Positioned(right: 0, top: 0, bottom: 0, child: IgnorePointer(child: BlindspotGlow(left: false,
            fastBlink: st.rightBlinker, width: screenW * .06))),
        ..._connectingLayers(scale),
        // Gemini 語音助理（橫向 HUD）：麥克風鈕在左上角、錄影計時貼在鈕下緣（左側中間會擋到車速表，2026-11-26 移到左上）
        AssistantOverlay(showMic: !_showRail && widget.showControls, portrait: false, hudStyle: style),
        if (!_showRail && widget.showControls) _exitFullscreenButton(bottom: style == LandscapeHud.jimmy,
            compact: style == LandscapeHud.style3),
      ]),
    );
  }

  /// 橫向 HUD 相機區上方的警示列（碰撞注意 > 巡航解除）。
  /// 樣式3的中央是寶石形：往下移到 14% 高、置中，寬度不超過那裡的寶石寬度
  Widget _clusterBanner(LandscapeHud style, Size cam) {
    final banner = widget.uiState.eventBanner;
    if (banner.text.isEmpty) return const SizedBox.shrink();
    final style3 = style == LandscapeHud.style3;
    // 寶石形在 14% 高處的寬度約為 外框寬 − 0.45 × 高
    final maxW = style3 ? max(80.0, cam.width - cam.height * .45) : max(80.0, cam.width - 16);
    final marquee = EventMarquee(text: banner.text, collision: banner.collision,
        disengage: banner.disengage, fontSize: 17, maxWidth: maxW);
    return Positioned(top: style3 ? cam.height * .14 : 8, left: 8, right: 8, child: IgnorePointer(child: RepaintBoundary(
      child: style3 ? Center(child: marquee) : marquee)));
  }

  /// Connecting 遮罩（滾動連線紀錄）＋重新連線按鈕（一般畫面與橫向 HUD 共用）
  List<Widget> _connectingLayers(double scale) => [
    // Container(color:) 是 opaque hit test，同樣需讓點擊穿透
    if (!widget.pip && !widget.uiState.isConnected)
      IgnorePointer(child: Container(
        color: const Color(0xCC000000),
        alignment: Alignment.center,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Connecting…',
              style: TextStyle(
                color: const Color(0x99FFFFFF),
                fontSize: 40 * scale,
                fontWeight: FontWeight.w300,
              ),
            ),
            SizedBox(height: 20 * scale),
            ...widget.uiState.connectionLog.map((line) => Text(
              line,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: const Color(0x66FFFFFF),
                fontSize: 16 * scale,
                fontFamily: 'monospace',
                fontWeight: FontWeight.w300,
              ),
            )),
          ],
        ),
      )),

    // 重新連線：放右下角。原本在左下角，橫向會蓋住卡片左側的狀態徽章（資料中斷 / EXPERIMENTAL）
    if (!widget.pip && !widget.uiState.isConnected && widget.onReconnect != null)
      Positioned(
        bottom: 24,
        right: 24,
        child: ElevatedButton.icon(
          onPressed: widget.onReconnect,
          icon: const Icon(Icons.refresh),
          label: Text(tr('重新連線', 'Reconnect')),
        ),
      ),
  ];

  List<_RailItem> _railItems() => [
    // （km/h 按鈕已移除，單位在顯示設定切換；介面 / 儀表卡片也只在顯示設定切換）
    if (widget.settings != null && widget.uiState.alertSize == 0)
      _RailItem(Icons.settings_outlined, tr('顯示設定', 'Settings'), _openSettings),
    if (widget.settings?.pictureInPicture == true && system.pipSupported.value && widget.uiState.isConnected)
      _RailItem(Icons.picture_in_picture_alt, tr('子母畫面', 'PiP'), () async {
        final entered = await system.enterPip();
        if (!entered && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(tr('Android 未允許進入子母畫面', 'Android did not allow picture-in-picture'))));
        }
      }),
    // 橫向 HUD 切換（2026-11-19）：關 → 吉米 → 樣式1 → 樣式2 → 樣式3；只在橫向側欄顯示（直向不套用橫向 HUD）
    if (widget.settings != null && !_isPortrait(context))
      _RailItem(Icons.speed, 'HUD ${landscapeHudShort(widget.settings!.landscapeHud)}', _cycleLandscapeHud),
    _RailItem(Icons.fullscreen, tr('全螢幕', 'Fullscreen'), () => _enterFullscreen(landscape: true)),
    if (widget.onExit != null)
      _RailItem(Icons.logout, tr('退出', 'Exit'), widget.onExit!),
  ];

  // 系統字型放大最多跟到 1.2 倍：看得清楚，但不會撐爆固定寬度的側欄
  Widget _rail() {
    final mq = MediaQuery.of(context);
    final inset = mq.padding;
    final items = _railItems();
    return MediaQuery(
    data: mq.copyWith(textScaler: mq.textScaler.clamp(minScaleFactor: 1.0, maxScaleFactor: 1.2)),
    child: Container(width: _railContentWidth + inset.left,
    // 簡約樣式：純色卡片底；質感樣式：主畫面漸層
    color: OpStyle.isSimple ? (UiPalette.current.homeBg ?? Colors.black) : null,
    decoration: OpStyle.isSimple ? null : BoxDecoration(gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter,
        colors: [OpLook.of(UiPalette.current).bgTop, OpLook.of(UiPalette.current).bgMid])),
    padding: EdgeInsets.only(left: inset.left, top: inset.top, bottom: inset.bottom),
    child: LayoutBuilder(builder: (context, box) {
      final avail = box.maxHeight - _railHeaderH - _railFooterH;
      final slot = avail / items.length - 2 * _railBtnGapV;
      final h = slot.isFinite ? slot.clamp(_railBtnMinH, _railBtnMaxH).toDouble() : _railBtnMaxH;
      final t = (h - _railBtnMinH) / (_railBtnMaxH - _railBtnMinH);
      return SingleChildScrollView(child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        SizedBox(height: _railHeaderH, child: Center(child: OpStyle.isSimple ? _simpleLiveLabel(11) : _liveLabel(11))),
        for (var i = 0; i < items.length; i++) _railButton(items[i], h, t, i),
        const SizedBox(height: _railFooterH),
      ]));
    })));
  }

  // 退出全螢幕按鈕：放在最外層 Stack 最上面，不會被邊框 / Connecting 遮罩吃掉點擊
  // 放右上角：左上角是儀表介面的 "opview" 標題，放那裡會蓋住
  // [bottom]：放右下角（吉米 HUD 的右上角是「GEAR」標題）
  // [compact]：縮小並貼近右上角（樣式3：右上角稍內是方向燈）
  Widget _exitFullscreenButton({bool bottom = false, bool compact = false}) => Positioned(
    top: bottom ? null : 0, bottom: bottom ? 0 : null, right: 0,
    child: SafeArea(left: false, top: !bottom, bottom: bottom, child: Padding(
      padding: EdgeInsets.all(compact ? 4 : 10),
      child: Material(color: UiPalette.current.raised.withAlpha(0xB3), shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: IconButton(
          tooltip: tr('顯示操作列', 'Show controls'), iconSize: compact ? 22 : 26,
          constraints: compact ? const BoxConstraints(minWidth: 38, minHeight: 38) : null,
          padding: compact ? const EdgeInsets.all(8) : null,
          // 不要被 Material 撐成 48 點觸控區（圓框會跟著變大、壓到方向燈）
          style: compact ? const ButtonStyle(tapTargetSize: MaterialTapTargetSize.shrinkWrap) : null,
          icon: Icon(Icons.fullscreen_exit, color: dashboardTeal),
          onPressed: _exitFullscreen)))));

  // 警示列：道路畫面上方置中小膠囊，直向、橫向都有；碰撞注意（紅）> 巡航解除（藍）。
  // 原版介面放在 header（車速 / MAX 框）下方。
  // events.py 的 alert 不在這裡，維持 stock AlertRenderer（small / mid 底部橫幅、full 全螢幕）。
  /// [rightInset]：右側讓位寬度（直向右上角實驗模式符號亮著時，警示列畫到符號左邊就停，不覆蓋符號；2026-12-18）
  Widget _eventMarquee(double scale, double screenW, bool portrait, {double rightInset = 0}) {
    final modern = widget.uiState.modernOverlay;
    final banner = widget.uiState.eventBanner;
    if (banner.text.isEmpty) return const SizedBox.shrink();
    // 橫向：v20 字級 ×1.3（約 22.4），最寬畫面 70%（上限 560dp）；直向影像只有約 244 dp 高，字級 16、最寬扣左右邊距
    final maxW = portrait ? screenW - 24 - rightInset : (screenW * .7 < 560 ? screenW * .7 : 560.0);
    return Positioned(
      top: modern ? (portrait ? 8 : 12) : 300 * scale + 6,
      left: 12, right: 12 + rightInset,
      child: IgnorePointer(child: RepaintBoundary(
        child: EventMarquee(text: banner.text, collision: banner.collision, disengage: banner.disengage,
          fontSize: portrait ? 16 : 17.25 * 1.3, maxWidth: maxW))));
  }

  /// 橫向右上角第一個元件的上緣：全螢幕時讓給叫回按鈕（上下內距 10 + 按鈕 48）
  double get _rightTop => _showRail ? 12 : 66;

  /// 儀表介面的啟用狀態外框寬度（dp，固定，不隨畫面縮放）
  static const modernBorderSize = 6.0;

  /// 橫向警示列下緣
  static const _landscapeBannerBottom = 12 + 17.25 * 1.3 * 2.2;

  Widget _details() => Positioned(top: 50, bottom: 20, right: 16,
    child: Container(width: 270, padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: UiPalette.current.panel.withAlpha(0xED), borderRadius: BorderRadius.circular(18)),
      child: SingleChildScrollView(child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
        Text(tr('連線資訊', 'Connection'), style: TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 8),
        Text(tr('傳輸：WebRTC\n相機：${widget.uiState.streamType}\n裝置：${widget.uiState.deviceType.isEmpty ? tr("未知", 'Unknown') : widget.uiState.deviceType}\n校正：${widget.uiState.calStatus}\n資料：${_stale ? tr("等待更新", 'Waiting') : tr("接收中", 'Receiving')}\n介面運算：手機端', 'Transport: WebRTC\nCamera: ${widget.uiState.streamType}\nDevice: ${widget.uiState.deviceType.isEmpty ? tr("未知", 'Unknown') : widget.uiState.deviceType}\nCalibration: ${widget.uiState.calStatus}\nData: ${_stale ? tr("等待更新", 'Waiting') : tr("接收中", 'Receiving')}\nUI rendering: on phone'),
          style: const TextStyle(fontSize: 12, height: 1.6, color: Colors.white70)),
        const SizedBox(height: 8),
        ...widget.uiState.connectionLog.take(3).map((line) => Text(line,
          maxLines: 2, overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 10, color: Colors.white54))),
      ]))));

  // cached transform inputs — only recompute when these change
  List<double> _cachedRpyCalib = [];
  List<double> _cachedWideFromDeviceEuler = [];
  String _cachedCalStatus = '';
  String _cachedDeviceType = '';
  String _cachedSensor = '';
  String _cachedStreamType = '';
  double _cachedScreenW = 0;
  double _cachedScreenH = 0;
  List<List<double>> _cachedTransform = [
    [0, 0, 0], [0, 0, 0], [0, 0, 0],
  ];

  /// 直向：操作列放到影像下方（橫向放左側）。PiP 小窗一律視為橫向。
  bool _isPortrait(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    return !widget.pip && size.height > size.width;
  }

  @override
  Widget build(BuildContext context) {
    final portrait = _isPortrait(context);
    final showBar = _showRail && widget.showControls && !widget.pip;
    final videoStack = LayoutBuilder(builder: (context, constraints) {
        final screenW = constraints.maxWidth;
        final screenH = constraints.maxHeight;
        // HUD / 警示 / 邊框依「短邊」縮放：橫向 = 高（與原本相同），直向 = 寬（避免直向時被放大到超出寬度）
        final scale = min(screenW, screenH) / 1080.0;
        // 橫向 HUD（顯示設定 / 側欄「HUD」按鈕）：取代整個道路畫面堆疊
        final hudStyle = _clusterStyle(portrait);
        if (!widget.pip) _syncDetection(hudStyle);
        if (hudStyle != LandscapeHud.off) return _clusterStack(hudStyle, screenW, screenH, scale);
        // 啟用狀態外框（綠＝啟用、藍＝未啟用、灰＝介入）。儀表介面原本 3 × scale，手機上只有約 1 dp 看不出來，
        // 2026-11-14 改為固定 6 dp（不隨畫面縮放）；畫中畫維持 3 × scale，原版介面維持 uiBorderSize × scale。
        // HUD 層內縮同樣寬度（Padding），盲點光暈、路徑裁切區也跟著內縮，版面相對位置不變。
        final borderSize = widget.pip ? 3 * scale : widget.uiState.modernOverlay ? modernBorderSize : uiBorderSize * scale;
        // 實驗模式圖示（直向、橫向唯一的實驗模式標示，openpilot HUD 圖案）：直向 34 dp，橫向依短邊縮放（36~56 dp）。
        //   comma 回報實驗模式（selfdriveState.experimentalMode）時出現（UIState.e2eBadge）。
        //   直向：道路畫面右上角（2026-12-18 由左側中上移來），和上方跑馬燈警示列同一列（垂直置中對齊），
        //         符號亮著時警示列畫到符號左邊就停（_eventMarquee rightInset），不覆蓋符號；符號沒亮時警示列照舊全寬
        //   橫向：右上角（同 openpilot）。全螢幕時右上角是叫回按鈕 → 排在按鈕下方；
        //   起步提醒圈、車輛資訊框再往下排（直向、橫向都一樣），互不重疊
        // 專業除錯模式（直向）：sunnypilot 道路畫面元件（HUD、雷達點、前車目標、方向燈 / 盲點、轉向角 / 橫向加速度），見 sp_onroad.dart
        final spDebug = portrait && !widget.pip && !_stale && (widget.settings?.debugMode ?? false);
        // 專業除錯模式改用 sunnypilot HUD 右上角的實驗模式鈕（SpHud），不顯示 opview 的實驗模式圖示
        final expShown = !widget.pip && !_stale && widget.uiState.e2eBadge && !spDebug;
        final expSize = portrait ? 34.0 : (88 * scale).clamp(36.0, 56.0).toDouble();
        final bannerOn = widget.uiState.eventBanner.text.isNotEmpty;
        final bannerBottom = portrait ? 8.0 + 16 * 2.2 : _landscapeBannerBottom;
        // 直向：與警示列（上緣 8、高 16 × 2.2）垂直置中
        final expTop = portrait ? 8.0 + (16 * 2.2 - expSize) / 2 : _rightTop;
        // 直向符號亮著時，警示列右側讓出符號寬度 + 8 dp 間距
        final marqueeInset = portrait && expShown && widget.uiState.modernOverlay ? expSize + 8 : 0.0;
        // 右上角由上往下：全螢幕叫回按鈕（橫向全螢幕）→ 實驗模式圖示 → 車輛資訊框（詳細介面）→ 起步提醒圈，
        // 上方警示列出現時一起往下讓位（2026-11-13：原本資訊框與起步提醒圈都貼右上角 12 dp，會疊在一起）
        final rightBelow = expShown ? expTop + expSize + 8 : null;
        final detailed = widget.settings?.layout == ViewerLayout.detailed;
        final detailsTop = max(rightBelow ?? (portrait ? 12.0 : _rightTop), bannerOn ? bannerBottom + 6 : 0.0);
        final stopGoMinTop = detailed ? detailsTop + VehicleDetails.height + 8 : (rightBelow ?? 0.0);

        // recompute transform only when inputs change
        final transform = _getTransform(screenW, screenH);

        // content rect (inside border)
        final contentRect = Rect.fromLTWH(
          borderSize, borderSize,
          screenW - 2 * borderSize, screenH - 2 * borderSize,
        );

        return MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.noScaling),
          child: Stack(
            fit: StackFit.expand,
            children: [
              // layer 0 + 1a: video + model overlay（「3D 道路畫面」：改成三線道 3D 模型，不畫相機與路徑）
              if (_model3d && !widget.pip)
                Positioned.fromRect(rect: contentRect, child: ClipRect(child: LaneModelView(
                  state: widget.uiState, stale: _stale,
                  cameraObjects: () => ObjectDetectionService.instance.objects())))
              else
                _videoLayer(),
              if (!_stale && !(_model3d && !widget.pip)) ClipRect(
                clipper: _ContentClipper(contentRect),
                child: CustomPaint(
                  size: Size(screenW, screenH),
                  painter: ModelRendererPainter(
                    state: widget.uiState,
                    carSpaceTransform: transform,
                    contentRect: contentRect,
                    spStyle: spDebug, // 專業除錯模式：原版前車三角與路徑顏色（同 sunnypilot）
                  ),
                ),
              ),

              // layer 1a': 專業除錯模式：雷達點 + 前車目標（投影到道路畫面）
              if (spDebug && (widget.settings!.proRadar || widget.settings!.proLeads)) IgnorePointer(child: ClipRect(
                clipper: _ContentClipper(contentRect),
                child: CustomPaint(
                  size: Size(screenW, screenH),
                  painter: SpRadarLeadPainter(state: widget.uiState, link: DebugLink.instance,
                      transform: transform, contentRect: contentRect,
                      showRadar: widget.settings!.proRadar, showLeads: widget.settings!.proLeads),
                ),
              )),

              // layer 1b: HUD + alerts — always visible
              // RepaintBoundary isolates widget rebuilds from the video/model layer
              Padding(
                padding: EdgeInsets.all(borderSize),
                child: RepaintBoundary(
                  child: ClipRect(
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        if (widget.pip)
                          CompactHud(state: widget.uiState, stale: _stale)
                        else ...[
                          ThrottledHud(
                            version: widget.uiState.version,
                            every: widget.settings?.hudEvery ?? 4,
                            invalidateKey: (screenW, screenH, _stale,
                              widget.uiState.modernOverlay, widget.uiState.status,
                              widget.uiState.e2eBadge, widget.uiState.alertSize,
                              widget.uiState.leadDistance != null, widget.settings?.layout,
                              widget.uiState.leftBlinker, widget.uiState.rightBlinker,
                              widget.uiState.gearShifter, widget.uiState.hideHudCard),
                            builder: () => Stack(fit: StackFit.expand, children: [
                              // 直向（方案 B）：儀表卡片與兩側方向燈都在影像下方的 PortraitPanel
                              if (widget.uiState.modernOverlay) ...[
                                if (!portrait) DashboardHud(state: widget.uiState, stale: _stale),
                              ] else if (!_stale && !spDebug) HudRenderer(uiState: widget.uiState, scale: scale),
                              if (widget.settings?.layout == ViewerLayout.detailed)
                                VehicleDetails(state: widget.uiState, stale: _stale, top: detailsTop),
                            ]),
                          ),
                        ],
                        if (!widget.pip && _showDetails && widget.uiState.alertSize == 0) _details(),
                        if (!widget.pip) _eventMarquee(scale, screenW, portrait, rightInset: marqueeInset),
                        // comma 事件（接管方向盤等 alert）：直向、橫向都貼在道路畫面底部。
                        // 直向影像只有約 244 dp 高，依短邊算的 scale 太小 → 改用寬度 / 1500（字約 16 sp），
                        // 且高度依字級決定（不用 stock 固定高度，避免蓋掉太多道路畫面）
                        if (!widget.pip) AlertRenderer(uiState: widget.uiState,
                          scale: portrait ? max(scale, screenW / 1500) : scale,
                          compact: widget.uiState.modernOverlay, fitHeight: portrait),
                        // 前車起步 / 綠燈起步 / 停等計時：直向、橫向都顯示在道路畫面右側（聲音另由 app.dart 播放）
                        if (!widget.pip && !_stale && (StopGoAlerts.instance.greenLightEnabled ||
                            StopGoAlerts.instance.leadDepartEnabled || StopGoAlerts.instance.standstillTimerEnabled))
                          Positioned.fill(child: StopGoOverlay(state: widget.uiState, screenH: screenH,
                              minTop: stopGoMinTop)),
                        // 實驗模式圖示：道路畫面右上角（comma 在實驗模式才出現）
                        if (expShown)
                          Positioned(top: expTop, right: 12, child: ExperimentalBadge(size: expSize)),
                      ],
                    ),
                  ),
                ),
              ),

              // 專業除錯模式：方向燈 / 盲點圖示（中央兩側）、轉向角 / 橫向加速度（右上）、onroadEvents（中央，comma 警示框樣式）
              if (spDebug)
                Positioned.fromRect(rect: contentRect, child: Stack(fit: StackFit.expand, children: [
                  // sunnypilot HUD：上方漸層、MAX 框、目前車速、實驗模式鈕（最底層，其他元件畫在上面，同 HudRendererSP._render 順序）
                  SpHud(state: widget.uiState, width: contentRect.width),
                  if (widget.settings!.proSignals) SpTurnSignals(state: widget.uiState, width: contentRect.width),
                  // 轉向角 / 橫向加速度：sunnypilot 右側開發者欄位的位置（實驗模式鈕下方），自己換算位置
                  if (widget.settings!.proLateral)
                    Positioned.fill(child: SpLateralPanel(link: DebugLink.instance, width: contentRect.width)),
                  // comma onroadEvents：comma 警示框樣式，道路畫面垂直置中（下緣是 comma 本身的警示）
                  if (widget.settings!.proEvents)
                    Positioned.fill(child: Center(child: SpOnroadEvents(link: DebugLink.instance, width: contentRect.width))),
                ])),

              // layer 1c: 盲點邊緣光暈（從螢幕邊緣向內淡化）；盲點 + 同側方向燈 → 快閃
              // 專業除錯模式改用 sunnypilot 的盲點圖示（SpTurnSignals），不重複顯示光暈
              if (!(spDebug && widget.settings!.proSignals) && !widget.pip && !_stale && widget.uiState.leftBlindspot)
                Positioned(left: borderSize, top: borderSize, bottom: borderSize,
                  child: IgnorePointer(child: BlindspotGlow(left: true,
                    fastBlink: widget.uiState.leftBlinker, width: screenW * .09))),
              if (!(spDebug && widget.settings!.proSignals) && !widget.pip && !_stale && widget.uiState.rightBlindspot)
                Positioned(right: borderSize, top: borderSize, bottom: borderSize,
                  child: IgnorePointer(child: BlindspotGlow(left: false,
                    fastBlink: widget.uiState.rightBlinker, width: screenW * .09))),

              // layer 2: engagement border — always visible
              // IgnorePointer: 無 child 的 CustomPaint 預設 hitTest 為 true，
              // 會吃掉整個畫面的點擊（原本退出全螢幕按鈕因此按不到）
              IgnorePointer(child: CustomPaint(
                size: Size(screenW, screenH),
                painter: _EngagementBorderPainter(
                  status: widget.uiState.status,
                  borderSize: borderSize,
                ),
              )),

              // layer 3: connecting overlay with rolling status log + 重新連線
              ..._connectingLayers(scale),

              // layer 3b: Gemini 語音助理（橫向）：REC 計時、處理狀態、全螢幕時的圓形麥克風鈕；
              // 直向的語音按鈕在下方 PortraitPanel，這裡不顯示
              if (!widget.pip) Padding(padding: EdgeInsets.all(borderSize),
                child: AssistantOverlay(showMic: !_showRail && widget.showControls, portrait: portrait)),

              // layer 4: 退出全螢幕（永遠在最上層）
              if (!widget.pip && !_showRail && widget.showControls)
                _exitFullscreenButton(),
            ],
          ),
        );
      });
    if (!portrait) {
      return Scaffold(
        backgroundColor: Colors.black,
        body: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (showBar) _rail(),
          Expanded(child: videoStack),
        ]),
      );
    }
    // 直向（方案 B）：影像依相機比例完整顯示在上方 → 儀表區 → 操作列
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final debugMode = !widget.pip && (widget.settings?.debugMode ?? false);
    return Scaffold(
      // 質感樣式（2026-12-13 跟主畫面一致）：道路畫面以外的區域用主畫面漸層底（道路畫面本身仍是黑底）
      // 簡約樣式：黑底（newset 原樣）
      backgroundColor: OpStyle.isSimple ? (UiPalette.current.homeBg ?? Colors.black) : OpLook.of(UiPalette.current).bgTop,
      body: _pageBackground(SafeArea(bottom: false, child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        AspectRatio(aspectRatio: _videoAspect(), child: videoStack),
        // 專業除錯模式：加速度趨勢圖在道路畫面正下方（Candy0707 sunnypilot trend_ui 的三條線，20 Hz 自己重畫）
        if (debugMode && widget.settings!.proAccel)
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 6, 8, 0),
            child: SizedBox(height: 104, child: AccelTrendChart(link: DebugLink.instance)),
          ),
        Expanded(child: Padding(
          padding: EdgeInsets.only(bottom: showBar ? 0 : bottomInset),
          child: MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: TextScaler.noScaling),
            child: ThrottledHud(
              version: widget.uiState.version,
              every: widget.settings?.hudEvery ?? 4,
              invalidateKey: (_stale, widget.uiState.modernOverlay,
                widget.uiState.status, widget.uiState.e2eBadge,
                widget.uiState.alertSize, widget.uiState.alertText1, widget.uiState.leadDistance != null,
                widget.uiState.collisionText, widget.uiState.gearShifter,
                widget.uiState.leftBlinker, widget.uiState.rightBlinker,
                debugMode,
                widget.settings?.proDevice, widget.settings?.proDebugBlock,
                widget.uiState.hideHudCard,
                // 語音助理按鈕出現 / 消失（按鈕內的狀態動畫自己更新）
                GeminiConfig.instance.enabled),
              builder: () => PortraitPanel(state: widget.uiState, stale: _stale,
                  // 專業除錯模式：儀表卡片不顯示，下方給除錯區塊
                  debugMode: debugMode,
                  showDevice: widget.settings?.proDevice ?? true,
                  showDebugBlock: widget.settings?.proDebugBlock ?? true,
                  voiceEnabled: GeminiConfig.instance.enabled),
            ),
          ),
        )),
        if (showBar) _bottomBar(),
      ]))),
    );
  }

  /// 直向影像區比例 = 目前串流相機（road / wideRoad）的原始比例，
  /// 影像以 cover 填入時剛好不裁切，投影（路徑、前車框）與畫面一致
  double _videoAspect() {
    final cam = _lookupCamera();
    final c = widget.uiState.streamType == 'wideRoad' ? cam.ecam : cam.fcam;
    return c.width > 0 && c.height > 0 ? c.width / c.height : 1928 / 1208;
  }

  // 直向操作列：畫面最下方一排按鈕（同側欄的按鈕與順序），左側小字顯示 LIVE / OFFLINE
  // 操作列高度固定 64（不可改變）；v21 移除 km/h 按鈕後，按鈕變寬，圖示 20 → 28、字級 11 → 14
  // （64 扣下方間距 6 = 58；圖示 28 + 間距 4 + 字 14 × 1.2 倍字型 × 1.15 ≈ 51，放得下）
  static const double _barHeight = 64;
  /// 直向整頁底：質感樣式 = 主畫面漸層；簡約樣式 = 不加（Scaffold 黑底）
  Widget _pageBackground(Widget child) => OpStyle.isSimple ? child : OpBackground(child: child);

  Widget _bottomBar() {
    final mq = MediaQuery.of(context);
    final inset = mq.padding;
    final items = _railItems();
    // 簡約樣式（newset 原樣）：純色卡片底的操作列；LIVE 列高 14
    if (OpStyle.isSimple) {
      return MediaQuery(
        data: mq.copyWith(textScaler: mq.textScaler.clamp(minScaleFactor: 1.0, maxScaleFactor: 1.2)),
        child: Padding(
          // 2026-12-13：底色用整頁的主畫面底色（Scaffold 已鋪）
          padding: EdgeInsets.only(left: inset.left + 4, right: inset.right + 4, bottom: inset.bottom),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            SizedBox(height: 14, child: Center(child: _simpleLiveLabel(10))),
            SizedBox(height: _barHeight, child: Row(children: [
              for (var i = 0; i < items.length; i++) Expanded(child: Padding(
                padding: const EdgeInsets.fromLTRB(2, 0, 2, 6),
                child: _simpleButton(items[i], i, 28, 14, 16, 4),
              )),
            ])),
          ]),
        ),
      );
    }
    return MediaQuery(
      data: mq.copyWith(textScaler: mq.textScaler.clamp(minScaleFactor: 1.0, maxScaleFactor: 1.2)),
      child: Padding(
        // 2026-12-13：底色改用整頁的主畫面漸層（直向 Scaffold 已鋪），按鈕用主畫面面板樣式
        padding: EdgeInsets.only(left: inset.left + 6, right: inset.right + 6, bottom: inset.bottom),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          // LIVE / OFFLINE 列（2026-12-13 18 → 14）
          SizedBox(height: 14, child: Center(child: _liveLabel(10))),
          SizedBox(height: _barHeight, child: Row(children: [
            for (var i = 0; i < items.length; i++) Expanded(child: Padding(
              padding: const EdgeInsets.fromLTRB(3, 0, 3, 6),
              child: _chromeButton(items[i], i, 26, 13.5, 12),
            )),
          ])),
        ]),
      ),
    );
  }

  /// video layer: RTCVideoView with BoxFit.cover, or black placeholder
  Widget _videoLayer() {
    if (widget.videoRenderer == null) {
      return Container(color: Colors.black);
    }
    return RTCVideoView(
      widget.videoRenderer!,
      key: ObjectKey(widget.videoRenderer),
      objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
    );
  }

  /// return cached transform, recompute only when inputs changed
  List<List<double>> _getTransform(double screenW, double screenH) {
    final st = widget.uiState;
    if (screenW == _cachedScreenW &&
        screenH == _cachedScreenH &&
        st.calStatus == _cachedCalStatus &&
        st.deviceType == _cachedDeviceType &&
        st.sensor == _cachedSensor &&
        st.streamType == _cachedStreamType &&
        listEquals(st.rpyCalib, _cachedRpyCalib) &&
        listEquals(st.wideFromDeviceEuler, _cachedWideFromDeviceEuler)) {
      return _cachedTransform;
    }

    _cachedScreenW = screenW;
    _cachedScreenH = screenH;
    _cachedCalStatus = st.calStatus;
    _cachedDeviceType = st.deviceType;
    _cachedSensor = st.sensor;
    _cachedStreamType = st.streamType;
    _cachedRpyCalib = List.of(st.rpyCalib);
    _cachedWideFromDeviceEuler = List.of(st.wideFromDeviceEuler);
    _cachedTransform = _calcFrameMatrix(screenW, screenH);
    return _cachedTransform;
  }

  /// compute the 3D->2D projection matrix
  /// ported from augmented_road_view.py:161-218 + dashy augmented_road_view.js
  List<List<double>> _calcFrameMatrix(double screenW, double screenH) {
    final isWideCamera = widget.uiState.streamType == 'wideRoad';

    // camera config — ecam for wide, fcam for road (augmented_road_view.py:174-175)
    final deviceCamera = _lookupCamera();
    final camConfig = isWideCamera ? deviceCamera.ecam : deviceCamera.fcam;
    final intrinsic = camConfig.intrinsics;
    final camW = camConfig.width.toDouble();
    final camH = camConfig.height.toDouble();

    // zoom: 2.0 for wide, 1.1 for road (augmented_road_view.py:177)
    final zoom = isWideCamera ? 2.0 : 1.1;

    // calibration: wide uses view_from_wide_calib, road uses view_from_calib (augmented_road_view.py:176)
    final calibration = isWideCamera ? _computeWideViewFromCalib() : _computeViewFromCalib();

    // video scale matches BoxFit.cover: use the larger ratio
    final videoScale = max(screenW / camW, screenH / camH);
    final focalScaled = intrinsic[0][0] * videoScale * zoom;

    // scaled intrinsic: positive focal for Flutter Canvas (Y-down)
    // stock openpilot uses -focal for OpenGL (Y-up), dashy uses -focal + canvas transform
    final scaledIntrinsic = [
      [focalScaled, 0.0, screenW / 2],
      [0.0, focalScaled, screenH / 2],
      [0.0, 0.0, 1.0],
    ];

    // final transform: scaledIntrinsic @ calibration
    return matmul3x3(scaledIntrinsic, calibration);
  }

  /// look up camera by device type + sensor, fallback to default
  DeviceCameraConfig _lookupCamera() {
    final st = widget.uiState;
    if (st.deviceType.isNotEmpty && st.sensor.isNotEmpty) {
      return deviceCameras[(st.deviceType, st.sensor)] ?? defaultDeviceCamera;
    }
    return defaultDeviceCamera;
  }

  /// road camera: view_from_calib = VIEW_FRAME_FROM_DEVICE_FRAME @ device_from_calib
  List<List<double>> _computeViewFromCalib() {
    final st = widget.uiState;
    if (st.rpyCalib.length != 3 || st.calStatus != 'calibrated') {
      return viewFrameFromDeviceFrame;
    }
    final deviceFromCalib = rotFromEuler(st.rpyCalib);
    return matmul3x3(viewFrameFromDeviceFrame, deviceFromCalib);
  }

  /// wide camera: view_from_wide_calib = VIEW_FRAME_FROM_DEVICE_FRAME @ wide_from_device @ device_from_calib
  /// (augmented_road_view.py:157-159)
  List<List<double>> _computeWideViewFromCalib() {
    final st = widget.uiState;
    if (st.rpyCalib.length != 3 || st.calStatus != 'calibrated') {
      return viewFrameFromDeviceFrame;
    }
    final deviceFromCalib = rotFromEuler(st.rpyCalib);
    if (st.wideFromDeviceEuler.length == 3) {
      final wideFromDevice = rotFromEuler(st.wideFromDeviceEuler);
      return matmul3x3(viewFrameFromDeviceFrame, matmul3x3(wideFromDevice, deviceFromCalib));
    }
    // fallback: same as road calibration
    return matmul3x3(viewFrameFromDeviceFrame, deviceFromCalib);
  }
}

// -- content area clipper (replaces scissor mode from stock) --

class _ContentClipper extends CustomClipper<Rect> {
  final Rect contentRect;
  _ContentClipper(this.contentRect);

  @override
  Rect getClip(Size size) => contentRect;

  @override
  bool shouldReclip(_ContentClipper oldClipper) => oldClipper.contentRect != contentRect;
}

// -- engagement border painter --

class _EngagementBorderPainter extends CustomPainter {
  final UIStatus status;
  final double borderSize;

  _EngagementBorderPainter({required this.status, required this.borderSize});

  @override
  void paint(Canvas canvas, Size size) {
    // outer black border
    final outerRect = Offset.zero & size;
    canvas.drawRect(outerRect, Paint()
      ..color = Colors.black
      ..style = PaintingStyle.stroke
      ..strokeWidth = borderSize);

    // inner colored rounded rect
    final innerRect = Rect.fromLTWH(
      borderSize / 2, borderSize / 2,
      size.width - borderSize, size.height - borderSize,
    );
    final borderColor = borderColors[status] ?? borderColors[UIStatus.disengaged]!;
    final rrect = RRect.fromRectAndRadius(innerRect, Radius.circular(borderSize * 1.2));
    canvas.drawRRect(rrect, Paint()
      ..color = borderColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = borderSize);
  }

  @override
  bool shouldRepaint(_EngagementBorderPainter old) =>
    old.status != status || old.borderSize != borderSize;
}

// -- 側欄按鈕定義 --

class _RailItem {
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  // 圖示顏色：介面主色 dashboardTeal（多彩配色時依序輪流）。原本的 color 參數沒有任何地方傳入，2026-12-10 移除（analyzer unused_element_parameter）
  const _RailItem(this.icon, this.label, this.onTap);
}
