// 專業除錯模式的道路畫面元件（2026-11-27，只在直向、專業除錯模式顯示）
//
// 依 Candy0707/openpilot master selfdrive/ui/sunnypilot/onroad 重新設計（依使用者只做這四項，橫向不做）：
//   ・HUD           hud_renderer.py（HudRendererSP）、speed_renderer.py：車速、MAX 框、實驗模式鈕（[SpHud]，2026-11-28）
//   ・前車指示      原版紅色三角 chevron（ModelRendererPainter spStyle）
//   ・雷達點        radar_ui/__init__.py、radar_ui/elements.py（RADAR_UI_POINT：只畫點，不畫 ID / d / y / v 文字）
//   ・前車目標      visual_ui.py（leadsV3 信心度顏色、1×1 m 去重、多重軌道避讓文字、指向車輛的箭頭）
//   ・方向燈、盲點  turn_signal.py（盲點優先於方向燈；方向燈依 TURN_SIGNAL_BLINK_PERIOD 閃爍）
//   ・轉向角、橫向加速度 developer_ui/__init__.py _draw_right_dev_ui 的 REAL STEER / DESIRED / ACTUAL L.A.
//   ・comma onroadEvents：用 alert_renderer.py（AlertRendererSP）的警示框畫法，放在道路畫面中央 [SpOnroadEvents]；
//     新版 sunnypilot 另有 onroadEventsSP（前面標 SP）
//
// 座標與尺寸：sunnypilot 以 comma 螢幕 2160 px 寬設計，這裡依道路畫面寬度等比縮放（[spScale]）。
// 投影沿用 opview 的 carSpaceTransform（同 ModelRendererPainter._mapToScreen），z = 校正高度（_path_offset_z）。
//
// 與 Candy 刻意不同：
//   ・雷達點資料來自除錯通道的 0–120 m 點雲（10 Hz），不是每一筆 radarTracks（20 Hz）
//   ・轉向角欄位：Candy 的 DESIRED STEER（angleState）讀 steeringAngleDeg（實際角度），這裡用 steeringAngleDesiredDeg
//   ・右側欄位不放 REL DIST / REL SPEED（使用者只要轉向角、橫向加速度）；位置同 sunnypilot（實驗模式鈕下方）
//   ・不另外顯示 opview 原本的盲點邊緣光暈（改用 sunnypilot 的盲點圖示，避免重複）
// 專業除錯模式一律不使用「3D 道路畫面」（augmented_road_view.dart _model3d），道路畫面一定是相機影像。

import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:opview/common/transformations.dart';
import 'package:opview/selfdrive/ui/ui_state.dart';
import 'package:opview/services/debug_link.dart';
import 'package:opview/common/i18n.dart';

/// sunnypilot（2160 px 寬）→ 道路畫面寬度的縮放
double spScale(double width) => width / 2160;

// ─────────────────────────── 雷達點 + 前車目標 ───────────────────────────

class SpRadarLeadPainter extends CustomPainter {
  final UIState state;
  final DebugLink link;
  final List<List<double>> transform;
  final Rect contentRect;
  /// 顯示設定「專業模式」：雷達點、前車目標各自開關（雷達點的動態 / 靜態過濾在 DebugLink.radarFilter）
  final bool showRadar, showLeads;

  SpRadarLeadPainter({required this.state, required this.link, required this.transform, required this.contentRect,
      this.showRadar = true, this.showLeads = true})
      : super(repaint: Listenable.merge([state, link]));

  double get _z => state.calibHeight.isNotEmpty ? state.calibHeight[0] : heightInit;

  Offset? _map(double x, double y, double z) {
    final pt = matvec3(transform, [x, y, z]);
    if (pt[2].abs() < 1e-6) return null;
    final o = Offset(pt[0] / pt[2], pt[1] / pt[2]);
    if (!contentRect.inflate(40).contains(o)) return null;
    return o;
  }

  bool get _zeroTransform => transform.every((r) => r.every((v) => v == 0));

  @override
  void paint(Canvas canvas, Size size) {
    if (state.rpyCalib.isEmpty || _zeroTransform) return;
    final s = spScale(contentRect.width);
    if (showRadar) _radar(canvas, s);
    if (showLeads) _leads(canvas, s);
  }

  /// radar_ui：每個點一個實心圓，半徑 label_size / 2 = 20 px；顏色依危險程度、透明度依距離
  void _radar(Canvas canvas, double s) {
    final r = math.max(2.5, 20 * s);
    for (final p in link.filteredTracks) {
      final o = _map(p.d, p.y, _z);
      if (o == null) continue;
      canvas.drawCircle(o, r, Paint()..color = radarPointColor(p.d, p.y));
    }
  }

  /// radar_elements.radar_point_color：t（0 綠 → 0.5 黃 → 1 紅）＋ 透明度 80%（近）～40%（50 m 以外）
  static Color radarPointColor(double dRel, double yRel) {
    final absY = yRel.abs();
    final double t;
    if (dRel > 50 && absY > 3) {
      t = 0.0;
    } else if (dRel > 50 && absY <= 3) {
      t = 0.33;
    } else if (dRel < 10 || absY < 2) {
      t = 1.0;
    } else {
      t = 0.66;
    }
    final int r, g;
    if (t <= 0.5) {
      r = (255 * (t * 2)).toInt();
      g = 255;
    } else {
      r = 255;
      g = (255 * (1 - (t - 0.5) * 2)).toInt();
    }
    final d = dRel.clamp(0.0, 50.0);
    final a = (255 * (0.8 - (d / 50.0) * 0.4)).toInt();
    return Color.fromARGB(a, r, g, 0);
  }

  /// visual_ui：信心度 < 1% 略過；與已加入的點 x、y 都在 0.5 m 內視為同一台車
  static List<VisionLead> dedupLeads(List<VisionLead> leads) {
    final out = <VisionLead>[];
    for (final l in leads) {
      if (l.prob < 0.01) continue;
      if (out.any((e) => (l.x - e.x).abs() <= 0.5 && (l.y - e.y).abs() <= 0.5)) continue;
      out.add(l);
    }
    return out;
  }

  /// 信心度顏色：≥ 50% 綠；30–50% 黃 → 綠；< 30% 紅 → 黃
  static Color leadColor(double prob) {
    if (prob >= 0.5) return const Color(0xFF00FF00);
    if (prob >= 0.3) {
      final ratio = (prob - 0.3) / 0.2;
      return Color.fromARGB(255, (255 * (1.0 - ratio)).toInt(), 255, 0);
    }
    final ratio = prob / 0.3;
    return Color.fromARGB(255, 255, (255 * ratio).toInt(), 0);
  }

  static const _searchAngles = [-90, -120, -60, -150, -30, -180, 0, 150, 30, 120, 60, 90];

  void _leads(Canvas canvas, double s) {
    final leads = dedupLeads(state.visionLeads);
    if (leads.isEmpty) return;
    final drawn = <Rect>[];
    final tp = TextPainter(textDirection: TextDirection.ltr);
    final fontSize = math.max(9.0, 60 * s);
    final pad = 15 * s;
    for (final l in leads) {
      final c = _map(l.x, l.y, _z);
      if (c == null) continue;
      final color = leadColor(l.prob);
      // 依距離估算的車身像素大小（只用來決定環繞軌道半徑）
      final distance = math.max(l.x, 1.0);
      final boxW = ((1.8 / distance) * 1000).clamp(30.0, 400.0);
      final boxH = boxW * 0.8;
      tp.text = TextSpan(text: 'lead[${l.index}]${(l.prob * 100).toStringAsFixed(0)}%',
          style: TextStyle(color: color, fontSize: fontSize, fontWeight: FontWeight.bold));
      tp.layout();
      final tw = tp.width, th = tp.height;
      // 多重軌道擴張避讓：從正上方開始左右展開，內圈都被佔用就往外一圈（最多 5 圈）
      final baseR = math.max(80.0, boxH / 2 + 60) * s;
      final step = 60 * s;
      Rect? rect;
      var angle = -math.pi / 2;
      var radius = baseR;
      for (var orbit = 0; orbit < 5 && rect == null; orbit++) {
        final cr = baseR + orbit * step;
        for (final deg in _searchAngles) {
          final a = deg * math.pi / 180;
          final cx = c.dx + cr * math.cos(a), cy = c.dy + cr * math.sin(a);
          final test = Rect.fromLTWH(cx - tw / 2 - pad, cy - th / 2 - pad, tw + 2 * pad, th + 2 * pad);
          if (drawn.every((d) => !d.overlaps(test))) {
            rect = test;
            angle = a;
            radius = cr;
            break;
          }
        }
      }
      if (rect == null) {
        radius = baseR + 5 * step;
        final fy = c.dy - radius - th / 2;
        rect = Rect.fromLTWH(c.dx - tw / 2 - pad, fy - pad, tw + 2 * pad, th + 2 * pad);
        angle = -math.pi / 2;
      }
      drawn.add(rect);
      // 箭頭：從軌道邊緣（往內縮）指向車輛中心，兩翼與主幹夾 135°
      final stroke = math.max(1.5, 5 * s);
      final paint = Paint()
        ..color = color
        ..strokeWidth = stroke
        ..strokeCap = StrokeCap.round;
      final base = Offset(c.dx + (radius - 20 * s) * math.cos(angle), c.dy + (radius - 40 * s) * math.sin(angle));
      canvas.drawLine(base, c, paint);
      final la = math.atan2(c.dy - base.dy, c.dx - base.dx);
      final wing = math.max(5.0, 15 * s);
      for (final w in [la + 3 * math.pi / 4, la - 3 * math.pi / 4]) {
        canvas.drawLine(Offset(c.dx + math.cos(w) * wing, c.dy + math.sin(w) * wing), c, paint);
      }
      tp.paint(canvas, Offset(rect.left + pad, rect.top + pad));
    }
  }

  @override
  bool shouldRepaint(SpRadarLeadPainter old) =>
      !identical(old.transform, transform) || old.contentRect != contentRect ||
      old.showRadar != showRadar || old.showLeads != showLeads;
}

// ─────────────────────────── 方向燈 / 盲點 ───────────────────────────

/// turn_signal.py：道路畫面中央兩側（中心 ±80 px、往外 150 px 見方，距頂端 190 px）。
/// 盲點優先（常亮，blind_spot_left.png），否則方向燈（turn_signal_left.png）閃爍：
/// 每個週期（mici TURN_SIGNAL_BLINK_PERIOD = 0.75 s）亮度跳到 255，之後以 FirstOrderFilter（rc 0.3 s）衰減到 20%。
class SpTurnSignals extends StatefulWidget {
  final UIState state;
  /// 道路畫面（內容區）寬度：決定縮放
  final double width;
  const SpTurnSignals({super.key, required this.state, required this.width});

  static const blinkPeriod = 1 / (80 / 60);
  static const signalAsset = 'assets/icons/turn_signal_left.png';
  static const blindSpotAsset = 'assets/icons/blind_spot_left.png';

  /// 方向燈亮度（0–255）：週期開始 2×255（截到 255），以 rc = 0.3 s 指數衰減到 0.2×255
  static int blinkAlpha(double sinceCycleStart) {
    final x = 255 * 0.2 + (255 * 2 - 255 * 0.2) * math.exp(-sinceCycleStart / 0.3);
    return x.clamp(0, 255).toInt();
  }

  @override
  State<SpTurnSignals> createState() => _SpTurnSignalsState();
}

class _SpTurnSignalsState extends State<SpTurnSignals> with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  Duration _now = Duration.zero;
  // 各側目前的類型與這一輪閃爍的起點
  String? _leftType, _rightType;
  Duration _leftStart = Duration.zero, _rightStart = Duration.zero;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker((d) {
      _now = d;
      if (_leftType == 'signal' || _rightType == 'signal') setState(() {});
    })..start();
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  String? _type(bool blindspot, bool blinker) => blindspot ? 'blind_spot' : (blinker ? 'signal' : null);

  int _alpha(String? type, Duration start) {
    if (type != 'signal') return 255;
    final t = (_now - start).inMicroseconds / 1e6;
    return SpTurnSignals.blinkAlpha(t % SpTurnSignals.blinkPeriod);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.state,
        builder: (context, _) {
          final st = widget.state;
          final lt = _type(st.leftBlindspot, st.leftBlinker);
          final rt = _type(st.rightBlindspot, st.rightBlinker);
          // 啟用或類型改變：閃爍從頭開始（同 TurnSignalWidget.activate）
          if (lt != _leftType) _leftStart = _now;
          if (rt != _rightType) _rightStart = _now;
          _leftType = lt;
          _rightType = rt;
          if (lt == null && rt == null) return const SizedBox.shrink();
          final s = spScale(widget.width);
          final box = 150 * s, gapX = 80 * s, top = 190 * s;
          final cx = widget.width / 2;
          Widget icon(String type, bool left, int alpha) => Opacity(
                opacity: alpha / 255,
                child: Transform.flip(
                  flipX: !left,
                  child: Image.asset(type == 'blind_spot' ? SpTurnSignals.blindSpotAsset : SpTurnSignals.signalAsset,
                      width: 120 * s, height: 109 * s, fit: BoxFit.contain),
                ),
              );
          return IgnorePointer(child: Stack(children: [
            if (lt != null)
              Positioned(left: cx - gapX - box, top: top, width: box, height: box,
                  child: Center(child: icon(lt, true, _alpha(lt, _leftStart)))),
            if (rt != null)
              Positioned(left: cx + gapX, top: top, width: box, height: box,
                  child: Center(child: icon(rt, false, _alpha(rt, _rightStart)))),
          ]));
        },
      );
}

// ─────────────────────────── 轉向角 / 橫向加速度 ───────────────────────────

/// developer_ui _draw_right_dev_ui：右上角直排（REAL STEER → DESIRED（依控制類型）→ ACTUAL L.A.），
/// 每格「數值（大）＋ 標籤（小）」；顏色規則同 LateralControlElement.get_lat_color。
class SpLateralPanel extends StatelessWidget {
  final DebugLink link;
  final double width;
  const SpLateralPanel({super.key, required this.link, required this.width});

  static const _white = Colors.white, _red = Color(0xFFE62937), _orange = Color(0xFFFFBC00);
  static const _green = Color(0xFF00FF00), _grey = Color(0xFF919B95);

  /// get_lat_color
  static Color latColor(bool latActive, bool steerOverride, {double angle = 0, bool checkAngle = false}) {
    var c = _white;
    if (latActive) c = steerOverride ? _grey : _green;
    if (checkAngle) {
      if (angle.abs() > 180) {
        c = _red;
      } else if (angle.abs() > 90) {
        c = _orange;
      }
    }
    return c;
  }

  /// DESIRED STEER 的顏色：啟用時依實際角度（> 180 紅、> 90 橘、其他綠），未啟用白
  static Color desiredSteerColor(bool latActive, double angle) {
    if (!latActive) return _white;
    if (angle.abs() > 180) return _red;
    if (angle.abs() > 90) return _orange;
    return _green;
  }

  /// (數值, 標籤, 單位, 顏色)
  static List<(String, String, String, Color)> elements(DebugLat? l) {
    if (l == null) return const [];
    final active = l.latActive ?? false;
    final angle = l.steeringAngle ?? 0;
    String f(double? v, int d) => v == null ? '-' : v.toStringAsFixed(d);
    final out = <(String, String, String, Color)>[
      ('${f(l.steeringAngle, 1)}°', 'REAL STEER', '', latColor(active, l.steeringPressed, angle: angle, checkAngle: true)),
    ];
    switch (l.mode) {
      case 'torque':
        out.add((active ? f(l.desiredLatAccel, 2) : '-', 'DESIRED L.A.', 'm/s²', latColor(active, l.steeringPressed)));
      case 'angle':
      case 'pid':
        out.add((active && l.desiredAngle != null ? '${f(l.desiredAngle, 1)}°' : '-', 'DESIRED STEER', '',
            desiredSteerColor(active, angle)));
    }
    out.add((f(l.latAccel, 2), 'ACTUAL L.A.', 'm/s²', latColor(active, l.steeringPressed)));
    return out;
  }

  /// 版面（developer_ui/__init__.py _draw_right_dev_ui / _draw_right_dev_ui_element，2160 px 寬座標）：
  ///   x = 右緣 − 184 − 40；第一個欄位 y = 30 + 230，之後每個 +130；沒有底框
  ///   標籤 28 粗白（184 寬置中）→ 數值 y + 45，60 粗（依狀態上色，置中）→ 單位 28 粗白，逆時針轉 90° 貼在欄位右緣、對齊數值中間
  /// 這個元件鋪滿道路畫面（Positioned.fill），自己依 [width] 換算位置。
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
        valueListenable: link.latTick,
        builder: (context, _, __) {
          final items = elements(link.latFresh);
          if (items.isEmpty) return const SizedBox.shrink();
          final s = spScale(width);
          const cw = 184.0;
          final x = width - (cw + 40) * s;
          TextStyle st(double size, Color c) => TextStyle(color: c, fontSize: size * s, fontWeight: FontWeight.bold,
              height: 1.0);
          StrutStyle strut(double size) => StrutStyle(fontSize: size * s, height: 1.0, forceStrutHeight: true);
          final children = <Widget>[];
          for (var i = 0; i < items.length; i++) {
            final (value, label, unit, color) = items[i];
            final y = (30 + 230 + 130.0 * i) * s;
            children.add(Positioned(left: x, top: y, width: cw * s, child: Text(label, textAlign: TextAlign.center,
                maxLines: 1, softWrap: false, overflow: TextOverflow.visible, style: st(28, Colors.white), strutStyle: strut(28))));
            children.add(Positioned(left: x - cw * s, top: y + 45 * s, width: cw * 3 * s, child: Text(value,
                textAlign: TextAlign.center, maxLines: 1, softWrap: false, style: st(60, color), strutStyle: strut(60))));
            if (unit.isNotEmpty) {
              children.add(Positioned(left: x + cw * s, top: y + (45 + 30) * s, child: FractionalTranslation(
                translation: const Offset(0, -.5),
                child: RotatedBox(quarterTurns: 3, child: Text(unit, maxLines: 1, softWrap: false,
                    style: st(28, Colors.white), strutStyle: strut(28))),
              )));
            }
          }
          return IgnorePointer(child: Stack(clipBehavior: Clip.none, children: children));
        },
      );
}

// ─────────────────────────── comma onroadEvents（comma 警示樣式）───────────────────────────

/// onroadEvents 用 comma / sunnypilot 警示框的畫法顯示在道路畫面中央
/// （selfdrive/ui/onroad/alert_renderer.py ＋ sunnypilot/onroad/alert_renderer.py 的 AlertRendererSP）：
///   ・圓角 30 px 的底框，顏色依 AlertStatus：normal #151515、userPrompt #DA6F25、critical #C92231（alpha 0xF1）
///   ・mid 樣式：第一行粗體 88 px（自動換行）、行距 15 px、第二行一般 66 px；內距 60 px、左右邊距 40 px；高度依文字換行動態計算
///   ・事件沒有文字（文字是 selfdrived 依事件與狀態產生、放在 selfdriveState 的 alertText），
///     所以第一行是事件名稱、第二行是類型（立即解除 / 警告 …）；同時有多個事件時只畫最嚴重的一個，第二行附上其餘事件
///   ・狀態對應：immediateDisable / softDisable → critical；userDisable / noEntry / warning → userPrompt；其他 → normal
///   ・位置：comma 把警示畫在畫面下緣，但 opview 下緣已經是 comma 本身的警示（selfdriveState，AlertRenderer），
///     所以 onroadEvents 放在道路畫面垂直置中（刻意不同）
///   ・超過 3 秒沒收到更新：變淡
class SpOnroadEvents extends StatelessWidget {
  final DebugLink link;
  final double width;
  const SpOnroadEvents({super.key, required this.link, required this.width});

  static Map<String, String> get _labels => {
    'i': tr('立即解除', 'Immediate disable'), 's': tr('漸進解除', 'Soft disable'), 'u': tr('使用者解除', 'User disable'), 'n': tr('無法啟用', 'No entry'), 'w': tr('警告', 'Warning'), 'P': tr('常駐', 'Permanent'),
    'L': tr('介入·橫向', 'Override · lateral'), 'G': tr('介入·縱向', 'Override · longitudinal'), 'e': tr('啟用', 'Enable'), 'p': tr('預備啟用', 'Pre-enable'),
  };

  /// 類型旗標 → 中文標籤（依嚴重程度排序）
  static String label(String flags) =>
      [for (final c in const ['i', 's', 'u', 'n', 'w', 'P', 'L', 'G', 'e', 'p']) if (flags.contains(c)) _labels[c]!].join('·');

  /// AlertStatus：2 critical、1 userPrompt、0 normal
  static int status(String flags) {
    if (flags.contains('i') || flags.contains('s')) return 2;
    if (flags.contains('u') || flags.contains('n') || flags.contains('w')) return 1;
    return 0;
  }

  /// 嚴重程度排序用（大的在前）
  static int severity(String flags) {
    const order = ['i', 's', 'u', 'n', 'w', 'P', 'L', 'G', 'e', 'p'];
    for (var k = 0; k < order.length; k++) {
      if (flags.contains(order[k])) return order.length - k;
    }
    return 0;
  }

  /// ALERT_COLORS
  static const alertColors = [Color(0xF1151515), Color(0xF1DA6F25), Color(0xF1C92231)];

  /// 要畫的那一個（最嚴重）與其餘事件
  static (OnroadEventItem, List<OnroadEventItem>)? pick(List<OnroadEventItem> events) {
    if (events.isEmpty) return null;
    final sorted = [...events]..sort((a, b) => severity(b.flags).compareTo(severity(a.flags)));
    return (sorted.first, sorted.sublist(1));
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: link,
        builder: (context, _) {
          final p = pick(link.onroadEvents);
          if (p == null) return const SizedBox.shrink();
          final (main, rest) = p;
          final s = spScale(width);
          // 道路畫面很小（直向約 400 dp 寬 → s ≈ 0.19）：字級設下限，維持可讀
          final big = math.max(13.0, 88 * s), small = math.max(10.0, 66 * s);
          final pad = math.max(6.0, 60 * s), margin = math.max(6.0, 40 * s), radius = math.max(6.0, 30 * s);
          final lineGap = math.max(2.0, 15 * s);
          final text1 = '${main.sp ? 'SP ' : ''}${main.name}';
          final text2 = [
            if (main.flags.isNotEmpty) label(main.flags),
            if (rest.isNotEmpty) tr('另 ${rest.length} 個：${rest.take(3).map((e) => e.name).join(tr('、', ', '))}${rest.length > 3 ? '…' : ''}', '${rest.length} more: ${rest.take(3).map((e) => e.name).join(tr('、', ', '))}${rest.length > 3 ? '…' : ''}'),
          ].join(tr('　', ' '));
          return IgnorePointer(child: Opacity(
            opacity: link.onroadEventsFresh ? 1 : .45,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: margin),
              child: Container(
                width: double.infinity,
                padding: EdgeInsets.all(pad),
                decoration: BoxDecoration(color: alertColors[status(main.flags)], borderRadius: BorderRadius.circular(radius)),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Text(text1, textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.white, fontSize: big, fontWeight: FontWeight.bold, height: 1.15)),
                  if (text2.isNotEmpty) ...[
                    SizedBox(height: lineGap),
                    Text(text2, textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.white, fontSize: small, height: 1.15)),
                  ],
                ]),
              ),
            ),
          ));
        },
      );
}

// ─────────────────────────── HUD（車速 / MAX / 實驗模式鈕） ───────────────────────────

/// sunnypilot HUD（2026-11-28）：hud_renderer.py（HudRendererSP）+ speed_renderer.py + 原版 onroad/hud_renderer.py、exp_button.py
///   ・上方漸層        HEADER_GRADIENT 0,0,0,114 → 透明，高 300
///   ・MAX 框          x = 60 + (172 − 寬) / 2、y = 45，寬 200（公制）/ 172（英制）× 高 204，圓角 0.35，黑 166 底、白 75 框線 6；
///                     「MAX」40 半粗 y + 27，設定車速 90 粗 y + 77；顏色依 UIStatus（ENGAGED / DISENGAGED / OVERRIDE）
///   ・目前車速        176 粗，中心 y = 180；單位 66 中，中心 y = 290（白 200）；vEgoCluster 有值後用它（SpeedRenderer）
///   ・實驗模式鈕      右上（邊距 30）直徑 192 黑 166 圓，圖示 144（chffr_wheel / experimental），不能啟用時圖示 180 透明度
/// 與 sunnypilot 不同（opview 收不到的資料）：
///   ・ICBM（非 PCM 巡航車在 MAX 位置顯示車上巡航速度）需要 CarParamsSP.pcmCruiseSpeed，這裡一律當作 PCM 車（Toyota 都是）
///   ・速限輔助（SLA）啟用時的綠色 MAX / 設定車速需要 longitudinalPlanSP，dp 分支沒有，不畫
///   ・實驗模式鈕只顯示、不能按（切換用下方操作列的「實驗」按鈕）
class SpHud extends StatelessWidget {
  final UIState state;
  final double width;
  const SpHud({super.key, required this.state, required this.width});

  static const engaged = Color(0xFF80D8A6), disengaged = Color(0xFF919B95), override_ = Color(0xFF919B95);
  static const grey = Color(0xFFA6A6A6), darkGrey = Color(0xFF727272);
  static const blackTranslucent = Color(0xA6000000), whiteTranslucent = Color(0xC8FFFFFF);
  static const borderTranslucent = Color(0x4BFFFFFF);
  static const headerStart = Color(0x72000000), headerEnd = Color(0x00000000);
  static const wheelAsset = 'assets/icons/chffr_wheel.png', expAsset = 'assets/icons/experimental.png';

  /// MAX 文字顏色（_draw_set_speed）
  static Color maxColor(bool cruiseSet, UIStatus status) {
    if (!cruiseSet) return grey;
    return switch (status) {
      UIStatus.engaged => engaged,
      UIStatus.disengaged => disengaged,
      UIStatus.override_ => override_,
    };
  }

  Widget _text(String t, double size, FontWeight w, Color c) => Text(t,
      maxLines: 1, softWrap: false,
      style: TextStyle(fontSize: size, fontWeight: w, color: c, height: 1.0),
      strutStyle: StrutStyle(fontSize: size, height: 1.0, forceStrutHeight: true));

  @override
  Widget build(BuildContext context) {
    final s = spScale(width);
    final cruiseSet = state.isCruiseSet;
    // MAX 框固定公制寬 200（原版英制 172，位置以 172 為基準置中）
    final boxW = 200.0 * s, boxH = 204.0 * s;
    final boxX = (60 + (172 - 200.0) / 2) * s, boxY = 45.0 * s;
    final btn = 192.0 * s, icon = 144.0 * s, border = 30.0 * s;
    return IgnorePointer(child: Stack(fit: StackFit.expand, clipBehavior: Clip.hardEdge, children: [
      // 上方漸層
      Positioned(left: 0, right: 0, top: 0, height: 300 * s, child: const DecoratedBox(decoration: BoxDecoration(
          gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter,
              colors: [headerStart, headerEnd])))),
      // MAX 框
      if (state.isCruiseAvailable)
        Positioned(left: boxX, top: boxY, width: boxW, height: boxH, child: DecoratedBox(
          decoration: BoxDecoration(
            color: blackTranslucent,
            borderRadius: BorderRadius.circular(0.35 * math.min(boxW, boxH) / 2),
            border: Border.all(color: borderTranslucent, width: 6 * s),
          ),
          child: Stack(children: [
            Positioned(left: 0, right: 0, top: 27 * s, child: Center(
                child: _text('MAX', 40 * s, FontWeight.w600, maxColor(cruiseSet, state.status)))),
            Positioned(left: 0, right: 0, top: 77 * s, child: Center(child: _text(
                cruiseSet ? '${state.setSpeed.round()}' : '–', 90 * s, FontWeight.bold,
                cruiseSet ? Colors.white : darkGrey))),
          ]),
        )),
      // 目前車速與單位（中心 y = 180 / 290）
      Positioned(left: 0, right: 0, top: (180 - 176 / 2) * s, child: Center(
          child: _text('${state.displaySpeed.round()}', 176 * s, FontWeight.bold, Colors.white))),
      Positioned(left: 0, right: 0, top: (290 - 66 / 2) * s, child: Center(
          child: _text('km/h', 66 * s, FontWeight.w500, whiteTranslucent))),
      // 實驗模式鈕（只顯示）
      Positioned(right: border, top: border, width: btn, height: btn, child: DecoratedBox(
        decoration: const BoxDecoration(color: blackTranslucent, shape: BoxShape.circle),
        child: Center(child: Opacity(
          opacity: state.engageable || state.enabled ? 1 : 180 / 255,
          child: Image.asset(state.e2eBadge ? expAsset : wheelAsset, width: icon, height: icon,
              errorBuilder: (context, error, stack) => Icon(state.e2eBadge ? Icons.science : Icons.trip_origin,
                  color: Colors.white, size: icon * .8)),
        )),
      )),
    ]));
  }
}
