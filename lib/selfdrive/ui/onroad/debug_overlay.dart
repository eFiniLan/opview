// 專業除錯模式（2026-11-27）：資料來源見 services/debug_link.dart
//
//   直向：直向下方面板裡的「除錯區塊」[DebugPanel]（取代儀表卡片的位置），
//         加速度趨勢圖 [AccelTrendChart] 在道路畫面正下方
//   橫向：不顯示（2026-11-27 依使用者；原本的可拖曳面板已移除）
//   內容 [DebugContent]：錯誤 / 程序事件、對時、各 service 端到端延遲、comma 端各 service 頻寬、手機端各通道頻寬、
//         影像、雷達點雲俯視圖；右上角「分享」把完整報告（含全部錯誤與 traceback）用系統分享送出
//   錯誤 / 程序事件 App 關閉前一直保留（重新連線、關閉除錯模式都不清）
//   俯視圖：前方 0–120 m、左右 ±15 m；45 m 虛線 = 主通道 opviewTracks（相機融合）的範圍
//       綠 = 真實點（新版 openpilot 沒有 measured，全部是真實點；舊版 dp 分支 measured = true）、
//       灰 = 舊版 dp 分支 measured = false（Toyota 分數 > 50 保留的點）；45 m 外的點加外框
//   加速度趨勢圖：同 Candy0707/openpilot master selfdrive/ui/sunnypilot/onroad/trend_ui/trend.py
//       最近 10 秒、−3～+3 m/s²；綠 = aEgo、黃 = 控制命令（carControl.actuators.accel）、
//       藍 = 實際送出（carOutput.actuatorsOutput.accel）

import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:opview/services/debug_link.dart';
import 'package:opview/selfdrive/ui/ui_palette.dart';
import 'dashboard_hud.dart' show opviewPanel;
import 'package:opview/common/i18n.dart';

// 外觀跟介面配色一致（2026-11-28）：外框 / 底色用共用面板 opviewPanel()，標題與圖示用主色，內文同其他面板的白色
const _mono = TextStyle(fontFamily: 'monospace', fontSize: 10.5, height: 1.25, color: Color(0xDCFFFFFF));
Color get _accent => UiPalette.current.accent;
const _logChannel = MethodChannel('org.dragonpilot.opview/log');

/// 分享完整除錯報告（文字檔，與「分享 log」相同的系統分享）；回傳給使用者看的結果
Future<String> shareDebugReport(DebugLink link) async {
  try {
    String two(int v) => v.toString().padLeft(2, '0');
    final n = DateTime.now();
    final stamp = '${n.year}${two(n.month)}${two(n.day)}-${two(n.hour)}${two(n.minute)}${two(n.second)}';
    final dir = await getTemporaryDirectory();
    // 檔名以 opview-log- 開頭：下載/opview 裡 3 天前的舊檔會跟 log 一起自動清掉
    final f = File('${dir.path}/opview-log-debug-$stamp.txt');
    await f.writeAsString(link.report());
    final r = await _logChannel.invokeMethod<String>('share', f.path) ?? 'error';
    if (r.startsWith('ok:')) return tr('已存到 ${r.substring(3)}，並開啟分享', 'Saved to ${r.substring(3)} and opened sharing');
    if (r == 'text') return tr('已用文字分享', 'Shared as text');
    return tr('分享失敗：$r', 'Share failed: $r');
  } on MissingPluginException {
    return tr('此平台不支援分享', 'Sharing is not supported on this platform');
  } catch (e) {
    return tr('分享失敗：$e', 'Share failed: $e');
  }
}

Future<void> _share(BuildContext context, DebugLink link) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final msg = await shareDebugReport(link);
  messenger?.showSnackBar(SnackBar(content: Text(msg), duration: const Duration(seconds: 3)));
}

String _f(double? x, [int d = 0]) => x == null ? '–' : x.toStringAsFixed(d);

String _kbps(double x) => x >= 1000 ? '${(x / 1000).toStringAsFixed(2)}M' : '${x.toStringAsFixed(0)}k';

/// 標題列：「專業除錯模式」＋ 錯誤數 ＋ 分享鈕
class _Header extends StatelessWidget {
  final DebugLink link;
  const _Header({required this.link});
  @override
  Widget build(BuildContext context) => Row(children: [
        // 標題只放簡短狀態（無回應 / 已中斷 / 卡住），詳細原因在 log 與分享報告（2026-12-01）
        Expanded(child: Text.rich(TextSpan(children: [
          TextSpan(text: tr('專業除錯模式', 'Pro debug mode'), style: _mono.copyWith(color: _accent, fontWeight: FontWeight.bold, fontSize: 11.5)),
          if (link.commaStatus != null)
            TextSpan(text: ' · ${link.commaStatus}',
                style: _mono.copyWith(color: const Color(0xFFFFB74D), fontWeight: FontWeight.bold, fontSize: 11.5)),
          if (link.events.isNotEmpty)
            TextSpan(text: tr(' · 錯誤 / 事件 ${link.events.length}', ' · errors / events ${link.events.length}'),
                style: _mono.copyWith(color: _accent, fontWeight: FontWeight.bold, fontSize: 11.5)),
        ]), maxLines: 1, overflow: TextOverflow.ellipsis)),
        IconButton(
          tooltip: tr('分享除錯報告', 'Share debug report'),
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 32, minHeight: 28),
          icon: Icon(Icons.share, size: 18, color: _accent),
          onPressed: () => _share(context, link),
        ),
      ]);
}

/// 除錯內容（直向區塊與橫向面板共用）
class DebugContent extends StatelessWidget {
  final DebugLink link;
  /// 橫向面板沒有獨立的趨勢圖區，放在內容最後
  final bool withTrend;
  const DebugContent({super.key, required this.link, this.withTrend = false});

  @override
  Widget build(BuildContext context) {
    final l = link;
    final rows = <Widget>[];
    void head(String t) => rows.add(Padding(
          padding: const EdgeInsets.only(top: 4, bottom: 1),
          child: Text(t, style: _mono.copyWith(color: _accent, fontWeight: FontWeight.bold)),
        ));
    void line(String t, {Color? color}) => rows.add(Text(t, style: color == null ? _mono : _mono.copyWith(color: color)));

    head(tr('錯誤 / 程序事件（${l.errorCount} 錯誤、${l.procCount} 程序；App 關閉才清空）', 'Errors / process events (${l.errorCount} errors, ${l.procCount} processes; cleared when the app closes)'));
    if (l.events.isEmpty) line(tr('（無）', '(none)'));
    for (final e in l.events.take(30)) {
      rows.add(_EventTile(event: e));
    }
    if (l.events.length > 30) line(tr('…其餘 ${l.events.length - 30} 筆請用右上角分享查看', '…${l.events.length - 30} more, use Share at the top right'), color: Colors.white54);
    if (l.errorsDroppedByComma > 0) line(tr('comma 端限速略過 ${l.errorsDroppedByComma} 筆', '${l.errorsDroppedByComma} dropped by the comma-side rate limit'), color: Colors.white54);

    head(tr('連線', 'Connection'));
    line(tr('對時 RTT ${_f(l.rttMs, 1)} ms（最佳 ${_f(l.bestRttMs, 1)}，誤差 ≤ ${_f(l.bestRttMs == null ? null : l.bestRttMs! / 2, 1)}）'
        ' pong ${l.pongs}/${l.pingsSent}', 'Clock RTT ${_f(l.rttMs, 1)} ms (best ${_f(l.bestRttMs, 1)}, error ≤ ${_f(l.bestRttMs == null ? null : l.bestRttMs! / 2, 1)}) pong ${l.pongs}/${l.pingsSent}'));
    line(tr('ICE RTT ${_f(l.iceRttMs, 1)} ms · comma 迴圈最大 ${_f(l.commaLoopMaxMs, 1)} ms', 'ICE RTT ${_f(l.iceRttMs, 1)} ms · comma loop max ${_f(l.commaLoopMaxMs, 1)} ms'));
    // comma 端除錯通道狀態（主通道每 2 秒回報；webrtcd 2026-11-28 以後才有）
    final h = l.freshHealth;
    if (h != null) {
      line(tr('comma 除錯通道 ${h.attached ? (h.state ?? tr('連著', 'connected')) : tr('已中斷', 'lost')} · 已送 ${h.sent} 筆'
          '${h.buf == null ? '' : tr(' · 佇列 ${h.buf} B', ' · queue ${h.buf} B')}${h.idle == null ? '' : tr(' · 閒置 ${h.idle!.toStringAsFixed(1)} s', ' · idle ${h.idle!.toStringAsFixed(1)} s')}', 'comma debug channel ${h.attached ? (h.state ?? tr('連著', 'connected')) : tr('已中斷', 'lost')} · sent ${h.sent}${h.buf == null ? '' : tr(' · 佇列 ${h.buf} B', ' · queue ${h.buf} B')}${h.idle == null ? '' : tr(' · 閒置 ${h.idle!.toStringAsFixed(1)} s', ' · idle ${h.idle!.toStringAsFixed(1)} s')}'),
          color: h.attached ? null : const Color(0xFFFF6B6B));
      if (h.err.isNotEmpty) line(tr('  最後錯誤：${h.err}', '  Last error: ${h.err}'), color: const Color(0xFFFFD166));
    }

    head(tr('端到端延遲 ms（p50 / p95 / 最大，10 秒）', 'End-to-end latency ms (p50 / p95 / max, 10 s)'));
    final lat = l.latency.entries.toList()..sort((a, b) => b.value.p95.compareTo(a.value.p95));
    if (lat.isEmpty) line(l.offsetUs == null ? tr('等待對時…', 'Waiting for clock sync…') : tr('（尚無資料）', '(no data yet)'));
    for (final e in lat.take(8)) {
      final s = e.value;
      line('${e.key.padRight(16)} ${_f(s.p50).padLeft(4)} ${_f(s.p95).padLeft(5)} ${_f(s.max).padLeft(5)}',
          color: s.p95 > 200 ? const Color(0xFFFF6B6B) : (s.p95 > 100 ? const Color(0xFFFFD166) : null));
    }
    final fl = l.frameLatency;
    if (fl != null) {
      line('${tr('除錯通道', 'Debug channel').padRight(14)} ${_f(fl.p50).padLeft(4)} ${_f(fl.p95).padLeft(5)} ${_f(fl.max).padLeft(5)}',
          color: const Color(0xFF9AD0FF));
    }

    head(tr('comma 送出（主通道 ${_kbps(l.commaMainKbps)}bps）', 'comma sent (main channel ${_kbps(l.commaMainKbps)}bps)'));
    final svc = l.commaServices.entries.toList()..sort((a, b) => b.value.kbps.compareTo(a.value.kbps));
    for (final e in svc.take(8)) {
      line('${e.key.padRight(16)} ${_f(e.value.hz).padLeft(3)} Hz ${_kbps(e.value.kbps).padLeft(6)}bps');
    }
    line(tr('除錯通道 ${_kbps(l.commaDebugKbps)}bps 丟棄 ${l.commaDebugDrop}/s', 'Debug channel ${_kbps(l.commaDebugKbps)}bps dropped ${l.commaDebugDrop}/s'));
    line(tr('壅塞 ${l.congestionTotal} 次 · 略過 ${l.skippedTotal} 筆${l.commaBuffered == null ? '' : tr(' · 佇列 ${l.commaBuffered} B', ' · queue ${l.commaBuffered} B')}', 'Congested ${l.congestionTotal}× · skipped ${l.skippedTotal}${l.commaBuffered == null ? '' : tr(' · 佇列 ${l.commaBuffered} B', ' · queue ${l.commaBuffered} B')}'),
        color: l.commaCongestion > 0 ? const Color(0xFFFF6B6B) : null);

    head(tr('手機接收', 'Phone received'));
    final ch = l.phoneChannelKbps.entries.map((e) => '${e.key} ${_kbps(e.value)}').join(' · ');
    line(ch.isEmpty ? tr('通道 –', 'Channel –') : ch);
    line(tr('影像 ${_kbps(l.phoneVideoKbps)}bps ${_f(l.videoFps)} fps · jb ${_f(l.jitterMs)} ms'
        ' · 丟幀 ${l.videoDroppedPerSec}/s 掉包 ${l.videoLostPerSec}/s', 'Video ${_kbps(l.phoneVideoKbps)}bps ${_f(l.videoFps)} fps · jb ${_f(l.jitterMs)} ms · frames dropped ${l.videoDroppedPerSec}/s lost ${l.videoLostPerSec}/s'));
    line(tr('合計 ${_kbps(l.phoneTotalKbps)}bps', 'Total ${_kbps(l.phoneTotalKbps)}bps'));

    final shown = l.filteredTracks;
    head(tr('雷達點雲 0–120 m${l.radarFilter == 'moving' ? tr('（只顯示動態）', ' (moving only)') : l.radarFilter == 'static' ? tr('（只顯示靜態）', ' (static only)') : ''}', 'Radar points 0–120 m${l.radarFilter == 'moving' ? tr('（只顯示動態）', ' (moving only)') : l.radarFilter == 'static' ? tr('（只顯示靜態）', ' (static only)') : ''}'));
    line(tr('${l.trackSrc.isEmpty ? tr('無來源', 'no source') : l.trackSrc} ${l.radarFilter == 'all' ? '' : tr('顯示 ${shown.length} · ', 'showing ${shown.length} · ')}${l.tracks.length}/${l.trackTotal} 點'
        '${l.trackCut > 0 ? tr('（超過大小上限未送 ${l.trackCut}）', ' (${l.trackCut} not sent, over size limit)') : ''}'
        '${l.commaTrackMeasured == null ? tr(' · 全部真實點', ' · all real points') : ' · measured ${l.commaTrackMeasured}'}', '${l.trackSrc.isEmpty ? tr('無來源', 'no source') : l.trackSrc} ${l.radarFilter == 'all' ? '' : tr('顯示 ${shown.length} · ', 'showing ${shown.length} · ')}${l.tracks.length}/${l.trackTotal} pts${l.trackCut > 0 ? tr('（超過大小上限未送 ${l.trackCut}）', ' (${l.trackCut} not sent, over size limit)') : ''}${l.commaTrackMeasured == null ? tr(' · 全部真實點', ' · all real points') : ' · measured ${l.commaTrackMeasured}'}'));
    line(tr('點雲 ${_f(l.frameHz)} Hz 遺失 ${_f(l.lostPct, 1)}% · 雷達 ${_f(l.commaTrackHz)} Hz · 資料年齡 ${l.trackAgeMs} ms', 'Points ${_f(l.frameHz)} Hz lost ${_f(l.lostPct, 1)}% · radar ${_f(l.commaTrackHz)} Hz · data age ${l.trackAgeMs} ms'));
    rows.add(Padding(
      padding: const EdgeInsets.only(top: 4),
      child: SizedBox(height: 200, child: CustomPaint(painter: _RadarPainter(shown), size: Size.infinite)),
    ));
    if (withTrend) {
      head(tr('加速度（10 秒）', 'Acceleration (10 s)'));
      rows.add(SizedBox(height: 120, child: AccelTrendChart(link: l)));
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: rows);
  }
}

/// 一筆錯誤 / 程序事件：一行摘要，點一下展開完整內容（traceback），長按複製
class _EventTile extends StatefulWidget {
  final DebugEvent event;
  const _EventTile({required this.event});
  @override
  State<_EventTile> createState() => _EventTileState();
}

class _EventTileState extends State<_EventTile> {
  bool _open = false;
  @override
  Widget build(BuildContext context) {
    final e = widget.event;
    String two(int v) => v.toString().padLeft(2, '0');
    final t = e.commaAt ?? e.at;
    final ts = '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
    final color = e.severe ? const Color(0xFFFF6B6B) : const Color(0xFFFFD166);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => setState(() => _open = !_open),
      onLongPress: () {
        Clipboard.setData(ClipboardData(text: '${e.title}\n${e.detail}'));
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('已複製', 'Copied')), duration: Duration(seconds: 1)));
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 1),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('$ts ${_open ? '▾' : '▸'} ${e.title}', maxLines: _open ? null : 1,
              overflow: _open ? null : TextOverflow.ellipsis, style: _mono.copyWith(color: color)),
          if (_open && e.detail.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(left: 10, top: 1, bottom: 3),
              child: Text(e.detail, style: _mono.copyWith(color: Colors.white70, fontSize: 9.5)),
            ),
        ]),
      ),
    );
  }
}

/// 裝置狀態區塊（直向專業除錯模式，除錯區塊上方）：橫條圖
///   CPU 溫度（上限 110 °C）、RAM 使用量 %、風扇轉速比例 %、磁碟剩餘 %
class DeviceStatusBars extends StatelessWidget {
  final DebugLink link;
  const DeviceStatusBars({super.key, required this.link});

  /// 這個區塊需要的高度（標題 + 4 條）
  static const double height = 96; // 上下內距 8 + 外框 2 + 標題約 16 + 4 條 × 17，留一點餘裕
  static const cpuMaxC = 110.0;

  static const _green = Color(0xFF3DDC84), _yellow = Color(0xFFFFD166), _red = Color(0xFFFF5252), _blue = Color(0xFF4FC3F7);

  /// 各條的顏色：CPU ≥ 95 °C 紅、≥ 80 黃；RAM ≥ 90% 紅、≥ 75 黃；磁碟剩餘 ≤ 10% 紅、≤ 20 黃；風扇固定藍
  static Color cpuColor(double c) => c >= 95 ? _red : (c >= 80 ? _yellow : _green);
  static Color memColor(double p) => p >= 90 ? _red : (p >= 75 ? _yellow : _green);
  static Color freeColor(double p) => p <= 10 ? _red : (p <= 20 ? _yellow : _green);

  @override
  Widget build(BuildContext context) => Material(
        type: MaterialType.transparency,
        child: Container(
          padding: const EdgeInsets.fromLTRB(10, 4, 10, 4),
          decoration: opviewPanel(),
          child: ListenableBuilder(
            listenable: link,
            builder: (context, _) {
              final d = link.device;
              final fresh = link.deviceFresh;
              Widget bar(String label, double? value, double max, String text, Color color) {
                final f = value == null ? 0.0 : (value / max).clamp(0.0, 1.0);
                return SizedBox(height: 17, child: Row(children: [
                  SizedBox(width: 62, child: Text(label, style: _mono)),
                  Expanded(child: Container(
                    height: 10,
                    decoration: BoxDecoration(color: Colors.white12, borderRadius: BorderRadius.circular(3)),
                    alignment: Alignment.centerLeft,
                    child: FractionallySizedBox(widthFactor: f, heightFactor: 1, child: Container(
                      decoration: BoxDecoration(color: value == null ? Colors.transparent : color,
                          borderRadius: BorderRadius.circular(3)),
                    )),
                  )),
                  SizedBox(width: 74, child: Text(value == null ? '–' : text, textAlign: TextAlign.right,
                      style: _mono.copyWith(color: value == null ? Colors.white54 : color))),
                ]));
              }
              final cpu = d?.cpuTemp, mem = d?.memPercent, fan = d?.fanPercent, free = d?.freePercent;
              return Opacity(opacity: fresh || d == null ? 1 : .45, child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
                Text(tr('裝置狀態${d == null ? tr('（等待資料）', ' (waiting for data)') : fresh ? '' : tr('（過期）', ' (stale)')}', 'Device${d == null ? tr('（等待資料）', ' (waiting for data)') : fresh ? '' : tr('（過期）', ' (stale)')}'),
                    style: _mono.copyWith(color: _accent, fontWeight: FontWeight.bold, fontSize: 11.5, height: 1.3)),
                bar(tr('CPU 溫度', 'CPU temp'), cpu, cpuMaxC, '${cpu?.toStringAsFixed(0)}/110°C', cpuColor(cpu ?? 0)),
                bar('RAM', mem, 100, '${mem?.toStringAsFixed(0)}%', memColor(mem ?? 0)),
                bar(tr('風扇', 'Fan'), fan, 100, '${fan?.toStringAsFixed(0)}%', _blue),
                bar(tr('磁碟剩餘', 'Disk free'), free, 100, '${free?.toStringAsFixed(0)}%', freeColor(free ?? 100)),
              ]));
            },
          ),
        ),
      );
}

/// 直向下方面板的除錯區塊（填滿給它的高度，內容可捲動）
class DebugPanel extends StatelessWidget {
  final DebugLink link;
  const DebugPanel({super.key, required this.link});
  // Material 透明：只為了分享鈕的水波紋，外觀用共用面板
  @override
  Widget build(BuildContext context) => Material(
        type: MaterialType.transparency,
        child: Container(
          padding: const EdgeInsets.fromLTRB(10, 2, 8, 4),
          decoration: opviewPanel(),
          child: ListenableBuilder(
            listenable: link,
            builder: (context, _) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              _Header(link: link),
              Expanded(child: SingleChildScrollView(child: DebugContent(link: link))),
            ]),
          ),
        ),
      );
}

/// 加速度趨勢圖（Candy0707 sunnypilot trend_ui/trend.py 的版面：−3～+3 m/s² 虛線刻度、三條線、右下角數值）。
/// 只隨 [DebugLink.accelTick] 重畫畫布（20 Hz），不重建外層。
class AccelTrendChart extends StatelessWidget {
  final DebugLink link;
  const AccelTrendChart({super.key, required this.link});
  // 外框同介面共用面板（opviewPanel，圓角 14）；內距讓線條與右下角數值不碰到圓角
  @override
  Widget build(BuildContext context) => DecoratedBox(
        decoration: opviewPanel(),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(13),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(6, 2, 6, 4),
            child: CustomPaint(painter: _AccelPainter(link), size: Size.infinite),
          ),
        ),
      );
}

class _AccelPainter extends CustomPainter {
  final DebugLink link;
  _AccelPainter(this.link) : super(repaint: link.accelTick);

  static const vMin = -3.0, vMax = 3.0;
  static const ego = Color(0xFF00E430), cmd = Color(0xFFFDF900), out = Color(0xFF0079F1); // raylib GREEN / YELLOW / BLUE

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    double y(double v) => h - (v.clamp(vMin, vMax) - vMin) / (vMax - vMin) * h;
    // 標題
    final tp = TextPainter(textDirection: TextDirection.ltr);
    tp.text = TextSpan(text: 'Accel', style: TextStyle(color: _accent, fontSize: 10, fontWeight: FontWeight.bold));
    tp.layout();
    tp.paint(canvas, Offset((w - tp.width) / 2, 2));
    // 刻度：−2～+2 虛線（不畫 ±3），數值在虛線下方
    final dash = Paint()
      ..color = Colors.white54
      ..strokeWidth = 1;
    for (var v = -2.0; v <= 2.0; v += 1) {
      final yy = y(v).clamp(2.0, h - 12);
      for (var x = 6.0; x < w - 6; x += 8) {
        canvas.drawLine(Offset(x, yy), Offset(math.min(x + 5, w - 6), yy), dash);
      }
      tp.text = TextSpan(text: v.toStringAsFixed(1), style: const TextStyle(color: Colors.white70, fontSize: 8));
      tp.layout();
      tp.paint(canvas, Offset(6, math.min(yy + 1, h - 11)));
    }
    final pts = link.accel;
    if (pts.length >= 2) {
      final t0 = pts.first.$1, t1 = pts.last.$1;
      final span = math.max(1, t1 - t0);
      double x(int t) => (t - t0) / span * w;
      void series(double? Function((int, double?, double?, double?)) pick, Color color) {
        final path = Path();
        var started = false;
        for (final p in pts) {
          final v = pick(p);
          if (v == null) {
            started = false;
            continue;
          }
          final o = Offset(x(p.$1), y(v));
          if (started) {
            path.lineTo(o.dx, o.dy);
          } else {
            path.moveTo(o.dx, o.dy);
            started = true;
          }
        }
        canvas.drawPath(path, Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5);
      }
      // 畫的順序同 trend.py：命令、實際送出、aEgo（aEgo 在最上層）
      series((p) => p.$3, cmd);
      series((p) => p.$4, out);
      series((p) => p.$2, ego);
    }
    // 右下角數值
    final last = pts.isEmpty ? null : pts.last;
    final items = [('Accel_EGO', last?.$2, ego), ('Accel_CMD', last?.$3, cmd), ('Accel_OUT', last?.$4, out)];
    const fs = 9.5, lh = 12.0;
    final boxW = math.min(150.0, w * .5), boxH = lh * items.length + 4;
    final bx = w - boxW - 4, by = h - boxH - 3;
    canvas.drawRect(Rect.fromLTWH(bx, by, boxW, boxH), Paint()..color = const Color(0xB41E1E1E));
    for (var i = 0; i < items.length; i++) {
      final (name, v, color) = items[i];
      tp.text = TextSpan(text: '$name:', style: TextStyle(color: color, fontSize: fs, fontFamily: 'monospace'));
      tp.layout();
      tp.paint(canvas, Offset(bx + 3, by + 2 + i * lh));
      final s = v == null ? '–' : '${v >= 0 ? '+' : ''}${v.toStringAsFixed(2)} m/s²';
      tp.text = TextSpan(text: s, style: TextStyle(color: color, fontSize: fs, fontFamily: 'monospace'));
      tp.layout();
      tp.paint(canvas, Offset(bx + boxW - 3 - tp.width, by + 2 + i * lh));
    }
  }

  @override
  bool shouldRepaint(_AccelPainter old) => !identical(old.link, link);
}

class _RadarPainter extends CustomPainter {
  final List<DebugTrack> tracks;
  _RadarPainter(this.tracks);

  static const maxD = 120.0, halfW = 15.0, fusionD = 45.0;

  @override
  void paint(Canvas canvas, Size size) {
    final bg = Paint()..color = const Color(0x40FFFFFF);
    final grid = Paint()
      ..color = const Color(0x33FFFFFF)
      ..strokeWidth = 1;
    canvas.drawRect(Offset.zero & size, Paint()..color = const Color(0x22000000));
    Offset at(double d, double y) => Offset(size.width / 2 + y / halfW * size.width / 2, size.height - d / maxD * size.height);
    // 距離格線（每 20 m）
    final tp = TextPainter(textDirection: TextDirection.ltr);
    for (var d = 20.0; d <= maxD; d += 20) {
      final p = at(d, 0);
      canvas.drawLine(Offset(0, p.dy), Offset(size.width, p.dy), grid);
      tp.text = TextSpan(text: '${d.toInt()}', style: const TextStyle(color: Colors.white38, fontSize: 8.5));
      tp.layout();
      tp.paint(canvas, Offset(2, p.dy - tp.height));
    }
    canvas.drawLine(at(0, 0), at(maxD, 0), grid);
    // 45 m：主通道 opviewTracks（相機融合）範圍
    final fy = at(fusionD, 0).dy;
    final dash = Paint()
      ..color = _accent.withAlpha(0xAA)
      ..strokeWidth = 1;
    for (var x = 0.0; x < size.width; x += 8) {
      canvas.drawLine(Offset(x, fy), Offset(math.min(x + 4, size.width), fy), dash);
    }
    // 本車
    final ego = at(0, 0);
    canvas.drawRect(Rect.fromCenter(center: ego.translate(0, -4), width: 8, height: 8), bg);
    for (final t in tracks) {
      if (t.d <= 0 || t.d > maxD || t.y.abs() > halfW) continue;
      final p = at(t.d, t.y);
      // 新版沒有 measured（null）= 真實點，與 measured = true 同色
      final color = t.measured == false ? const Color(0xFF8A8F98) : const Color(0xFF3DDC84);
      canvas.drawCircle(p, 2.6, Paint()..color = color);
      if (t.d > fusionD) {
        canvas.drawCircle(p, 4.2, Paint()
          ..color = color.withValues(alpha: .6)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1);
      }
      // 速度向量（相對速度，1 s 位移；只畫縱向）
      if (t.v.abs() > .5) {
        final q = at(t.d + t.v, t.y);
        canvas.drawLine(p, q, Paint()
          ..color = color.withValues(alpha: .5)
          ..strokeWidth = 1);
      }
    }
  }

  @override
  bool shouldRepaint(_RadarPainter old) => !identical(old.tracks, tracks);
}
