// 道路畫面截圖 / 錄影（2026-11-24，Gemini 語音助理用）
// 來源：comma 傳來的 WebRTC 影像軌（目前顯示的道路相機，road 或 wideRoad），不含 opview 介面與聲音。
//   截圖：flutter_webrtc 原生 captureFrame（取下一張畫面存 JPEG）→ 相簿 Pictures/opview
//         （自己指定暫存檔名：flutter_webrtc 的 captureFrame() 固定寫 captureFrame.png，會和 3D 道路畫面搶同一個檔）
//   錄影：flutter_webrtc MediaRecorder（原生 VideoFileRenderer：H.264 MP4，原始解析度、最高 6 Mbps）
//         → 錄完從 App 快取搬到相簿 Movies/opview
// 自動停止：到錄影上限、連線中斷 / 換了影像軌（重新連線、回主畫面、App 進背景暫停串流）。
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:path_provider/path_provider.dart';
import 'package:opview/common/i18n.dart';

class CaptureResult {
  final bool ok;
  /// 念給使用者聽的一句話
  final String spoken;
  /// 存到哪裡（log 用）
  final String? location;
  const CaptureResult(this.ok, this.spoken, [this.location]);
}

class RecordingInfo {
  final DateTime start;
  final int limitSec;
  final String note;
  final String name;
  const RecordingInfo(this.start, this.limitSec, this.note, this.name);
}

/// 使用者指定秒數時的上限（10 分鐘，約 450 MB）
const maxRecordSec = 600;

const _assistantChannel = MethodChannel('org.dragonpilot.opview/assistant');

String captureFileStamp(DateTime t) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${t.year}${two(t.month)}${two(t.day)}_${two(t.hour)}${two(t.minute)}${two(t.second)}';
}

class RoadCapture {
  RoadCapture._();
  static final instance = RoadCapture._();

  /// 錄影中的資訊；null = 沒在錄
  final recording = ValueNotifier<RecordingInfo?>(null);
  /// 已錄秒數（每秒更新，畫面上的 REC 計時用）
  final elapsed = ValueNotifier<int>(0);
  /// 自動停止（到時間 / 畫面中斷）後的結果，語音助理會念出來
  final _autoStopped = StreamController<CaptureResult>.broadcast();
  Stream<CaptureResult> get autoStopped => _autoStopped.stream;

  MediaStreamTrack? Function()? _track;
  MediaRecorder? _rec;
  String? _tmpPath;
  String? _trackId;
  Timer? _tick;
  bool _starting = false, _stopping = false, _shooting = false;
  bool _cleaned = false;
  /// 開始錄影後 [emptyCheckSec] 秒檢查暫存檔：仍是 0 位元組 = 編碼器沒有啟動（MP4 muxer 一啟動就會寫檔頭），提早停止
  bool _emptyChecked = false;
  static const emptyCheckSec = 8;
  static const _reasonNotStarted = '沒有啟動成功';

  bool get isRecording => recording.value != null;

  void attach(MediaStreamTrack? Function() track) {
    _track = track;
    if (!_cleaned) {
      _cleaned = true;
      unawaited(_cleanupLeftovers());
    }
  }

  MediaStreamTrack? _currentTrack() {
    try {
      return _track?.call();
    } catch (_) {
      return null;
    }
  }

  /// 上次 App 被關掉時沒收尾的錄影暫存檔（沒有 MP4 索引，播不了）：刪掉
  Future<void> _cleanupLeftovers() async {
    try {
      final dir = await getTemporaryDirectory();
      for (final f in dir.listSync()) {
        if (f is File && f.path.split('/').last.startsWith('opview_rec_')) {
          if (_tmpPath != f.path) await f.delete();
        }
      }
    } catch (_) {}
  }

  Future<CaptureResult> screenshot({String note = ''}) async {
    if (_shooting) return CaptureResult(false, tr('正在截圖', 'A screenshot is already being taken'));
    final track = _currentTrack();
    if (track == null) return CaptureResult(false, tr('目前沒有道路畫面，無法截圖', 'No road view right now, can\'t take a screenshot'));
    _shooting = true;
    final t0 = DateTime.now();
    final dir = await getTemporaryDirectory();
    final tmp = File('${dir.path}/opview_shot_${t0.microsecondsSinceEpoch}.jpg');
    try {
      await WebRTC.invokeMethod('captureFrame', <String, dynamic>{
        'trackId': track.id,
        'peerConnectionId': _peerConnectionId(track),
        'path': tmp.path,
      }).timeout(const Duration(seconds: 4));
      final bytes = await tmp.readAsBytes();
      final name = 'opview_${captureFileStamp(t0)}.jpg';
      final r = await _assistantChannel.invokeMapMethod<String, dynamic>('saveImage', {'bytes': bytes, 'name': name});
      final ok = r?['ok'] as String?;
      if (ok == null) {
        debugPrint('[opview] 語音助理：截圖存檔失敗（${r?['error'] ?? '無回應'}）');
        return CaptureResult(false, tr('截圖存檔失敗', 'Failed to save the screenshot'));
      }
      debugPrint('[opview] 語音助理：截圖 $ok（${(bytes.length / 1024).round()} KB，'
          '${DateTime.now().difference(t0).inMilliseconds} ms${note.isEmpty ? '' : '，備註「$note」'}）');
      return CaptureResult(true, tr('已截圖', 'Screenshot saved'), ok);
    } on TimeoutException {
      debugPrint('[opview] 語音助理：截圖逾時（4 秒內沒有收到畫面）');
      return CaptureResult(false, tr('沒有收到畫面，截圖失敗', 'No image received, screenshot failed'));
    } catch (e) {
      debugPrint('[opview] 語音助理：截圖失敗 ${e.runtimeType} $e');
      return CaptureResult(false, tr('截圖失敗', 'Screenshot failed'));
    } finally {
      _shooting = false;
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  }

  /// [seconds]：使用者指定的秒數（null = 用設定的錄影上限 [limitSec]），最長 [maxRecordSec]
  Future<CaptureResult> startRecording({int? seconds, String note = '', required int limitSec}) async {
    final cur = recording.value;
    if (cur != null) {
      return CaptureResult(false, tr('已經在錄影了，錄了 ${_spokenDuration(elapsed.value)}', 'Already recording, ${_spokenDuration(elapsed.value)} so far'));
    }
    if (_starting || _stopping) return CaptureResult(false, tr('錄影處理中，請稍等', 'Still processing the recording, please wait'));
    final track = _currentTrack();
    if (track == null) return CaptureResult(false, tr('目前沒有道路畫面，無法錄影', 'No road view right now, can\'t record'));
    _starting = true;
    try {
      final limit = (seconds != null && seconds > 0) ? (seconds > maxRecordSec ? maxRecordSec : seconds) : limitSec;
      final t0 = DateTime.now();
      final dir = await getTemporaryDirectory();
      final path = '${dir.path}/opview_rec_${captureFileStamp(t0)}.mp4';
      final rec = MediaRecorder();
      await rec.start(path, videoTrack: track).timeout(const Duration(seconds: 5));
      _rec = rec;
      _tmpPath = path;
      _trackId = track.id;
      elapsed.value = 0;
      _emptyChecked = false;
      recording.value = RecordingInfo(t0, limit, note, 'opview_${captureFileStamp(t0)}.mp4');
      _tick?.cancel();
      _tick = Timer.periodic(const Duration(seconds: 1), (_) => _onTick());
      debugPrint('[opview] 語音助理：開始錄影（上限 $limit 秒${note.isEmpty ? '' : '，備註「$note」'}）');
      return CaptureResult(true, seconds != null ? tr('開始錄影，${_spokenDuration(limit)}後自動停止', 'Recording, will stop after ${_spokenDuration(limit)}') : tr('開始錄影', 'Recording started'));
    } catch (e) {
      debugPrint('[opview] 語音助理：開始錄影失敗 ${e.runtimeType} $e');
      _rec = null;
      _tmpPath = null;
      return CaptureResult(false, tr('無法開始錄影', 'Can\'t start recording'));
    } finally {
      _starting = false;
    }
  }

  void _onTick() {
    final info = recording.value;
    if (info == null) return;
    final sec = DateTime.now().difference(info.start).inSeconds;
    elapsed.value = sec;
    final t = _currentTrack();
    if (t == null || t.id != _trackId) {
      unawaited(_autoStop('畫面中斷'));
    } else if (sec >= info.limitSec) {
      unawaited(_autoStop('到時間'));
    } else if (!_emptyChecked && sec >= emptyCheckSec) {
      _emptyChecked = true;
      final path = _tmpPath;
      var size = -1;
      try {
        if (path != null) size = File(path).lengthSync();
      } catch (_) {}
      if (size == 0) {
        // 不要錄滿上限才說失敗：編碼器沒有輸出（log 的 [webrtc] recording … 會寫原因）
        debugPrint('[opview] 語音助理：錄影 $emptyCheckSec 秒後暫存檔仍是 0 位元組，編碼器沒有啟動，提早停止');
        unawaited(_autoStop(_reasonNotStarted));
      } else {
        debugPrint('[opview] 語音助理：錄影 $emptyCheckSec 秒檢查：暫存檔 ${size < 0 ? '讀不到' : '${(size / 1024).round()} KB'}');
      }
    }
  }

  Future<void> _autoStop(String why) async {
    if (_stopping) return;
    final r = await stopRecording(reason: why);
    _autoStopped.add(why == '畫面中斷' && r.ok
        ? CaptureResult(true, tr('畫面中斷，錄影已存到相簿的 opview 資料夾', 'The video was lost. The recording is saved in the opview album'), r.location)
        : r);
  }

  Future<CaptureResult> stopRecording({String reason = '使用者'}) async {
    final info = recording.value;
    final rec = _rec;
    final path = _tmpPath;
    if (info == null || rec == null || path == null) return CaptureResult(false, tr('目前沒有在錄影', 'Not recording right now'));
    if (_stopping) return CaptureResult(false, tr('錄影存檔中', 'The recording is being saved'));
    _stopping = true;
    _tick?.cancel();
    _tick = null;
    final sec = DateTime.now().difference(info.start).inSeconds;
    try {
      try {
        await rec.stop().timeout(const Duration(seconds: 10));
      } catch (e) {
        debugPrint('[opview] 語音助理：停止錄影時錯誤 ${e.runtimeType} $e（照樣嘗試存檔）');
      }
      // 空檔：講清楚「沒有存檔」，避免使用者到相簿找資料夾
      var size = -1;
      try {
        size = File(path).lengthSync();
      } catch (_) {}
      if (size == 0) {
        debugPrint('[opview] 語音助理：錄影沒有錄到畫面（暫存檔 0 位元組，$reason），沒有存檔');
        try {
          File(path).deleteSync();
        } catch (_) {}
        return CaptureResult(false, reason == _reasonNotStarted
            ? tr('錄影沒有啟動成功，已經停止，沒有存檔', 'Recording did not start and was stopped. Nothing was saved')
            : tr('沒有錄到畫面，所以沒有存檔', 'No video was captured, so nothing was saved'));
      }
      final r = await _assistantChannel
          .invokeMapMethod<String, dynamic>('saveVideo', {'path': path, 'name': info.name, 'seconds': sec});
      final ok = r?['ok'] as String?;
      if (ok == null) {
        debugPrint('[opview] 語音助理：錄影存檔失敗（${r?['error'] ?? '無回應'}）');
        return CaptureResult(false, tr('錄影存檔失敗，沒有存到相簿', 'Failed to save the recording to the gallery'));
      }
      final mb = ((r?['bytes'] as num?)?.toDouble() ?? 0) / 1024 / 1024;
      debugPrint('[opview] 語音助理：錄影停止（$reason），$sec 秒，${mb.toStringAsFixed(1)} MB → $ok');
      return CaptureResult(true, tr('錄影已停止，存到相簿的 opview 資料夾', 'Recording stopped and saved in the opview album'), ok);
    } catch (e) {
      debugPrint('[opview] 語音助理：錄影存檔失敗 ${e.runtimeType} $e');
      return CaptureResult(false, tr('錄影存檔失敗', 'Failed to save the recording'));
    } finally {
      _rec = null;
      _tmpPath = null;
      _trackId = null;
      recording.value = null;
      elapsed.value = 0;
      _stopping = false;
    }
  }

  static String? _peerConnectionId(MediaStreamTrack track) {
    try {
      return (track as dynamic).peerConnectionId as String?;
    } catch (_) {
      return null;
    }
  }
}

/// 65 → 「1 分 5 秒」；30 → 「30 秒」
String _spokenDuration(int sec) {
  if (sec < 60) return tr('$sec 秒', '$sec seconds');
  final m = sec ~/ 60, s = sec % 60;
  return s == 0 ? tr('$m 分鐘', '$m ${m == 1 ? 'minute' : 'minutes'}') : tr('$m 分 $s 秒', '$m minutes $s seconds');
}

String spokenDuration(int sec) => _spokenDuration(sec);
