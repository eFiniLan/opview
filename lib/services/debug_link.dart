// 專業除錯模式（2026-11-27）：頻寬、延遲、0–120 m 雷達點雲
//
// ■ 通道
//   主通道「data」（可靠、有序）完全不變；除錯模式另外開一條「opviewDebug」（2026-11-28 起同樣可靠、有序，見 webrtc_client.dart），
//   comma 端 webrtcd 在這條送 opviewDebug（10 Hz 點雲）、opviewDebugStats（1 Hz 統計）、回 opviewDebugPong。
//   格式見 comma 端 webrtcd.py 的「opview 專業除錯模式」註解。
//
// ■ 對時（類 NTP）
//   手機每秒送 ping{t0 = 手機時鐘 µs}，comma 收到立刻回 pong{t0, tc = comma 單調時鐘 ns}，手機收到記 t1。
//   RTT = t1 − t0；時鐘差 offset = tc − (t0 + t1) / 2（假設去回對稱）。
//   取最近 [syncSamples] 次裡 RTT 最小的那次（排隊最少、最接近對稱）；誤差上限 = 那次 RTT / 2。
//
// ■ 端到端延遲
//   主通道每筆訊息帶 logMonoTime（comma 發佈該訊息的時間）：延遲 = 手機收到時間 − (logMonoTime − offset)。
//   包含 comma 端 webrtcd 排隊 + 網路 + 手機收到前的處理，不含手機畫面繪製。依 service 分開算 p50 / p95 / 最大。
//   除錯通道的 opviewDebug 也算一次（t = comma 送出時間）：主通道延遲遠大於除錯通道 → 主通道在排隊（隊頭阻塞）。
//
// ■ 頻寬
//   comma 端：opviewDebugStats 的 svc（主通道每個 service 實際送出的 bytes）。
//   手機端：getStats 的 data-channel（每條通道收到的 bytes）、inbound-rtp（影像）。

import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:opview/common/i18n.dart';

/// comma 端回報的除錯通道狀態（主通道 opviewDebugHealth）
class DebugHealth {
  final bool attached;
  final String? state;
  final int? buf;
  final int sent;
  final double? idle;
  final String err;
  const DebugHealth({required this.attached, this.state, this.buf, this.sent = 0, this.idle, this.err = ''});
}

/// 除錯點雲的一個點（comma 端 radarTracks 原始欄位；y 已轉成右正，同 RadarPoint）
/// 新版 openpilot / opendbc 的 RadarPoint 只有 trackId / dRel / yRel / vRel（aRel / yvRel / measured 已移進 deprecated，
/// 所有點都是真實點）→ comma 端每點只送 4 個值，a / yv / measured 為 null。
/// 舊版（dplcc、dp0111pre）才有 measured（Toyota：VALID = true；分數 > 50 保留的點 = false）。
class DebugTrack {
  final int id;
  final double d, y, v;
  final double? a, yv;
  /// measured：true / false（舊版 RadarPoint）；null = 新版沒有這個欄位（全部是真實點）
  final bool? measured;
  const DebugTrack(this.id, this.d, this.y, this.v, this.a, this.yv, this.measured);
}

/// 錯誤 / 程序事件（errorLogMessage、managerState），App 關閉前一直保留
class DebugEvent {
  /// 手機收到的時間
  final DateTime at;
  /// comma 端記錄的時間（errorLogMessage 的 created；程序事件為 null）
  final DateTime? commaAt;
  /// true = 程序異常（應該在跑卻停了 / exitCode ≠ 0）或 ERROR 以上的錯誤
  final bool severe;
  /// 一行摘要：程序名稱 + 訊息
  final String title;
  /// 完整內容（traceback 等），可能是空字串
  final String detail;
  const DebugEvent(this.at, this.commaAt, this.severe, this.title, this.detail);
}

/// 轉向角、橫向加速度（opviewDebugLat，10 Hz；同 Candy0707 sunnypilot developer_ui 右側欄位）
class DebugLat {
  /// carState.steeringAngleDeg（°）、steeringPressed、carControl.latActive（null = 讀不到）
  final double? steeringAngle;
  final bool steeringPressed;
  final bool? latActive;
  /// torque / angle / pid / other（controlsState.lateralControlState）
  final String mode;
  /// 目標轉向角（angle、pid 才有）
  final double? desiredAngle;
  /// 實際 / 目標橫向加速度（m/s²，已扣 roll）
  final double? latAccel, desiredLatAccel;
  const DebugLat(this.steeringAngle, this.steeringPressed, this.latActive, this.mode, this.desiredAngle,
      this.latAccel, this.desiredLatAccel);
}

/// 裝置狀態（opviewDebugDev，1 Hz；deviceState）
class DebugDevice {
  /// CPU 溫度（cpuTempC 最高的一顆，°C）、maxTempC（風扇控制用的最高溫，°C）
  final double? cpuTemp, maxTemp;
  /// RAM 使用量、風扇轉速比例（fanSpeedPercentDesired）、磁碟剩餘（%）
  final double? memPercent, fanPercent, freePercent;
  const DebugDevice(this.cpuTemp, this.maxTemp, this.memPercent, this.fanPercent, this.freePercent);
}

/// comma 的 onroadEvents（opviewDebugEvents）裡的一個事件
class OnroadEventItem {
  /// EventName（例如 steerOverride）
  final String name;
  /// 類型旗標：e enable、n noEntry、w warning、u userDisable、s softDisable、i immediateDisable、
  /// p preEnable、P permanent、L overrideLateral、G overrideLongitudinal
  final String flags;
  /// 來自 onroadEventsSP（新版 sunnypilot）
  final bool sp;
  const OnroadEventItem(this.name, this.flags, {this.sp = false});
}

/// 雷達點是不是動態目標：絕對速度 |vEgo + vRel| ≥ [radarMovingMinMs]（1 m/s = 3.6 km/h）。
/// 靜態 = 路邊護欄、號誌桿、停住的車等；動態 = 行進中的車。
const radarMovingMinMs = 1.0;
bool radarPointMoving(double vRel, double vEgo) => (vEgo + vRel).abs() >= radarMovingMinMs;

/// 一個 service 的延遲統計（ms）
class LatencyStat {
  final int n;
  final double p50, p95, max;
  const LatencyStat(this.n, this.p50, this.p95, this.max);
}

/// 一個 service 的頻寬（comma 端實際送出）
class ServiceRate {
  final double hz, kbps;
  const ServiceRate(this.hz, this.kbps);
}

class _Sync {
  final int atUs, rttUs, offsetUs;
  const _Sync(this.atUs, this.rttUs, this.offsetUs);
}

class DebugLink extends ChangeNotifier {
  /// App 共用的一份（ConnectionManager 寫入、道路畫面 / 直向面板顯示）
  static final DebugLink instance = DebugLink();

  static const syncSamples = 20;
  /// 錯誤 / 程序事件最多保留幾筆（App 關閉才清空；重新連線、關閉除錯模式都不清）
  static const maxEvents = 300;
  static const latencyWindowUs = 10 * 1000000;
  static const _notifyIntervalUs = 200000; // 畫面最多 5 Hz 更新

  DebugLink({Stopwatch? clock}) : _clock = clock ?? (Stopwatch()..start());
  final Stopwatch _clock;
  int get nowUs => _clock.elapsedMicroseconds;

  bool _enabled = false;
  bool get enabled => _enabled;

  /// 送出除錯通道訊息（ConnectionManager 設定）
  Future<bool> Function(String text)? sender;
  /// 手機端原始累計統計（ConnectionManager 設定）
  Future<Map<String, dynamic>?> Function()? statsSource;

  Timer? _timer;
  bool _tickBusy = false;
  int _lastNotifyUs = 0;
  bool _dirty = false;

  // -- 對時 --
  final List<_Sync> _syncs = [];
  int pingsSent = 0, pongs = 0;
  /// comma 時鐘 − 手機時鐘（µs）；尚未對時 = null
  int? offsetUs;
  double? rttMs, bestRttMs;

  // -- 點雲 --
  List<DebugTrack> tracks = const [];
  /// 顯示設定「專業模式 → 雷達點」：all 全部、moving 只動態、static 只靜態（app.dart 同步）
  String radarFilter = 'all';
  /// 本車速度（m/s，ConnectionManager 設定；判斷動態 / 靜態用）
  double Function()? vEgoSource;

  /// 依 [radarFilter] 過濾後的點（道路畫面與除錯區塊俯視圖共用）
  List<DebugTrack> get filteredTracks {
    if (radarFilter == 'all') return tracks;
    final v = vEgoSource?.call() ?? 0.0;
    final moving = radarFilter == 'moving';
    return [for (final t in tracks) if (radarPointMoving(t.v, v) == moving) t];
  }
  String trackSrc = '';
  int trackTotal = 0, trackCut = 0, trackAgeMs = -1;
  int? _lastSeq;
  int frames = 0, lostFrames = 0;
  double frameHz = 0;
  int _framesWin = 0, _lostWin = 0;
  double lostPct = 0;
  int? _lastFrameUs;
  /// 除錯通道本身的延遲（comma 送出 → 手機收到），用來和主通道比對
  final List<(int, double)> _frameLat = [];
  LatencyStat? frameLatency;

  // -- 主通道端到端延遲 --
  final Map<String, List<(int, double)>> _lat = {};
  Map<String, LatencyStat> latency = const {};

  // -- 加速度趨勢（opviewDebugAccel，20 Hz，最近 [accelWindowUs]）--
  static const accelWindowUs = 10 * 1000000;
  /// (手機收到時間 µs, aEgo, 控制命令 accel, 實際送出 accel)，m/s²
  final List<(int, double?, double?, double?)> accel = [];
  /// 每收到一筆加 1：趨勢圖只重畫畫布（不重建整個面板）
  final ValueNotifier<int> accelTick = ValueNotifier(0);

  // -- 轉向角、橫向加速度（opviewDebugLat）--
  DebugLat? lat;
  int? _latAtUs;
  /// 每收到一筆加 1（道路畫面右側欄位只隨這個重建）
  final ValueNotifier<int> latTick = ValueNotifier(0);
  /// 超過 1 秒沒有新資料 = null
  DebugLat? get latFresh => _latAtUs != null && nowUs - _latAtUs! < 1000000 ? lat : null;

  // -- 裝置狀態（opviewDebugDev）--
  DebugDevice? device;
  int? _deviceAtUs;
  /// 超過 5 秒沒收到 = 過期（deviceState 每秒送一次）
  bool get deviceFresh => _deviceAtUs != null && nowUs - _deviceAtUs! < 5000000;

  // -- comma onroadEvents（selfdrived 每秒或有變化時發一次）--
  List<OnroadEventItem> onroadEvents = const [];
  /// 有沒有收過 onroadEventsSP（dp 分支沒有）
  bool hasSpEvents = false;
  int? _onroadAtUs;
  /// 超過 3 秒沒收到（selfdrived 至少每秒發一次）= 資料過期
  bool get onroadEventsFresh => _onroadAtUs != null && nowUs - _onroadAtUs! < 3000000;

  // -- 錯誤 / 程序事件（新的在前）--
  final List<DebugEvent> events = [];
  int errorCount = 0, procCount = 0, errorsDroppedByComma = 0;

  // -- comma 端統計 --
  Map<String, ServiceRate> commaServices = const {};
  double commaMainKbps = 0, commaDebugKbps = 0;
  int commaDebugDrop = 0, commaCongestion = 0, commaSkipped = 0;
  double commaLoopMaxMs = 0;
  int? commaBuffered;
  /// 這一筆雷達軌跡 measured 的點數；null = 新版 RadarPoint 沒有 measured（全部是真實點）
  int? commaTrackMeasured;
  double commaTrackHz = 0;
  int? _lastStatsUs;
  int congestionTotal = 0, skippedTotal = 0;

  // -- comma 回報的除錯通道狀態（主通道 opviewDebugHealth，每 2 秒；2026-11-28）--
  DebugHealth? health;
  int? _healthAtUs;
  int? _reopenAtUs; // null = 這段連線還沒重開過（不能用 0：時鐘從 App 啟動算起，開頭 15 秒內會被誤擋）
  int _reopens = 0;
  static const _reopenGapUs = 15000000, _maxReopens = 5;

  /// 最近 6 秒內有收到 comma 的狀態回報
  DebugHealth? get freshHealth => health != null && _healthAtUs != null && nowUs - _healthAtUs! < 6000000 ? health : null;

  // 主通道有沒有在收資料：沒連線（OFFLINE / 重連中）時不顯示除錯通道的問題，避免「未回應」誤報。
  // 連上後先等主通道收到 300 筆（約 2 秒）再判斷，給除錯通道建立的時間。
  int _mainCount = 0;
  int? _mainAtUs;
  static const _mainGapUs = 3000000, _mainWarmup = 300;
  bool get mainFlowing => _mainAtUs != null && nowUs - _mainAtUs! < _mainGapUs && _mainCount >= _mainWarmup;

  /// 標題用的簡短狀態（無回應 / 已中斷 / 卡住）；正常或沒連線時為 null。詳細原因見 commaProblem（log、分享報告）
  String? get commaStatus {
    if (commaResponding || !mainFlowing) return null;
    final h = freshHealth;
    if (h == null) return tr('無回應', 'no response');
    return h.attached ? tr('卡住', 'stuck') : tr('已中斷', 'lost');
  }

  /// comma 端沒回應時的詳細說明（log、分享報告用）；有回應或沒連線時為 null
  String? get commaProblem {
    if (commaResponding || !mainFlowing) return null;
    final h = freshHealth;
    if (h == null) return tr('comma 未回應除錯通道（webrtcd 未更新？）', 'No response on the comma debug channel (webrtcd not updated?)');
    if (!h.attached) return tr('comma 端除錯通道已中斷${h.err.isEmpty ? '' : tr('：${h.err}', ': ${h.err}')}', 'The comma debug channel was lost${h.err.isEmpty ? '' : tr('：${h.err}', ': ${h.err}')}');
    final idle = h.idle == null ? '' : tr('，${h.idle!.toStringAsFixed(0)} 秒沒送出', ', nothing sent for ${h.idle!.toStringAsFixed(0)} s');
    final buf = h.buf == null ? '' : tr('，佇列 ${h.buf} B', ', queue ${h.buf} B');
    return tr('comma 端除錯通道卡住（${h.state ?? '?'}$buf$idle）${h.err.isEmpty ? '' : tr('：${h.err}', ': ${h.err}')}', 'The comma debug channel is stuck (${h.state ?? '?'}$buf$idle)${h.err.isEmpty ? '' : tr('：${h.err}', ': ${h.err}')}');
  }

  /// 主通道的 opviewDebugHealth；回傳 true = comma 說除錯通道已中斷，呼叫端應重開除錯通道（每 15 秒最多一次，每段連線最多 5 次）
  bool onHealth(String text) {
    if (!_enabled) return false;
    Object? j;
    try {
      j = jsonDecode(text);
    } catch (_) {
      return false;
    }
    if (j is! Map) return false;
    final h = DebugHealth(
      attached: j['attached'] == true,
      state: j['state'] is String ? j['state'] as String : null,
      buf: j['buf'] is num ? (j['buf'] as num).toInt() : null,
      sent: j['sent'] is num ? (j['sent'] as num).toInt() : 0,
      idle: _dbl(j['idle']),
      err: j['err'] is String ? j['err'] as String : '',
    );
    final changed = health == null || health!.attached != h.attached || health!.err != h.err;
    health = h;
    _healthAtUs = nowUs;
    if (changed) {
      debugPrint('[opview] comma 除錯通道狀態：${h.attached ? '連著' : '已中斷'} ${h.state ?? ''}'
          '${h.err.isEmpty ? '' : '（${h.err}）'}');
      _dirty = true;
    }
    if (h.attached || commaResponding) return false;
    final now = nowUs;
    if (_reopens >= _maxReopens || (_reopenAtUs != null && now - _reopenAtUs! < _reopenGapUs)) return false;
    _reopenAtUs = now;
    _reopens++;
    return true;
  }

  // -- 手機端統計（每秒差值）--
  Map<String, double> phoneChannelKbps = const {};
  double phoneVideoKbps = 0, phoneTotalKbps = 0;
  double? iceRttMs, videoFps, jitterMs;
  int videoDroppedPerSec = 0, videoLostPerSec = 0;
  Map<String, dynamic>? _prevStats;
  int? _prevStatsUs;

  /// 開 / 關除錯模式（ConnectionManager 呼叫）
  void setEnabled(bool on) {
    if (_enabled == on) return;
    _enabled = on;
    _timer?.cancel();
    _timer = null;
    reset();
    if (on) _timer = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
    notifyListeners();
  }

  /// 重新連線：清掉上一段連線的狀態（comma 時鐘基準、序號、累計統計都會變）
  void reset() {
    _syncs.clear();
    pingsSent = pongs = 0;
    offsetUs = null;
    rttMs = bestRttMs = null;
    tracks = const [];
    trackSrc = '';
    trackTotal = trackCut = 0;
    trackAgeMs = -1;
    _lastSeq = null;
    frames = lostFrames = _framesWin = _lostWin = 0;
    frameHz = lostPct = 0;
    _lastFrameUs = null;
    _frameLat.clear();
    frameLatency = null;
    accel.clear();
    lat = null;
    _latAtUs = null;
    onroadEvents = const [];
    hasSpEvents = false;
    device = null;
    _deviceAtUs = null;
    _onroadAtUs = null;
    _lat.clear();
    latency = const {};
    commaServices = const {};
    commaMainKbps = commaDebugKbps = commaLoopMaxMs = commaTrackHz = 0;
    commaDebugDrop = commaCongestion = commaSkipped = 0;
    commaTrackMeasured = null;
    commaBuffered = null;
    _lastStatsUs = null;
    congestionTotal = skippedTotal = 0;
    phoneChannelKbps = const {};
    phoneVideoKbps = phoneTotalKbps = 0;
    iceRttMs = videoFps = jitterMs = null;
    videoDroppedPerSec = videoLostPerSec = 0;
    _prevStats = null;
    _prevStatsUs = null;
    health = null;
    _healthAtUs = null;
    _reopenAtUs = null;
    _reopens = 0;
    _mainCount = 0;
    _mainAtUs = null;
    _dirty = true;
  }

  /// comma 端有沒有回應除錯通道（最近 3 秒內收到點雲或統計）
  bool get commaResponding {
    final t = _lastFrameUs ?? _lastStatsUs;
    return t != null && nowUs - t < 3000000;
  }

  // ---------------------------------------------------------------------------
  // 主通道訊息（ConnectionManager._listenData 每筆呼叫；只在除錯模式開啟時）

  void onMainMessage(String type, int logMonoTimeNs, int arrivalUs) {
    if (!_enabled) return;
    final t = nowUs;
    if (_mainAtUs == null || t - _mainAtUs! >= _mainGapUs) _mainCount = 0;
    _mainCount++;
    _mainAtUs = t;
    final off = offsetUs;
    if (off == null) return;
    final ms = (arrivalUs - (logMonoTimeNs ~/ 1000 - off)) / 1000;
    (_lat[type] ??= []).add((arrivalUs, ms));
  }

  // ---------------------------------------------------------------------------
  // 除錯通道訊息

  void onDebugMessage(String text, {int? arrivalUs}) {
    if (!_enabled) return;
    final t1 = arrivalUs ?? nowUs;
    Object? j;
    try {
      j = jsonDecode(text);
    } catch (_) {
      return;
    }
    if (j is! Map) return;
    switch (j['type']) {
      case 'opviewDebugPong':
        _onPong(j, t1);
      case 'opviewDebug':
        _onFrame(j, t1);
      case 'opviewDebugStats':
        _onStats(j, t1);
      case 'opviewDebugErr':
        _onErr(j);
      case 'opviewDebugProc':
        _onProc(j);
      case 'opviewDebugAccel':
        _onAccel(j, t1);
        return; // 20 Hz：只通知趨勢圖，不觸發整個面板重建
      case 'opviewDebugDev':
        device = DebugDevice(_dbl(j['cpu']), _dbl(j['max']), _dbl(j['mem']), _dbl(j['fan']), _dbl(j['free']));
        _deviceAtUs = t1;
        _dirty = true;
      case 'opviewDebugEvents':
        List<OnroadEventItem> parse(Object? v, bool sp) => [
              if (v is List)
                for (final e in v)
                  if (e is List && e.isNotEmpty) OnroadEventItem('${e[0]}', e.length > 1 ? '${e[1]}' : '', sp: sp),
            ];
        hasSpEvents = j['sp'] is List;
        onroadEvents = [...parse(j['ev'], false), ...parse(j['sp'], true)];
        _onroadAtUs = t1;
        _dirty = true;
      case 'opviewDebugLat':
        lat = DebugLat(_dbl(j['sa']), j['sp'] == 1 || j['sp'] == true, j['la'] == null ? null : (j['la'] == 1 || j['la'] == true),
            '${j['mode'] ?? 'other'}', _dbl(j['dsa']), _dbl(j['lat']), _dbl(j['dlat']));
        _latAtUs = t1;
        latTick.value++;
        return;
    }
    _maybeNotify();
  }

  void _onPong(Map j, int t1) {
    final t0 = j['t0'], tc = j['tc'];
    if (t0 is! int || tc is! int || t0 > t1) return;
    pongs++;
    final rtt = t1 - t0;
    final s = _Sync(t1, rtt, tc ~/ 1000 - (t0 + t1) ~/ 2);
    _syncs.add(s);
    if (_syncs.length > syncSamples) _syncs.removeAt(0);
    var best = _syncs.first;
    for (final x in _syncs) {
      if (x.rttUs < best.rttUs) best = x;
    }
    offsetUs = best.offsetUs;
    rttMs = rtt / 1000;
    bestRttMs = best.rttUs / 1000;
    _dirty = true;
  }

  void _onFrame(Map j, int t1) {
    final seq = j['seq'];
    if (seq is int) {
      final last = _lastSeq;
      if (last != null && seq > last + 1) {
        lostFrames += seq - last - 1;
        _lostWin += seq - last - 1;
      }
      if (last == null || seq > last) _lastSeq = seq;
    }
    frames++;
    _framesWin++;
    _lastFrameUs = t1;
    trackSrc = '${j['src'] ?? ''}';
    trackTotal = _int(j['n']);
    trackCut = _int(j['cut']);
    trackAgeMs = j['age'] is num ? (j['age'] as num).toInt() : -1;
    final pts = j['pts'];
    final out = <DebugTrack>[];
    if (pts is List) {
      for (final p in pts) {
        if (p is! List || p.length < 4) continue;
        final d = _dbl(p[1]), y = _dbl(p[2]), v = _dbl(p[3]);
        if (d == null || y == null || v == null) continue;
        final m = p.length > 6 ? p[6] : null;
        out.add(DebugTrack(_int(p[0]), d, -y, v, p.length > 4 ? _dbl(p[4]) : null,
            p.length > 5 ? _dbl(p[5]) : null, m == null ? null : m == 1 || m == true));
      }
    }
    tracks = out;
    final off = offsetUs;
    final t = j['t'];
    if (off != null && t is int) _frameLat.add((t1, (t1 - (t ~/ 1000 - off)) / 1000));
    _dirty = true;
  }

  void _onAccel(Map j, int t1) {
    accel.add((t1, _dbl(j['e']), _dbl(j['c']), _dbl(j['o'])));
    final cutoff = t1 - accelWindowUs;
    var drop = 0;
    while (drop < accel.length && accel[drop].$1 < cutoff) {
      drop++;
    }
    if (drop > 0) accel.removeRange(0, drop);
    if (accel.length > 500) accel.removeRange(0, accel.length - 500);
    accelTick.value++;
  }

  void _addEvent(DebugEvent e) {
    events.insert(0, e);
    if (events.length > maxEvents) events.removeRange(maxEvents, events.length);
    _dirty = true;
  }

  void _onErr(Map j) {
    errorCount++;
    errorsDroppedByComma += _int(j['drop']);
    final wall = j['wall'];
    final commaAt = wall is num ? DateTime.fromMillisecondsSinceEpoch((wall * 1000).round()) : null;
    final d = '${j['d'] ?? ''}';
    final msg = '${j['msg'] ?? ''}';
    final src = '${j['src'] ?? ''}';
    final exc = '${j['exc'] ?? ''}';
    final lvl = '${j['lvl'] ?? ''}';
    _addEvent(DebugEvent(DateTime.now(), commaAt, lvl != 'WARNING',
        '${d.isEmpty ? '' : tr('$d：', '$d: ')}${msg.split('\n').first}',
        [if (lvl.isNotEmpty || src.isNotEmpty) '$lvl ${src.isEmpty ? '' : '($src)'}'.trim(), msg, if (exc.isNotEmpty) exc]
            .join('\n')));
  }

  void _onProc(Map j) {
    procCount++;
    final name = '${j['name'] ?? '?'}';
    final running = j['running'] == true, should = j['should'] == true;
    final exit = _int(j['exit']);
    final abnormal = should && !running;
    final state = running ? tr('執行中', 'running') : (should ? tr('停止（應該在執行）', 'stopped (should be running)') : tr('停止', 'stopped'));
    _addEvent(DebugEvent(DateTime.now(), null, abnormal || exit != 0,
        tr('程序 $name $state${exit != 0 ? tr('，exitCode $exit${exit == -11 ? tr('（segfault）', ' (segfault)') : exit == -6 ? tr('（abort）', ' (abort)') : exit == -9 ? tr('（被終止）', ' (killed)') : ''}', ', exitCode $exit${exit == -11 ? tr('（segfault）', ' (segfault)') : exit == -6 ? tr('（abort）', ' (abort)') : exit == -9 ? tr('（被終止）', ' (killed)') : ''}') : ''}', 'process $name $state${exit != 0 ? tr('，exitCode $exit${exit == -11 ? tr('（segfault）', ' (segfault)') : exit == -6 ? tr('（abort）', ' (abort)') : exit == -9 ? tr('（被終止）', ' (killed)') : ''}', ', exitCode $exit${exit == -11 ? tr('（segfault）', ' (segfault)') : exit == -6 ? tr('（abort）', ' (abort)') : exit == -9 ? tr('（被終止）', ' (killed)') : ''}') : ''}'),
        'running=$running shouldBeRunning=$should exitCode=$exit'));
  }

  /// 分享用的完整報告（摘要 + 全部錯誤 / 程序事件）
  String report({String header = ''}) {
    String two(int v) => v.toString().padLeft(2, '0');
    String ts(DateTime t) => '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
    final b = StringBuffer()
      ..writeln(tr('opview 專業除錯模式報告 ${ts(DateTime.now())}', 'opview pro debug report ${ts(DateTime.now())}'))
      ..writeln(header)
      ..writeln(tr('== 連線摘要 ==', '== Connection =='))
      ..writeln(summary())
      ..writeln()
      ..writeln(tr('== 裝置狀態${deviceFresh ? '' : tr('（資料過期）', ' (stale data)')} ==', '== Device${deviceFresh ? '' : tr('（資料過期）', ' (stale data)')} =='))
      ..writeln(device == null ? tr('（無）', '(none)')
          : tr('CPU ${device!.cpuTemp?.toStringAsFixed(1) ?? '?'}°C（maxTempC ${device!.maxTemp?.toStringAsFixed(1) ?? '?'}）'
            ' RAM ${device!.memPercent?.toStringAsFixed(0) ?? '?'}% 風扇 ${device!.fanPercent?.toStringAsFixed(0) ?? '?'}%'
            ' 磁碟剩餘 ${device!.freePercent?.toStringAsFixed(1) ?? '?'}%', 'CPU ${device!.cpuTemp?.toStringAsFixed(1) ?? '?'}°C (maxTempC ${device!.maxTemp?.toStringAsFixed(1) ?? '?'}) RAM ${device!.memPercent?.toStringAsFixed(0) ?? '?'}% fan ${device!.fanPercent?.toStringAsFixed(0) ?? '?'}% disk free ${device!.freePercent?.toStringAsFixed(1) ?? '?'}%'))
      ..writeln()
      ..writeln(tr('== 目前的 onroadEvents${onroadEventsFresh ? '' : tr('（資料過期）', ' (stale data)')} ==', '== Current onroadEvents${onroadEventsFresh ? '' : tr('（資料過期）', ' (stale data)')} =='))
      ..writeln(onroadEvents.isEmpty ? tr('（無）', '(none)')
          : onroadEvents.map((e) => '${e.sp ? 'SP ' : ''}${e.name} [${e.flags}]').join('\n'))
      ..writeln()
      ..writeln(tr('== 錯誤 / 程序事件（$errorCount 筆錯誤、$procCount 筆程序事件'
          '${errorsDroppedByComma > 0 ? tr('，comma 端限速略過 $errorsDroppedByComma 筆', ', $errorsDroppedByComma dropped by the comma-side rate limit') : ''}；新的在前，最多 $maxEvents 筆）==', '== Errors / process events ($errorCount errors, $procCount process events${errorsDroppedByComma > 0 ? tr('，comma 端限速略過 $errorsDroppedByComma 筆', ', $errorsDroppedByComma dropped by the comma-side rate limit') : ''}; newest first, up to $maxEvents) =='));
    if (events.isEmpty) b.writeln(tr('（無）', '(none)'));
    for (final e in events) {
      b
        ..writeln('--- ${ts(e.at)}${e.commaAt == null ? '' : tr('（comma ${ts(e.commaAt!)}）', ' (comma ${ts(e.commaAt!)})')} ${e.severe ? '[!] ' : ''}${e.title}')
        ..writeln(e.detail);
    }
    return b.toString();
  }

  void _onStats(Map j, int t1) {
    _lastStatsUs = t1;
    final dt = _dbl(j['dt']) ?? 1.0;
    if (dt <= 0) return;
    final svc = j['svc'];
    final rates = <String, ServiceRate>{};
    var mainBytes = 0;
    if (svc is Map) {
      svc.forEach((k, v) {
        if (v is List && v.length >= 2) {
          final n = _int(v[0]), b = _int(v[1]);
          mainBytes += b;
          rates['$k'] = ServiceRate(n / dt, b * 8 / dt / 1000);
        }
      });
    }
    commaServices = rates;
    commaMainKbps = mainBytes * 8 / dt / 1000;
    final dbg = j['dbg'];
    if (dbg is List && dbg.length >= 3) {
      commaDebugKbps = _int(dbg[1]) * 8 / dt / 1000;
      commaDebugDrop = _int(dbg[2]);
    }
    final cong = j['cong'];
    if (cong is List && cong.length >= 2) {
      commaCongestion = _int(cong[0]);
      commaSkipped = _int(cong[1]);
      congestionTotal += commaCongestion;
      skippedTotal += commaSkipped;
    }
    commaLoopMaxMs = _dbl(j['loop']) ?? 0;
    commaBuffered = j['buf'] is num ? (j['buf'] as num).toInt() : null;
    final trk = j['trk'];
    if (trk is Map) {
      commaTrackMeasured = trk['meas'] is num ? (trk['meas'] as num).toInt() : null;
      commaTrackHz = _int(trk['rx']) / dt;
    }
    _dirty = true;
  }

  // ---------------------------------------------------------------------------
  // 每秒：ping、手機端統計、延遲視窗

  Future<void> _tick() async {
    if (!_enabled || _tickBusy) return;
    _tickBusy = true;
    try {
      final send = sender;
      if (send != null && await send(jsonEncode({'type': 'opviewDebugPing', 't0': nowUs}))) pingsSent++;
      final src = statsSource;
      if (src != null) applyPhoneStats(await src(), nowUs);
      computeWindows(nowUs);
      _dirty = true;
      _maybeNotify(force: true);
    } finally {
      _tickBusy = false;
    }
  }

  /// 手機端累計統計 → 每秒差值（測試可直接呼叫）
  void applyPhoneStats(Map<String, dynamic>? s, int atUs) {
    if (!_enabled) return;
    if (s == null) {
      _prevStats = null;
      return;
    }
    iceRttMs = s['rtt'] is num ? (s['rtt'] as num).toDouble() * 1000 : null;
    videoFps = s['fps'] is num ? (s['fps'] as num).toDouble() : null;
    final prev = _prevStats, prevUs = _prevStatsUs;
    _prevStats = s;
    _prevStatsUs = atUs;
    if (prev == null || prevUs == null || atUs <= prevUs) return;
    final dt = (atUs - prevUs) / 1e6;
    double kbps(int now, int before) => now >= before ? (now - before) * 8 / dt / 1000 : 0.0;
    final dc = s['dc'], pdc = prev['dc'];
    final ch = <String, double>{};
    if (dc is Map && pdc is Map) {
      dc.forEach((k, v) {
        final p = pdc[k];
        if (v is List && p is List && v.isNotEmpty && p.isNotEmpty) ch['$k'] = kbps(_int(v[0]), _int(p[0]));
      });
    }
    phoneChannelKbps = ch;
    phoneVideoKbps = kbps(_int(s['videoBytes']), _int(prev['videoBytes']));
    phoneTotalKbps = kbps(_int(s['pairBytesReceived']), _int(prev['pairBytesReceived']));
    videoDroppedPerSec = _nonNeg(_int(s['framesDropped']) - _int(prev['framesDropped']));
    videoLostPerSec = _nonNeg(_int(s['videoLost']) - _int(prev['videoLost']));
    final dEmit = _int(s['jbEmitted']) - _int(prev['jbEmitted']);
    final dJb = (_dbl(s['jbDelay']) ?? 0) - (_dbl(prev['jbDelay']) ?? 0);
    jitterMs = dEmit > 0 && dJb >= 0 ? dJb / dEmit * 1000 : null;
  }

  /// 延遲視窗（最近 10 秒）與點雲頻率（測試可直接呼叫）
  void computeWindows(int atUs) {
    final cutoff = atUs - latencyWindowUs;
    final out = <String, LatencyStat>{};
    _lat.removeWhere((k, list) {
      list.removeWhere((e) => e.$1 < cutoff);
      if (list.isEmpty) return true;
      out[k] = _stat(list);
      return false;
    });
    latency = out;
    _frameLat.removeWhere((e) => e.$1 < cutoff);
    frameLatency = _frameLat.isEmpty ? null : _stat(_frameLat);
    final total = _framesWin + _lostWin;
    frameHz = _framesWin.toDouble();
    lostPct = total > 0 ? _lostWin / total * 100 : 0;
    _framesWin = _lostWin = 0;
  }

  static LatencyStat _stat(List<(int, double)> list) {
    final v = list.map((e) => e.$2).toList()..sort();
    double q(double p) => v[((v.length - 1) * p).round()];
    return LatencyStat(v.length, q(.5), q(.95), v.last);
  }

  /// log 用的一行摘要（ConnectionManager 每 10 秒寫一次）
  String summary() {
    String f(double? x, [int d = 0]) => x == null ? '?' : x.toStringAsFixed(d);
    final lat = latency.entries.toList()..sort((a, b) => b.value.p95.compareTo(a.value.p95));
    final top = lat.take(4).map((e) => '${e.key} ${f(e.value.p50)}/${f(e.value.p95)}/${f(e.value.max)}').join(', ');
    final svc = commaServices.entries.toList()..sort((a, b) => b.value.kbps.compareTo(a.value.kbps));
    final bw = svc.take(5).map((e) => '${e.key} ${f(e.value.kbps)}').join(', ');
    return 'sync rtt ${f(rttMs, 1)}ms (best ${f(bestRttMs, 1)}, pong $pongs/$pingsSent)'
        ' | e2e ms p50/p95/max: ${top.isEmpty ? '(no sync)' : top}'
        ' | dbg ch ${f(frameLatency?.p50)}/${f(frameLatency?.p95)}ms'
        ' | comma main ${f(commaMainKbps)}kbps [$bw] dbg ${f(commaDebugKbps)}kbps drop $commaDebugDrop'
        ' cong $congestionTotal skip $skippedTotal loop ${f(commaLoopMaxMs, 1)}ms buf ${commaBuffered ?? '-'}'
        ' | phone ${phoneChannelKbps.entries.map((e) => '${e.key} ${f(e.value)}').join(' ')} video ${f(phoneVideoKbps)} total ${f(phoneTotalKbps)}kbps'
        ' ice ${f(iceRttMs, 1)}ms | radar ${tracks.length}/$trackTotal pts cut $trackCut ${f(frameHz)}Hz lost ${f(lostPct, 1)}%'
        '${commaProblem == null ? '' : ' | $commaProblem'}';
  }

  void _maybeNotify({bool force = false}) {
    if (!_dirty) return;
    final now = nowUs;
    if (!force && now - _lastNotifyUs < _notifyIntervalUs) return;
    _lastNotifyUs = now;
    _dirty = false;
    notifyListeners();
  }

  static int _int(dynamic x) => x is num ? x.toInt() : int.tryParse('$x') ?? 0;
  static double? _dbl(dynamic x) => x is num ? x.toDouble() : null;
  static int _nonNeg(int x) => x < 0 ? 0 : x;

  @override
  void dispose() {
    _timer?.cancel();
    _timer = null;
    accelTick.dispose();
    latTick.dispose();
    super.dispose();
  }
}
