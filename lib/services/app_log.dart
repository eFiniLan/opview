// opview 持久化 log（可分享）
//
// - 攔截所有 debugPrint（連線狀態列、mDNS、網段掃描、WebRTC 等都經由 debugPrint 輸出）
//   以及 Flutter / 平台未捕捉例外，加上時間戳寫入 App 私有目錄的 opview.log
// - 單檔超過 1 MB 輪替成 opview.log.1（最多保留約 2 MB）
// - 只保留最近 3 天：啟動時、每 6 小時、匯出前刪掉 3 天前的行（依每行開頭的時間戳；
//   沒有時間戳的行，例如 codec / app / 例外堆疊，跟著前一個有時間戳的行一起保留或刪除）
//   「下載/opview/」裡分享過的舊檔也只留 3 天內的（MainActivity.shareLog）
// - 分享：合併兩個檔 → Android 存到「下載/opview/」並開啟系統分享選單（通訊軟體、Email…）
//   Android 9 以下沒有 MediaStore Downloads，改分享最後 100 KB 文字
//
// 只記錄連線與資料統計，不記錄定位等個資。
//
// 2026-11-14 效能：原本每一行都在 UI 執行緒同步開檔、寫入、關檔（writeAsStringSync），
// 手機儲存忙碌時單行可能卡到數十 ms（例如設定畫面按按鈕、網段掃描每 10 秒寫 log 時畫面頓一下）。
// 改為先放進記憶體緩衝，flushDelay 後一次非同步寫入；錯誤行立即寫。
// 3 天清理（讀整個檔、逐行比對時間）改在背景 isolate 做。
// 另外記錄卡頓的畫面幀（[jank]），之後的 log 可看出卡在 build（Dart）還是 raster（繪圖）。

import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:opview/common/i18n.dart';

const _channel = MethodChannel('org.dragonpilot.opview/log');
const _maxFileBytes = 1024 * 1024;
const logRetention = Duration(days: 3);

final _lineTsRe = RegExp(r'^(\d{4})-(\d{2})-(\d{2}) (\d{2}):(\d{2}):(\d{2})');
final _startTsRe = RegExp(r'opview start (\d{4})-(\d{2})-(\d{2}) (\d{2}):(\d{2}):(\d{2})');

DateTime? _lineTime(String line) {
  final m = _lineTsRe.firstMatch(line) ?? _startTsRe.firstMatch(line);
  if (m == null) return null;
  int g(int i) => int.parse(m.group(i)!);
  return DateTime(g(1), g(2), g(3), g(4), g(5), g(6));
}

/// 背景 isolate：整份文字做 3 天清理；沒有變動回傳 null
String? _pruneText((String, int) a) {
  final (text, cutoffMs) = a;
  final lines = text.split('\n');
  if (lines.isNotEmpty && lines.last.isEmpty) lines.removeLast();
  final kept = pruneLogLines(lines, DateTime.fromMillisecondsSinceEpoch(cutoffMs));
  if (kept.length == lines.length) return null;
  return kept.isEmpty ? '' : '${kept.join('\n')}\n';
}

/// 卡頓幀統計：累積 [window] 內超過 [threshold] 的幀，每段時間最多記一行
@visibleForTesting
class JankTracker {
  static const threshold = Duration(milliseconds: 80);
  static const window = Duration(seconds: 2);
  int count = 0;
  Duration worst = Duration.zero, worstBuild = Duration.zero, worstRaster = Duration.zero;

  /// 加入一幀；回傳 true 表示是卡頓幀
  bool add(Duration total, Duration build, Duration raster) {
    if (total < threshold) return false;
    count++;
    if (total > worst) { worst = total; worstBuild = build; worstRaster = raster; }
    return true;
  }

  /// 輸出一行並歸零；沒有卡頓幀回傳 null
  String? take() {
    if (count == 0) return null;
    final s = '[jank] $count 幀超過 ${threshold.inMilliseconds} ms，最長 ${worst.inMilliseconds} ms'
        '（build ${worstBuild.inMilliseconds} ms / raster ${worstRaster.inMilliseconds} ms）';
    count = 0;
    worst = worstBuild = worstRaster = Duration.zero;
    return s;
  }
}

/// 刪掉 [cutoff] 之前的行；沒有時間戳的行跟著前一個有時間戳的行走
/// （檔案開頭沒有時間戳的行，跟著第一個有時間戳的行走）。回傳保留的行。
@visibleForTesting
List<String> pruneLogLines(List<String> lines, DateTime cutoff) {
  final out = <String>[];
  final leading = <String>[];
  bool? keep;
  for (final l in lines) {
    final t = _lineTime(l);
    if (t != null) {
      final k = !t.isBefore(cutoff);
      if (keep == null && k) out.addAll(leading);
      keep = k;
    } else if (keep == null) {
      leading.add(l);
      continue;
    }
    if (keep) out.add(l);
  }
  return out;
}

class AppLog {
  AppLog._();
  static final AppLog instance = AppLog._();

  File? _file;
  final List<String> _pending = []; // init 完成前先暫存
  int _writesSinceCheck = 0;
  /// 緩衝多久寫一次檔
  static const flushDelay = Duration(milliseconds: 500);
  final _buf = StringBuffer();
  Timer? _flushTimer;
  /// 檔案操作依序執行（寫入、輪替、清理、刪除不會交錯）
  Future<void> _io = Future.value();
  final _jank = JankTracker();
  Timer? _jankTimer;
  bool _jankInstalled = false;
  DebugPrintCallback? _origDebugPrint;
  Timer? _pruneTimer;

  /// 在 main() 最前面呼叫：攔截 debugPrint 與未捕捉例外
  void install() {
    if (_origDebugPrint != null) return;
    _origDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      _origDebugPrint!(message, wrapWidth: wrapWidth);
      if (message != null) add(message);
    };
    final prevFlutterError = FlutterError.onError;
    FlutterError.onError = (details) {
      add('[error] ${details.exceptionAsString()}\n${details.stack ?? ''}');
      prevFlutterError?.call(details);
    };
    PlatformDispatcher.instance.onError = (error, stack) {
      add('[error] uncaught: $error\n$stack');
      return false; // 交回預設處理
    };
    _installJankMonitor();
  }

  /// 記錄卡頓幀：每 2 秒最多一行「[jank] N 幀超過 80 ms，最長 …（build / raster）」
  void _installJankMonitor() {
    if (_jankInstalled) return;
    _jankInstalled = true;
    SchedulerBinding.instance.addTimingsCallback((timings) {
      var any = false;
      for (final t in timings) {
        any = _jank.add(t.totalSpan, t.buildDuration, t.rasterDuration) || any;
      }
      if (any) {
        _jankTimer ??= Timer(JankTracker.window, () {
          _jankTimer = null;
          final s = _jank.take();
          if (s != null) add(s);
        });
      }
    });
  }

  /// 取得 App 私有目錄、寫入啟動資訊
  Future<void> init() async {
    try {
      final dir = await _channel.invokeMethod<String>('dir');
      if (dir == null) return;
      _file = File('$dir/opview.log');
      unawaited(_pruneOld());
      _pruneTimer ??= Timer.periodic(const Duration(hours: 6), (_) => unawaited(_pruneOld()));
      final info = await _channel.invokeMapMethod<String, dynamic>('info') ?? const {};
      _writeRaw('\n========== opview start ${_ts()} ==========');
      _writeRaw('app ${info['version'] ?? '?'} (${info['build'] ?? '?'}) · '
          '${info['manufacturer'] ?? '?'} ${info['model'] ?? '?'} · Android ${info['release'] ?? '?'} (SDK ${info['sdk'] ?? '?'})');
      for (final l in _pending) {
        _writeRaw(l);
      }
      _pending.clear();
      // 上次程式怎麼結束的（閃退 / ANR / 被系統回收…），見 MainActivity.lastExitReport
      try {
        final exits = await _channel.invokeListMethod<String>('lastExit');
        for (final l in exits ?? const <String>[]) {
          _writeRaw(l);
        }
      } catch (e) {
        _writeRaw('prev exit 查詢失敗：$e');
      }
      // H.264 解碼器能力：c2.qti 若不支援 1928×1208，WebRTC 會退回軟體解碼（每幀約 120 ms）
      try {
        final codecs = await _channel.invokeListMethod<String>('codecs', {'width': 1928, 'height': 1208});
        for (final c in codecs ?? const <String>[]) {
          _writeRaw('codec $c');
        }
      } catch (e) {
        _writeRaw('codec 查詢失敗：$e');
      }
    } on MissingPluginException {
      // 非 Android（測試 / iOS）：只保留 debugPrint
    } on PlatformException {
      // best-effort
    }
  }

  String _ts() {
    final n = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    final ms = n.millisecond.toString().padLeft(3, '0');
    return '${n.year}-${two(n.month)}-${two(n.day)} ${two(n.hour)}:${two(n.minute)}:${two(n.second)}.$ms';
  }

  void add(String message) {
    final line = '${_ts()} $message';
    if (_file == null) {
      if (_pending.length < 500) _pending.add(line);
      return;
    }
    _writeRaw(line);
  }

  void _writeRaw(String line) {
    if (_file == null) return;
    _buf.writeln(line);
    if (line.contains('[error]')) {
      unawaited(flush()); // 例外馬上寫，萬一接著閃退也留得住
    } else {
      _flushTimer ??= Timer(flushDelay, () => unawaited(flush()));
    }
  }

  /// 把緩衝寫進檔案（非同步、依序）；App 進背景、分享前呼叫
  Future<void> flush() {
    _flushTimer?.cancel();
    _flushTimer = null;
    final f = _file;
    if (f == null || _buf.isEmpty) return _io;
    final text = _buf.toString();
    _buf.clear();
    return _io = _io.then((_) async {
      try {
        await f.writeAsString(text, mode: FileMode.append, flush: false);
        if (++_writesSinceCheck >= 20) {
          _writesSinceCheck = 0;
          if (await f.exists() && await f.length() > _maxFileBytes) {
            final old = File('${f.path}.1');
            if (await old.exists()) await old.delete();
            await f.rename(old.path);
          }
        }
      } catch (_) {
        // 磁碟滿 / 權限：放棄這批，不影響 App
      }
    });
  }

  /// 只保留最近 3 天（見檔頭說明）；讀檔與逐行比對在背景 isolate
  Future<void> _pruneOld() {
    final f = _file;
    if (f == null) return _io;
    final cutoff = DateTime.now().subtract(logRetention);
    return _io = _io.then((_) async {
      for (final p in ['${f.path}.1', f.path]) {
        final x = File(p);
        try {
          if (!await x.exists()) continue;
          if ((await x.lastModified()).isBefore(cutoff)) { await x.delete(); continue; } // 整檔都是 3 天前
          final out = await compute(_pruneText, (await x.readAsString(), cutoff.millisecondsSinceEpoch));
          if (out != null) await x.writeAsString(out, flush: true);
        } catch (_) {
          // best-effort
        }
      }
    });
  }

  /// 合併 opview.log.1 + opview.log 成分享用檔案，回傳路徑
  Future<String?> export() async {
    final f = _file;
    if (f == null) return null;
    await _pruneOld();
    await flush();
    final out = File('${f.parent.path}/opview-log-${_stamp()}.txt');
    final sink = out.openWrite();
    for (final p in ['${f.path}.1', f.path]) {
      final src = File(p);
      if (await src.exists()) await sink.addStream(src.openRead());
    }
    await sink.close();
    // 清掉舊的匯出檔，只留這一份
    await for (final e in f.parent.list()) {
      if (e is File && e.path != out.path && e.path.contains('opview-log-')) {
        try { await e.delete(); } catch (_) {}
      }
    }
    return out.path;
  }

  String _stamp() {
    final n = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${n.year}${two(n.month)}${two(n.day)}-${two(n.hour)}${two(n.minute)}${two(n.second)}';
  }

  /// 匯出並開啟系統分享；回傳給使用者看的結果文字
  Future<String> share() async {
    add('[opview] log shared');
    final path = await export();
    if (path == null) return tr('此平台不支援 log 檔', 'Log files are not supported on this platform');
    try {
      final r = await _channel.invokeMethod<String>('share', path) ?? 'error';
      if (r.startsWith('ok:')) return tr('已存到 ${r.substring(3)}，並開啟分享', 'Saved to ${r.substring(3)} and opened sharing');
      if (r == 'text') return tr('已用文字分享（Android 9 以下只含最後 100 KB）', 'Shared as text (Android 9 or older: last 100 KB only)');
      return tr('分享失敗：$r', 'Share failed: $r');
    } on PlatformException catch (e) {
      return tr('分享失敗：${e.message}', 'Share failed: ${e.message}');
    } on MissingPluginException {
      return tr('此平台不支援分享', 'Sharing is not supported on this platform');
    }
  }

  /// 清除 log 檔
  Future<void> clear() async {
    final f = _file;
    if (f == null) return;
    _flushTimer?.cancel();
    _flushTimer = null;
    _buf.clear();
    await (_io = _io.then((_) async {
      for (final p in [f.path, '${f.path}.1']) {
        final x = File(p);
        if (await x.exists()) await x.delete();
      }
    }));
    add('[opview] log cleared');
  }
}
