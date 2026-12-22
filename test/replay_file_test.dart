import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:opview/services/replay_file.dart';

/// 和 scripts/export_opview_replay.py 相同的格式（OPREPLAY2：索引 + 資料區；畫面資料分塊 gzip）
Future<File> _writeV2(Directory dir, List<List<Map<String, dynamic>>> chunks, List<List<int>> jpegs) async {
  final data = BytesBuilder();
  final cm = <Map<String, dynamic>>[];
  for (final c in chunks) {
    final z = gzip.encode(utf8.encode(jsonEncode(c)));
    cm.add({'t0': c.first['t'], 't1': c.last['t'], 'o': data.length, 'n': z.length, 'calib': {'calStatus': 'calibrated'}});
    data.add(z);
  }
  final im = <Map<String, dynamic>>[];
  for (var i = 0; i < jpegs.length; i++) {
    im.add({'t': i * .1, 'o': data.length, 'n': jpegs[i].length});
    data.add(jpegs[i]);
  }
  final index = {'source': 'test', 'sensor': 'ox03c10', 'calib': null, 'duration': chunks.last.last['t'],
    'chunks': cm, 'images': im};
  final z = gzip.encode(utf8.encode(jsonEncode(index)));
  final b = BytesBuilder()
    ..add(ascii.encode(ReplayFile.magic))
    ..add((ByteData(4)..setUint32(0, z.length, Endian.little)).buffer.asUint8List())
    ..add(z)
    ..add(data.toBytes());
  final f = File('${dir.path}/t.opreplay');
  await f.writeAsBytes(b.toBytes());
  return f;
}

void main() {
  test('chunks and images are read on demand by time', () async {
    final dir = await Directory.systemTemp.createTemp('opreplay');
    addTearDown(() => dir.delete(recursive: true));
    final c0 = [for (var i = 0; i < 200; i++) <String, dynamic>{'t': i * .05, 'm': <String, dynamic>{}}];
    final c1 = [for (var i = 200; i < 260; i++) <String, dynamic>{'t': i * .05, 'm': <String, dynamic>{}}];
    final a = [1, 2, 3], b = [4, 5, 6, 7];
    final f = await _writeV2(dir, [c0, c1], [a, b]);
    final r = await ReplayFile.open(f.path);
    addTearDown(r.close);
    expect(r.chunks.length, 2);
    expect(r.duration, closeTo(12.95, 1e-9));
    expect(r.chunkAt(-1), 0);
    expect(r.chunkAt(9.99), 0);
    expect(r.chunkAt(10), 1);
    expect(r.chunks[1].calib?['calStatus'], 'calibrated');
    expect(r.imageAt(.05), 0);
    expect(r.imageAt(.1), 1);
    final res = await Future.wait([r.chunk(1), r.readImage(1), r.chunk(0), r.readImage(0)]);
    expect((res[0] as List).length, 60);
    expect(((res[0] as List).first as Map)['t'], 10.0);
    expect(res[1], b);
    expect((res[2] as List).length, 200);
    expect(res[3], a);
  });

  test('rejects other files', () async {
    final dir = await Directory.systemTemp.createTemp('opreplay');
    addTearDown(() => dir.delete(recursive: true));
    final f = File('${dir.path}/x.opreplay');
    await f.writeAsString('hello world, not a replay');
    expect(ReplayFile.open(f.path), throwsA(isA<FormatException>()));
  });
}
