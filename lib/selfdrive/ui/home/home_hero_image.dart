// 主畫面夜間道路主視覺素材（2026-12-13 依設計稿重做）
//
// 兩張圖取自設計稿（粉紫版、香檳金版）的道路段落，標題與狀態文字已修補去除。
// 2026-12-13 畫質改善：原本 base64 內嵌、二次壓縮（各約 27 KB）細節被抹掉；
// 改為從設計稿原圖重新處理（去壓縮色塊 → 放大 1.5 倍 → 銳化），WebP 品質 90（各約 85 KB），
// 放在 assets/home/，1440p 等高解析度手機也不會被放大糊掉。
//   ・粉紫圖：糖果色、櫻花粉直接使用（不染色）
//   ・金色圖：香檳金直接使用；其他配色以介面主色染色（op_look.dart 的 OpLook）

const homeHeroPinkAsset = 'assets/home/hero_pink.webp';
const homeHeroGoldAsset = 'assets/home/hero_gold.webp';

/// 主視覺原始比例（寬 / 高）
const homeHeroAspect = 1632 / 1342;
