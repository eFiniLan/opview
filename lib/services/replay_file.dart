// 重播測試檔（.opreplay，v2.0.13）：scripts/export_opview_replay.py 從 openpilot 紀錄（rlog / qlog + 道路鏡頭）匯出
//
// 格式 OPREPLAY2：b"OPREPLAY2\n" + u32 LE（索引長度）+ 索引（gzip 的 JSON）+ 資料區
//   索引：{"source", "sensor", "calib", "duration",
//          "chunks": [{"t0", "t1", "o", "n", "calib"}],   畫面資料每 10 秒一塊（gzip 的 JSON 陣列）
//          "images": [{"t", "o", "n"}]}                   JPEG
//   o / n = 在資料區的位置與長度；t 是秒
//   畫面資料每筆：{"t", "m", "c", "s", "r", "l"}：modelV2（20 Hz）與當時最新的 carState、selfdriveState、radarState，
//   校準有變才有 l；chunks[].calib = 那一塊開始時的校準
// 整條路線（十幾分鐘）的畫面資料解開有幾百 MB，所以分塊、只解開正在播的那幾塊；影像也是要用時才從檔案讀
// 舊格式 OPREPLAY1（索引裡直接放 frames，JPEG 接在索引後面）也讀得到

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:opview/common/i18n.dart';

class ReplayImage {
  final double t;
  final int offset, length;
  const ReplayImage(this.t, this.offset, this.length);
}

class ReplayChunk {
  final double t0, t1;
  final int offset, length;
  final Map<String, dynamic>? calib;
  /// 舊格式：畫面資料直接在索引裡
  final List<Map<String, dynamic>>? inline;
  const ReplayChunk(this.t0, this.t1, this.offset, this.length, this.calib, [this.inline]);
}

class ReplayFile {
  static const magic = 'OPREPLAY2\n', magicV1 = 'OPREPLAY1\n';

  final String path;
  final String source;
  final String? sensor;
  final Map<String, dynamic>? calib;
  final double duration;
  final List<ReplayChunk> chunks;
  final List<ReplayImage> images;
  final int _dataBase;
  RandomAccessFile? _raf;
  /// 解開的畫面資料（最多留 3 塊）
  final _cache = <int, Future<List<Map<String, dynamic>>>>{};
  final _order = <int>[];

  ReplayFile._(this.path, this.source, this.sensor, this.calib, this.duration, this.chunks, this.images, this._dataBase);

  static Future<ReplayFile> open(String path) async {
    final raf = await File(path).open();
    try {
      final head = await raf.read(magic.length + 4);
      final m = head.length < magic.length + 4 ? '' : ascii.decode(head.sublist(0, magic.length), allowInvalid: true);
      if (m != magic && m != magicV1) throw FormatException(tr('不是 opview 重播測試檔（.opreplay）', 'Not an opview replay file (.opreplay)'));
      final n = ByteData.sublistView(head, magic.length).getUint32(0, Endian.little);
      final z = await raf.read(n);
      if (z.length != n) throw FormatException(tr('檔案不完整', 'The file is incomplete'));
      final j = jsonDecode(utf8.decode(gzip.decode(z))) as Map<String, dynamic>;
      Map<String, dynamic>? map(Object? v) => v is Map ? v.cast<String, dynamic>() : null;
      double num0(Object? v) => (v as num?)?.toDouble() ?? 0;
      final images = [
        for (final m in (j['images'] as List? ?? const []).whereType<Map>())
          ReplayImage(num0(m['t']), (m['o'] as num).toInt(), (m['n'] as num).toInt()),
      ];
      final List<ReplayChunk> chunks;
      if (m == magicV1) {
        final frames = (j['frames'] as List? ?? const []).whereType<Map>().map((e) => e.cast<String, dynamic>()).toList();
        chunks = frames.isEmpty ? const []
            : [ReplayChunk(num0(frames.first['t']), num0(frames.last['t']), 0, 0, map(j['calib']), frames)];
      } else {
        chunks = [
          for (final c in (j['chunks'] as List? ?? const []).whereType<Map>())
            ReplayChunk(num0(c['t0']), num0(c['t1']), (c['o'] as num).toInt(), (c['n'] as num).toInt(), map(c['calib'])),
        ];
      }
      if (chunks.isEmpty) throw FormatException(tr('沒有畫面資料', 'No frame data'));
      final f = ReplayFile._(path, j['source'] as String? ?? '', j['sensor'] as String?, map(j['calib']),
          num0(j['duration']), chunks, images, magic.length + 4 + n);
      f._raf = raf;
      return f;
    } catch (_) {
      await raf.close();
      rethrow;
    }
  }

  bool get hasImages => images.isNotEmpty;

  /// 時間 [t] 秒所在的那一塊（第一塊之前 = 0）
  int chunkAt(double t) => _lastAtOrBefore(chunks.length, (i) => chunks[i].t0, t);

  /// 時間 [t] 秒之前（含）最後一張影像的編號；第一張之前回傳 0
  int imageAt(double t) => _lastAtOrBefore(images.length, (i) => images[i].t, t);

  static int _lastAtOrBefore(int n, double Function(int) at, double t) {
    var lo = 0, hi = n - 1;
    if (n == 0) return 0;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (at(mid) <= t) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }

  /// 第 [i] 塊的畫面資料（每筆的 t 是秒）
  Future<List<Map<String, dynamic>>> chunk(int i) {
    final c = chunks[i];
    if (c.inline != null) return Future.value(c.inline!);
    final hit = _cache[i];
    if (hit != null) return hit;
    final f = _read(c.offset, c.length).then((z) =>
        (jsonDecode(utf8.decode(gzip.decode(z))) as List).whereType<Map>().map((e) => e.cast<String, dynamic>()).toList());
    _cache[i] = f;
    _order.add(i);
    while (_order.length > 3) {
      _cache.remove(_order.removeAt(0));
    }
    f.catchError((Object _) {
      _cache.remove(i);
      return const <Map<String, dynamic>>[];
    });
    return f;
  }

  /// 第 [i] 張 JPEG
  Future<Uint8List> readImage(int i) => _read(images[i].offset, images[i].length);

  Future<Uint8List> _pending = Future.value(Uint8List(0));

  /// 依序讀（避免兩個讀取同時移動檔案位置）
  Future<Uint8List> _read(int offset, int length) {
    final next = _pending.then((_) async {
      final raf = _raf;
      if (raf == null) return Uint8List(0);
      await raf.setPosition(_dataBase + offset);
      return raf.read(length);
    });
    _pending = next.catchError((Object _) => Uint8List(0));
    return next;
  }

  Future<void> close() async {
    final raf = _raf;
    _raf = null;
    await _pending.catchError((Object _) => Uint8List(0));
    await raf?.close();
  }
}
