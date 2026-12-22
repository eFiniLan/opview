// 英文語音指令（dp1.0）：和 local_commands.dart 同一套規則的英文版。
// 語音辨識結果沒有漢字時由 local_commands.dart 轉過來；聽不出來回 null（交給 Gemini）。

import 'local_commands.dart';

String _norm(String s) => ' ${s.toLowerCase().replaceAll(RegExp(r"[^a-z0-9' -]"), ' ').replaceAll(RegExp(r'\s+'), ' ').trim()} ';
int _wordCount(String t) => t.trim().isEmpty ? 0 : t.trim().split(' ').length;
bool _has(String t, String pattern) => RegExp(pattern).hasMatch(t);

/// 句子超過這個字數且有 Gemini 可用時，交給 Gemini
const localCommandMaxWordsEn = 8;
const localQueryMaxWordsEn = 12;

LocalCommand? parseLocalCommandEn(String text, {bool strict = true}) {
  final t = _norm(text);
  final n = _wordCount(t);
  if (n == 0) return null;
  if (strict && n > localCommandMaxWordsEn) return null;
  final rec = _has(t, r'\b(record|recording|video|filming|film)\b');
  if (rec && _has(t, r'\b(are|is) (you|it|opview|the video)?\s*(still )?(recording|filming)\b|\bstill recording\b|\bhow long\b.*\brecord')) {
    return const LocalCommand(LocalAction.recordingStatus);
  }
  if (_has(t, r'^ (stop|end|finish)( it| now)? $') ||
      (rec && _has(t, r"\b(stop|end|finish|cancel|quit|turn off|don't)\b"))) {
    return const LocalCommand(LocalAction.stopRecording);
  }
  if (_has(t, r'\bscreen ?shot\b|\bsnapshot\b|\b(take|snap|grab|capture)\b.*\b(picture|photo|pic|image|shot)\b')) {
    return const LocalCommand(LocalAction.screenshot);
  }
  if (rec && (_has(t, r'\b(start|begin|take|make|record|film)\b') || n <= 3)) {
    return LocalCommand(LocalAction.startRecording, seconds: parseDurationSecEn(t));
  }
  return null;
}

const _numbers = {
  'a': 1, 'an': 1, 'one': 1, 'two': 2, 'three': 3, 'four': 4, 'five': 5, 'six': 6, 'seven': 7, 'eight': 8, 'nine': 9,
  'ten': 10, 'fifteen': 15, 'twenty': 20, 'thirty': 30, 'forty': 40, 'forty-five': 45, 'fifty': 50, 'sixty': 60, 'ninety': 90,
};

/// "30 seconds", "two minutes", "half a minute", "a minute and a half" → 秒數
int? parseDurationSecEn(String text) {
  final t = _norm(text);
  if (_has(t, r'\bhalf a minute\b')) return 30;
  final m = RegExp(r'\b([0-9]+|[a-z]+(?:-[a-z]+)?)[ -](seconds?|secs?|minutes?|mins?)\b').firstMatch(t);
  if (m == null) return null;
  final n = int.tryParse(m.group(1)!) ?? _numbers[m.group(1)!];
  if (n == null || n <= 0) return null;
  if (m.group(2)!.startsWith('s')) return n;
  return n * 60 + (_has(t, r'\band a half\b') ? 30 : 0);
}

typedef _Poi = ({String pattern, String label, String query});
const _pois = <_Poi>[
  (pattern: r'\b(restrooms?|toilets?|bathrooms?|washrooms?|pee|poop)\b', label: 'restrooms', query: 'restroom'),
  (pattern: r'\b(parking|car ?parks?)\b|\bplace to park\b|\bwhere can i park\b', label: 'parking', query: 'parking'),
  (pattern: r'\b(gas stations?|petrol|fuel|refuel|filling station)\b|\b(need|get|out of|low on) gas\b', label: 'gas stations', query: 'gas station'),
  (pattern: r'\b(ev|car|vehicle) charg|\bcharging stations?\b|\bsuperchargers?\b|\bfast charg', label: 'EV charging stations', query: 'EV charging station'),
  (pattern: r'\brest (areas?|stops?)\b|\bservice areas?\b', label: 'rest areas', query: 'rest area'),
  (pattern: r'\b(convenience stores?|7-eleven|seven eleven|corner shop)\b', label: 'convenience stores', query: 'convenience store'),
  (pattern: r'\b(supermarkets?|grocery|groceries)\b', label: 'supermarkets', query: 'supermarket'),
  (pattern: r'\b(vet|vets|veterinary|animal hospital)\b', label: 'animal hospitals', query: 'animal hospital'),
  (pattern: r'\b(hospitals?|emergency room|clinics?|doctor)\b', label: 'hospitals', query: 'hospital'),
  (pattern: r'\b(pharmacy|pharmacies|drug ?stores?)\b', label: 'pharmacies', query: 'pharmacy'),
  (pattern: r'\bpolice station\b', label: 'police stations', query: 'police station'),
  (pattern: r'\b(atms?|cash machine)\b', label: 'ATMs', query: 'ATM'),
  (pattern: r'\bcar wash\b', label: 'car washes', query: 'car wash'),
  (pattern: r'\b(coffee|cafes?|starbucks)\b', label: 'coffee shops', query: 'coffee shop'),
  (pattern: r'\bbreakfast\b', label: 'breakfast places', query: 'breakfast'),
  (pattern: r'\b(mcdonald|burger king|kfc|fast food|burgers?)', label: 'fast food', query: 'fast food'),
  (pattern: r'\b(pizza)\b', label: 'pizza', query: 'pizza'),
  (pattern: r"\b(restaurants?|hungry|lunch|dinner|something to eat|place to eat|food)\b", label: 'restaurants', query: 'restaurant'),
  (pattern: r'\b(hotels?|motels?|place to stay)\b', label: 'hotels', query: 'hotel'),
];

final _finding = RegExp(r"\b(near|nearby|nearest|closest|find|search|where|take me|navigate|any|around here|i need|i want|i'm|looking for)\b");

/// 附近地點：要有「找」的說法（nearest / find / where…），或整句很短（"gas station"）
({String label, String query})? parsePoiEn(String text) {
  final t = _norm(text);
  if (_wordCount(t) == 0 || (!_finding.hasMatch(t) && _wordCount(t) > 3)) return null;
  for (final p in _pois) {
    if (RegExp(p.pattern).hasMatch(t)) return (label: p.label, query: p.query);
  }
  // 清單外：「find the nearest hardware store」→ hardware store
  final m = RegExp(r"\b(?:nearest|closest|find(?: me)?|search for|looking for)\s+(?:a |an |the |some |any |nearest |closest |nearby )*([a-z0-9' -]{3,40}?)(?: near me| nearby| around here| near here| please)* $").firstMatch(t);
  final q = m?.group(1)?.trim();
  return q == null || q.isEmpty ? null : (label: q, query: q);
}

QueryIntent? parseQueryIntentEn(String text) {
  final t = _norm(text);
  if (_wordCount(t) == 0) return null;
  if (_has(t, r'\b(weather|rain|raining|snow|snowing|temperature|forecast|umbrella|sunny|cloudy|hot outside|cold outside|how (hot|cold))\b')) {
    return QueryIntent.weather;
  }
  // 前方路況：opview 沒有資料，不在本機回答
  if (_has(t, r'\b(traffic|congestion|congested|accident|road ?works?|construction|jam)\b')) return null;
  if (_has(t, r'\b(what|which) (road|street|highway|freeway)\b|\bwhere (am i|are we)\b|\bmy location\b')) return QueryIntent.road;
  if (_has(t, r"\bwhat('s| is)? (the )?(time|date|day)\b|\bwhat time\b|\bwhat day\b|\btoday's date\b")) return QueryIntent.time;
  if (_has(t, r'\bhow fast\b|\b(my|current|car|our) speed\b|\blead (car|vehicle)\b|\b(car|vehicle) (in front|ahead)\b')) return QueryIntent.speed;
  if (parsePoiEn(text) != null) return QueryIntent.poi;
  return null;
}

bool localQueryFirstEn(String text) {
  final t = _norm(text);
  final n = _wordCount(t);
  if (n == 0 || n > localQueryMaxWordsEn) return false;
  return !_has(t, r'\b(why|explain|mean|meaning|should|recommend|compare|and then|also|then)\b');
}

/// "weather in Tokyo tomorrow" → tokyo；沒講地點回 null（目前位置）
String? weatherPlaceEn(String text) {
  final m = RegExp(r"\b(?:in|at|for)\s+([\p{L}][\p{L}' .-]*)", caseSensitive: false, unicode: true).firstMatch(text);
  var p = m?.group(1) ?? '';
  p = p.replaceAll(RegExp(r'\b(today|tomorrow|tonight|now|right now|this (morning|afternoon|evening|week)|the (morning|afternoon|evening)|please|later|here)\b',
      caseSensitive: false), ' ');
  p = p.replaceAll(RegExp(r'\s+'), ' ').replaceAll(RegExp(r'[ .]+$'), '').trim();
  return p.length >= 2 ? p : null;
}

const _weekdays = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];
const _months = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];

/// "It's 6:32 PM" / "Today is Tuesday, November 24"
String spokenTimeEn(DateTime now, String text) {
  final t = _norm(text);
  final wantDate = _has(t, r'\b(date|day|today|tomorrow|yesterday)\b');
  final wantClock = _has(t, r'\b(time|clock)\b') || !wantDate;
  final off = asksTomorrow(text) ? 1 : _has(t, r'\byesterday\b') ? -1 : 0;
  final d = DateTime(now.year, now.month, now.day + off);
  final name = off == 1 ? 'Tomorrow is' : off == -1 ? 'Yesterday was' : 'Today is';
  final date = '$name ${_weekdays[d.weekday - 1]}, ${_months[d.month - 1]} ${d.day}';
  if (!wantClock) return date;
  final h12 = now.hour % 12 == 0 ? 12 : now.hour % 12;
  final clock = "It's $h12:${now.minute.toString().padLeft(2, '0')} ${now.hour < 12 ? 'AM' : 'PM'}";
  return wantDate ? '$clock. $date' : clock;
}

