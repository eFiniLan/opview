// 號誌路口偵測（traffic light 框 → 前方是不是號誌路口）
//
// 2026-12-17 清理：v2.0.13 的燈色 / 箭頭判讀（SignalHead / TrafficSignalTracker、原生端 SignalReader.kt）
// 自 2026-11-23 起已停用（燈號不顯示），程式移除；這裡只留號誌框的路口判斷。

// v2.0.13，2026-11-23 依使用者：燈號不用顯示，用來判斷前方是不是路口。
// 只用車型辨識模型的「traffic light」框（不判讀燈色，原生端不再解碼燈頭）：
//   ・框中心在畫面上 65%、離消失點水平距離 ≤ 0.3（畫面寬）、高度 ≥ 1.2%、分數 ≥ 0.4
//   ・連續兩張都看到才算（單張誤判不算）；兩張的時間窗口 [IntersectionCue.window]（實際間隔 × 2.5，至少 1.5 秒）
//   ・最後一次看到後，本車再開 [junctionSignalKeep] m 就失效（停等紅燈時不前進，不會失效）
//
// 用途（lane_model_view.dart）：
//   ・打方向燈的路口畫面：有號誌時不必等模型路徑轉 30°，一打方向燈就進入；剛進入預設十字路口
//   ・轉彎車道：有號誌時路徑轉 10° 就啟用（沒有號誌 15°）

/// 看到號誌後保留的行駛距離（m）
const junctionSignalKeep = 50.0;

class IntersectionCue {
  DateTime? _cand, _seen, _tick;
  /// 「連續兩張」的時間窗口（2026-12-08：辨識服務依實際間隔 × 2.5 設定，至少 1.5 秒）
  Duration window = const Duration(milliseconds: 1500);
  /// 最後一次看到後本車開過的距離（m）
  double _since = double.infinity;

  /// 是否為「前方路口的號誌」：[x0]–[y1] 正規化座標
  /// [minH]：框最小高度（整張畫面比例）；[minScore]：分數門檻
  static bool aheadBox(double score, double x0, double y0, double x1, double y1,
          {double centerX = .5, double minH = .012, double minScore = .4}) =>
      score >= minScore && (y0 + y1) / 2 <= .65 && ((x0 + x1) / 2 - centerX).abs() <= .3 && (y1 - y0) >= minH;

  /// 一次辨識：[seen] = 這張有沒有看到前方號誌
  void observe(bool seen, DateTime now) {
    if (!seen) return;
    final c = _cand;
    if (c != null && now.difference(c) <= window) {
      _seen = now;
      _since = 0;
    }
    _cand = now;
  }

  /// 每次畫面更新：依本車車速累積距離
  void tick(DateTime now, double vEgo) {
    final last = _tick;
    _tick = now;
    if (last == null || _since.isInfinite) return;
    final dt = (now.difference(last).inMicroseconds / 1e6).clamp(0.0, .5).toDouble();
    _since += vEgo.abs() * dt;
  }

  /// 前方有號誌路口
  bool get active => _seen != null && _since <= junctionSignalKeep;

  void clear() {
    _cand = _seen = _tick = null;
    _since = double.infinity;
  }
}
