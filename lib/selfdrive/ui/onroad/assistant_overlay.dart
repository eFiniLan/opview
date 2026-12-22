// Gemini 語音助理的畫面元件（2026-11-24）
//   直向：PortraitPanel 裡儀表卡片正下方的整列「語音助理」按鈕（[VoiceAssistantButton]），
//         按鈕本身顯示處理狀態（待命 / 聆聽中 / 思考中 / 說話中 / 錄影中），不另外疊在影像上
//   橫向全螢幕：道路畫面左側中間的圓形麥克風鈕（[AssistantOverlay]，同樣有狀態動畫），旁邊是狀態標籤
//   錄影中：橫向在影像左側顯示「● REC mm:ss」（點一下停止）；直向顯示在語音按鈕裡
//   側欄 / 直向操作列不放語音按鈕（2026-11-24 依使用者）
// 點按動畫：按下縮小 0.94 倍、放開回彈＋水波紋＋輕震動；處理中各狀態有各自的循環動畫
//   聆聽中 = 麥克風外圈擴散、思考中 = 圓圈轉動、說話中 = 三條聲波跳動、錄影中 = 紅點閃爍
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show HapticFeedback;

import 'package:opview/services/assistant/gemini_config.dart';
import 'package:opview/services/assistant/road_capture.dart';
import 'package:opview/services/assistant/voice_assistant.dart';
import 'package:opview/selfdrive/ui/ui_palette.dart';
import 'package:opview/services/viewer_settings.dart' show LandscapeHud;
import 'cluster_hud.dart' show Style1Geometry, clusterUnit;
import 'package:opview/common/i18n.dart';

const _listenColor = Color(0xFF29B6F6);
const _thinkColor = Color(0xFFFFB300);
const _speakColor = Color(0xFF43A047);
const _recColor = Color(0xFFE53935);

Color _phaseColor(AssistantPhase p) => switch (p) {
      AssistantPhase.listening => _listenColor,
      AssistantPhase.thinking => _thinkColor,
      AssistantPhase.speaking => _speakColor,
      AssistantPhase.idle => UiPalette.current.accent,
    };

String _mmss(int sec) =>
    '${(sec ~/ 60).toString().padLeft(2, '0')}:${(sec % 60).toString().padLeft(2, '0')}';

Listenable _assistantListenable() {
  final cap = RoadCapture.instance;
  final va = VoiceAssistant.instance;
  return Listenable.merge([GeminiConfig.instance, va.phase, va.label, cap.recording, cap.elapsed]);
}

/// 點按動畫（縮放回彈）＋輕震動
class _PressScale extends StatefulWidget {
  final Widget child;
  final VoidCallback onTap;
  final ShapeBorder shape;
  final Color color;
  const _PressScale({required this.child, required this.onTap, required this.shape, required this.color});
  @override
  State<_PressScale> createState() => _PressScaleState();
}

class _PressScaleState extends State<_PressScale> {
  bool _down = false;
  @override
  Widget build(BuildContext context) => AnimatedScale(
        scale: _down ? .94 : 1,
        duration: Duration(milliseconds: _down ? 70 : 220),
        curve: _down ? Curves.easeOut : Curves.elasticOut,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 250),
          decoration: ShapeDecoration(shape: widget.shape, color: widget.color),
          child: Material(
            type: MaterialType.transparency,
            shape: widget.shape,
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              customBorder: widget.shape,
              splashColor: Colors.white24,
              onTapDown: (_) => setState(() => _down = true),
              onTapCancel: () => setState(() => _down = false),
              onTap: () {
                setState(() => _down = false);
                HapticFeedback.lightImpact();
                widget.onTap();
              },
              child: widget.child,
            ),
          ),
        ),
      );
}

/// 圓形麥克風圖示＋依狀態的循環動畫（直向按鈕左側、橫向全螢幕圓鈕共用）
class _MicAnim extends StatefulWidget {
  final AssistantPhase phase;
  final double size;
  /// 實心白底（直向按鈕）或透明底（橫向圓鈕）
  final bool filled;
  const _MicAnim({required this.phase, required this.size, this.filled = true});
  @override
  State<_MicAnim> createState() => _MicAnimState();
}

class _MicAnimState extends State<_MicAnim> with SingleTickerProviderStateMixin {
  late final AnimationController _c =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 1100));

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(covariant _MicAnim old) {
    super.didUpdateWidget(old);
    if (old.phase != widget.phase) _sync();
  }

  void _sync() {
    if (widget.phase == AssistantPhase.idle) {
      _c.stop();
      _c.value = 0;
    } else if (!_c.isAnimating) {
      _c.repeat();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.size;
    final color = _phaseColor(widget.phase);
    final iconColor = widget.filled ? color : Colors.white;
    final icon = switch (widget.phase) {
      AssistantPhase.listening => Icons.mic,
      AssistantPhase.thinking => Icons.auto_awesome,
      AssistantPhase.speaking => Icons.volume_up_rounded,
      AssistantPhase.idle => Icons.mic_none_rounded,
    };
    return SizedBox(
      width: s, height: s,
      child: AnimatedBuilder(
        animation: _c,
        builder: (context, _) {
          final t = _c.value;
          return Stack(alignment: Alignment.center, clipBehavior: Clip.none, children: [
            // 聆聽中：兩圈往外擴散、淡出
            if (widget.phase == AssistantPhase.listening)
              for (final off in const [0.0, .5])
                Builder(builder: (_) {
                  final k = (t + off) % 1.0;
                  return Container(
                    width: s * (1 + .55 * k), height: s * (1 + .55 * k),
                    decoration: BoxDecoration(shape: BoxShape.circle,
                        border: Border.all(color: Colors.white.withAlpha((200 * (1 - k)).round()), width: 2)),
                  );
                }),
            // 思考中：外圈轉動
            if (widget.phase == AssistantPhase.thinking)
              Transform.rotate(angle: t * 2 * math.pi,
                child: SizedBox(width: s + 6, height: s + 6,
                  child: const CircularProgressIndicator(strokeWidth: 3, value: .3, color: Colors.white))),
            // 底圓：聆聽中跟著脈動放大
            Transform.scale(
              scale: widget.phase == AssistantPhase.listening ? 1 + .06 * math.sin(t * 2 * math.pi) : 1,
              child: Container(
                width: s, height: s,
                decoration: BoxDecoration(shape: BoxShape.circle,
                    color: widget.filled ? Colors.white : Colors.white.withAlpha(0x22)),
                child: widget.phase == AssistantPhase.speaking
                    ? _Bars(t: t, color: iconColor, size: s)
                    : Icon(icon, color: iconColor, size: s * .62),
              ),
            ),
          ]);
        },
      ),
    );
  }
}

/// 說話中：三條聲波
class _Bars extends StatelessWidget {
  final double t, size;
  final Color color;
  const _Bars({required this.t, required this.color, required this.size});
  @override
  Widget build(BuildContext context) => Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          for (var i = 0; i < 3; i++)
            Container(
              margin: EdgeInsets.symmetric(horizontal: size * .04),
              width: size * .1,
              height: size * (.2 + .32 * (.5 + .5 * math.sin((t + i * .22) * 2 * math.pi)).abs()),
              decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(size)),
            ),
        ],
      );
}

/// 閃爍紅點（錄影中）
class _RecDot extends StatelessWidget {
  final int seconds;
  final double size;
  const _RecDot({required this.seconds, this.size = 12});
  @override
  Widget build(BuildContext context) => AnimatedOpacity(
        opacity: seconds.isEven ? 1 : .25,
        duration: const Duration(milliseconds: 400),
        child: Container(width: size, height: size,
            decoration: const BoxDecoration(color: _recColor, shape: BoxShape.circle)),
      );
}

/// 直向：儀表卡片下方的整列語音按鈕。
///   左：麥克風動畫圓　中：小字 AI 語音助理＋狀態大字（＋錄影中 REC 計時）　右：白框動作鈕
class VoiceAssistantButton extends StatelessWidget {
  const VoiceAssistantButton({super.key});

  static const double height = 56;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: _assistantListenable(),
        builder: (context, _) {
          final va = VoiceAssistant.instance;
          final cap = RoadCapture.instance;
          final phase = va.phase.value;
          final rec = cap.recording.value != null;
          final sec = cap.elapsed.value;
          final label = va.label.value;
          final (stateText, action) = switch (phase) {
            AssistantPhase.listening => (tr('聆聽中…請說話', 'Listening… please speak'), tr('點擊取消', 'Cancel')),
            AssistantPhase.thinking => (tr('處理中…', 'Working…'), tr('點擊取消', 'Cancel')),
            AssistantPhase.speaking => (label ?? tr('回答中', 'Answering'), tr('點擊再說', 'Speak again')),
            AssistantPhase.idle => (rec ? tr('錄影中 ${_mmss(sec)}', 'Recording ${_mmss(sec)}') : tr('點一下說話', 'Tap to speak'), tr('點擊說話', 'Speak')),
          };
          final bg = phase == AssistantPhase.idle
              ? (rec ? const Color(0xFF7A1F1F) : UiPalette.current.raised)
              : _phaseColor(phase);
          final shape = RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: rec ? const BorderSide(color: _recColor, width: 2.5) : BorderSide.none,
          );
          return _PressScale(
            onTap: va.trigger,
            shape: shape,
            color: bg,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Row(children: [
                _MicAnim(phase: phase, size: 36),
                const SizedBox(width: 10),
                Expanded(child: FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerLeft,
                  child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Row(mainAxisSize: MainAxisSize.min, children: [
                      Text(tr('AI 語音助理', 'AI voice assistant'), style: TextStyle(color: Colors.white70, fontSize: 11,
                          fontWeight: FontWeight.w700, letterSpacing: 1, height: 1.1)),
                      // 處理中但也在錄影：小字補上 REC 計時
                      if (rec && phase != AssistantPhase.idle) ...[
                        const SizedBox(width: 8),
                        _RecDot(seconds: sec, size: 8),
                        const SizedBox(width: 3),
                        Text('REC ${_mmss(sec)}', style: const TextStyle(color: Colors.white, fontSize: 11,
                            fontWeight: FontWeight.w700, height: 1.1, fontFeatures: [FontFeature.tabularFigures()])),
                      ],
                    ]),
                    AnimatedSwitcher(
                      duration: const Duration(milliseconds: 200),
                      transitionBuilder: (c, a) => FadeTransition(opacity: a,
                          child: SlideTransition(position: Tween(begin: const Offset(0, .3), end: Offset.zero).animate(a),
                              child: c)),
                      child: Row(key: ValueKey(stateText), mainAxisSize: MainAxisSize.min, children: [
                        if (rec && phase == AssistantPhase.idle) ...[
                          _RecDot(seconds: sec, size: 14),
                          const SizedBox(width: 6),
                        ],
                        Text(stateText, style: const TextStyle(color: Colors.white, fontSize: 22,
                            fontWeight: FontWeight.w900, height: 1.1, fontFeatures: [FontFeature.tabularFigures()])),
                      ]),
                    ),
                  ]))),
                const SizedBox(width: 8),
                // 錄影中（待命時）多一顆「停止錄影」：不用講話也能停
                if (rec && phase == AssistantPhase.idle) ...[
                  _ActionChip(text: tr('停止錄影', 'Stop'), icon: Icons.stop_rounded, onTap: () => cap.stopRecording()),
                  const SizedBox(width: 6),
                ],
                _ActionChip(text: action),
              ]),
            ),
          );
        },
      );
}

class _ActionChip extends StatelessWidget {
  final String text;
  final IconData? icon;
  final VoidCallback? onTap;
  const _ActionChip({required this.text, this.icon, this.onTap});
  @override
  Widget build(BuildContext context) {
    final body = Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(borderRadius: BorderRadius.circular(10),
          color: onTap != null ? Colors.black26 : null,
          border: Border.all(color: Colors.white, width: 1.5)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        if (icon != null) Icon(icon, color: Colors.white, size: 16),
        Text(text, style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w700)),
      ]),
    );
    if (onTap == null) return body;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        HapticFeedback.lightImpact();
        onTap!();
      },
      child: body,
    );
  }
}

/// 疊在道路畫面上（橫向）：REC 計時、狀態標籤、全螢幕時的圓形麥克風鈕
class AssistantOverlay extends StatelessWidget {
  /// 顯示圓形麥克風鈕（橫向全螢幕、側欄收起時）
  final bool showMic;
  /// 直向：語音按鈕與 REC 都在下方 PortraitPanel 的語音按鈕裡，這裡不顯示
  final bool portrait;
  /// 橫向 HUD（jimmy / style2 / style1 / style3）時傳入樣式：麥克風鈕改放左上角、避開各 HUD 的資訊（2026-11-26）；
  /// null = 一般道路畫面（維持左側中間）
  final LandscapeHud? hudStyle;
  const AssistantOverlay({super.key, required this.showMic, required this.portrait, this.hudStyle});

  /// 麥克風鈕直徑（dp）：9 + 44 + 9
  static const micDiameter = 62.0;

  /// 各 HUD 左上角放麥克風鈕的左邊距（dp，頂端 4 dp）。依各 HUD 的版面計算，避開：
  ///   - 手機狀態列左上的時鐘（約 55–90 dp）
  ///   - 吉米：左上「SPEED」、下方 MEM / CPU、斜框線、上方中央圖示列 → 放在 SPEED 與中央圖示列之間
  ///   - 樣式2：左錶框上方（只會碰到錶框外的裝飾斜線，不碰數字）
  ///   - 樣式1：左車速錶外圈右上方、上方資訊框左側（圓鈕與錶圈不相交）
  ///   - 樣式3：最左上角（左錶上方的溫度字在錶心正上方，不重疊）
  static double hudLeft(LandscapeHud style, Size size) {
    final u = clusterUnit(size);
    return switch (style) {
      LandscapeHud.jimmy => u * .225,
      LandscapeHud.style2 => u * .13,
      LandscapeHud.style1 => (() { final g = Style1Geometry(size); return g.left.dx + g.r * .17; })(),
      LandscapeHud.style3 => 8.0,
      LandscapeHud.off => 12.0,
    };
  }

  @override
  Widget build(BuildContext context) {
    if (portrait) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: _assistantListenable(),
      builder: (context, _) {
        final va = VoiceAssistant.instance;
        final cap = RoadCapture.instance;
        final enabled = GeminiConfig.instance.enabled;
        final rec = cap.recording.value != null;
        final phase = va.phase.value;
        final mic = showMic && enabled;
        final hs = hudStyle;
        if (hs != null && hs != LandscapeHud.off) return _hudLayout(context, hs, va, cap, rec, phase, mic);
        final children = <Widget>[
          if (rec) _RecChip(seconds: cap.elapsed.value, onTap: () => cap.stopRecording()),
          // 沒有圓鈕時（側欄顯示中）處理狀態只能看這個標籤
          if (phase != AssistantPhase.idle || mic)
            Row(mainAxisSize: MainAxisSize.min, children: [
              if (mic) _RoundMic(phase: phase, onTap: va.trigger),
              if (mic && phase != AssistantPhase.idle) const SizedBox(width: 8),
              if (phase != AssistantPhase.idle) _PhaseChip(phase: phase, label: va.label.value),
            ]),
        ];
        if (children.isEmpty) return const SizedBox.shrink();
        return Align(
          alignment: Alignment.centerLeft,
          child: Padding(
            padding: const EdgeInsets.only(left: 12),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              for (var i = 0; i < children.length; i++) ...[
                if (i > 0) const SizedBox(height: 8),
                children[i],
              ],
            ]),
          ),
        );
      },
    );
  }

  /// 橫向 HUD：左上角原尺寸麥克風鈕；錄影時計時疊在鈕的下半部（右邊在樣式1會碰到上方資訊框），
  /// 處理狀態（聆聽中 / 回答）暫時顯示在下方。不放在左側中間（會擋到車速表）。
  Widget _hudLayout(BuildContext context, LandscapeHud style, VoiceAssistant va, RoadCapture cap, bool rec,
      AssistantPhase phase, bool mic) {
    final busy = phase != AssistantPhase.idle;
    if (!mic && !rec && !busy) return const SizedBox.shrink();
    // 用 HUD 本身的尺寸（側欄顯示時比螢幕窄；MediaQuery 是整個螢幕，位置會偏）
    return LayoutBuilder(builder: (context, c) {
      final screen = MediaQuery.sizeOf(context);
      final size = Size(c.maxWidth.isFinite ? c.maxWidth : screen.width, c.maxHeight.isFinite ? c.maxHeight : screen.height);
      return _hudColumn(style, size, va, cap, rec, phase, mic, busy);
    });
  }

  Widget _hudColumn(LandscapeHud style, Size size, VoiceAssistant va, RoadCapture cap, bool rec,
      AssistantPhase phase, bool mic, bool busy) {
    final recChip = _RecChip(seconds: cap.elapsed.value, onTap: () => cap.stopRecording(), compact: true);
    return Align(
      alignment: Alignment.topLeft,
      child: Padding(
        padding: EdgeInsets.only(left: hudLeft(style, size), top: 4),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (mic)
            Stack(clipBehavior: Clip.none, alignment: Alignment.bottomCenter, children: [
              _RoundMic(phase: phase, onTap: va.trigger),
              // 錄影計時疊在鈕的下半部、不超出鈕的範圍（外面在 樣式2 會蓋到「220」、樣式1會碰到錶圈）
              if (rec) Positioned(bottom: -2, child: recChip),
            ])
          else if (rec)
            recChip,
          if (busy) ...[
            const SizedBox(height: 6),
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: size.width * .3 < 200 ? 200 : size.width * .3),
              child: _PhaseChip(phase: phase, label: va.label.value, compact: true),
            ),
          ],
        ]),
      ),
    );
  }
}

/// 橫向全螢幕的圓形麥克風鈕：底色隨狀態變化，內含狀態動畫
class _RoundMic extends StatelessWidget {
  final AssistantPhase phase;
  final VoidCallback onTap;
  const _RoundMic({required this.phase, required this.onTap});
  @override
  Widget build(BuildContext context) {
    final idle = phase == AssistantPhase.idle;
    return _PressScale(
      onTap: onTap,
      shape: const CircleBorder(side: BorderSide(color: Colors.white54, width: 1.5)),
      color: idle ? UiPalette.current.raised.withAlpha(0xC8) : _phaseColor(phase),
      child: Padding(
        padding: const EdgeInsets.all(9),
        child: _MicAnim(phase: phase, size: 44, filled: idle),
      ),
    );
  }
}

class _RecChip extends StatelessWidget {
  final int seconds;
  final VoidCallback onTap;
  /// HUD 用：只有紅點與時間（不寫 REC、沒有停止圖示），約 60 dp 寬，疊在麥克風鈕下半部
  final bool compact;
  const _RecChip({required this.seconds, required this.onTap, this.compact = false});

  @override
  Widget build(BuildContext context) => Material(
        color: Colors.black.withAlpha(0xA0),
        shape: const StadiumBorder(side: BorderSide(color: _recColor, width: 1.5)),
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: () {
            HapticFeedback.lightImpact();
            onTap();
          },
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: compact ? 6 : 10, vertical: compact ? 3 : 5),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              _RecDot(seconds: seconds),
              SizedBox(width: compact ? 4 : 6),
              Text(compact ? _mmss(seconds) : 'REC ${_mmss(seconds)}', style: TextStyle(color: Colors.white,
                  fontSize: compact ? 13 : 14, fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()])),
              if (!compact) ...[
                const SizedBox(width: 6),
                const Icon(Icons.stop_rounded, size: 18, color: Colors.white70),
              ],
            ]),
          ),
        ),
      );
}

class _PhaseChip extends StatelessWidget {
  final AssistantPhase phase;
  final String? label;
  /// HUD 用：字小一點、最多兩行（回答很長時不會蓋住整個儀表）
  final bool compact;
  const _PhaseChip({required this.phase, this.label, this.compact = false});

  @override
  Widget build(BuildContext context) {
    final text = switch (phase) {
      AssistantPhase.listening => tr('聆聽中…請說話', 'Listening… please speak'),
      AssistantPhase.thinking => tr('處理中…', 'Working…'),
      AssistantPhase.speaking => label ?? tr('回答中', 'Answering'),
      AssistantPhase.idle => '',
    };
    final color = _phaseColor(phase);
    return IgnorePointer(child: DecoratedBox(
      decoration: BoxDecoration(color: Colors.black.withAlpha(0xB0), borderRadius: BorderRadius.circular(14),
          border: Border.all(color: color, width: 1.5)),
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: compact ? 10 : 12, vertical: compact ? 4 : 6),
        child: Text(text, maxLines: compact ? 2 : null, overflow: compact ? TextOverflow.ellipsis : null,
            style: TextStyle(color: color, fontSize: compact ? 13 : 16, fontWeight: FontWeight.w700)),
      ),
    ));
  }
}
