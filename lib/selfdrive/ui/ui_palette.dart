// 介面配色（2026-11-16）
//
// 顯示設定 →「畫面」→「介面配色」選擇，存在 viewer_palette。
// 只換「opview 自己的介面色」：主色（數字、圖示、LIVE、標題、前車鎖定框、行駛路徑）與深色底（側欄、卡片、面板）。
// 有意義的警示 / 狀態色一律不跟著換：
//   警示列（紅 / 黃 / 藍）、方向燈、盲點、近距離警示、
//   紅綠燈 / 起步提示、實驗模式琥珀色、openpilot 啟用邊框（綠 / 灰 / 藍）、彩虹模式、實驗模式路徑。
//
// 「青綠（預設）」的每個值都等於改版前寫死的色碼，選預設時畫面與改版前完全相同。
//
// 使用方式：UiPalette.current.accent 等。切換後 UiPalette.version 會 +1：
//   app.dart 重建 MaterialApp（主題主色）；ThrottledHud 看到 version 改變就重畫快取的面板。

import 'package:opview/common/i18n.dart';
import 'package:flutter/material.dart';

class OpPalette {
  final String id;
  final String nameZh, nameEn;
  String get name => tr(nameZh, nameEn);
  /// 主色：車速 / MAX、LIVE、側欄圖示、ENGAGED、前車鎖定框
  final Color accent;
  /// 主畫面主色（標題、車型、按鈕圖示；預設比 accent 稍深）
  final Color home;
  /// 不透明深色底：側欄、操作列、主畫面卡片
  final Color card;
  /// 按鈕底：側欄 / 操作列按鈕、全螢幕退出鈕
  final Color raised;
  /// 半透明面板的底色（RGB；透明度由使用處決定）：徽章、連線資訊、標籤底
  final Color panel;
  /// 儀表卡片 / 車輛資訊共用面板底
  final Color panelFill;
  /// 共用面板邊框
  final Color panelBorder;
  /// 行駛路徑色（2026-11-17 起預測線改用 openpilot 原版顏色，此欄位保留但不再用於畫面）
  final Color path;
  /// 車速錶背景弧
  final Color gaugeTrack;
  /// 多彩配色（可選）：側欄 / 操作列 / 主畫面按鈕圖示依序輪流用這些顏色；null = 全部用主色
  final List<Color>? multiColors;
  /// 多彩路徑（可選，3 色：近 → 中 → 遠）；null = 單色 [path]
  final List<Color>? pathColors;
  /// 主畫面背景（可選）；null = 純黑（與改版前相同）
  final Color? homeBg;

  const OpPalette({
    required this.id,
    required this.nameZh,
    required this.nameEn,
    required this.accent,
    required this.home,
    required this.card,
    required this.raised,
    required this.panel,
    required this.panelFill,
    required this.panelBorder,
    required this.path,
    required this.gaugeTrack,
    this.multiColors,
    this.pathColors,
    this.homeBg,
  });

  /// 主畫面第 i 張卡片 / 按鈕的底色：多彩配色用該顏色淡淡染在 [card] 上（約 30%），單色配色 = [card]
  Color homeTile(int i) {
    final m = multi(i);
    return m == null ? card : Color.alphaBlend(m.withAlpha(0x4C), card);
  }

  /// 第 i 顆按鈕的圖示色（多彩配色輪流；單色配色回傳 null，呼叫端用主色）
  Color? multi(int i) {
    final m = multiColors;
    return m == null || m.isEmpty ? null : m[i % m.length];
  }

  /// 預覽用的色點（多彩配色顯示全部，單色只有主色）
  List<Color> get swatch => multiColors ?? [accent];

  /// 行駛路徑漸層：透明度由近到遠線性遞減，近 50%（0x80）→ 中 23%（0x3B，位置 0.6，線性）→ 遠 5%（0x0D）
  /// （目前預測線改照 dp / openpilot 原版顏色與透明度，見 model_renderer.dart；此漸層保留給測試與預覽）
  static const pathNearAlpha = 0x80, pathMidAlpha = 0x3B, pathFarAlpha = 0x0D;
  List<Color> get pathGradient {
    final c = pathColors;
    return c == null || c.length < 3
        ? [path.withAlpha(pathNearAlpha), path.withAlpha(pathMidAlpha), path.withAlpha(pathFarAlpha)]
        : [c[0].withAlpha(pathNearAlpha), c[1].withAlpha(pathMidAlpha), c[2].withAlpha(pathFarAlpha)];
  }

  /// 面板內分隔線
  Color get divider => panelBorder.withAlpha(0x24);
}

const opPalettes = <OpPalette>[
  // 改版前的配色（色碼與原本寫死的值相同）
  OpPalette(id: 'teal', nameZh: '青綠（預設）', nameEn: 'Teal (default)',
    accent: Color(0xFF61E3D4), home: Color(0xFF48D1CC),
    card: Color(0xFF0D151B), raised: Color(0xFF182127), panel: Color(0xFF10191D),
    panelFill: Color(0xDC0D171C), panelBorder: Color(0x335DE3D4),
    path: Color(0xFF2CD4C3), gaugeTrack: Color(0xFF35484D)),
  OpPalette(id: 'blue', nameZh: '海洋藍', nameEn: 'Ocean blue',
    accent: Color(0xFF6CB8FF), home: Color(0xFF4FA3F0),
    card: Color(0xFF0C1420), raised: Color(0xFF172231), panel: Color(0xFF0F1A28),
    panelFill: Color(0xDC0C1724), panelBorder: Color(0x336CB8FF),
    path: Color(0xFF3D9BF0), gaugeTrack: Color(0xFF2E4258)),
  OpPalette(id: 'purple', nameZh: '星空紫', nameEn: 'Starry purple',
    accent: Color(0xFFB79CFF), home: Color(0xFFA487F5),
    card: Color(0xFF120F1D), raised: Color(0xFF1F1A2E), panel: Color(0xFF161226),
    panelFill: Color(0xDC130F22), panelBorder: Color(0x33B79CFF),
    path: Color(0xFF9A7CF0), gaugeTrack: Color(0xFF3F3657)),
  OpPalette(id: 'pink', nameZh: '櫻花粉', nameEn: 'Cherry pink',
    accent: Color(0xFFFF9EC4), home: Color(0xFFF582B0),
    card: Color(0xFF1A0F15), raised: Color(0xFF2A1A22), panel: Color(0xFF21131A),
    panelFill: Color(0xDC1B1016), panelBorder: Color(0x33FF9EC4),
    path: Color(0xFFF07AAB), gaugeTrack: Color(0xFF553846)),
  OpPalette(id: 'gold', nameZh: '香檳金', nameEn: 'Champagne gold',
    accent: Color(0xFFF2CC7A), home: Color(0xFFE3B85E),
    card: Color(0xFF17130B), raised: Color(0xFF262016), panel: Color(0xFF1D180E),
    panelFill: Color(0xDC18140C), panelBorder: Color(0x33F2CC7A),
    path: Color(0xFFE0B456), gaugeTrack: Color(0xFF524630)),
  OpPalette(id: 'silver', nameZh: '極簡銀', nameEn: 'Minimal silver',
    accent: Color(0xFFDCE3E8), home: Color(0xFFC5CED4),
    card: Color(0xFF111416), raised: Color(0xFF1E2226), panel: Color(0xFF16191C),
    panelFill: Color(0xDC121517), panelBorder: Color(0x33DCE3E8),
    path: Color(0xFFB8C4CC), gaugeTrack: Color(0xFF3E454B)),
  // 純黑底 + 白色主色：無彩度、對比最高（極簡銀是帶藍灰的深灰底）
  OpPalette(id: 'black', nameZh: '簡約黑', nameEn: 'Plain black',
    accent: Color(0xFFFFFFFF), home: Color(0xFFF2F2F2),
    card: Color(0xFF000000), raised: Color(0xFF161616), panel: Color(0xFF0A0A0A),
    panelFill: Color(0xDC000000), panelBorder: Color(0x40FFFFFF),
    path: Color(0xFFBDBDBD), gaugeTrack: Color(0xFF333333)),
  // 多彩糖果色（參考 jelly bean 配色：橘 / 桃紅 / 粉紅 / 奶油 / 薰衣草，調亮以適合黑底）：
  // 主色桃紅；側欄 / 操作列 / 主畫面按鈕圖示輪流用五種糖果色；路徑桃紅 → 薰衣草 → 橘漸層；深梅紫底、薰衣草邊框
  // 主畫面另外加淡（homeBg、homeTile 染色）讓整頁更繽紛；行車畫面維持深底，避免夜間刺眼
  OpPalette(id: 'candy', nameZh: '糖果色', nameEn: 'Candy',
    accent: Color(0xFFFF7AB8), home: Color(0xFFFFB23F),
    card: Color(0xFF1C1222), raised: Color(0xFF2C1C33), panel: Color(0xFF22152A),
    panelFill: Color(0xDC1D1224), panelBorder: Color(0x44C9B2F0),
    path: Color(0xFFFF7AB8), gaugeTrack: Color(0xFF4A3550),
    // 2026-12-13 依主畫面設計稿：粉 / 珊瑚 / 薰衣草 / 青 / 鵝黃
    multiColors: [Color(0xFFFA7AC3), Color(0xFFF37181), Color(0xFFB491FA), Color(0xFF90E8EC), Color(0xFFFAF28C)],
    pathColors: [Color(0xFFFF7AB8), Color(0xFFC9B2F0), Color(0xFFFFB23F)],
    // 主畫面：較淡的梅紫底，卡片 / 按鈕各染一種糖果色，標題每個字母不同顏色
    homeBg: Color(0xFF2A1D33)),
];

OpPalette opPaletteById(String? id) =>
    opPalettes.firstWhere((p) => p.id == id, orElse: () => opPalettes.first);

/// 目前使用中的配色（全 App 共用）
class UiPalette {
  UiPalette._();
  static OpPalette current = opPalettes.first;
  /// 每次切換 +1；快取畫面（ThrottledHud）與 app.dart 用來判斷要不要重畫
  static int version = 0;

  static void apply(String? id) {
    final p = opPaletteById(id);
    if (identical(p, current)) return;
    current = p;
    version++;
  }
}
