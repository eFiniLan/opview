// 3D 道路畫面效能測試：統計、判定、建議（lib/services/detector_perf.dart）
import 'package:flutter_test/flutter_test.dart';
import 'package:opview/services/detector_perf.dart';

/// 模擬一段：[n] 張、原生耗時 [ms]（每張 ± [jitter]）、間隔 [gap] ms
List<PerfSample> _seg(String mode, int n, int ms, {int jitter = 0, int gap = 600, DateTime? from}) {
  final t0 = from ?? DateTime(2026, 11, 22, 10);
  return [
    for (var i = 0; i < n; i++)
      PerfSample(mode: mode, captureMs: 25, nativeMs: ms + (i.isEven ? jitter : -jitter), inferMs: ms ~/ 2,
          cycleMs: ms + 40, objects: 3, at: t0.add(Duration(milliseconds: gap * i))),
  ];
}

PerfReport _report(Map<String, int> msByMode, {Map<String, double> ui = const {}, int thermalMax = 0,
    double? batteryEnd = 31}) {
  final bySeg = <int, List<PerfSample>>{};
  final all = <PerfSample>[];
  for (var i = 0; i < perfPlan.length; i++) {
    final m = perfPlan[i];
    final seg = _seg(m, 10, msByMode[m]!, from: DateTime(2026, 11, 22, 10).add(Duration(seconds: 15 * i)));
    bySeg[i] = seg;
    all.addAll(seg);
  }
  return buildPerfReport(at: DateTime(2026, 11, 22, 10), device: 'Test', backend: 'CPU', accel: 'auto',
      seconds: 120, samples: all, bySegment: bySeg, errors: const {}, uiFrameMs: ui, thermalStart: 0,
      thermalMax: thermalMax, batteryStart: 30, batteryEnd: batteryEnd);
}

void main() {
  test('plan is ABBA over the four modes', () {
    expect(perfPlan, ['ultra', 'high', 'mid', 'low', 'low', 'mid', 'high', 'ultra']);
    for (final m in ['ultra', 'high', 'mid', 'low']) {
      expect(perfPlan.where((x) => x == m).length, 2);
    }
    // 每個模式兩段的平均位置都在正中間（溫度漂移抵銷）
    for (final m in ['ultra', 'high', 'mid', 'low']) {
      final idx = [for (var i = 0; i < perfPlan.length; i++) if (perfPlan[i] == m) i];
      expect((idx[0] + idx[1]) / 2, 3.5);
    }
  });

  test('mode passes only with 30% margin under the auto-downgrade threshold (offline test)', () {
    expect(perfMargin, .7);
    // 中：門檻 900 → 中位數 ≤ 630
    expect(summarizeMode('mid', _seg('mid', 8, 620), const []).pass, isTrue);
    final slow = summarizeMode('mid', _seg('mid', 8, 660), const []);
    expect(slow.pass, isFalse);
    expect(slow.reason, contains('630'));
    expect(slow.reason, contains('70%'));
    // 中位數過關但 P90 超過門檻（偶爾很慢）
    final spiky = summarizeMode('mid', [..._seg('mid', 7, 500), ..._seg('mid', 2, 1200)], const []);
    expect(spiky.nativeMedian, 500);
    expect(spiky.pass, isFalse);
    expect(spiky.reason, contains('P90'));
    // 樣本不足、錯誤、3D 畫面卡頓
    expect(summarizeMode('low', _seg('low', 3, 300), const []).pass, isFalse);
    expect(summarizeMode('low', _seg('low', 8, 300), const [], errors: 1).pass, isFalse);
    expect(summarizeMode('low', _seg('low', 8, 300), const [], uiFrameMs: 45).pass, isFalse);
    expect(summarizeMode('low', _seg('low', 8, 300), const [], uiFrameMs: 30).pass, isTrue);
  });

  test('recommendation picks the highest passing mode', () {
    // 高階手機：全部過 → 最高
    expect(_report({'ultra': 200, 'high': 210, 'mid': 120, 'low': 120}).recommended, 'ultra');
    // 最高門檻 450（×0.7 = 315）不過、高過 → 高
    expect(_report({'ultra': 400, 'high': 400, 'mid': 220, 'low': 220}).recommended, 'high');
    // 車機：兩塊太慢（高門檻 900 → 630）、一塊 500 → 中
    expect(_report({'ultra': 1000, 'high': 1000, 'mid': 500, 'low': 500}).recommended, 'mid');
    // 一塊也要 1000（中 630 不過、低 1050 過）→ 低
    expect(_report({'ultra': 2000, 'high': 2000, 'mid': 1000, 'low': 1000}).recommended, 'low');
    // 都不過 → null，報告建議關閉
    final none = _report({'ultra': 3000, 'high': 3000, 'mid': 1600, 'low': 1600});
    expect(none.recommended, isNull);
    expect(none.summary, contains('關閉'));
    // 3D 畫面卡（每格 45 ms）會讓該模式不過
    expect(_report({'ultra': 200, 'high': 210, 'mid': 120, 'low': 120}, ui: {'ultra': 45, 'high': 30}).recommended,
        'high');
  });

  test('report: intervals are measured within a segment, merged across both segments of a mode', () {
    final r = _report({'ultra': 200, 'high': 400, 'mid': 300, 'low': 300});
    final ultra = r.modes.firstWhere((m) => m.mode == 'ultra');
    expect(ultra.n, 20);                 // 兩段各 10 張
    expect(ultra.intervalMedian, 600);   // 跨段（相隔 105 秒）的間隔不算
    expect(ultra.updatesPerSec, closeTo(1.67, .01));
    expect(ultra.ttlMs, 900);            // 最高：存活至少 0.9 秒
    final text = r.toText();
    expect(text, contains('【最高】'));
    expect(text, contains('建議：辨識性能「最高」'));
    expect(text, contains('ABBA'));
    expect(r.hot, isFalse);
  });

  test('report says it is the offline test and explains the 70% margin', () {
    final text = _report({'ultra': 200, 'high': 210, 'mid': 120, 'low': 120}).toText();
    expect(text, contains('離線'));
    expect(text, contains('70%'));
    expect(text, contains('不代表實際辨識率'));
  });

  test('report warns when the phone heats up during the test', () {
    expect(_report({'ultra': 200, 'high': 210, 'mid': 120, 'low': 120}, thermalMax: 3).hot, isTrue);
    expect(_report({'ultra': 200, 'high': 210, 'mid': 120, 'low': 120}, batteryEnd: 36).hot, isTrue);
    expect(_report({'ultra': 200, 'high': 210, 'mid': 120, 'low': 120}, thermalMax: 3).toText(), contains('變熱'));
    expect(thermalLabel(-1), '不支援');
  });
}
