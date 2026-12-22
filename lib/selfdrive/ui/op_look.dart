// 共用外觀（2026-12-13）：主畫面、顯示設定、opview 行車畫面的外框 / 面板 / 按鈕用同一套顏色與字型
//   OpLook：依介面配色算出的顏色（原本是主畫面的 _HomeLook）
//   OpBackground：近黑 → 帶配色的漸層底 + 底部柔光
//   OpPanel：毛玻璃面板（上緣較亮的漸層邊框 + 漸層底）
//   OpTile：圓角方塊圖示（糖果色 = 四色實心、其他 = 深色描邊）
//   OpType：字型（拉丁字 / 數字用 Outfit，中文用系統字型）
// 警示色、行車狀態色、道路畫面本身不跟這裡（顏色有意義，不能被配色蓋掉）

import 'package:flutter/material.dart';
import 'package:opview/common/i18n.dart';
import 'package:opview/selfdrive/ui/ui_palette.dart';
import 'package:opview/selfdrive/ui/home/home_hero_image.dart';

/// 介面樣式（2026-12-13，主畫面「版面設定」切換，存在 viewer_ui_style）
///   質感樣式（quality，預設）：設計稿版面（夜間道路主視覺、毛玻璃面板、Outfit 字型）
///   簡約樣式（simple）：newset 分支的版面（主畫面方塊按鈕、原本的設定頁與行車畫面按鈕）
/// 配色兩種樣式共用。切換時 UiPalette.version +1：app.dart 重建整個畫面、儀表面板快取重畫。
enum OpStyle {
  quality('quality', '質感樣式', 'Premium style', '質感', 'Premium', '夜間道路主視覺、毛玻璃面板', 'Night road artwork, frosted glass panels'),
  simple('simple', '簡約樣式', 'Simple style', '簡約', 'Simple', '方塊按鈕、純色底（舊版面）', 'Tile buttons, solid background (previous layout)');

  final String id;
  final String _labelZh, _labelEn, _shortZh, _shortEn, _descZh, _descEn;
  String get label => tr(_labelZh, _labelEn);
  /// 版面設定樣式卡上顯示的名稱（只放兩個字，系統字體放大也不會被截成「質感…」）
  String get short => tr(_shortZh, _shortEn);
  /// 說明（收在版面設定右上角的說明按鈕裡）
  String get desc => tr(_descZh, _descEn);
  const OpStyle(this.id, this._labelZh, this._labelEn, this._shortZh, this._shortEn, this._descZh, this._descEn);

  static OpStyle current = OpStyle.quality;
  /// 目前是不是簡約樣式（各畫面依此選版面）
  static bool get isSimple => current == OpStyle.simple;

  static OpStyle byId(String? id) =>
      OpStyle.values.firstWhere((s) => s.id == id, orElse: () => OpStyle.quality);

  static void apply(String? id) {
    final s = byId(id);
    if (s == current) return;
    current = s;
    UiPalette.version++;
  }
}

/// 字型：opview 標誌、英文、數字用 Outfit（幾何無襯線，隨 App 附帶）；中文沒有的字自動用系統中文字型
class OpType {
  static const latin = 'Outfit';
  /// 中英混排的一般文字：拉丁字走 Outfit、中文走系統字型
  static TextStyle mixed({double size = 14, FontWeight weight = FontWeight.w400, Color color = Colors.white,
      double spacing = .6, double? height}) => TextStyle(fontFamily: latin, fontSize: size, fontWeight: weight,
      color: color, letterSpacing: spacing, height: height);
}

/// 主畫面配色（設計稿兩版：粉紫 = 糖果色、金色 = 香檳金）
///   糖果色：直接用粉紫稿取的色碼（標誌漸層字、四色實心圖示方塊、粉紫道路圖）
///   香檳金：直接用金色稿取的色碼
///   其他配色：照香檳金稿的明暗關係，由該配色的主色 / 深色底推算（深色描邊圖示方塊、金色道路圖染主色）
class OpLook {
  final Color bgTop, bgMid, bgGlow;
  final Color panelTop, panelBottom, panelBorderTop, panelBorder, divider;
  /// 主按鈕漸層（左 → 右）
  final List<Color> button;
  final Color buttonBorder, buttonGlow;
  /// 標誌漸層字；null = 白字
  final List<Color>? logoGradient;
  final Color logoDot, statusDot;
  /// 多彩：每列一組實心漸層（白色圖示）；null = 深色描邊方塊
  final List<List<Color>>? tileFills;
  final Color tileTop, tileBottom, tileBorder, tileIcon;
  /// 道路圖（assets/home/）
  final String heroAsset;
  /// 道路圖染色（ColorFilter.matrix，見 home_page.dart）；null = 原圖
  final Color? heroTint;
  /// 介面配色膠囊：true = 色點，false = 調色盤圖示
  final bool multi;
  final Color pillFill, pillBorder, pillIcon, pillGlow;

  const OpLook({
    required this.bgTop, required this.bgMid, required this.bgGlow,
    required this.panelTop, required this.panelBottom, required this.panelBorderTop,
    required this.panelBorder, required this.divider,
    required this.button, required this.buttonBorder, required this.buttonGlow,
    required this.logoGradient, required this.logoDot, required this.statusDot,
    required this.tileFills, required this.tileTop, required this.tileBottom,
    required this.tileBorder, required this.tileIcon,
    required this.heroAsset, required this.heroTint, required this.multi,
    required this.pillFill, required this.pillBorder, required this.pillIcon, required this.pillGlow,
  });

  static OpLook of(OpPalette p) {
    if (p.id == 'candy') {
      return OpLook(
        bgTop: const Color(0xFF11010B), bgMid: const Color(0xFF2E0B24), bgGlow: const Color(0xFF6A2C45),
        panelTop: const Color(0xFF4C2351), panelBottom: const Color(0xFF3A1A3D),
        panelBorderTop: const Color(0xFF94669B), panelBorder: const Color(0xFF5E3768),
        divider: const Color(0x2EFFFFFF),
        button: const [Color(0xFFB23C68), Color(0xFFE7779F), Color(0xFFFEA8CC)],
        buttonBorder: const Color(0xFFFFB8D4), buttonGlow: const Color(0xFFFF5FA2),
        logoGradient: const [Color(0xFFF5A2C5), Color(0xFFF8C5B0), Color(0xFFB88AEC),
            Color(0xFFC0F9DC), Color(0xFFFDF9A8)],
        logoDot: const Color(0xFFF963C3), statusDot: const Color(0xFFFD6EB5),
        tileFills: const [
          [Color(0xFFC995D2), Color(0xFF7E5FA0)], // 車型：紫
          [Color(0xFFA8D0AA), Color(0xFF5E9E72)], // 尋找愛車：綠
          [Color(0xFFA0CEEC), Color(0xFF5B93CC)], // 顯示設定：藍
          [Color(0xFFF2DFB8), Color(0xFFD6AE6E)], // 裝置設定：金
        ],
        tileTop: const Color(0xFF5A2E60), tileBottom: const Color(0xFF3A1A3D),
        tileBorder: const Color(0xFF94669B), tileIcon: Colors.white,
        heroAsset: homeHeroPinkAsset, heroTint: null, multi: true,
        pillFill: const Color(0xB33A1338), pillBorder: const Color(0xB3B07BB0),
        pillIcon: const Color(0xFFFFB3D1), pillGlow: const Color(0x40FF5FA2),
      );
    }
    if (p.id == 'gold') {
      // 香檳金：直接用金色稿取的色碼（暖棕面板、棕色描邊圖示方塊、金色道路圖）
      return OpLook(
        bgTop: const Color(0xFF080303), bgMid: const Color(0xFF22140C), bgGlow: const Color(0xFF4B361D),
        panelTop: const Color(0xFF3D2C20), panelBottom: const Color(0xFF2B1D15),
        panelBorderTop: const Color(0xFF8A6C52), panelBorder: const Color(0xFF4A3222),
        divider: const Color(0x33E8C9A0),
        button: const [Color(0xFFAA7740), Color(0xFFDCB67A), Color(0xFFF7E1B1)],
        buttonBorder: const Color(0xFFF0D3A0), buttonGlow: const Color(0xFFE0A960),
        logoGradient: null, logoDot: const Color(0xFFEDCC9C), statusDot: const Color(0xFFFBDAAA),
        tileFills: null,
        tileTop: const Color(0xFF6E4E30), tileBottom: const Color(0xFF3E2814),
        tileBorder: const Color(0xFF8E6A45), tileIcon: const Color(0xFFF2E2C8),
        heroAsset: homeHeroGoldAsset, heroTint: null, multi: false,
        pillFill: const Color(0xCC1A100A), pillBorder: const Color(0xFF7A5C40),
        pillIcon: const Color(0xFFF2DDB8), pillGlow: const Color(0x40E0A960),
      );
    }
    final a = p.accent, card = p.card;
    Color mix(Color x, Color y, double t) => Color.lerp(x, y, t)!;
    return OpLook(
      bgTop: mix(Colors.black, card, .5), bgMid: mix(card, a, .06), bgGlow: mix(card, a, .22),
      panelTop: mix(card, a, .16), panelBottom: mix(card, a, .09),
      panelBorderTop: mix(card, a, .42), panelBorder: mix(card, a, .2),
      divider: a.withValues(alpha: .16),
      button: [mix(p.home, Colors.black, .25), mix(p.home, a, .5), mix(a, Colors.white, .45)],
      buttonBorder: mix(a, Colors.white, .3), buttonGlow: a,
      logoGradient: null, logoDot: a, statusDot: mix(a, Colors.white, .25),
      tileFills: null,
      tileTop: mix(card, a, .32), tileBottom: mix(card, a, .12),
      tileBorder: mix(card, a, .5), tileIcon: mix(a, Colors.white, .6),
      // 櫻花粉用粉紫圖（不染色）；其他配色用金色圖染主色
      heroAsset: p.id == 'pink' ? homeHeroPinkAsset : homeHeroGoldAsset,
      heroTint: p.id == 'pink' ? null : a,
      multi: p.multiColors != null,
      pillFill: mix(Colors.black, card, .8).withValues(alpha: .75),
      pillBorder: mix(card, a, .45), pillIcon: mix(a, Colors.white, .5),
      pillGlow: a.withValues(alpha: .18),
    );
  }
}

/// 頁面底：近黑 → 帶配色的漸層，最下方中央一圈柔光（主畫面同款）
class OpBackground extends StatelessWidget {
  final Widget child;
  final OpLook? look;
  const OpBackground({super.key, required this.child, this.look});
  @override
  Widget build(BuildContext context) {
    final l = look ?? OpLook.of(UiPalette.current);
    return DecoratedBox(
      decoration: BoxDecoration(gradient: LinearGradient(
        begin: Alignment.topCenter, end: Alignment.bottomCenter,
        colors: [l.bgTop, l.bgTop, l.bgMid], stops: const [0, .35, 1])),
      child: DecoratedBox(
        decoration: BoxDecoration(gradient: RadialGradient(
          center: const Alignment(0, 1.25), radius: .9,
          colors: [l.bgGlow, l.bgGlow.withValues(alpha: 0)])),
        child: child),
    );
  }
}

/// 毛玻璃面板：外層畫上緣較亮的漸層邊框，內層畫面板底；[opacity] < 1 = 疊在畫面上時半透明
class OpPanel extends StatelessWidget {
  final Widget child;
  final double radius;
  final double opacity;
  final bool glow;
  final OpLook? look;
  const OpPanel({super.key, required this.child, this.radius = 16, this.opacity = 1, this.glow = true, this.look});
  @override
  Widget build(BuildContext context) {
    final l = look ?? OpLook.of(UiPalette.current);
    Color a(Color c) => c.withValues(alpha: c.a * opacity);
    return Container(
      padding: const EdgeInsets.all(1.2),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter,
            colors: [l.panelBorderTop, l.panelBorder, l.panelBorder, l.panelBorderTop.withValues(alpha: .7)],
            stops: const [0, .25, .85, 1]),
        boxShadow: glow ? [
          BoxShadow(color: Colors.black.withValues(alpha: .3), blurRadius: 24, offset: const Offset(0, 4)),
          BoxShadow(color: l.buttonGlow.withValues(alpha: .12), blurRadius: 30),
        ] : null,
      ),
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(radius - 1.2),
          gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight,
              colors: [a(l.panelTop), a(l.panelBottom)]),
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(color: Colors.transparent, child: child),
      ),
    );
  }
}

/// 圓角方塊圖示：糖果色 = 第 [index] 組實心漸層＋白色圖示；其他配色 = 深色描邊方塊＋淺色圖示。
/// [accent] 指定時（例如駕駛輔助的警示琥珀色）一律用該顏色描邊與圖示
class OpTile extends StatelessWidget {
  final IconData icon;
  final int index;
  final double size;
  final Color? accent;
  final OpLook? look;
  const OpTile({super.key, required this.icon, this.index = 0, this.size = 40, this.accent, this.look});
  @override
  Widget build(BuildContext context) {
    final l = look ?? OpLook.of(UiPalette.current);
    final fills = accent == null ? l.tileFills : null;
    final filled = fills != null;
    final fill = filled ? fills[index % fills.length] : null;
    return Container(
      width: size, height: size,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(size / 4),
        gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight,
            colors: fill ?? (accent != null
                ? [Color.lerp(l.tileTop, accent, .18)!, l.tileBottom]
                : [l.tileTop, l.tileBottom])),
        border: Border.all(color: filled ? Colors.white.withValues(alpha: .28)
            : (accent?.withValues(alpha: .7) ?? l.tileBorder), width: 1),
        boxShadow: [BoxShadow(color: (fill?.last ?? Colors.black).withValues(alpha: .35),
            blurRadius: 10, offset: const Offset(0, 3))],
      ),
      child: Icon(icon, size: size * .55, color: filled ? Colors.white : (accent ?? l.tileIcon)),
    );
  }
}

/// 面板內的分隔線（左右內縮）
class OpDivider extends StatelessWidget {
  final double inset;
  final OpLook? look;
  const OpDivider({super.key, this.inset = 16, this.look});
  @override
  Widget build(BuildContext context) => Padding(
      padding: EdgeInsets.symmetric(horizontal: inset),
      child: Container(height: 1, color: (look ?? OpLook.of(UiPalette.current)).divider));
}
