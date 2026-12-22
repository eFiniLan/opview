// 3D 道路畫面：效能測試（v2.0.11；2026-12-10 起在 顯示設定 → 駕駛輔助 → 相機辨識 → 效能測試，測試模式才顯示）
//
// 目的：在使用者自己的手機 / 車機上量出四種辨識性能（最高 / 高 / 中 / 低）的實際耗時，給數據與建議模式。
// 只有離線測試（v2.0.11 依使用者需求；連線實測要連著 comma，行駛中操作危險，已移除）：
//   ・不連 comma、不必開車，隨時可測。內建 rlog 抽出的 30 秒畫面資料（車道線、前車、雷達點、車速、方向盤；不含 GPS）
//     以 20 Hz 重播驅動 3D 畫面，辨識用 12 張合成的 1280×720 道路畫面（JPEG 大小接近實際串流）
//     （offline_perf_test_page.dart；偵測服務 beginOffline / endOffline）
//   ・其餘照平常辨識的同一條路：JPEG → 原生 LiteRT → 解碼 → 追蹤 → 3D 畫面
//   ・用目前選定的辨識硬體（自動時就是比速選出來的 NPU / GPU / CPU），測的是「這台裝置現在會用的配置」
//   ・ABBA 輪測：最高 → 高 → 中 → 低 → 低 → 中 → 高 → 最高，每段 15 秒。手機越測越熱、會降頻，
//     單向輪一次會讓後測的模式吃虧；來回各一次，兩段合併後溫度影響大致抵銷
//   ・每段前 3 秒不算（切換模式後的第一、二張、排程還沒穩定）
//   ・判定標準和實際的「太慢自動降級」一致（[detectorModeParams] 的 maxMs，看原生端每張耗時），
//     留 30% 餘裕（門檻 × 0.7）：離線沒有影像串流的解碼與網路負載，實際行車會比較慢；
//     也讓建議的模式開車時不會因為偶爾變慢就被自動降級
//   ・同時記錄 3D 畫面每格繪製時間（build + raster），超過門檻的 80%（40 ms）代表畫面會卡，也不建議
//   ・記錄測試前後的手機熱狀態與電池溫度：測試中過熱（熱狀態 ≥ 3）時提示數據偏慢、冷卻後重測
//
// 指標（每個模式）：
//   原生耗時 = 原生端解 JPEG + 切塊 + 推論 + 解碼框（自動降級判定用的就是這個）
//   推論 = 只算模型推論；擷取 = 取得 JPEG（離線是讀記憶體，幾乎 0）；一輪 = 擷取到拿到結果
//   更新間隔 = 實際兩次辨識結果的間隔（含排程等待）；每秒更新 = 1000 / 更新間隔
//   目標存活 = 依該模式與原生耗時算出的追蹤存活時間（[detectorTiming]）

import 'dart:math' as math;

import 'package:opview/services/object_detection.dart' show detectorModeParams, detectorTiming;
import 'package:opview/common/i18n.dart';

/// 測試順序（ABBA）與每段長度
const perfPlan = ['ultra', 'high', 'mid', 'low', 'low', 'mid', 'high', 'ultra'];
const perfSegment = Duration(seconds: 15);
const perfWarmup = Duration(seconds: 3);
/// 建議條件：原生耗時中位數 ≤ 門檻 × 0.7、P90 ≤ 門檻；3D 畫面每格 ≤ 40 ms；至少 4 張、沒有錯誤
/// （0.7：離線測試沒有影像串流的解碼與網路負載，實際行車會比較慢）
const perfMargin = .7;
const perfUiFrameLimitMs = 40.0;
const perfMinSamples = 4;

/// 一張辨識的量測
class PerfSample {
  final String mode;
  final int captureMs, nativeMs, inferMs, cycleMs, objects;
  final DateTime at;
  const PerfSample({required this.mode, required this.captureMs, required this.nativeMs, required this.inferMs,
    required this.cycleMs, required this.objects, required this.at});
}

/// 熱狀態（PowerManager.THERMAL_STATUS_*）
String thermalLabel(int s) => switch (s) {
  0 => tr('正常', 'normal'), 1 => tr('輕微', 'light'), 2 => tr('中等', 'moderate'), 3 => tr('嚴重', 'severe'), 4 => tr('危急', 'critical'), 5 => tr('緊急', 'emergency'), 6 => tr('關機', 'shutdown'),
  _ => tr('不支援', 'not supported'),
};

class PerfModeStats {
  final String mode;
  final int n, errors;
  final double nativeMedian, nativeP90, inferMedian, captureMedian, cycleMedian, intervalMedian, objectsAvg;
  /// 3D 畫面每格平均（ms）；沒量到為 null
  final double? uiFrameMs;
  final bool pass;
  /// 不建議的原因（pass 時為空）
  final String reason;
  const PerfModeStats({required this.mode, required this.n, required this.errors, required this.nativeMedian,
    required this.nativeP90, required this.inferMedian, required this.captureMedian, required this.cycleMedian,
    required this.intervalMedian, required this.objectsAvg, required this.uiFrameMs, required this.pass,
    required this.reason});

  String get label => detectorModeParams(mode).label;
  double get updatesPerSec => intervalMedian > 0 ? 1000 / intervalMedian : 0;
  int get ttlMs => detectorTiming(mode, nativeMedian.round()).$2.inMilliseconds;
}

double _pct(List<double> v, double p) {
  if (v.isEmpty) return 0;
  final s = [...v]..sort();
  // 最近秩（nearest-rank）：P50 = 中位數、P90 = 90% 的張數不超過
  final i = (p * s.length).ceil() - 1;
  return s[i.clamp(0, s.length - 1).toInt()];
}

double _median(List<double> v) {
  if (v.isEmpty) return 0;
  final s = [...v]..sort();
  final m = s.length ~/ 2;
  return s.length.isOdd ? s[m] : (s[m - 1] + s[m]) / 2;
}

/// 一個模式的統計與判定。[samples] 只放這個模式、已扣掉暖機的；[intervals] 同一段內相鄰兩張結果的間隔（ms）
PerfModeStats summarizeMode(String mode, List<PerfSample> samples, List<double> intervals,
    {int errors = 0, double? uiFrameMs, double margin = perfMargin}) {
  final p = detectorModeParams(mode);
  final native = [for (final s in samples) s.nativeMs.toDouble()];
  final med = _median(native), p90 = _pct(native, .9);
  final reasons = <String>[];
  if (samples.length < perfMinSamples) reasons.add(tr('樣本不足（${samples.length} 張）', 'not enough samples (${samples.length})'));
  if (errors > 0) reasons.add(tr('辨識錯誤 $errors 次', '$errors detection errors'));
  if (samples.isNotEmpty && med > p.maxMs * margin) {
    reasons.add(tr('每張 ${med.round()} 毫秒，超過 ${(p.maxMs * margin).round()} 毫秒（門檻 ${p.maxMs} 的 ${(margin * 100).round()}%）', '${med.round()} ms per frame, over ${(p.maxMs * margin).round()} ms (${(margin * 100).round()}% of the ${p.maxMs} limit)'));
  } else if (samples.isNotEmpty && p90 > p.maxMs) {
    reasons.add(tr('偶爾太慢（P90 ${p90.round()} 毫秒，門檻 ${p.maxMs}）', 'sometimes too slow (P90 ${p90.round()} ms, limit ${p.maxMs})'));
  }
  if (uiFrameMs != null && uiFrameMs > perfUiFrameLimitMs) reasons.add(tr('3D 畫面每格 ${uiFrameMs.round()} 毫秒，會卡頓', '3D view takes ${uiFrameMs.round()} ms per frame and will stutter'));
  return PerfModeStats(
    mode: mode, n: samples.length, errors: errors, nativeMedian: med, nativeP90: p90,
    inferMedian: _median([for (final s in samples) s.inferMs.toDouble()]),
    captureMedian: _median([for (final s in samples) s.captureMs.toDouble()]),
    cycleMedian: _median([for (final s in samples) s.cycleMs.toDouble()]),
    intervalMedian: _median(intervals),
    objectsAvg: samples.isEmpty ? 0 : samples.map((s) => s.objects).reduce((a, b) => a + b) / samples.length,
    uiFrameMs: uiFrameMs, pass: reasons.isEmpty, reason: reasons.join(tr('；', '; ')));
}

/// 建議：通過的模式裡最高的一個（最高 > 高 > 中 > 低）；都沒通過回傳 null
String? recommendMode(List<PerfModeStats> modes) {
  for (final m in const ['ultra', 'high', 'mid', 'low']) {
    final s = modes.where((x) => x.mode == m).firstOrNull;
    if (s != null && s.pass) return m;
  }
  return null;
}

class PerfReport {
  final DateTime at;
  final String device, backend, accel;
  /// 辨識模型（lite0 / lite1，v2.0.13）
  final String model;
  final int seconds;
  final int thermalStart, thermalMax;
  final double? batteryStart, batteryEnd;
  final List<PerfModeStats> modes;
  final String? recommended;
  const PerfReport({required this.at, required this.device, required this.backend, required this.accel,
    this.model = 'lite0',
    required this.seconds, required this.thermalStart, required this.thermalMax, required this.batteryStart,
    required this.batteryEnd, required this.modes, required this.recommended});

  /// 測試中過熱：熱狀態到「嚴重」以上，或電池升溫 ≥ 5 °C
  bool get hot => thermalMax >= 3 ||
      (batteryStart != null && batteryEnd != null && batteryEnd! - batteryStart! >= 5);

  String get recommendedLabel => recommended == null ? '' : detectorModeParams(recommended!).label;

  /// 一句話的結論（設定頁狀態列、SnackBar）
  String get summary => recommended == null
      ? tr('四種辨識性能都太慢，建議關閉 3D 道路畫面或改用其他辨識硬體', 'All four settings are too slow. Turn off the 3D road view or try other hardware')
      : tr('建議辨識性能「$recommendedLabel」', 'Recommended detection quality: "$recommendedLabel"');

  /// 給使用者看 / 複製的完整報告
  String toText() {
    String f0(double v) => v.round().toString();
    String two(int v) => v.toString().padLeft(2, '0');
    final b = StringBuffer()
      ..writeln(tr('3D 道路畫面效能測試　${at.year}/${two(at.month)}/${two(at.day)} ${two(at.hour)}:${two(at.minute)}', '3D road view performance test  ${at.year}/${two(at.month)}/${two(at.day)} ${two(at.hour)}:${two(at.minute)}'))
      ..writeln(tr('裝置：$device', 'Device: $device'))
      ..writeln(tr('辨識模型：${detectorModelLabel(model)}', 'Model: ${detectorModelLabel(model)}'))
      ..writeln(tr('辨識硬體：$backend（設定：${_accelLabel(accel)}）', 'Hardware: $backend (setting: ${_accelLabel(accel)})'))
      ..writeln(tr('測試：離線（內建實車畫面資料＋合成影像，不連 comma）、'
          'ABBA 輪測 ${perfPlan.length} 段 × ${perfSegment.inSeconds} 秒（每段前 ${perfWarmup.inSeconds} 秒不算），共 $seconds 秒', 'Test: offline (built-in driving data + synthetic images, no comma), ABBA order ${perfPlan.length} parts × ${perfSegment.inSeconds} s (first ${perfWarmup.inSeconds} s of each not counted), $seconds s total'))
      ..writeln(tr('溫度：熱狀態 ${thermalLabel(thermalStart)} → 最高 ${thermalLabel(thermalMax)}'
          '${batteryStart != null && batteryEnd != null ? tr('，電池 ${batteryStart!.toStringAsFixed(1)} → ${batteryEnd!.toStringAsFixed(1)} °C', ', battery ${batteryStart!.toStringAsFixed(1)} → ${batteryEnd!.toStringAsFixed(1)} °C') : ''}', 'Temperature: thermal state ${thermalLabel(thermalStart)} → max ${thermalLabel(thermalMax)}${batteryStart != null && batteryEnd != null ? tr('，電池 ${batteryStart!.toStringAsFixed(1)} → ${batteryEnd!.toStringAsFixed(1)} °C', ', battery ${batteryStart!.toStringAsFixed(1)} → ${batteryEnd!.toStringAsFixed(1)} °C') : ''}'))
      ..writeln();
    for (final m in modes) {
      final p = detectorModeParams(m.mode);
      b
        ..writeln(tr('【${m.label}】推論 ${p.tiles} 次／張｜${m.pass ? tr('✓ 可用', '✓ usable') : tr('✗ 不建議', '✗ not recommended')}', '[${m.label}] ${p.tiles} inference(s) per frame | ${m.pass ? tr('✓ 可用', '✓ usable') : tr('✗ 不建議', '✗ not recommended')}'))
        ..writeln(tr('  原生每張：中位 ${f0(m.nativeMedian)}、P90 ${f0(m.nativeP90)} 毫秒（門檻 ${p.maxMs}）', '  Native per frame: median ${f0(m.nativeMedian)}, P90 ${f0(m.nativeP90)} ms (limit ${p.maxMs})'))
        ..writeln(tr('  推論 ${f0(m.inferMedian)}｜擷取 ${f0(m.captureMedian)}｜一輪 ${f0(m.cycleMedian)} 毫秒', '  Inference ${f0(m.inferMedian)} | capture ${f0(m.captureMedian)} | full cycle ${f0(m.cycleMedian)} ms'))
        ..writeln(tr('  更新間隔 ${f0(m.intervalMedian)} 毫秒（每秒 ${m.updatesPerSec.toStringAsFixed(1)} 次）｜目標存活 ${(m.ttlMs / 1000).toStringAsFixed(1)} 秒', '  Update interval ${f0(m.intervalMedian)} ms (${m.updatesPerSec.toStringAsFixed(1)} per second) | target kept ${(m.ttlMs / 1000).toStringAsFixed(1)} s'))
        ..writeln(tr('  3D 畫面每格 ${m.uiFrameMs == null ? '—' : tr('${m.uiFrameMs!.toStringAsFixed(1)} 毫秒', '${m.uiFrameMs!.toStringAsFixed(1)} ms')}｜平均 ${m.objectsAvg.toStringAsFixed(1)} 個框｜${m.n} 張', '  3D view per frame ${m.uiFrameMs == null ? '—' : tr('${m.uiFrameMs!.toStringAsFixed(1)} 毫秒', '${m.uiFrameMs!.toStringAsFixed(1)} ms')} | ${m.objectsAvg.toStringAsFixed(1)} boxes on average | ${m.n} frames'))
        ..writeln(m.pass ? '' : tr('  原因：${m.reason}\n', '  Reason: ${m.reason}\n'));
    }
    b.writeln(tr('建議：${recommended == null ? summary : tr('辨識性能「$recommendedLabel」', 'detection quality "$recommendedLabel"')}', 'Recommendation: ${recommended == null ? summary : tr('辨識性能「$recommendedLabel」', 'detection quality "$recommendedLabel"')}'));
    if (recommended != null) b.writeln(_why(recommended!));
    b.writeln(tr('說明：離線測試沒有影像串流的解碼與網路負載，判定門檻用 70% 預留差距；'
        '框數是合成畫面的結果，不代表實際辨識率', 'Note: the offline test has no video decoding or network load, so a 70% limit leaves headroom. Box counts come from synthetic images and don\'t show real detection rates'));
    if (hot) b.writeln(tr('注意：測試中手機變熱（降頻），數據偏慢；冷卻後重測或改善散熱，結果會比較好', 'Warning: the phone heated up (throttled) during the test, so the numbers are slow. Retest after it cools down or with better cooling'));
    return b.toString().trimRight();
  }

  String _why(String m) {
    final s = modes.firstWhere((x) => x.mode == m);
    final cover = detectorModeParams(m).tiles == 2 ? tr('左右兩塊，涵蓋兩側車道', 'two tiles, covering both side lanes') : tr('只辨識正中央一塊，兩側車道靠 openpilot 視覺目標（未分類）', 'center tile only; side lanes rely on openpilot vision targets (unclassified)');
    return tr('理由：通過的模式中最高的一個；$cover，每秒更新 ${s.updatesPerSec.toStringAsFixed(1)} 次', 'Why: the highest setting that passed; $cover, ${s.updatesPerSec.toStringAsFixed(1)} updates per second');
  }
}

String _accelLabel(String a) => switch (a) { 'npu' => 'NPU', 'gpu' => 'GPU', 'cpu' => 'CPU', _ => tr('自動', 'Auto') };

/// 辨識模型名稱（v2.0.13；設定、log、效能測試報告共用）
String detectorModelLabel(String m) => switch (m) {
  'lite1' => 'EfficientDet-Lite1',
  _ => 'EfficientDet-Lite0',
};

/// 由所有樣本組出報告：同一模式兩段合併；更新間隔只取同一段內相鄰兩張（跨段的不算）
PerfReport buildPerfReport({required DateTime at, required String device, required String backend,
    required String accel, String model = 'lite0', required int seconds, required List<PerfSample> samples,
    required Map<int, List<PerfSample>> bySegment, required Map<String, int> errors,
    required Map<String, double> uiFrameMs, required int thermalStart, required int thermalMax,
    double? batteryStart, double? batteryEnd}) {
  final modes = <PerfModeStats>[];
  for (final m in const ['ultra', 'high', 'mid', 'low']) {
    final intervals = <double>[];
    for (final seg in bySegment.entries) {
      if (perfPlan[seg.key] != m) continue;
      final list = seg.value;
      for (var i = 1; i < list.length; i++) {
        intervals.add(list[i].at.difference(list[i - 1].at).inMilliseconds.toDouble());
      }
    }
    modes.add(summarizeMode(m, samples.where((s) => s.mode == m).toList(), intervals,
        errors: errors[m] ?? 0, uiFrameMs: uiFrameMs[m]));
  }
  return PerfReport(at: at, device: device, backend: backend, accel: accel, model: model, seconds: seconds,
    thermalStart: thermalStart, thermalMax: math.max(thermalStart, thermalMax), batteryStart: batteryStart,
    batteryEnd: batteryEnd, modes: modes, recommended: recommendMode(modes));
}
