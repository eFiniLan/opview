// 版面設定（主畫面「版面設定」按鈕開啟；2026-12-13 由「介面配色」改名）
//   樣式：質感 / 簡約（ViewerSettings.setUiStyle → viewer_ui_style，見 op_look.dart OpStyle）
//   配色：點色塊立即套用並記住（ViewerSettings.setPalette → viewer_palette），兩種樣式共用
//   說明：標題列最右側「？」按鈕（showHelpDialog），視窗內不直接放說明文字
//
// 會換 / 不會換的範圍見 lib/selfdrive/ui/ui_palette.dart。

import 'package:flutter/material.dart';
import 'package:opview/selfdrive/ui/ui_palette.dart';
import 'package:opview/services/viewer_settings.dart';
import 'package:opview/selfdrive/ui/settings/help_text.dart';
import 'package:opview/selfdrive/ui/op_look.dart';
import 'package:opview/common/i18n.dart';

String get paletteHelp => tr('樣式和配色點一下立即套用並記住，兩種樣式共用同一個配色。\n\n'
    '【樣式】\n'
    '・質感：夜間道路主視覺、毛玻璃面板\n'
    '・簡約：方塊按鈕、純色底（舊版面）\n\n'
    '【配色】\n'
    '・選擇 opview 介面的主色與深色底\n\n'
    '【會跟著換】\n'
    '・車速 / MAX 數字、LIVE、側欄與操作列、按鈕\n'
    '・儀表卡片的底色與邊框\n'
    '・前車鎖定框（20 公尺內固定亮紅色）\n'
    '・主畫面、設定頁的標題與開關\n\n'
    '【不會換（顏色本身有意義）】\n'
    '・警示列、方向燈、盲點、近距離警示\n'
    '・紅綠燈與起步提示\n'
    '・行駛預測線（與 openpilot 原版相同）、彩虹模式\n'
    '・E2E 模式琥珀色、openpilot 啟用狀態邊框\n\n'
    '【注意】\n'
    '・「青綠（預設）」與改版前的配色相同\n'
    '・橫向 HUD 的錶面用各自的配色，只有前車 L1 標記跟著主色', 'Tap a style or color to apply it right away. Both styles share the same colors.\n\n'
        '【Styles】\n'
        '・Premium: night road artwork, frosted glass panels\n'
        '・Simple: tile buttons, solid background (previous layout)\n\n'
        '【Colors】\n'
        '・Sets the main color and dark background of opview\n\n'
        '【What changes】\n'
        '・Speed / MAX numbers, LIVE, side rail and control bar, buttons\n'
        '・Background and border of the dashboard card\n'
        '・Lead car lock box (always bright red within 20 m)\n'
        '・Titles and switches on the home and settings screens\n\n'
        '【What stays (the color has a meaning)】\n'
        '・Alert bar, turn signals, blind spot, proximity alert\n'
        '・Traffic light and departure icons\n'
        '・Driving path (same as stock openpilot), rainbow mode\n'
        '・E2E mode amber, openpilot engagement border\n\n'
        '【Notes】\n'
        '・"Teal (default)" is the original color set\n'
        '・Landscape HUD dials use their own colors; only the L1 lead mark follows the main color');

Future<void> showLayoutPicker(BuildContext context, ViewerSettings settings) async {
  final scroll = ScrollController();
  await showDialog<void>(
  context: context,
  builder: (ctx) => ListenableBuilder(
    listenable: settings,
    builder: (ctx, _) {
      // 留白隨字體大小逐步縮緊（2026-12-14）：字體 1.0 維持原本寬鬆的留白；字體越大、空間越不夠才越緊，
      // 到 1.6 倍以上用最緊的留白，確保 8 個配色（含最後的糖果色）都放得下。
      // 真的放不下時內容可捲動，右側顯示捲軸提示還有內容。
      final t = ((MediaQuery.textScalerOf(ctx).scale(14) / 14 - 1.0) / 0.6).clamp(0.0, 1.0);
      double l(double loose, double tight) => loose + (tight - loose) * t;
      return AlertDialog(
      insetPadding: EdgeInsets.symmetric(horizontal: l(40, 24), vertical: l(24, 12)),
      // 標題列：圖示＋「版面設定」靠左，說明按鈕放最右側（說明文字收進去，不佔視窗版面）
      titlePadding: EdgeInsets.fromLTRB(l(24, 20), l(16, 8), l(12, 8), 0),
      contentPadding: EdgeInsets.fromLTRB(l(24, 20), l(16, 4), l(24, 20), l(24, 0)),
      actionsPadding: EdgeInsets.fromLTRB(l(24, 12), 0, l(24, 12), l(24, 4)),
      title: Row(children: [
        const Icon(Icons.dashboard_customize_outlined),
        const SizedBox(width: 8),
        Expanded(child: Text(tr('版面設定', 'Layout'))),
        IconButton(tooltip: tr('版面設定說明', 'About layouts'), icon: const Icon(Icons.help_outline),
            onPressed: () => showHelpDialog(ctx, tr('版面設定', 'Layout'), paletteHelp)),
      ]),
      content: SizedBox(width: 420, child: Scrollbar(controller: scroll, thumbVisibility: true,
        child: SingleChildScrollView(controller: scroll, padding: EdgeInsets.only(right: l(0, 8)), child: Column(
        mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          _pickerLabel(ctx, tr('樣式', 'Style')),
          // 兩種樣式並排同寬；點了立即切換整個 App（主畫面、顯示設定、行車畫面按鈕）
          Row(children: [
            for (final st in OpStyle.values) ...[
              if (st != OpStyle.values.first) const SizedBox(width: 8),
              Expanded(child: StyleChip(vPad: l(12, 10), style: st, selected: settings.uiStyle == st.id,
                  onTap: () => settings.setUiStyle(st.id))),
            ],
          ]),
          SizedBox(height: l(16, 12)),
          _pickerLabel(ctx, tr('配色', 'Colors')),
          // 每格同寬：直向手機（寬度 < 360）一欄、較寬時兩欄；名稱靠左、色點靠右，選取時只換顏色，排版不會跳動
          LayoutBuilder(builder: (ctx, box) {
            const gap = 8.0;
            final cols = box.maxWidth >= 360 ? 2 : 1;
            final w = ((box.maxWidth - gap * (cols - 1)) / cols).floorToDouble();
            return Wrap(spacing: gap, runSpacing: gap, children: [
              for (final p in opPalettes)
                SizedBox(width: w, child: PaletteChip(vPad: l(8, 6), palette: p, selected: settings.palette == p.id,
                  onTap: () => settings.setPalette(p.id))),
            ]);
          }),
        ])))),
      actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('完成', 'Done')))],
      );
    },
  ),
  );
  scroll.dispose();
}

Widget _pickerLabel(BuildContext context, String text) => Padding(
  padding: const EdgeInsets.only(bottom: 8),
  child: Text(text, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, letterSpacing: 1.5,
      color: Theme.of(context).colorScheme.primary)),
);

/// 樣式選項：圖示 + 兩字名稱（質感 / 簡約），選中加主色框與勾號（尺寸固定，選取時排版不跳動）。
/// 樣式說明收在標題列右側的說明按鈕裡，卡片上不放說明文字。
class StyleChip extends StatelessWidget {
  final OpStyle style;
  final bool selected;
  final VoidCallback onTap;
  /// 上下內距：字體 1.0 為 12，字體放大時版面設定會傳入較小的值
  final double vPad;
  const StyleChip({super.key, required this.style, required this.selected, required this.onTap, this.vPad = 12});

  @override
  Widget build(BuildContext context) {
    final p = UiPalette.current;
    return Semantics(
      selected: selected, button: true, label: tr('樣式：${style.short}', 'Style: ${style.short}'),
      child: Material(
        color: p.card,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: selected ? p.accent : p.accent.withAlpha(70), width: 2)),
        clipBehavior: Clip.antiAlias,
        child: InkWell(onTap: onTap, child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 12, vertical: vPad),
          child: Row(children: [
            Icon(style == OpStyle.quality ? Icons.auto_awesome_outlined : Icons.grid_view_rounded,
                size: 18, color: selected ? p.accent : Colors.white60),
            const SizedBox(width: 8),
            // 只有兩個字，不設省略號；字體放大時仍完整顯示
            Expanded(child: Text(style.short, softWrap: false,
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600,
                    color: selected ? p.accent : Colors.white70))),
            Visibility(visible: selected, maintainSize: true, maintainAnimation: true, maintainState: true,
              child: Icon(Icons.check_rounded, size: 16, color: p.accent)),
          ]))),
      ),
    );
  }
}

/// 配色色塊：用該配色的卡片底 + 主色圓點預覽，選中加主色框與勾號。
/// 選取 / 未選取尺寸完全相同（框線固定 2、字重固定、勾號位置永遠保留），避免排版跳動。
class PaletteChip extends StatelessWidget {
  final OpPalette palette;
  final bool selected;
  final VoidCallback onTap;
  /// 上下內距：字體 1.0 為 8，字體放大時版面設定會傳入較小的值
  final double vPad;
  const PaletteChip({super.key, required this.palette, required this.selected, required this.onTap, this.vPad = 8});

  @override
  Widget build(BuildContext context) => Semantics(
    selected: selected, button: true, label: tr('介面配色：${palette.name}', 'Colors: ${palette.name}'),
    child: Material(
      color: palette.card,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: selected ? palette.accent : palette.accent.withAlpha(70), width: 2)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(onTap: onTap, child: Padding(
        padding: EdgeInsets.symmetric(horizontal: 10, vertical: vPad),
        child: Row(children: [
          // 名稱在前（靠左對齊），色點與勾號在後（靠右），每格對齊整齊
          Expanded(child: Text(palette.name, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600,
                  color: selected ? palette.accent : Colors.white70))),
          const SizedBox(width: 6),
          // 色點：單色配色一顆主色；多彩配色（糖果色）把每種顏色都排出來
          for (var i = 0; i < palette.swatch.length; i++)
            Padding(padding: EdgeInsets.only(left: i == 0 ? 0 : 2),
              child: Container(width: palette.swatch.length > 1 ? 9 : 14, height: palette.swatch.length > 1 ? 9 : 14,
                decoration: BoxDecoration(color: palette.swatch[i], shape: BoxShape.circle))),
          const SizedBox(width: 4),
          // 勾號位置永遠保留，只切換顯示
          Visibility(visible: selected, maintainSize: true, maintainAnimation: true, maintainState: true,
            child: Icon(Icons.check_rounded, size: 16, color: palette.accent)),
        ]))),
    ),
  );
}
