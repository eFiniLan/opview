// 專業除錯模式（lib/services/debug_link.dart）：對時、端到端延遲、點雲解析、頻寬換算
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:opview/services/debug_link.dart';

void main() {
  DebugLink enabled() {
    final l = DebugLink();
    l.setEnabled(true);
    addTearDown(l.dispose);
    return l;
  }

  test('pong 用 RTT 最小的那次估計時鐘差', () {
    final l = enabled();
    // comma 時鐘 = 手機時鐘 + 5 s；第一次 RTT 40 ms（不對稱），第二次 RTT 4 ms
    const off = 5000000;
    l.onDebugMessage(jsonEncode({'type': 'opviewDebugPong', 't0': 1000000, 'tc': (1000000 + 35000 + off) * 1000}),
        arrivalUs: 1040000);
    l.onDebugMessage(jsonEncode({'type': 'opviewDebugPong', 't0': 2000000, 'tc': (2000000 + 2000 + off) * 1000}),
        arrivalUs: 2004000);
    expect(l.bestRttMs, closeTo(4, 1e-9));
    expect(l.offsetUs, off);
    expect(l.pongs, 2);
  });

  test('主通道 logMonoTime → 端到端延遲（依 service 分開）', () {
    final l = enabled();
    const off = 7000000;
    l.onDebugMessage(jsonEncode({'type': 'opviewDebugPong', 't0': 100, 'tc': (100 + off) * 1000}), arrivalUs: 100);
    // modelV2 在手機時間 1.000 s 發佈（comma 1.000 s + off），手機 1.030 s 收到 → 30 ms
    for (var i = 0; i < 10; i++) {
      final pub = 1000000 + i * 50000;
      l.onMainMessage('modelV2', (pub + off) * 1000, pub + 30000 + (i == 9 ? 170000 : 0));
    }
    l.onMainMessage('carState', (1000000 + off) * 1000, 1005000);
    l.computeWindows(1500000);
    expect(l.latency['modelV2']!.p50, closeTo(30, 1e-9));
    expect(l.latency['modelV2']!.max, closeTo(200, 1e-9));
    expect(l.latency['carState']!.p50, closeTo(5, 1e-9));
    // 10 秒後移出視窗
    l.computeWindows(1500000 + 11000000);
    expect(l.latency, isEmpty);
  });

  test('尚未對時不記延遲', () {
    final l = enabled();
    l.onMainMessage('modelV2', 123, 456);
    l.computeWindows(1000);
    expect(l.latency, isEmpty);
  });

  test('點雲解析：yRel 轉右正、null 欄位、序號跳號算遺失', () {
    final l = enabled();
    String frame(int seq) => jsonEncode({
          'type': 'opviewDebug', 't': 1, 'seq': seq, 'src': 'radarTracks', 'n': 3, 'age': 12, 'cut': 1,
          'pts': [
            [7, 30.5, 1.2, -3.0, null, null, 1],
            [8, 95.0, -2.0, 0.0, 0.4, 0.1, 0],
            [9, 110.0, 0.0, 1.0, null, null, null],
          ],
        });
    l.onDebugMessage(frame(1));
    l.onDebugMessage(frame(4)); // 2、3 遺失
    expect(l.tracks.length, 3);
    expect(l.tracks[0].y, -1.2);
    expect(l.tracks[0].measured, true);
    expect(l.tracks[1].measured, false);
    expect(l.tracks[2].measured, isNull);
    expect(l.tracks[1].a, .4);
    expect(l.trackCut, 1);
    expect(l.lostFrames, 2);
    l.computeWindows(0);
    expect(l.lostPct, closeTo(50, 1e-9));
  });

  test('comma 統計換算成每秒頻寬', () {
    final l = enabled();
    l.onDebugMessage(jsonEncode({
      'type': 'opviewDebugStats', 't': 1, 'dt': 2.0,
      'svc': {'modelV2': [40, 200000], 'carState': [66, 20000]},
      'dbg': [22, 10000, 1], 'cong': [1, 30], 'loop': 12.5, 'buf': null,
      'trk': {'src': 'radarTracks', 'n': 16, 'meas': 9, 'rx': 40},
    }));
    expect(l.commaServices['modelV2']!.hz, 20);
    expect(l.commaServices['modelV2']!.kbps, closeTo(800, 1e-9));
    expect(l.commaMainKbps, closeTo(880, 1e-9));
    expect(l.commaDebugKbps, closeTo(40, 1e-9));
    expect(l.congestionTotal, 1);
    expect(l.commaBuffered, isNull);
    expect(l.commaTrackHz, 20);
    expect(l.commaTrackMeasured, 9);
    // 新版 RadarPoint 沒有 measured → null
    l.onDebugMessage(jsonEncode({'type': 'opviewDebugStats', 't': 2, 'dt': 1.0, 'svc': {},
      'dbg': [0, 0, 0], 'cong': [0, 0], 'loop': 10, 'buf': null, 'trk': {'src': 'radarTracks', 'n': 5, 'meas': null, 'rx': 20}}));
    expect(l.commaTrackMeasured, isNull);
  });

  test('新版 RadarPoint：每點只有 4 個值', () {
    final l = enabled();
    l.onDebugMessage(jsonEncode({'type': 'opviewDebug', 't': 1, 'seq': 1, 'src': 'radarTracks', 'n': 1, 'age': 5,
      'cut': 0, 'pts': [[3, 88.4, -1.5, -6.2]]}));
    expect(l.tracks.single.d, 88.4);
    expect(l.tracks.single.y, 1.5);
    expect(l.tracks.single.measured, isNull);
    expect(l.tracks.single.a, isNull);
  });

  test('手機 getStats 累計值 → 每秒差值', () {
    final l = enabled();
    Map<String, dynamic> s(int data, int video, int pair) => {
          'dc': {'data': [data, 0, 0, 0], 'opviewDebug': [data ~/ 10, 0, 0, 0]},
          'videoBytes': video, 'pairBytesReceived': pair, 'framesDropped': 3, 'videoLost': 1,
          'jbDelay': 1.0, 'jbEmitted': 10, 'rtt': .004, 'fps': 20,
        };
    l.applyPhoneStats(s(0, 0, 0), 0);
    l.applyPhoneStats(s(25000, 625000, 700000), 1000000);
    expect(l.phoneChannelKbps['data'], closeTo(200, 1e-9));
    expect(l.phoneChannelKbps['opviewDebug'], closeTo(20, 1e-9));
    expect(l.phoneVideoKbps, closeTo(5000, 1e-9));
    expect(l.iceRttMs, closeTo(4, 1e-9));
  });

  test('錯誤 / 程序事件：重新連線（reset）不清空，報告含 traceback', () {
    final l = enabled();
    l.onDebugMessage(jsonEncode({'type': 'opviewDebugErr', 't': 1, 'wall': 1764200000.5, 'lvl': 'ERROR',
      'd': 'controlsd', 'src': 'process.py:41', 'msg': 'crash', 'exc': 'Traceback...\nZeroDivisionError', 'drop': 2}));
    l.onDebugMessage(jsonEncode({'type': 'opviewDebugProc', 't': 2, 'name': 'modeld', 'running': false,
      'should': true, 'exit': -11}));
    expect(l.events.length, 2);
    expect(l.events.first.title, contains('modeld'));
    expect(l.events.first.title, contains('segfault'));
    expect(l.events.first.severe, isTrue);
    expect(l.events.last.title, 'controlsd：crash');
    expect(l.errorsDroppedByComma, 2);
    l.reset();
    expect(l.events.length, 2);
    final r = l.report();
    expect(r, contains('ZeroDivisionError'));
    expect(r, contains('exitCode -11'));
  });

  test('加速度趨勢：只留最近 10 秒', () {
    final l = enabled();
    l.onDebugMessage(jsonEncode({'type': 'opviewDebugAccel', 't': 1, 'e': -1.2, 'c': -1.5, 'o': null}), arrivalUs: 0);
    l.onDebugMessage(jsonEncode({'type': 'opviewDebugAccel', 't': 2, 'e': 0.3, 'c': 0.2, 'o': 0.1}), arrivalUs: 5000000);
    expect(l.accel.length, 2);
    expect(l.accel.first.$4, isNull);
    l.onDebugMessage(jsonEncode({'type': 'opviewDebugAccel', 't': 3, 'e': 0, 'c': 0, 'o': 0}), arrivalUs: 11000000);
    expect(l.accel.length, 2); // 0 µs 那筆超過 10 秒
    expect(l.accelTick.value, 3);
  });

  test('onroadEvents：dp 沒有 SP、sp 標 SP', () {
    final l = enabled();
    l.onDebugMessage(jsonEncode({'type': 'opviewDebugEvents', 't': 1, 'ev': [['steerOverride', 'L']], 'sp': null}));
    expect(l.onroadEvents.single.name, 'steerOverride');
    expect(l.hasSpEvents, isFalse);
    expect(l.onroadEventsFresh, isTrue);
    l.onDebugMessage(jsonEncode({'type': 'opviewDebugEvents', 't': 2, 'ev': [], 'sp': [['speedLimitActive', 'w']]}));
    expect(l.onroadEvents.single.sp, isTrue);
    expect(l.report(), contains('SP speedLimitActive [w]'));
  });

  test('裝置狀態', () {
    final l = enabled();
    l.onDebugMessage(jsonEncode({'type': 'opviewDebugDev', 't': 1, 'cpu': 61.4, 'max': 63.0, 'mem': 47, 'fan': 35, 'free': 72.3}));
    expect(l.device!.cpuTemp, 61.4);
    expect(l.device!.memPercent, 47);
    expect(l.deviceFresh, isTrue);
    expect(l.report(), contains('磁碟剩餘 72.3%'));
  });

  test('雷達點過濾：動態 / 靜態 / 全部', () {
    final l = enabled();
    l.vEgoSource = () => 20.0;
    l.onDebugMessage(jsonEncode({'type': 'opviewDebug', 't': 1, 'seq': 1, 'src': 'radarTracks', 'n': 3, 'age': 5, 'cut': 0,
      'pts': [[1, 30.0, 0.0, -20.0], [2, 40.0, 1.0, -5.0], [3, 60.0, -3.0, -19.5]]}));
    expect(radarPointMoving(-20, 20), isFalse); // 絕對速度 0 → 靜態
    expect(l.filteredTracks.length, 3);
    l.radarFilter = 'moving';
    expect(l.filteredTracks.map((t) => t.id), [2]);
    l.radarFilter = 'static';
    expect(l.filteredTracks.map((t) => t.id), [1, 3]);
  });

  test('關閉後忽略訊息、壞掉的 JSON 不丟例外', () {
    final l = DebugLink();
    addTearDown(l.dispose);
    l.onDebugMessage('{"type":"opviewDebug","seq":1,"pts":[[1,10,0,0]]}');
    expect(l.tracks, isEmpty);
    l.setEnabled(true);
    l.onDebugMessage('not json');
    l.onDebugMessage('[1,2,3]');
    expect(l.frames, 0);
    expect(l.summary(), isNot(contains('comma 未回應'))); // 主通道沒資料（沒連線）：不報除錯通道問題
    for (var i = 0; i < 300; i++) {
      l.onMainMessage('carState', 0, 0);
    }
    expect(l.summary(), contains('comma 未回應'));
  });

  test('沒連線時標題不顯示除錯通道狀態；連上 2 秒（300 筆）後才判斷', () {
    final l = enabled();
    expect(l.commaStatus, isNull);
    expect(l.commaProblem, isNull);
    for (var i = 0; i < 299; i++) {
      l.onMainMessage('carState', 0, 0);
    }
    expect(l.commaStatus, isNull);
    l.onMainMessage('carState', 0, 0);
    expect(l.commaStatus, '無回應');
    l.reset();
    expect(l.commaStatus, isNull);
  });

  test('comma 回報除錯通道狀態（主通道 opviewDebugHealth）：說明原因、中斷時要求重開（有間隔與上限）', () {
    final l = enabled();
    for (var i = 0; i < 300; i++) {
      l.onMainMessage('carState', 0, 0);
    }
    expect(l.commaProblem, contains('webrtcd 未更新'));
    expect(l.commaStatus, '無回應');
    final ok = jsonEncode({'type': 'opviewDebugHealth', 'attached': true, 'state': 'open', 'buf': 640, 'sent': 12,
        'idle': 8.0, 'err': ''});
    expect(l.onHealth(ok), isFalse);
    expect(l.commaProblem, contains('卡住'));
    expect(l.commaProblem, contains('640'));
    expect(l.commaStatus, '卡住');
    final gone = jsonEncode({'type': 'opviewDebugHealth', 'attached': false, 'state': 'detached', 'buf': null,
        'sent': 12, 'idle': 9.0, 'err': 'send 失敗：InvalidStateError: x'});
    expect(l.onHealth(gone), isTrue); // 第一次：重開
    expect(l.commaProblem, contains('已中斷'));
    expect(l.commaProblem, contains('InvalidStateError'));
    expect(l.commaStatus, '已中斷');
    expect(l.onHealth(gone), isFalse); // 15 秒內不再重開
    expect(l.summary(), contains('已中斷'));
  });
}
