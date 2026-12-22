// 直向 opview 的下方資訊區（方案 B）：影像在上方完整顯示，這裡放在影像與操作列之間。
//
//   ┌ ◀ 儀表卡片：MAX ｜ 車速 ｜ 前車距離 / 車頭時距 ▶  ┐  ← 兩側為方向燈箭頭；v21 卡片變矮、字級不變
//   │ AI 語音助理按鈕（2026-11-24）                     │  ← 儀表卡片正下方；
//   │                                                  │     顯示設定開啟 Gemini 語音助理時才出現，按鈕本身顯示處理狀態
//   │   （v21 移除上方徽章列：ENGAGED / 資料中斷 / EXPERIMENTAL / opview）│
//   └ （comma 事件 / alert 改顯示在道路畫面底部，見 AugmentedRoadView）┘
//

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../ui_state.dart';
import 'dashboard_hud.dart';
import 'debug_overlay.dart' show DebugPanel, DeviceStatusBars;
import 'package:opview/services/debug_link.dart';
import 'assistant_overlay.dart' show VoiceAssistantButton;

class PortraitPanel extends StatelessWidget {
  final UIState state;
  final bool stale;
  /// 顯示 AI 語音助理按鈕（顯示設定 → Gemini 語音助理開啟）
  final bool voiceEnabled;
  /// 專業除錯模式（2026-11-27）：不顯示儀表卡片，下方剩餘空間全部給除錯區塊；
  /// 語音按鈕照舊
  final bool debugMode;
  /// 專業模式：裝置狀態、除錯區塊各自開關（顯示設定「專業模式」）
  final bool showDevice, showDebugBlock;
  const PortraitPanel({
    super.key,
    required this.state,
    this.stale = false,
    this.voiceEnabled = false,
    this.debugMode = false,
    this.showDevice = true,
    this.showDebugBlock = true,
  });

  /// 除錯區塊最小高度（不到就不顯示）
  static const double debugMinH = 60;

  static const double pad = 16, gap = 12;
  static const double badgeH = 26;
  // 儀表卡片尺寸，以 390 寬螢幕為例：
  //   v8：寬 = 原本 90%（245）；高 = 原本 150 × 0.624 ≈ 94；上邊距 10、徽章與卡片間距 8
  //   （v13 曾放大 20%，v14 依需求改回）
  //   v20：高度 ×1.2（94 → 約 113），寬度不變（仍依 0.624 的高度計算方向燈欄位與卡片寬）
  // v21：影像與卡片間的留白 10 → 2（只留一條細縫，空間給下方）
  static const double topPad = 2, cardGap = 8;
  static const double cardWidthScale = .9, cardHeightScale = .624;
  static const double cardHeightZoom = 1.2;
  static const double cardMaxH = 150 * cardHeightScale, cardMinH = 72;
  // v21：卡片實際高度為內容高度的 80%（字級不變，只縮上下留白），約 113 → 90
  static const double cardBoxTrim = .8;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final w = box.maxWidth;
      final modern = state.modernOverlay;
      // 語音助理按鈕：優先級最高，先扣掉它的高度，卡片用剩下的空間
      final voiceH = voiceEnabled
          ? math.min(VoiceAssistantButton.height,
              math.max(0.0, box.maxHeight - topPad)) : 0.0;
      // 卡片：內容高度（字級依此）＝ 寬度的 0.42 × 0.624 × 1.2（上限約 113），卡片實際高度 × cardBoxTrim；
      // 剩餘高度不夠時再一起縮（短螢幕不溢出）
      final fixed =
          topPad +
          (voiceH > 0 ? voiceH + gap : 0) +
          8;
      final cardH = math.max(
        0.0,
        math.min(
          math.min(cardMaxH, (w - 2 * pad) * .42 * cardHeightScale) * cardHeightZoom,
          (box.maxHeight - fixed) / cardBoxTrim,
        ),
      );
      // 「無卡片」：卡片與兩側方向燈不顯示
      final showCard = !debugMode && modern && !state.hideHudCard && cardH >= cardMinH;
      final cardBoxH = cardH * cardBoxTrim;

      final used =
          topPad +
          (voiceH > 0 ? voiceH + gap : 0) +
          (showCard ? cardBoxH : 0);
      // 下方剩餘高度（上方間距 8，底部留 2）
      final rest = math.max(0.0, box.maxHeight - used - 10);
      // 專業除錯模式：裝置狀態區塊（固定高度）在上、除錯區塊拿其餘；空間不夠時只留除錯區塊
      final needForDebug = showDebugBlock ? 8 + debugMinH : 0.0;
      final devH = debugMode && showDevice && rest >= DeviceStatusBars.height + needForDebug
          ? DeviceStatusBars.height : 0.0;
      final debugRest = rest - (devH > 0 ? devH + 8 : 0.0);
      final debugH = debugMode && showDebugBlock && debugRest >= debugMinH ? debugRest : 0.0;
      final column = Padding(
        padding: const EdgeInsets.fromLTRB(pad, topPad, pad, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            // 上方徽章列（ENGAGED / 資料中斷 / EXPERIMENTAL / opview）已移除，空間給下方；
            // 連線狀態仍由卡片顏色與卡片內 LIVE TELEMETRY / TELEMETRY STALE 表示
            if (showCard)
              SizedBox(
                key: const ValueKey('card'),
                height: cardBoxH,
                child: _cardWithBlinkers(cardH, cardBoxH, w - 2 * pad),
              ),
            // AI 語音助理按鈕：儀表卡片正下方（自己監聽狀態，不受儀表節流影響）
            if (voiceH > 0) ...[
              if (showCard) const SizedBox(height: gap),
              SizedBox(key: const ValueKey('voice'), height: voiceH, child: const VoiceAssistantButton()),
            ],
            // 專業除錯模式：裝置狀態（CPU 溫度 / RAM / 風扇 / 磁碟剩餘）
            if (devH > 0) ...[
              const SizedBox(height: 8),
              SizedBox(key: const ValueKey('device'), height: devH, child: DeviceStatusBars(link: DebugLink.instance)),
            ],
            // 專業除錯模式：除錯區塊（自己監聽 DebugLink，不受儀表節流影響）
            if (debugH > 0) ...[
              const SizedBox(height: 8),
              SizedBox(key: const ValueKey('debug'), height: debugH, child: DebugPanel(link: DebugLink.instance)),
            ],
          ],
        ),
      );

      return ClipRect(
        child: Stack(
          fit: StackFit.expand,
          children: [
            // 內容高度已依可用空間計算；萬一系統字型過大，裁掉而不是丟 overflow
            SingleChildScrollView(
              physics: const NeverScrollableScrollPhysics(),
              child: column,
            ),
          ],
        ),
      );
    },
  );

  /// 儀表卡片置中、寬度為原本的 90%；兩側固定留方向燈欄位（不亮時空白，卡片不會跳動），
  /// 與橫向 DashboardHud 相同位置邏輯。卡片縮窄後多出的寬度給方向燈箭頭（上限 卡片高 × 0.42）。
  Widget _cardWithBlinkers(double cardH, double boxH, double rowW) {
    // 卡片寬度用放大前的高度計算（v20：高度提高、寬度不變）
    final baseSlot = math.min(cardH / cardHeightZoom * .42, rowW * .12);
    final cardW = math.min(rowW, (rowW - 2 * baseSlot) * cardWidthScale);
    // 方向燈箭頭大小維持原本（依內容高度），卡片變矮後仍放得下（0.42 × 113 ≈ 47 < 90）
    final slot = math.min(math.min(cardH * .42, boxH), (rowW - cardW) / 2);
    Widget side(bool left) => SizedBox(
      width: slot,
      child: Center(
        child: !stale && (left ? state.leftBlinker : state.rightBlinker)
            ? BlinkerArrow(left: left, size: slot)
            : null,
      ),
    );
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        side(true),
        SizedBox(
          width: cardW,
          child: DashboardCard(
            state: state,
            stale: stale,
            contentHeight: cardH, // 字級依原本高度，卡片本身較矮
          ),
        ),
        side(false),
      ],
    );
  }
}
