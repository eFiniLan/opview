// opview 主畫面：簡約樣式（2026-12-13 從 newset 分支的主畫面搬來；主畫面「版面設定」切換，見 op_look.dart OpStyle）
//   最上方：車型選擇（品牌 / 車型）→ 確認按鈕 → 顯示目前 comma 車型
//   下方按鈕：尋找愛車（2026-12-02）/ 進入 opview / 顯示設定 / 裝置設定（瀏覽器開啟 comma IP:5088）/ 離開程式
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
import 'package:opview/common/i18n.dart';
import 'package:opview/selfdrive/ui/fit_text.dart';
import 'package:opview/selfdrive/ui/settings/language_picker.dart';

// 主畫面主色 / 卡片底跟隨「介面配色」（預設 0xFF48D1CC / 0xFF0D151B）
Color get _teal => UiPalette.current.home;
Color get _card => UiPalette.current.card;

// App 存活期間保留最後一次讀到的車型清單（主畫面每次回到時都會重建）
CommaModels? _lastModels;
String? _lastModelsHost;

class SimpleHomePage extends StatefulWidget {
  final ViewerSettings settings;
  /// 目前或最近一次找到的 comma IP（ConnectionManager.lastKnownHost）
  final String? Function() hostGetter;
  final VoidCallback onEnterOpview;
  /// 讀不到 comma 時呼叫（重新搜尋 comma，IP 可能變了）
  final VoidCallback? onHostUnreachable;

  const SimpleHomePage({
    super.key,
    required this.settings,
    required this.hostGetter,
    required this.onEnterOpview,
    this.onHostUnreachable,
  });

  @override
  State<SimpleHomePage> createState() => _SimpleHomePageState();
}

class _SimpleHomePageState extends State<SimpleHomePage> {
  CommaModels? _models;
  String? _host;
  String? _brand; // null = 自動偵測
  String? _model;
  String? _status;
  bool _loading = false;
  bool _saving = false;
  bool _fresh = false; // 這次進主畫面後已成功讀過（false = 顯示的是上次讀取的清單）
  Timer? _poll;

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

  Widget _modelSection({required bool portrait}) {
    final m = _models;
    final brands = m?.byBrand.keys.toList() ?? const <String>[];
    final models = (m != null && _brand != null) ? (m.byBrand[_brand] ?? const <String>[]) : const <String>[];
    final brandDd = DropdownButton<String?>(
      isExpanded: true,
      value: _brand,
      hint: FitText(tr('品牌', 'Brand'), alignment: Alignment.centerLeft),
      items: [
        DropdownMenuItem<String?>(value: null, child: FitText(tr('自動偵測', 'Auto detect'), alignment: Alignment.centerLeft)),
        for (final b in brands) DropdownMenuItem<String?>(value: b, child: Text(b, overflow: TextOverflow.ellipsis)),
      ],
      onChanged: m == null ? null : (v) => setState(() { _brand = v; _model = null; }),
    );
    final modelDd = DropdownButton<String>(
      isExpanded: true,
      value: models.contains(_model) ? _model : null,
      hint: FitText(_brand == null ? tr('自動偵測（不指定車型）', 'Auto detect (no model set)') : tr('車型', 'Car model'),
          alignment: Alignment.centerLeft),
      items: [for (final x in models) DropdownMenuItem(value: x, child: Text(x, overflow: TextOverflow.ellipsis))],
      onChanged: (m == null || _brand == null) ? null : (v) => setState(() => _model = v),
    );
    return Container(
      padding: const EdgeInsets.all(14),
      // 多彩配色（糖果色）：車型卡片染薰衣草（multi 第 3 色）；單色配色 = 原本卡片底
      decoration: BoxDecoration(color: UiPalette.current.homeTile(2), borderRadius: BorderRadius.circular(16)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        // 這一列東西多：系統字體放大最多跟到 1.15 倍，標題、狀態、「設定 IP」大小一致
        MediaQuery.withClampedTextScaling(maxScaleFactor: 1.15, child: Row(children: [
          // 英文較長、窄手機放不下時整組縮小
          Expanded(child: FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerLeft,
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.directions_car_outlined, color: _teal, size: 20),
              const SizedBox(width: 8),
              Text(tr('車型選擇', 'Car model'), style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              const SizedBox(width: 8),
              _stateChip(),
            ]))),
          TextButton(onPressed: _setIp, style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 8)),
            child: Text(tr('設定 IP', 'Set IP'))),
          IconButton(tooltip: tr('重新讀取', 'Reload'), icon: const Icon(Icons.refresh, size: 20),
            onPressed: _loading ? null : () => _tryLoad(force: true)),
        ])),
        const SizedBox(height: 6),
        // 直向：品牌 / 車型上下排；橫向：左右並排
        if (portrait) ...[brandDd, modelDd]
        else Row(children: [
          Expanded(flex: 2, child: brandDd),
          const SizedBox(width: 12),
          Expanded(flex: 3, child: modelDd),
        ]),
        const SizedBox(height: 8),
        SizedBox(height: 44, child: FilledButton.icon(
          style: FilledButton.styleFrom(backgroundColor: _teal, foregroundColor: Colors.black),
          // 選擇與 comma 目前車型相同時不需要再確認：按鈕停用並顯示「已是目前車型」
          onPressed: (m == null || _saving || !_pendingDiffers) ? null : _confirm,
          icon: _saving
              ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
              : Icon(m != null && !_pendingDiffers ? Icons.check_circle_outline : Icons.check),
          label: FitText(m != null && !_pendingDiffers ? tr('已是目前車型', 'Current model') : tr('確認變更', 'Apply'),
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
        )),
        const SizedBox(height: 8),
        Text.rich(TextSpan(children: [
          TextSpan(text: tr('目前車型：', 'Current: '), style: TextStyle(color: Colors.white70)),
          TextSpan(text: _currentText, style: TextStyle(color: _teal, fontWeight: FontWeight.bold)),
          if (_pendingDiffers)
            TextSpan(text: tr('　（待確認：${_brand == null ? tr('自動偵測', 'Auto detect') : (_model ?? tr('未選車型', 'no model selected'))}）', '  (pending: ${_brand == null ? tr('自動偵測', 'Auto detect') : (_model ?? tr('未選車型', 'no model selected'))})'),
              style: const TextStyle(color: Colors.orangeAccent)),
        ]), style: const TextStyle(fontSize: 14)),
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

  /// 標題旁的狀態：已讀取 / 上次讀取 / 讀取中 / 未連線
  Widget _stateChip() {
    final (text, color) = _models != null
        ? (_fresh ? (tr('已讀取', 'Loaded'), _teal) : (tr('上次讀取', 'Last read'), Colors.white54))
        : (_loading ? (tr('讀取中', 'Reading'), Colors.white54) : (tr('未連線', 'Not connected'), Colors.orangeAccent));
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(borderRadius: BorderRadius.circular(10),
          border: Border.all(color: color.withAlpha(140))),
      child: Text(text, style: TextStyle(fontSize: 11, color: color, fontWeight: FontWeight.w600)),
    );
  }

  /// 一排按鈕：同一排一樣高（以最高的那顆為準，例如「尋找愛車」有記錄時間那一行）
  Widget _row(List<Widget> children) =>
      IntrinsicHeight(child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: children));

  Widget _button(IconData icon, String label, VoidCallback onTap, {Color? color, Color? fill, String? sub}) {
    return Expanded(child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 5),
      child: Material(
        color: fill ?? _card,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          // 最少 86、內容多時長高（2026-12-12：系統字體放大時「尋找愛車」第三行記錄時間被切掉）；
          // 同一排的按鈕由外層 IntrinsicHeight + stretch 對齊成一樣高
          child: ConstrainedBox(constraints: const BoxConstraints(minHeight: 86), child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 12), // 左右留白：英文較長時縮小，不貼邊
            child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
              Icon(icon, size: 30, color: color ?? _teal),
              const SizedBox(height: 6),
              FitText(label, style: const TextStyle(fontSize: 15)),
              if (sub != null)
                Padding(padding: const EdgeInsets.only(top: 2),
                  child: FitText(sub, style: const TextStyle(fontSize: 11, color: Colors.white60))),
            ]))),
        ),
      ),
    ));
  }

  /// 標題 opview：多彩配色每個字母輪流用糖果色；單色配色 = 主畫面主色
  Widget _title() {
    const style = TextStyle(fontSize: 22, fontWeight: FontWeight.bold);
    final p = UiPalette.current;
    if (p.multiColors == null) return Text('opview', style: style.copyWith(color: _teal));
    const word = 'opview';
    return Text.rich(TextSpan(style: style, children: [
      for (var i = 0; i < word.length; i++) TextSpan(text: word[i], style: TextStyle(color: p.multi(i))),
    ]));
  }

  /// 版面設定按鈕（2026-12-13 由「介面配色」改名）：目前配色的色點，點了開啟樣式 / 配色選擇
  Widget _paletteButton() {
    final p = UiPalette.current;
    return Material(
      color: _card,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: p.accent.withAlpha(110))),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => showLayoutPicker(context, widget.settings),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.dashboard_customize_outlined, size: 18, color: p.accent),
            const SizedBox(width: 6),
            Text(tr('版面設定', 'Layout'), style: TextStyle(fontSize: 13)),
            const SizedBox(width: 8),
            // 目前配色的色點（糖果色等多彩配色顯示全部顏色）
            for (var i = 0; i < p.swatch.length; i++)
              Padding(padding: EdgeInsets.only(left: i == 0 ? 0 : 2),
                child: Container(width: p.swatch.length > 1 ? 9 : 12, height: p.swatch.length > 1 ? 9 : 12,
                    decoration: BoxDecoration(color: p.swatch[i], shape: BoxShape.circle))),
          ]),
        ),
      ),
    );
  }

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

  Future<void> _openSettings() {
    unawaited(FloatWindow.instance.refreshPermission()); // 懸浮窗權限狀態：開設定時重新查（2026-12-10）
    return showDialog<void>(context: context,
        builder: (_) => ViewerSettingsDialog(settings: widget.settings, opHost: widget.hostGetter));
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final portrait = size.height > size.width;
    // 尋找愛車：記錄狀態改變時（打 P 檔記錄完成）跟著更新小字
    // （ListenableBuilder 不是 RenderObject，裡面的 Expanded 仍直接作用在外層 Row）
    final findCar = ListenableBuilder(listenable: ParkedCar.instance, builder: (_, __) =>
        _button(Icons.where_to_vote_outlined, tr('尋找愛車', 'Find my car'), _findCar,
            color: UiPalette.current.multi(3), fill: UiPalette.current.homeTile(3), sub: _findCarSub()));
    final buttons = [
      // 多彩配色（糖果色）：三顆按鈕圖示輪流用不同糖果色；單色配色 multi() 為 null → 主色
      // 糖果色：每顆按鈕底色也各染一種糖果色（homeTile）；單色配色 homeTile = 原本卡片底
      _button(Icons.play_circle_outline, tr('進入 opview', 'Enter opview'), widget.onEnterOpview,
          color: UiPalette.current.multi(0), fill: UiPalette.current.homeTile(0)),
      _button(Icons.settings_outlined, tr('顯示設定', 'Display settings'), _openSettings,
          color: UiPalette.current.multi(1), fill: UiPalette.current.homeTile(1)),
      _button(Icons.tune, tr('裝置設定', 'Device settings'), () => openOpSettings(context, widget.hostGetter() ?? _host),
          color: UiPalette.current.multi(2), fill: UiPalette.current.homeTile(3)),
      _button(Icons.power_settings_new, tr('離開程式', 'Exit app'), () => SystemNavigator.pop(), color: Colors.redAccent,
          fill: UiPalette.current.homeTile(4)),
    ];
    return Scaffold(
      backgroundColor: UiPalette.current.homeBg ?? Colors.black,
      body: SafeArea(child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          // 標題列：opview ｜ 介面配色按鈕（2026-11-16 從顯示設定移來）
          Padding(padding: const EdgeInsets.only(left: 4, bottom: 8),
            child: Row(children: [
              _title(),
              const SizedBox(width: 12),
              Expanded(child: Align(alignment: Alignment.centerRight, child: FittedBox(fit: BoxFit.scaleDown,
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  _paletteButton(),
                  const SizedBox(width: 8),
                  LanguageButton(fill: _card, border: UiPalette.current.accent.withAlpha(110),
                      iconColor: UiPalette.current.accent),
                ])))),
            ])),
          _modelSection(portrait: portrait),
          const SizedBox(height: 14),
          // 直向：尋找愛車一整排 + 2×2；橫向：一排五個（尋找愛車在離開程式前面；
          // 橫向手機高度只有 ~390，多一排會把按鈕擠出畫面）
          if (portrait) ...[
            _row([findCar]),
            const SizedBox(height: 10),
            _row([buttons[0], buttons[1]]),
            const SizedBox(height: 10),
            _row([buttons[2], buttons[3]]),
          ] else
            _row([buttons[0], buttons[1], buttons[2], findCar, buttons[3]]),
        ]),
      )),
    );
  }
}
