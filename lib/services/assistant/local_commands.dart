// 簡單指令直接在手機判斷（不經 Gemini）：截圖、開始 / 停止錄影、錄影狀態。
// 好處：反應快（省一次網路來回）、不耗 Gemini 額度、沒網路 / 沒金鑰也能用。
// 句子比較長（可能夾帶其他要求，例如「截圖然後告訴我車速」）時交給 Gemini 判斷。

import 'package:opview/common/i18n.dart';
import 'local_commands_en.dart';

enum LocalAction { screenshot, startRecording, stopRecording, recordingStatus }

class LocalCommand {
  final LocalAction action;
  /// 錄影秒數（「錄 30 秒」）；null = 用設定的錄影上限
  final int? seconds;
  const LocalCommand(this.action, {this.seconds});
  @override
  bool operator ==(Object other) => other is LocalCommand && other.action == action && other.seconds == seconds;
  @override
  int get hashCode => Object.hash(action, seconds);
  @override
  String toString() => 'LocalCommand($action${seconds == null ? '' : ', $seconds s'})';
}

/// 超過這個字數（去掉空白標點後）且有 Gemini 可用時，交給 Gemini
const localCommandMaxChars = 12;

final _strip = RegExp(r'[\s，。！？、,.!?：:；;「」"“”…~～]');

String normalizeSpeech(String s) => s.replaceAll(_strip, '');

// 關鍵字（2026-11-24 擴充：台灣華語口語＋台語）。
// 台語：Google 語音辨識（zh-TW）是華語模型，台語會被轉成台語漢字或華語諧音（「落雨」「窒車」「佗位」「偌緊」「毋免」），
// 這裡把常見的寫法都列進來；整句純台語辨識率不穩定，台灣國語（華語夾台語詞）比較準。
// 注意：不要放單一個「拍」（「拍謝」= 不好意思）。
const _stopWords = [
  '停止錄', '結束錄', '停錄', '關掉錄', '關閉錄', '關錄影', '暫停錄', '不要錄', '不用錄', '別錄', '錄影停', '停止攝影', '結束攝影',
  '錄好了', '錄完了', '錄完', '錄夠了', '先不要錄',
  // 台語：免錄 / 毋免錄（不用錄）、莫錄（別錄）、錄好矣（錄好了）、錄煞（錄完）
  '免錄', '毋免錄', '母免錄', '莫錄', '錄好矣', '錄煞', '毋通錄',
];
const _stopExact = {'停止', '停', '結束', '停止錄影', '結束錄影', '停掉', '停下來', '關掉', '收工', '停落來', '煞'};
const _shotWords = [
  '截圖', '截個圖', '截一張', '截張', '截一下', '截畫面', '截屏', '擷圖', '擷取畫面', '擷取', '抓圖', '抓一張',
  '拍照', '拍一張', '拍張', '拍個照', '拍下來', '拍起來', '拍一下', '幫我拍', '照一張', '照相', '照下來', '存一張', '快照',
  // 台語：翕相（拍照；辨識常出現諧音「吸相」）
  '翕相', '翕一張', '翕起來', '翕落來', '吸相', '吸一張',
];
/// 明確要開始錄影（「可以開始錄影嗎」是要錄，不是問狀態）
const _startWords = ['開始錄', '幫我錄', '錄一下', '錄起來', '錄下來', '錄一段', '開錄', '開始攝影', '錄個'];
const _askWords = ['嗎', '有沒有', '是不是', '還在', '多久了', '錄了多久', '錄多久', '了沒', '沒有在錄', '有在錄',
  // 台語：句尾「無」（有咧錄無？）、「敢」（敢有咧錄？）
  '咧錄', '敢有', '錄無'];

/// [strict] = true：句子太長就回 null（交給 Gemini）；沒有 Gemini 可用時傳 false，盡量判斷
LocalCommand? parseLocalCommand(String text, {bool strict = true}) {
  if (!hasHan(text)) return parseLocalCommandEn(text, strict: strict);
  final t = normalizeSpeech(text);
  if (t.isEmpty) return null;
  if (strict && t.length > localCommandMaxChars) return null;
  final rec = t.contains('錄') || t.contains('攝影');
  if (rec && _askWords.any(t.contains) && !_startWords.any(t.contains)) {
    return const LocalCommand(LocalAction.recordingStatus);
  }
  if (_stopExact.contains(t) || _stopWords.any(t.contains)) return const LocalCommand(LocalAction.stopRecording);
  if (_shotWords.any(t.contains)) return const LocalCommand(LocalAction.screenshot);
  if (rec) return LocalCommand(LocalAction.startRecording, seconds: parseDurationSec(t));
  return null;
}

final _durRe = RegExp(r'([0-9]+|[零〇一二兩三四五六七八九十百半]+)(秒|分鐘|分)(半)?');

/// 「30秒」「三十秒」「兩分鐘」「一分半」「半分鐘」→ 秒數；沒有就 null
int? parseDurationSec(String text) {
  final m = _durRe.firstMatch(normalizeSpeech(text));
  if (m == null) return null;
  final numText = m.group(1)!;
  final unit = m.group(2)!;
  final half = m.group(3) != null;
  double? n;
  if (numText == '半') {
    n = 0.5;
  } else {
    n = int.tryParse(numText)?.toDouble() ?? parseChineseNumber(numText)?.toDouble();
  }
  if (n == null || n <= 0) return null;
  final sec = unit == '秒' ? n : n * 60 + (half ? 30 : 0);
  final r = sec.round();
  return r > 0 ? r : null;
}

const _digits = {'零': 0, '〇': 0, '一': 1, '二': 2, '兩': 2, '三': 3, '四': 4, '五': 5, '六': 6, '七': 7, '八': 8, '九': 9};

/// 中文數字（0–999）：「十」「二十五」「一百二十」「兩」
int? parseChineseNumber(String s) {
  if (s.isEmpty) return null;
  var total = 0, cur = 0;
  var any = false;
  for (final ch in s.split('')) {
    final d = _digits[ch];
    if (d != null) {
      cur = d;
      any = true;
    } else if (ch == '十') {
      total += (cur == 0 ? 1 : cur) * 10;
      cur = 0;
      any = true;
    } else if (ch == '百') {
      total += (cur == 0 ? 1 : cur) * 100;
      cur = 0;
      any = true;
    } else {
      return null;
    }
  }
  return any ? total + cur : null;
}

/// 查詢類問題的種類：沒有 Gemini（沒金鑰）或 Gemini 失敗（額度用完 / 沒網路）時，改用手機直接組一句回答
enum QueryIntent { weather, speed, road, time, poi }

const _weatherWords = [
  '天氣', '下雨', '會下雨', '降雨', '雨會停', '雨停', '出太陽', '太陽', '晴天', '陰天', '起霧', '大霧', '濃霧', '打雷', '雷雨',
  '氣溫', '溫度', '幾度', '帶傘', '雨傘', '冷不冷', '熱不熱', '會冷', '會熱', '颱風', '豪雨', '大雨',
  // 台語：落雨（下雨）、風颱（颱風）、好天 / 歹天（好 / 壞天氣）、寒（冷）
  '落雨', '風颱', '好天', '歹天', '天氣按怎', '會寒', '寒毋寒', '寒袂', '熱袂',
];
/// 前方路況（塞車、事故、施工）：opview 沒有路況資料，不在本機回答（交給 Gemini 說明；避免「哪裡塞車」被當成問道路）
const _trafficWords = [
  '路況', '塞車', '塞不塞', '有沒有塞', '會塞', '很塞', '好塞', '堵車', '壅塞', '回堵', '卡住', '卡不卡', '卡車陣',
  '車多不多', '車多嗎', '車很多', '順不順', '順嗎', '好不好走', '好走嗎', '走不走得動',
  '事故', '車禍', '擦撞', '追撞', '撞車', '施工', '修路', '封閉', '封路', '管制', '改道',
  '車流', '前面塞', '前方車速', '前面速度', '前面怎麼了', '前面發生什麼', '前面狀況', '前方狀況', '前面有什麼', '高速公路塞', '國道塞',
  // 台語：窒車（塞車）、車真濟（車很多）、好行 / 歹行（好走 / 難走）、出代誌（出事）、挵車（撞車）、頭前（前面）
  '窒車', '窒無', '真窒', '車真濟', '車濟', '好行', '歹行', '出代誌', '挵車', '頭前按怎', '頭前有代誌', '頭前窒',
];
const _speedWords = [
  '車速', '時速', '多快', '開多快', '跑多快', '現在多快', '速度', '前車', '跟車', '前面那台', '前面的車', '離前車', '跟前面',
  // 台語：偌緊（多快）、駛（開車）、頭前彼台（前面那台）
  '偌緊', '駛偌緊', '開偌緊', '頭前彼台', '頭前的車', '頭前車',
];
const _roadWords = [
  '哪條路', '哪一條路', '什麼路', '在哪', '哪裡', '路名', '位置', '這條路', '哪條高速', '哪個路段', '哪一段', '到哪',
  '什麼地方', '國道幾', '幾號國道', '哪條國道', '交流道', '哪個縣市', '哪個區', '哪一區',
  // 台語：佗位 / 佇佗（哪裡 / 在哪）、啥物 / 啥（什麼）、遮（這裡）
  '佗位', '佇佗', '啥物路', '啥路', '這是佗', '遮是佗', '行到佗',
];
/// 時間 / 日期（2026-11-24）。不收單獨的「時間」「今天」：「錄影時間」「今天天氣」不是問時間
const _timeWords = [
  '幾點', '幾分', '現在時間', '時間多少', '時間是', '報時', '點了',
  '幾號', '幾月幾', '星期幾', '禮拜幾', '週幾', '今天日期', '日期', '今天是',
  // 台語：幾點矣、這馬（現在）幾點、今仔日幾號、拜幾（禮拜幾）、初幾（農曆，回國曆）
  '幾點矣', '這馬幾點', '拜幾', '今仔日幾號', '今仔日是', '初幾',
];
const _timeDateWords = ['幾號', '幾月', '星期幾', '禮拜幾', '週幾', '拜幾', '日期', '今天是', '今仔日是', '初幾'];
const _timeClockWords = ['幾點', '幾分', '時間', '報時', '點了', '點矣'];

/// 本機報時（國台語問法都回華語）：「現在是晚上 6 點 32 分」「今天是 11 月 24 日，星期二」
/// 問日期就回日期；問「明天 / 明仔載 / 後天 / 昨天 / 昨昏」回那一天；同時問時間和日期兩個都講
String spokenTime(DateTime now, String text) {
  if (AppLang.isEn) return spokenTimeEn(now, text);
  final t = normalizeSpeech(text);
  final wantDate = _timeDateWords.any(t.contains);
  final wantClock = _timeClockWords.any(t.contains) || !wantDate;
  var dayOffset = 0, dayName = '今天';
  if (asksTomorrow(t)) {
    dayOffset = 1;
    dayName = '明天';
  } else if (['後天', '後日'].any(t.contains)) {
    dayOffset = 2;
    dayName = '後天';
  } else if (['昨天', '昨昏', '昨日'].any(t.contains)) {
    dayOffset = -1;
    dayName = '昨天';
  }
  const week = ['一', '二', '三', '四', '五', '六', '日'];
  final d = DateTime(now.year, now.month, now.day + dayOffset);
  final date = '$dayName是 ${d.month} 月 ${d.day} 日，星期${week[d.weekday - 1]}';
  if (!wantClock) return date;
  final h = now.hour, m = now.minute;
  final part = h < 5 ? '凌晨' : h < 12 ? '上午' : h == 12 ? '中午' : h < 18 ? '下午' : '晚上';
  final h12 = h % 12 == 0 ? 12 : h % 12;
  final clock = '現在是$part $h12 點${m == 0 ? '整' : ' $m 分'}';
  return wantDate ? '$clock，$date' : clock;
}

// ---- 附近地點（2026-11-25，方案 B：打開 Google 地圖搜尋，不用金鑰）----
// 依序比對，先比對到的種類勝出；品牌（麥當勞、7-11、中油…）直接用品牌名搜尋。
// 台語：Google 語音辨識（華語模型）會寫成台語漢字或諧音，常見寫法都列進來。
typedef PoiCategory = ({String label, String query, List<String> words});
const List<PoiCategory> _poiCategories = [
  // 廁所（2026-11-26 依使用者：非常重要，放第一個）：「加油站的廁所」「超商有廁所嗎」都是找廁所
  (label: '廁所', query: '廁所', words: [
    '廁所', '洗手間', '化妝室', '盥洗室', '衛生間', '公廁', '茅房', '茅坑', 'WC', 'wc', 'toilet', 'Toilet',
    '上廁所', '借廁所', '尿急', '內急', '急尿', '想尿尿', '要尿尿', '尿尿', '噓噓', '小便', '大便', '想上大號', '想上小號',
    '上大號', '上小號', '大號', '小號', '解手', '方便一下', '想拉', '拉肚子', '肚子痛', '憋不住', '忍不住了', '快忍不住', '撐不住',
    // 台語：便所（廁所）、放尿（尿尿）、放屎（大便）、欲放尿 / 欲放屎、屎緊 / 尿緊（急）、漏屎 / 落屎（拉肚子）、腹肚痛（肚子痛）
    '便所', '放尿', '欲放尿', '欲放屎', '放屎', '屎緊', '尿緊', '漏屎', '落屎', '腹肚痛', '擋袂牢', '擋袂住',
  ]),
  // 停車場：打開 Google 地圖搜尋
  (label: '停車場', query: '停車場', words: [
  '停車場', '停車位', '停車格', '車位', '哪裡停', '哪裡可以停', '可以停車', '找停車', '找車位', '停哪', '好停', '好不好停', '路邊停',
  // 台語：通停（可以停）、停佗（停哪）、欲停（要停）
  '通停', '停佗', '欲停', '停車的所在',
  ]),
  (label: '加油站', query: '加油站', words: [
    '加油站', '油站', '要加油', '去加油', '哪裡加油', '加個油', '加油的地方', '沒油', '快沒油', '油快沒', '缺油',
    // 台語：欲加油（要加油）、無油（沒油）、加油的所在（加油的地方）、油站
    '欲加油', '無油矣', '油欲無', '加油的所在', '佗位加油',
    // 2026-11-26 擴充：油種、油表警示、加油站別稱（不收單獨「加油」：常是打氣用語）
    '加汽油', '加柴油', '加滿', '加九五', '加九二', '加九八', '加95', '加92', '加98', '無鉛汽油', '柴油', '自助加油',
    '油燈', '油不夠', '加油機', '加油的', '找油', // 不收「油表 / 油量」：可能是問車上剩多少油
    // 台語：入油（加油）、欲入油、油欲焦（油快乾了）、無油通好駛（沒油可開）
    '入油', '欲入油', '油欲焦', '無油',
  ]),
  // 不收「沒電了」「要充電」：常是講手機；要講到「車」或充電設施才算
  (label: '充電站', query: '電動車充電站', words: [
    '充電站', '充電樁', '充電柱', '充電座', '充電的地方', '欲充電', '充電的所在', '超充', '快充站', '快充', '慢充',
    '電動車充電', '電車充電', '車要充電', '車子要充電', '車子充電', '幫車充電', '車快沒電', '車子沒電', '電車沒電', '電動車沒電',
    'EV充電', 'ev充電', '充電車位', '充電格',
    // 台語：欲充電、車欲無電、電欲無矣
    '車欲無電', '電車欲無電',
  ]),
  (label: '換電站', query: 'Gogoro 換電站', words: ['換電站', '換電池', '換電', 'GoStation', 'gogoro換電']),
  (label: '便利商店', query: '便利商店', words: ['便利商店', '超商', '超市', '量販店', '欲買物件', '買東西']),
  (label: '休息站', query: '休息站', words: ['休息站', '服務區', '歇睏']),
  (label: '動物醫院', query: '動物醫院', words: ['動物醫院', '寵物醫院', '獸醫']), // 要在「醫院」之前
  (label: '醫院', query: '醫院', words: ['醫院', '急診', '診所', '看醫生', '病院', '看先生']),
  (label: '藥局', query: '藥局', words: ['藥局', '藥房', '買藥']),
  (label: '警察局', query: '派出所', words: ['警察局', '派出所']), // 不收單獨「警察」：「前面有警察嗎」是問測速
  (label: 'ATM', query: 'ATM', words: ['ATM', 'atm', '提款機', '領錢', '提錢', '銀行']),
  (label: '洗車場', query: '洗車場', words: ['洗車']),
  (label: '咖啡店', query: '咖啡店', words: ['咖啡', '啉咖啡']),
];

/// 一般「找吃的」：沒講吃什麼才用（講了早餐、牛肉麵、火鍋…會先被 _poiFoods 接走）
const PoiCategory _poiEatOut = (label: '餐廳', query: '餐廳', words: [
  '餐廳', '吃飯', '吃東西', '吃的', '好吃', '美食', '午餐', '晚餐', '肚子餓', '好餓',
  // 台語：食飯（吃飯）、食晝（午餐）、食暗（晚餐）、好食（好吃）、枵（餓）、腹肚枵（肚子餓）、呷飯（諧音）
  '食飯', '欲食', '食晝', '食暗', '好食', '食物件', '腹肚枵', '枵矣', '真枵', '呷飯', '呷',
]);

/// 吃什麼（2026-11-26：「附近的早餐店」不能一律搜「餐廳」）。說法 → Google 地圖搜尋字（也當播報名稱）。
/// 比對時長的先比（「早午餐」先於「早餐」、「牛肉麵」先於「吃麵」）。單字詞只收「粥」「羹」這種不會跟別的意思混的。
const Map<String, String> _poiFoods = {
  // 早餐 / 早午餐（台語：早頓 = 早餐）
  '早午餐': '早午餐', 'brunch': '早午餐', '早餐': '早餐店', '吃早': '早餐店', '食早': '早餐店', '早頓': '早餐店',
  '豆漿': '早餐店', '蛋餅': '早餐店', '飯糰': '早餐店', '燒餅': '早餐店', '油條': '早餐店', '美而美': '美而美', '麥味登': '麥味登',
  '拉亞': '拉亞漢堡', '弘爺': '弘爺漢堡', '晨間廚房': '晨間廚房',
  // 宵夜、夜市、便當
  '宵夜': '宵夜', '消夜': '宵夜', '夜宵': '宵夜', '夜市': '夜市', '暗市': '夜市',
  '便當': '便當', '飯包': '便當', '自助餐': '自助餐', '吃到飽': '吃到飽', 'buffet': '吃到飽', '合菜': '合菜餐廳',
  // 鍋類
  '火鍋': '火鍋', '麻辣鍋': '麻辣鍋', '涮涮鍋': '涮涮鍋', '小火鍋': '小火鍋', '鍋物': '火鍋', '食鍋': '火鍋',
  '薑母鴨': '薑母鴨', '羊肉爐': '羊肉爐', '燒酒雞': '燒酒雞',
  // 麵飯小吃
  '牛肉麵': '牛肉麵', '拉麵': '拉麵', '麵店': '麵店', '吃麵': '麵店', '食麵': '麵店', '麵線': '麵線', '陽春麵': '麵店', '意麵': '意麵',
  '涼麵': '涼麵', '乾麵': '麵店', '小吃': '小吃', '滷肉飯': '滷肉飯', '魯肉飯': '滷肉飯', '雞肉飯': '雞肉飯', '肉圓': '肉圓',
  '碗粿': '碗粿', '蚵仔煎': '蚵仔煎', '米糕': '米糕', '擔仔麵': '擔仔麵', '臭豆腐': '臭豆腐', '鹽酥雞': '鹽酥雞', '雞排': '雞排',
  '滷味': '滷味', '鍋貼': '鍋貼', '水餃': '水餃', '小籠包': '小籠包', '刈包': '刈包', '割包': '刈包', '粥': '清粥小菜',
  '清粥': '清粥小菜', '鹹粥': '鹹粥', '廣東粥': '廣東粥', '羹': '羹湯', '魯味': '滷味',
  // 料理類型
  '熱炒': '熱炒', '快炒': '熱炒', '海產': '海產店', '海鮮': '海鮮餐廳', '燒烤': '燒烤', '烤肉': '燒烤', '燒肉': '燒肉',
  '串燒': '串燒', '居酒屋': '居酒屋', '鐵板燒': '鐵板燒', '牛排': '牛排', '壽司': '壽司', '丼飯': '丼飯', '咖哩': '咖哩飯',
  '日式': '日式料理', '日本料理': '日式料理', '韓式': '韓式料理', '韓國料理': '韓式料理', '泰式': '泰式料理', '泰國菜': '泰式料理',
  '越南菜': '越南料理', '越南料理': '越南料理', '河粉': '越南河粉', '港式': '港式飲茶', '飲茶': '港式飲茶', '茶餐廳': '港式茶餐廳',
  '義大利麵': '義大利麵', '披薩': '披薩', 'pizza': '披薩', '漢堡': '漢堡', '炸雞': '炸雞', '速食': '速食店',
  '素食': '素食', '吃素': '素食', '蔬食': '素食', '食菜': '素食',
  // 甜點飲料
  '甜點': '甜點', '蛋糕': '蛋糕店', '麵包': '麵包店', '烘焙': '麵包店', '冰店': '冰店', '剉冰': '冰店', '挫冰': '冰店', '豆花': '豆花',
  '飲料': '飲料店', '手搖': '手搖飲', '珍奶': '手搖飲', '珍珠奶茶': '手搖飲', '茶飲': '手搖飲', '啉茶': '手搖飲',
  '飲料店': '飲料店', '手搖飲': '手搖飲', '冷飲': '飲料店', '喝的': '飲料店', '奶茶': '手搖飲', '鮮奶茶': '手搖飲', '紅茶': '手搖飲',
  '綠茶': '手搖飲', '泡沫紅茶': '泡沫紅茶店', '珍珠': '手搖飲', '果汁': '果汁店', '水果茶': '手搖飲', '冬瓜茶': '手搖飲',
  // 台語：啉物件（喝東西）、啉涼的（喝冷飲）
  '啉物件': '飲料店', '啉涼的': '飲料店', '啉飲料': '飲料店',
};
/// 景點、休閒（2026-11-26）：說法 → 搜尋字。也是長的先比。
/// 不收「走走」（「走走停停」是路況）、單獨「拍照」（截圖指令）、「湖」（湖口等地名）。
const Map<String, String> _poiPlaces = {
  '景點': '景點', '觀光': '觀光景點', '旅遊': '旅遊景點', '好玩': '景點', '玩的地方': '景點', '去哪玩': '景點', '哪裡玩': '景點',
  '逛逛': '景點', '踏青': '踏青景點', '郊遊': '景點', '風景': '風景區', '風景區': '風景區', '看風景': '風景區', '拍照的地方': '拍照景點', '拍照景點': '拍照景點',
  '打卡': '打卡景點', '網美': '網美景點', '秘境': '秘境', '親子': '親子景點', '溜小孩': '親子景點',
  '老街': '老街', '夜景': '夜景', '觀景台': '觀景台', '步道': '步道', '爬山': '登山步道', '登山': '登山步道', '健行': '步道',
  '海邊': '海灘', '看海': '海灘', '海灘': '海灘', '沙灘': '海灘', '漁港': '漁港', '燈塔': '燈塔', '湖泊': '湖泊景點', '瀑布': '瀑布',
  '溫泉': '溫泉', '泡湯': '溫泉', '泡溫泉': '溫泉', '露營': '露營區', '營地': '露營區', '農場': '休閒農場', '牧場': '牧場',
  '採草莓': '草莓園', '草莓園': '草莓園', '花海': '花海', '賞花': '賞花景點', '賞楓': '賞楓景點', '櫻花': '賞櫻景點', '賞櫻': '賞櫻景點',
  '遊樂園': '遊樂園', '樂園': '遊樂園', '動物園': '動物園', '水族館': '水族館', '博物館': '博物館', '美術館': '美術館', '展覽': '展覽',
  '古蹟': '古蹟', '廟宇': '廟宇', '寺廟': '寺廟', '拜拜': '廟宇', '教堂': '教堂', '觀光工廠': '觀光工廠', '商圈': '商圈',
  '百貨': '百貨公司', '購物中心': '購物中心', 'outlet': 'outlet', 'Outlet': 'outlet', '電影院': '電影院', '看電影': '電影院',
  '公園': '公園', '散步': '公園', '運動公園': '運動公園', '自行車道': '自行車道', '騎腳踏車': '自行車道',
  // 台語：𨑨迌 / 坦迌 / 七逃（遊玩）、好耍（好玩）、踅街（逛街）、四界行行（到處走走）
  '𨑨迌': '景點', '坦迌': '景點', '七逃': '景點', '佚陶': '景點', '好耍': '景點', '踅街': '商圈', '四界行': '景點',
};
final List<MapEntry<String, String>> _poiPlacesByLength = _poiPlaces.entries.toList()
  ..sort((a, b) => b.key.length.compareTo(a.key.length));

final List<MapEntry<String, String>> _poiFoodsByLength = _poiFoods.entries.toList()
  ..sort((a, b) => b.key.length.compareTo(a.key.length));

// 沒在清單裡的店（「附近有沒有鍋貼專賣店」「最近的五金行」）：有「附近 / 哪裡…」這類找地方的說法，
// 去掉贅字後剩下的是「…店 / 館 / 行…」就直接拿去搜。
const _poiFindCues = ['附近', '最近', '哪裡', '哪邊', '哪間', '哪家', '有沒有', '在哪', '找', '導航', '帶我去',
  // 台語：佗位 / 佇佗（哪裡）、有無（有沒有）、揣（找）
  '佗位', '佇佗', '有無', '揣'];
const _poiPlaceSuffixes = ['店', '館', '攤', '料理', '餐廳', '屋', '坊', '鋪', '舖', '行', '中心', '公園', '市場', '診所', '專賣'];
const _poiFillers = ['這附近', '附近', '最近的', '最近', '哪裡有', '哪裡', '哪邊', '哪間', '哪家', '有沒有', '有什麼', '在哪裡', '在哪',
  '幫我', '幫忙', '請問', '我想要', '我想', '我要', '想去', '要去', '帶我去', '導航到', '導航', '找一下', '找一家', '找一間', '找',
  '查一下', '查', '一下', '一家', '一間', '推薦', '好吃的', '好吃', '可以', '的', '嗎', '呢', '啊', '吧', '有', '去', '間', '家',
  '佗位', '佇佗', '有無', '揣', '欲', '咧', '啦', '無'];

String? _poiFreeForm(String t) {
  if (!_poiFindCues.any(t.contains)) return null;
  var r = t;
  for (final f in [..._poiFillers]..sort((a, b) => b.length.compareTo(a.length))) {
    r = r.replaceAll(f, '');
  }
  if (r.length < 2 || r.length > 10) return null;
  return _poiPlaceSuffixes.any(r.endsWith) ? r : null;
}

/// 品牌：說了品牌就直接搜品牌（「附近有沒有麥當勞」→ 麥當勞）
const _poiBrands = {
  '麥當勞': '麥當勞', '麥噹噹': '麥當勞', '肯德基': '肯德基', '摩斯': '摩斯漢堡', '漢堡王': '漢堡王', '頂呱呱': '頂呱呱',
  '星巴克': '星巴克', '路易莎': '路易莎咖啡', '85度C': '85度C', 'cama': 'cama café',
  '7-11': '7-ELEVEN', '711': '7-ELEVEN', '7-ELEVEN': '7-ELEVEN', '小七': '7-ELEVEN', '全家': '全家便利商店',
  '萊爾富': '萊爾富', 'OK超商': 'OK超商', '美廉社': '美廉社', '全聯': '全聯福利中心', '家樂福': '家樂福', '好市多': '好市多',
  '中油': '中油加油站', '台塑': '台塑石油加油站', '全國加油': '全國加油站', '台亞': '台亞加油站', '福懋': '福懋加油站',
  '特斯拉': 'Tesla 超級充電站', 'Tesla': 'Tesla 超級充電站', 'tesla': 'Tesla 超級充電站',
  'U-POWER': 'U-POWER 充電站', 'UPOWER': 'U-POWER 充電站', 'upower': 'U-POWER 充電站', 'EVOASIS': 'EVOASIS 源點充電站',
  '源點': 'EVOASIS 源點充電站', 'EVALUE': 'EVALUE 充電站', 'iCharging': 'iCharging 充電站', 'Gogoro': 'Gogoro 換電站',
  '山隆': '山隆加油站', '西歐': '西歐加油站', '統一精工': '統一精工加油站',
  // 飲料店（2026-11-26）：語音辨識常把數字念成國字、英文大小寫不一，各種寫法都收。
  // 不收「可不可」（「可不可以…」會誤判），要說「可不可熟成 / 可不可紅茶」；不收「都可」（「都可以」）
  '50嵐': '50嵐', '五十嵐': '50嵐', '五零嵐': '50嵐', '清心福全': '清心福全', '清心': '清心福全', '福全': '清心福全',
  'CoCo': 'CoCo都可', 'coco': 'CoCo都可', 'COCO': 'CoCo都可', '可可都可': 'CoCo都可',
  '迷客夏': '迷客夏', '迷克夏': '迷客夏', '可不可熟成': '可不可熟成紅茶', '可不可紅茶': '可不可熟成紅茶',
  '大苑子': '大苑子', '五桐號': '五桐號', '麻古': '麻古茶坊', '茶湯會': '茶湯會', '一沐日': '一沐日', '鶴茶樓': '鶴茶樓',
  '萬波': '萬波島嶼紅茶', '珍煮丹': '珍煮丹', '春水堂': '春水堂', '老虎堂': '老虎堂', '幸福堂': '幸福堂', '得正': '得正',
  '再睡5分鐘': '再睡5分鐘', '再睡五分鐘': '再睡5分鐘', '龜記': '龜記茗品', '烏弄': '烏弄', '天仁': '天仁茗茶', '喫茶趣': '天仁喫茶趣',
  '日出茶太': '日出茶太', '茶之魔手': '茶之魔手', '茶的魔手': '茶之魔手', '水巷茶弄': '水巷茶弄', '先喝道': '先喝道',
  '樺達': '樺達奶茶', '康青龍': '康青龍', '圓石': '圓石', '鮮茶道': '鮮茶道', 'TEATOP': 'TEA TOP 第一味', '第一味': 'TEA TOP 第一味',
  '茶聚': '茶聚', '橘子工坊': '橘子工坊', '布萊恩': '布萊恩紅茶', '歇腳亭': '歇腳亭', '一芳': '一芳水果茶', '吃茶三千': '吃茶三千',
  '大茗': '大茗本位製茶堂', '十杯': '十杯', 'MrWish': 'Mr. Wish 鮮果茶玩家', 'mrwish': 'Mr. Wish 鮮果茶玩家',
  '鮮果茶玩家': 'Mr. Wish 鮮果茶玩家', 'COMEBUY': 'COMEBUY', 'comebuy': 'COMEBUY', '八曜和茶': '八曜和茶',
  // 咖啡連鎖（星巴克、路易莎、cama 在上面）
  '伯朗': '伯朗咖啡', '丹堤': '丹堤咖啡', '怡客': '怡客咖啡', '黑沃': '黑沃咖啡', '咖啡瑪榭': '咖啡瑪榭',
};

/// 品牌名稱剛好是一般詞的一部分時排除（「說得正確」不是得正）
const Map<String, List<String>> _brandFalse = {
  '得正': ['得正確', '得正常', '得正好', '得正式'],
};

/// 問附近地點：回傳要搜尋的關鍵字與種類名稱；不是問地點回 null
({String label, String query})? parsePoi(String text) {
  if (!hasHan(text)) {
    final en = parsePoiEn(text);
    if (en != null) return en;
  }
  final t = normalizeSpeech(text);
  if (t.isEmpty) return null;
  // 順序：廁所 > 品牌 > 非吃的種類（加油站、廁所…）> 吃什麼（早餐、牛肉麵…）> 景點休閒 > 清單外的店名 > 一般「找吃的」
  // 廁所最優先（2026-11-26 依使用者）：「全家有廁所嗎」「中油的洗手間」也是找廁所，不是找品牌
  final toilet = _poiCategories.first;
  if (toilet.words.any(t.contains)) return (label: toilet.label, query: toilet.query);
  final lowerT = t.toLowerCase();
  for (final e in _poiBrands.entries) {
    if (_brandFalse[e.key]?.any(t.contains) ?? false) continue;
    if (t.contains(e.key) || lowerT.contains(e.key.toLowerCase())) return (label: e.value, query: e.value);
  }
  for (final c in _poiCategories) {
    if (c.words.any(t.contains)) return (label: c.label, query: c.query);
  }
  for (final e in _poiFoodsByLength) {
    if (lowerT.contains(e.key)) return (label: e.value, query: e.value);
  }
  for (final e in _poiPlacesByLength) {
    if (t.contains(e.key)) return (label: e.value, query: e.value);
  }
  final free = _poiFreeForm(t);
  if (free != null) return (label: free, query: free);
  if (_poiEatOut.words.any(t.contains)) return (label: _poiEatOut.label, query: _poiEatOut.query);
  return null;
}

QueryIntent? parseQueryIntent(String text) {
  if (!hasHan(text)) return parseQueryIntentEn(text);
  final t = normalizeSpeech(text);
  if (t.isEmpty) return null;
  // 順序：天氣 > 附近地點 > 路況（不在本機回答）> 所在道路 > 時間 > 本車車速
  if (_weatherWords.any(t.contains)) return QueryIntent.weather;
  // 附近地點（加油站、餐廳…）放在路況、所在道路之前：「前面有什麼好吃的」「哪裡有加油站」不是問路況 / 道路
  if (parsePoi(t) != null) return QueryIntent.poi;
  if (_trafficWords.any(t.contains)) return null;
  if (_roadWords.any(t.contains)) return QueryIntent.road;
  // 時間放在所在道路之後：「這是國道幾號」是問道路，不是問日期
  if (_timeWords.any(t.contains)) return QueryIntent.time;
  if (_speedWords.any(t.contains)) return QueryIntent.speed;
  return null;
}

// ---- 查詢類問題本機優先（2026-11-24 依使用者：預設就是，不設開關）----
// 車速 / 天氣 / 所在道路 / 時間：有金鑰也先用手機直接回答（快、不耗額度）。
// 下面這些情況才交給 Gemini（有金鑰時）：
//   要解釋或判斷（為什麼、什麼意思、建議、要不要…）、一句話問好幾件事（然後、還有、順便…）、句子太長

const _explainWords = ['為什麼', '為何', '什麼意思', '意思', '解釋', '建議', '應該', '怎麼辦', '比較', '適合', '要不要帶'];
const _comboWords = ['然後', '還有', '順便', '另外', '並且', '同時', '再幫我'];
/// 本機優先的句子長度上限（去掉空白標點）
const localQueryMaxChars = 16;

bool localQueryFirst(String text) {
  if (!hasHan(text)) return localQueryFirstEn(text);
  final t = normalizeSpeech(text);
  if (t.isEmpty || t.length > localQueryMaxChars) return false;
  if (_explainWords.any(t.contains) || _comboWords.any(t.contains)) return false;
  return true;
}

/// 天氣問句裡的地名（「台中天氣」「墾丁明天會下雨嗎」→ 台中 / 墾丁）；沒有地名回 null（目前位置）
String? weatherPlace(String text) {
  if (!hasHan(text)) return weatherPlaceEn(text);
  var t = normalizeSpeech(text);
  const filler = [
    '今天', '明天', '後天', '今晚', '晚上', '早上', '下午', '中午', '明早', '等一下', '等等', '待會', '現在', '目前', '這裡', '這邊',
    '附近', '我這', '外面', '天氣', '下雨', '降雨', '氣溫', '溫度', '幾度', '帶傘', '冷不冷', '熱不熱', '颱風', '會不會', '會',
    '怎麼樣', '怎樣', '如何', '好不好', '多少', '的', '嗎', '呢', '啊', '吧', '請問', '幫我', '查一下', '查', '看看', '告訴我', '我想知道',
    '有沒有', '要', '不', '冷', '熱', '雨', '了',
    // 台語：今仔日（今天）、明仔載 / 明仔再（明天）、敢會（會不會）、無（嗎）、按怎 / 啥款（怎樣）、遮（這裡）
    '今仔日', '明仔載', '明仔再', '敢會', '按怎', '啥款', '遮', '落雨', '風颱', '好天', '歹天', '寒', '袂', '毋', '無', '咧',
    '出太陽', '太陽', '晴天', '陰天', '起霧', '打雷', '雷雨', '雨傘', '豪雨', '大雨',
  ];
  // 長的先去掉（「落雨」要在「雨」之前，否則會剩下「落」被當成地名）
  for (final f in [...filler]..sort((a, b) => b.length.compareTo(a.length))) {
    t = t.replaceAll(f, '');
  }
  return t.length >= 2 ? t : null;
}

/// 問的是明天（天氣摘要改念明天）
bool asksTomorrow(String text) {
  if (!hasHan(text)) return RegExp(r'\btomorrow\b', caseSensitive: false).hasMatch(text);
  final t = normalizeSpeech(text);
  return ['明天', '明早', '明仔載', '明仔再', '明日'].any(t.contains);
}

