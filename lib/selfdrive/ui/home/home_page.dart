// opview 主畫面
//   HomePage 依「版面設定」的樣式選主畫面：質感樣式 = 本檔 QualityHomePage、簡約樣式 = home_page_simple.dart
//
// 質感樣式（2026-12-13 依設計稿重做，newmain 分支）
//   版面照設計稿（粉紫 = 糖果色、金色 = 香檳金）：
//   opview. 標誌 + 版面設定膠囊 → 夜間道路主視覺（home_hero_image.dart）→ 準備出發 + 連線狀態
//   → 進入 opview 發光主按鈕 → 毛玻璃面板：車型（點開選品牌 / 車型）/ 尋找愛車 / 顯示設定 / 裝置設定 → 離開程式
//   顏色由 OpLook 依目前介面配色決定；切換配色整頁自動跟著換
//   尋找愛車：車輛打 P 檔時自動記錄的手機 GPS 座標 → Google Maps 標點（services/parked_car.dart）
//
// 車型讀寫透過 comma 的 dashy serverd（lib/services/comma_models_api.dart），offroad 也能用；
// 寫入 dp_dev_model_selected，comma 重新開機後生效。
//
// 主畫面只需要找到 comma（mDNS / 快取 IP / 手動 IP）並連 :5088，不建立 WebRTC（見 ConnectionManager.setStreaming）。
// 讀到的車型清單存在 _lastModels（App 存活期間）：從 opview 畫面返回主畫面時立即顯示，再於背景更新；
// 背景更新失敗不清掉清單（只把狀態標成「上次讀取」）。錯誤只顯示一行簡短原因，完整內容寫 log。

import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:opview/services/comma_models_api.dart';
import 'package:opview/services/parked_car.dart';
import 'package:opview/services/viewer_settings.dart';
import 'package:opview/services/float_window.dart';
import 'package:opview/selfdrive/ui/settings/viewer_settings_dialog.dart';
import 'package:opview/selfdrive/ui/settings/op_settings_link.dart';
import 'package:opview/selfdrive/ui/ui_palette.dart';
import 'package:opview/selfdrive/ui/settings/palette_picker.dart';
import 'package:opview/selfdrive/ui/home/home_hero_image.dart';
import 'package:opview/selfdrive/ui/op_look.dart';
import 'package:opview/selfdrive/ui/home/home_page_simple.dart';
import 'package:opview/common/i18n.dart';
import 'package:opview/selfdrive/ui/fit_text.dart';
import 'package:opview/selfdrive/ui/settings/language_picker.dart';

// App 存活期間保留最後一次讀到的車型清單（HomePage 每次回到主畫面都會重建）
CommaModels? _lastModels;
String? _lastModelsHost;

/// 主畫面：依「版面設定」的樣式（OpStyle）顯示質感樣式或簡約樣式，切換時立即換
class HomePage extends StatelessWidget {
  final ViewerSettings settings;
  final String? Function() hostGetter;
  final VoidCallback onEnterOpview;
  final VoidCallback? onHostUnreachable;

  const HomePage({
    super.key,
    required this.settings,
    required this.hostGetter,
    required this.onEnterOpview,
    this.onHostUnreachable,
  });

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: settings,
    builder: (context, _) => OpStyle.isSimple
        ? SimpleHomePage(settings: settings, hostGetter: hostGetter,
            onEnterOpview: onEnterOpview, onHostUnreachable: onHostUnreachable)
        : QualityHomePage(settings: settings, hostGetter: hostGetter,
            onEnterOpview: onEnterOpview, onHostUnreachable: onHostUnreachable),
  );
}

/// 質感樣式主畫面
class QualityHomePage extends StatefulWidget {
  final ViewerSettings settings;
  /// 目前或最近一次找到的 comma IP（ConnectionManager.lastKnownHost）
  final String? Function() hostGetter;
  final VoidCallback onEnterOpview;
  /// 讀不到 comma 時呼叫（重新搜尋 comma，IP 可能變了）
  final VoidCallback? onHostUnreachable;

  const QualityHomePage({
    super.key,
    required this.settings,
    required this.hostGetter,
    required this.onEnterOpview,
    this.onHostUnreachable,
  });

  @override
  State<QualityHomePage> createState() => _QualityHomePageState();
}

class _QualityHomePageState extends State<QualityHomePage> {
  CommaModels? _models;
  String? _host;
  String? _brand; // null = 自動偵測
  String? _model;
  String? _status;
  bool _loading = false;
  bool _saving = false;
  bool _fresh = false; // 這次進主畫面後已成功讀過（false = 顯示的是上次讀取的清單）
  Timer? _poll;
  bool _modelExpanded = false; // 車型列點開後顯示品牌 / 車型選擇

  @override
  void initState() {
    super.initState();
    final cached = _lastModels;
    if (cached != null) {
      _applyModels(_lastModelsHost, cached);
      _status = null;
    } else {
      _status = tr('尋找 comma 中…', 'Searching for comma…');
    }
    _tryLoad(force: cached != null);
    // comma 還沒找到 / 還沒開機：每 3 秒再試，讀到車型清單就停
    _poll = Timer.periodic(const Duration(seconds: 3), (_) {
      if (!_fresh) _tryLoad(force: true);
    });
  }

  void _applyModels(String? host, CommaModels m) {
    _host = host;
    _models = m;
    _model = m.selected.isEmpty ? null : m.selected;
    _brand = _model == null ? null : m.brandOf(_model!);
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<String?> _resolveHost() async => widget.hostGetter() ?? await loadManualCommaHost();

  Future<void> _tryLoad({bool force = false}) async {
    if (_loading || (_models != null && !force)) return;
    final host = await _resolveHost();
    if (!mounted) return;
    if (host == null) {
      if (_models == null) setState(() => _status = tr('尋找 comma 中…', 'Searching for comma…'));
      return;
    }
    _loading = true;
    if (_models == null) setState(() => _status = tr('讀取車型中…', 'Reading car model…'));
    try {
      final m = await fetchCommaModels(host);
      if (!mounted) return;
      // 使用者正在改選（待確認）時不要蓋掉下拉選單，只更新清單與目前車型
      final keepPending = _models != null && _pendingDiffers;
      final brand = _brand, model = _model;
      _applyModels(host, m);
      if (keepPending) { _brand = brand; _model = model; }
      _lastModels = m;
      _lastModelsHost = host;
      _fresh = true;
      _status = null;
      debugPrint('[opview] home: models loaded from $host (${m.byBrand.length} brands, selected=${m.selected.isEmpty ? 'AUTO' : m.selected})');
    } catch (e) {
      // 已有清單（上次讀取）時不清掉、也不顯示錯誤，只把狀態標成「上次讀取」
      if (_models == null) _status = tr('未連線：${shortCommaError(e)}', 'Not connected: ${shortCommaError(e)}');
      debugPrint('[opview] home: load models failed $host: $e');
      widget.onHostUnreachable?.call();
    } finally {
      _loading = false;
      if (mounted) setState(() {});
    }
  }

  Future<void> _setIp() async {
    final v = await askCommaHost(context, _host ?? widget.hostGetter());
    if (v == null || !mounted) return;
    // 手動 IP 只在找不到 comma 時使用；這裡直接用輸入的 IP 讀一次
    _loading = true;
    setState(() => _status = tr('讀取車型中…', 'Reading car model…'));
    try {
      final m = await fetchCommaModels(v);
      if (!mounted) return;
      _applyModels(v, m);
      _lastModels = m;
      _lastModelsHost = v;
      _fresh = true;
      _status = null;
    } catch (e) {
      _status = tr('未連線：${shortCommaError(e)}（$v）', 'Not connected: ${shortCommaError(e)} ($v)');
      debugPrint('[opview] home: load models failed $v: $e');
    } finally {
      _loading = false;
      if (mounted) setState(() {});
    }
  }

  Future<void> _confirm() async {
    final host = _host;
    final messenger = ScaffoldMessenger.of(context);
    if (host == null || _models == null) return;
    if (_brand != null && _model == null) {
      messenger.showSnackBar(SnackBar(content: Text(tr('請選擇車型', 'Select a car model'))));
      return;
    }
    final target = _brand == null ? null : _model; // null = 自動偵測
    setState(() => _saving = true);
    try {
      await selectCommaModel(host, target);
      debugPrint('[opview] home: model set to ${target ?? 'AUTO'} on $host');
      final m = await fetchCommaModels(host);
      if (!mounted) return;
      _lastModels = m;
      _lastModelsHost = host;
      setState(() => _applyModels(host, m));
      messenger.showSnackBar(SnackBar(content: Text(
          tr('已設定為「${target ?? tr('自動偵測', 'Auto detect')}」，${m.applyText}', 'Set to "${target ?? tr('自動偵測', 'Auto detect')}". ${m.applyText}'))));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(tr('設定失敗：$e', 'Failed: $e'))));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  String get _currentText {
    final m = _models;
    if (m == null) return '—';
    return m.selected.isEmpty ? tr('自動偵測', 'Auto detect') : m.selected;
  }

  bool get _pendingDiffers {
    final m = _models;
    if (m == null) return false;
    final pending = _brand == null ? '' : (_model ?? '');
    return pending != m.selected;
  }


  // ───────────── 主畫面 UI（2026-12-13 依設計稿重做）─────────────

  String get _layoutLabel => switch (widget.settings.layout) {
        ViewerLayout.dashboard => tr('儀表介面', 'Dashboard'),
        ViewerLayout.classic => tr('原版介面', 'Stock'),
        ViewerLayout.detailed => tr('儀表介面＋資訊框', 'Dashboard + info box'),
      };

  /// 標誌 opview.：糖果色 = 粉 → 桃 → 薰衣草 → 薄荷 → 鵝黃漸層字；單色配色 = 白字。圓點用主色
  Widget _logo(OpLook l) {
    // 2026-12-13 字型：Outfit（幾何無襯線），字距略開
    const style = TextStyle(fontFamily: OpType.latin, fontSize: 30, fontWeight: FontWeight.w500,
        letterSpacing: .4, height: 1.1, color: Colors.white);
    Widget word = const Text('opview', style: style);
    final g = l.logoGradient;
    if (g != null) {
      word = ShaderMask(
        blendMode: BlendMode.srcIn,
        shaderCallback: (r) => LinearGradient(colors: g).createShader(r),
        child: word,
      );
    }
    return Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.end, children: [
      word,
      Padding(
        padding: const EdgeInsets.only(left: 3, bottom: 7),
        child: Container(width: 7, height: 7,
            decoration: BoxDecoration(color: l.logoDot, shape: BoxShape.circle)),
      ),
    ]);
  }

  /// 版面設定膠囊（2026-12-13 由「介面配色」改名）：多彩配色 = 色點 + 文字；單色配色 = 版面圖示 + 文字。點了開啟樣式 / 配色選擇
  Widget _paletteButton(OpLook l) {
    final p = UiPalette.current;
    final radius = BorderRadius.circular(999);
    return Container(
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: [BoxShadow(color: l.pillGlow, blurRadius: 14)],
      ),
      child: Material(
        color: l.pillFill,
        shape: RoundedRectangleBorder(borderRadius: radius,
            side: BorderSide(color: l.pillBorder, width: 1.2)),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => showLayoutPicker(context, widget.settings),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              if (l.multi)
                for (var i = 0; i < p.swatch.length; i++)
                  Padding(padding: EdgeInsets.only(left: i == 0 ? 0 : 3),
                    child: Container(width: 8, height: 8,
                        decoration: BoxDecoration(color: p.swatch[i], shape: BoxShape.circle)))
              else
                Icon(Icons.dashboard_customize_outlined, size: 17, color: l.pillIcon),
              const SizedBox(width: 9),
              Text(tr('版面設定', 'Layout'), style: TextStyle(fontSize: 13, color: Color(0xE6FFFFFF),
                  fontWeight: FontWeight.w500, letterSpacing: cjkSpacing(1.6))),
            ]),
          ),
        ),
      ),
    );
  }

  /// 連線狀態：(圓點顏色, 文字)
  (Color, String) _statusLine(OpLook l) {
    if (_models == null) return (Colors.orangeAccent, _status ?? tr('尋找 comma 中…', 'Searching for comma…'));
    return _fresh
        ? (l.statusDot, tr('comma 已連線・$_currentText', 'comma connected · $_currentText'))
        : (Colors.white54, tr('comma 上次讀取・$_currentText', 'comma, last read · $_currentText'));
  }

  /// 金色主視覺改染主色：取亮度再乘上主色（保持原圖明暗，透明度不變）
  static List<double> _tintMatrix(Color c) {
    // 主色亮度太低時放大一些，避免整張圖變得太暗
    final lum = (.2126 * c.r + .7152 * c.g + .0722 * c.b).clamp(.35, 1.0);
    final k = 1.15 / lum;
    final r = c.r * k, g = c.g * k, b = c.b * k;
    return [
      .2126 * r, .7152 * r, .0722 * r, 0, 0,
      .2126 * g, .7152 * g, .0722 * g, 0, 0,
      .2126 * b, .7152 * b, .0722 * b, 0, 0,
      0, 0, 0, 1, 0,
    ];
  }

  /// 主視覺：夜間道路圖 + 上方標題列 + 下方「準備出發」與連線狀態
  Widget _hero(OpLook l) {
    final connected = _models != null;
    final (dot, text) = _statusLine(l);
    // 染色用 ColorFilter.matrix（只改顏色、不動透明度）：
    // BlendMode.color 會把圖片邊緣半透明的像素染成不透明的主色，
    // 在手機上變成主按鈕兩側、標題列上方的細橫線
    Widget img = Image.asset(l.heroAsset, fit: BoxFit.cover, filterQuality: FilterQuality.high,
        alignment: Alignment.bottomCenter, gaplessPlayback: true);
    final tint = l.heroTint;
    if (tint != null) img = ColorFiltered(colorFilter: ColorFilter.matrix(_tintMatrix(tint)), child: img);
    return LayoutBuilder(builder: (context, c) {
      // 圖片保持原比例、寬度撐滿，底部貼齊主按鈕上緣；高度不夠時裁掉上方夜空
      const bottomGap = 6.0;
      final imgH = (c.maxWidth / homeHeroAspect).clamp(0.0, (c.maxHeight - bottomGap).clamp(0.0, double.infinity));
      // 圖片下緣往下延伸到主按鈕後面（Clip.none；按鈕畫在上層），道路不會在按鈕上方斷成一條線
      const under = 34.0;
      return Stack(clipBehavior: Clip.none, children: [
        Positioned(left: 0, right: 0, bottom: bottomGap - under, height: imgH + under, child: Stack(fit: StackFit.expand, children: [
          // 上下緣用透明度淡出（不是蓋一層背景色）：圖片邊界不會跟後面的漸層背景接出一條線
          ShaderMask(
            blendMode: BlendMode.dstIn,
            shaderCallback: (r) => const LinearGradient(
              begin: Alignment.topCenter, end: Alignment.bottomCenter,
              colors: [Color(0x00000000), Color(0xFF000000), Color(0xFF000000), Color(0x00000000)],
              stops: [0, .22, .8, 1],
            ).createShader(r),
            child: img,
          ),
        ])),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 14, 18, 18),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              _logo(l),
              const SizedBox(width: 12),
              // 窄螢幕 / 系統字體放大時一起縮小，不會超出畫面
              Expanded(child: Align(alignment: Alignment.centerRight, child: FittedBox(fit: BoxFit.scaleDown,
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  _paletteButton(l),
                  const SizedBox(width: 8),
                  LanguageButton(fill: l.pillFill, border: l.pillBorder, iconColor: l.pillIcon),
                ])))),
            ]),
            const Spacer(),
            FitText(connected ? tr('準備出發', 'Ready to go') : tr('等待連線', 'Waiting for comma'), alignment: Alignment.centerLeft,
                style: TextStyle(fontSize: 32, fontWeight: FontWeight.w700,
                    color: Colors.white, letterSpacing: cjkSpacing(5), height: 1.2,
                    shadows: const [Shadow(color: Color(0x99000000), blurRadius: 12)])),
            const SizedBox(height: 10),
            Row(children: [
              Container(width: 8, height: 8,
                  decoration: BoxDecoration(color: dot, shape: BoxShape.circle,
                      boxShadow: [BoxShadow(color: dot.withValues(alpha: .9), blurRadius: 9, spreadRadius: 1)])),
              const SizedBox(width: 12),
              Expanded(child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: OpType.mixed(size: 14.5, color: const Color(0xD9FFFFFF), spacing: 1))),
            ]),
          ]),
        ),
      ]);
    });
  }

  /// 進入 opview 主按鈕：配色漸層 + 亮邊 + 外光暈，黑色播放圖示與文字
  Widget _primaryButton(OpLook l) {
    final radius = BorderRadius.circular(12);
    return Container(
      height: 52,
      decoration: BoxDecoration(
        borderRadius: radius,
        gradient: LinearGradient(colors: l.button),
        border: Border.all(color: l.buttonBorder, width: 1.2),
        boxShadow: [
          BoxShadow(color: l.buttonGlow.withValues(alpha: .55), blurRadius: 26, spreadRadius: 1),
          BoxShadow(color: l.buttonGlow.withValues(alpha: .25), blurRadius: 6),
        ],
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: radius,
          onTap: widget.onEnterOpview,
          child: Center(child: Padding(padding: const EdgeInsets.symmetric(horizontal: 14), child: FittedBox(fit: BoxFit.scaleDown,
            child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.play_circle_fill, size: 28, color: Color(0xE6000000)),
            SizedBox(width: 12),
            Text(tr('進入 opview', 'Enter opview'), style: TextStyle(fontFamily: OpType.latin, fontSize: 19,
                fontWeight: FontWeight.w700, color: Color(0xE6000000), letterSpacing: cjkSpacing(2.5))),
          ])))),
        ),
      ),
    );
  }

  /// 面板清單列：圓角方塊圖示 + 標題 / 狀態小字 + ›
  Widget _menuRow(OpLook l, {required int index, required IconData icon, required String title,
      required String status, required VoidCallback onTap, bool expanded = false}) {
    final fills = l.tileFills;
    final filled = fills != null;
    final tile = Container(
      width: 40, height: 40,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight,
            colors: filled ? fills[index % fills.length] : [l.tileTop, l.tileBottom]),
        border: Border.all(color: filled ? Colors.white.withValues(alpha: .28) : l.tileBorder, width: 1),
        boxShadow: [BoxShadow(
            color: (filled ? fills[index % fills.length].last : Colors.black).withValues(alpha: .35),
            blurRadius: 10, offset: const Offset(0, 3))],
      ),
      child: Icon(icon, size: 22, color: filled ? Colors.white : l.tileIcon),
    );
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 13, 20, 13),
        child: Row(children: [
          tile,
          const SizedBox(width: 12),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: TextStyle(fontSize: 16.5, color: const Color(0xF2FFFFFF),
                fontWeight: FontWeight.w500, letterSpacing: cjkSpacing(2))),
            const SizedBox(height: 4),
            Text(status, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: OpType.mixed(size: 13, color: const Color(0x85FFFFFF), spacing: .8)),
          ])),
          AnimatedRotation(
            turns: expanded ? .25 : 0,
            duration: const Duration(milliseconds: 150),
            child: const Icon(Icons.arrow_forward_ios_rounded, size: 15, color: Color(0x73FFFFFF)),
          ),
        ]),
      ),
    );
  }

  Widget _divider(OpLook l) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Container(height: 1, color: l.divider));

  /// 車型選擇（點「車型」列展開）：品牌 / 車型清單選擇 + 確認 + 設定 IP / 重新讀取
  Widget _modelEditor(OpLook l, {required bool portrait}) {
    final m = _models;
    final brands = m?.byBrand.keys.toList() ?? const <String>[];
    final models = (m != null && _brand != null) ? (m.byBrand[_brand] ?? const <String>[]) : const <String>[];
    Widget dropdown<T>({required T? value, required String hint,
        required List<DropdownMenuItem<T>> items, required ValueChanged<T?>? onChanged}) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 14),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: .22),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: l.divider),
        ),
        child: DropdownButtonHideUnderline(child: DropdownButton<T>(
          isExpanded: true, value: value, hint: FitText(hint, alignment: Alignment.centerLeft),
          dropdownColor: l.panelBottom,
          items: items, onChanged: onChanged,
        )),
      );
    }
    final brandDd = dropdown<String?>(
      value: _brand, hint: tr('品牌', 'Brand'),
      items: [
        DropdownMenuItem<String?>(value: null, child: FitText(tr('自動偵測', 'Auto detect'), alignment: Alignment.centerLeft)),
        for (final b in brands)
          DropdownMenuItem<String?>(value: b, child: Text(b, overflow: TextOverflow.ellipsis)),
      ],
      onChanged: m == null ? null : (v) => setState(() { _brand = v; _model = null; }),
    );
    final modelDd = dropdown<String>(
      value: models.contains(_model) ? _model : null,
      hint: _brand == null ? tr('自動偵測（不指定車型）', 'Auto detect (no model set)') : tr('車型', 'Car model'),
      items: [for (final x in models)
        DropdownMenuItem(value: x, child: Text(x, overflow: TextOverflow.ellipsis))],
      onChanged: (m == null || _brand == null) ? null : (v) => setState(() => _model = v),
    );
    final accent = l.button[1];
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (portrait) ...[brandDd, const SizedBox(height: 10), modelDd]
        else Row(children: [
          Expanded(flex: 2, child: brandDd),
          const SizedBox(width: 12),
          Expanded(flex: 3, child: modelDd),
        ]),
        const SizedBox(height: 12),
        SizedBox(height: 46, child: FilledButton.icon(
          style: FilledButton.styleFrom(
              backgroundColor: accent, foregroundColor: Colors.black,
              disabledBackgroundColor: Colors.white.withValues(alpha: .06),
              disabledForegroundColor: Colors.white38,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))),
          // 選擇與 comma 目前車型相同時不需要再確認：按鈕停用並顯示「已是目前車型」
          onPressed: (m == null || _saving || !_pendingDiffers) ? null : _confirm,
          icon: _saving
              ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
              : Icon(m != null && !_pendingDiffers ? Icons.check_circle_outline : Icons.check),
          label: FitText(m != null && !_pendingDiffers ? tr('已是目前車型', 'Current model') : tr('確認變更', 'Apply'),
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
        )),
        const SizedBox(height: 8),
        Row(children: [
          Expanded(child: Text.rich(TextSpan(children: [
            TextSpan(text: tr('目前車型：', 'Current: '), style: TextStyle(color: Colors.white70)),
            TextSpan(text: _currentText,
                style: TextStyle(color: l.statusDot, fontWeight: FontWeight.bold)),
            if (_pendingDiffers)
              TextSpan(text: tr('　（待確認：${_brand == null ? tr('自動偵測', 'Auto detect') : (_model ?? tr('未選車型', 'no model selected'))}）', '  (pending: ${_brand == null ? tr('自動偵測', 'Auto detect') : (_model ?? tr('未選車型', 'no model selected'))})'),
                  style: const TextStyle(color: Colors.orangeAccent)),
          ]), style: const TextStyle(fontSize: 14))),
          TextButton(onPressed: _setIp,
              style: TextButton.styleFrom(foregroundColor: l.statusDot),
              child: Text(tr('設定 IP', 'Set IP'))),
          IconButton(tooltip: tr('重新讀取', 'Reload'), icon: const Icon(Icons.refresh, size: 20),
              color: Colors.white70,
              onPressed: _loading ? null : () => _tryLoad(force: true)),
        ]),
        if (_models != null)
          Text(tr('變更車型後：${_models!.applyText}', 'After changing the model: ${_models!.applyText}'),
              style: const TextStyle(fontSize: 11, color: Colors.white38)),
        if (_status != null)
          Padding(padding: const EdgeInsets.only(top: 4),
              child: Text(_status!, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12, color: Colors.white54))),
      ]),
    );
  }

  /// 車型列小字：自動偵測 / 品牌 · 車型 / 尋找中
  String get _modelSub {
    final m = _models;
    if (m == null) return _status ?? tr('尋找 comma 中…', 'Searching for comma…');
    if (m.selected.isEmpty) return tr('自動偵測', 'Auto detect');
    final b = m.brandOf(m.selected);
    return b == null ? m.selected : '$b・${m.selected}';
  }

  /// 毛玻璃面板：車型 / 尋找愛車 / 顯示設定 / 裝置設定（亮邊在上、柔和陰影）
  Widget _panel(OpLook l, {required bool portrait}) {
    final radius = BorderRadius.circular(16);
    return Container(
      // 外層畫邊框漸層（上緣較亮），內層畫面板底
      padding: const EdgeInsets.all(1.2),
      decoration: BoxDecoration(
        borderRadius: radius,
        gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter,
            colors: [l.panelBorderTop, l.panelBorder, l.panelBorder, l.panelBorderTop.withValues(alpha: .7)],
            stops: const [0, .25, .85, 1]),
        boxShadow: [
          BoxShadow(color: Colors.black.withValues(alpha: .3), blurRadius: 24, offset: const Offset(0, 4)),
          BoxShadow(color: l.buttonGlow.withValues(alpha: .12), blurRadius: 30),
        ],
      ),
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(15),
          gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight,
              colors: [l.panelTop, l.panelBottom]),
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(
          color: Colors.transparent,
          child: Column(children: [
            _menuRow(l, index: 0, icon: Icons.directions_car_outlined, title: tr('車型', 'Car model'), status: _modelSub,
                expanded: _modelExpanded,
                onTap: () => setState(() => _modelExpanded = !_modelExpanded)),
            if (_modelExpanded) _modelEditor(l, portrait: portrait),
            _divider(l),
            // 尋找愛車：記錄狀態改變時（打 P 檔記錄完成）跟著更新小字
            ListenableBuilder(listenable: ParkedCar.instance, builder: (_, __) =>
                _menuRow(l, index: 1, icon: Icons.location_on_outlined, title: tr('尋找愛車', 'Find my car'),
                    status: _findCarSub(), onTap: _findCar)),
            _divider(l),
            _menuRow(l, index: 2, icon: Icons.tune, title: tr('顯示設定', 'Display settings'),
                status: '$_layoutLabel・3D ${widget.settings.objectDetection ? tr('開', 'on') : tr('關', 'off')}',
                onTap: _openSettings),
            _divider(l),
            _menuRow(l, index: 3, icon: Icons.settings_outlined, title: tr('裝置設定', 'Device settings'), status: tr('comma 設定網頁', 'comma settings page'),
                onTap: () => openOpSettings(context, widget.hostGetter() ?? _host)),
          ]),
        ),
      ),
    );
  }

  Widget _exitButton() => Center(child: TextButton.icon(
        onPressed: () => SystemNavigator.pop(),
        // 2026-12-13 使用者要求放大：20 / 半粗、圖示 26，點擊範圍也加大
        style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 26, vertical: 12)),
        icon: const Icon(Icons.power_settings_new, size: 26, color: Color(0xFFE5534B)),
        label: Text(tr('離開程式', 'Exit app'),
            // 2026-12-13 字型調整：維持使用者要求的 20 / 半粗，只把字距拉開
            style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600,
                color: Color(0xB3FFFFFF), letterSpacing: cjkSpacing(4))),
      ));

  /// 尋找愛車：有記錄 → 開 Google Maps；沒有 → 提示怎麼記錄
  bool _findingCar = false; // 開地圖中：連點不重複開

  Future<void> _findCar() async {
    if (_findingCar) return;
    final messenger = ScaffoldMessenger.of(context);
    final car = ParkedCar.instance;
    await car.load();
    if (!mounted) return;
    final s = car.spot;
    // 連點時提示不排隊：先清掉目前和排隊中的提示，只顯示最新一則
    messenger.clearSnackBars();
    if (s == null) {
      messenger.showSnackBar(SnackBar(content: Text(
          tr('尚未記錄停車位置：在 opview 連線中，車輛打 P 檔時會自動記錄', 'No parking spot saved yet. While connected in opview, shifting into P saves it automatically.'))));
      return;
    }
    _findingCar = true;
    final bool ok;
    try {
      ok = await car.openInMaps();
    } finally {
      _findingCar = false;
    }
    if (!mounted) return;
    messenger.clearSnackBars();
    messenger.showSnackBar(SnackBar(content: Text(ok
        ? tr('停車位置記錄於 ${s.timeText(DateTime.now())}${s.accuracy == null ? '' : tr('（誤差約 ${s.accuracy!.round()} 公尺）', ' (accuracy about ${s.accuracy!.round()} m)')}', 'Parked at ${s.timeText(DateTime.now())}${s.accuracy == null ? '' : tr('（誤差約 ${s.accuracy!.round()} 公尺）', ' (accuracy about ${s.accuracy!.round()} m)')}')
        : tr('無法開啟 Google Maps：${s.lat.toStringAsFixed(6)}, ${s.lon.toStringAsFixed(6)}', 'Can\'t open Google Maps: ${s.lat.toStringAsFixed(6)}, ${s.lon.toStringAsFixed(6)}'))));
  }

  /// 尋找愛車按鈕下方的小字：記錄時間 / 記錄中 / 失敗原因 / 尚未記錄
  String _findCarSub() {
    final car = ParkedCar.instance;
    if (car.recording) return tr('記錄位置中…', 'Saving location…');
    final s = car.spot;
    final t = s?.timeText(DateTime.now());
    // 這次記錄失敗：按鈕仍會開上一筆記錄，小字標明沿用哪一筆
    if (car.lastError != null) return t == null ? tr('記錄失敗：${car.lastError}', 'Save failed: ${car.lastError}') : tr('記錄失敗，沿用 $t', 'Save failed, keeping $t');
    return t == null ? tr('尚未記錄（P 檔自動記錄）', 'Saved when in P') : tr('$t 記錄', 'Saved $t');
  }

  Future<void> _openSettings() async {
    unawaited(FloatWindow.instance.refreshPermission()); // 懸浮窗權限狀態：開設定時重新查（2026-12-10）
    await showDialog<void>(context: context,
        builder: (_) => ViewerSettingsDialog(settings: widget.settings, opHost: widget.hostGetter));
    if (mounted) setState(() {}); // 顯示設定狀態小字（介面樣式 / 3D）跟著更新
  }


  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final portrait = size.height > size.width;
    final l = OpLook.of(UiPalette.current);
    // 主按鈕 / 面板 / 離開程式
    Widget lower({required bool portrait}) => Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _primaryButton(l),
            const SizedBox(height: 22),
            _panel(l, portrait: portrait),
            const SizedBox(height: 16),
            _exitButton(),
          ]),
        );
    return Scaffold(
      backgroundColor: l.bgTop,
      body: DecoratedBox(
        // 背景：上方近黑 → 下方帶配色；最下方中央一圈柔光（設計稿底部的暖光）
        decoration: BoxDecoration(gradient: LinearGradient(
          begin: Alignment.topCenter, end: Alignment.bottomCenter,
          colors: [l.bgTop, l.bgTop, l.bgMid],
          stops: const [0, .35, 1],
        )),
        child: DecoratedBox(
          decoration: BoxDecoration(gradient: RadialGradient(
            center: const Alignment(0, 1.25), radius: .9,
            colors: [l.bgGlow, l.bgGlow.withValues(alpha: 0)],
          )),
          child: SafeArea(child: LayoutBuilder(builder: (context, constraints) {
            // 直向且車型未展開：整頁塞進一屏不捲動，主視覺高度依剩餘空間伸縮
            // （系統字體放大時面板變高，主視覺自動變矮，「離開程式」不會被擠出畫面）
            if (portrait && !_modelExpanded) {
              return Center(child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
                child: SizedBox(
                  height: constraints.maxHeight,
                  child: Column(children: [
                    Expanded(child: _hero(l)),
                    lower(portrait: true),
                  ]),
                ),
              ));
            }
            // 橫向 / 車型展開：可捲動，主視覺固定高度
            return SingleChildScrollView(
              child: Center(child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  SizedBox(height: portrait ? 330 : 200, child: _hero(l)),
                  lower(portrait: portrait),
                ]),
              )),
            );
          })),
        ),
      ),
    );
  }
}
