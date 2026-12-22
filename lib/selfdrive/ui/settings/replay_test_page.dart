// 重播測試（v2.0.13，2026-11-23 依使用者：每次開車出去測很麻煩，載入紀錄和影像在家處理）
//
// 載入 scripts/export_opview_replay.py 匯出的 .opreplay（openpilot 紀錄 + 道路鏡頭 JPEG），照原本的時間重播：
//   ・畫面資料（modelV2 / carState / selfdriveState / radarState / 校準）依時間餵給獨立的 UIState（replay = true，
//     不觸發停等提醒、近距離警示），3D 畫面和實車連線時走同一條路（車道、轉彎動畫、路口、雷達點、前車）
//   ・車型辨識：偵測服務的離線模式（同效能測試），辨識的影像是重播時間當下的那張 JPEG
//   ・右上角小畫面顯示同一張影像，方便對照
//   ・播放 / 暫停、拖曳時間軸、前後 5 秒；跳時間時清掉車道的平滑狀態（resetLaneEdgeState）
// 檔案放在 App 的資料夾（Android/data/org.dragonpilot.opview/files/replay/，畫面上會顯示完整路徑），用 USB 從電腦複製
//
// 限制：3D 畫面的動畫（轉彎動畫的本車位置、淡入淡出）用手機的實際時間，暫停時本車位置仍依當下車速前進；
// 轉彎動畫請在播放中看

import 'dart:async';
import 'dart:io';
import 'dart:typed_data' show Uint8List;

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:opview/selfdrive/ui/onroad/lane_model_view.dart' show LaneModelView, resetLaneEdgeState;
import 'package:opview/selfdrive/ui/ui_state.dart';
import 'package:opview/services/object_detection.dart';
import 'package:opview/services/replay_file.dart';
import 'package:opview/services/viewer_settings.dart';
import 'package:opview/common/i18n.dart';

class ReplayTestPage extends StatefulWidget {
  final ViewerSettings? settings;
  const ReplayTestPage({super.key, this.settings});

  @override
  State<ReplayTestPage> createState() => _ReplayTestPageState();
}

class _ReplayTestPageState extends State<ReplayTestPage> {
  final _svc = ObjectDetectionService.instance;
  final _st = UIState()
    ..replay = true
    ..isConnected = true;
  Directory? _dir;
  List<FileSystemEntity> _files = const [];
  String? _error;
  bool _loading = false;

  ReplayFile? _file;
  final _clock = Stopwatch();
  double _base = 0;
  /// 正在播的那一塊畫面資料（[ReplayFile.chunk]）與已經餵到第幾筆；換塊載入中 [_cur] 為 null
  int _ci = 0, _j = -1, _gen = 0;
  List<Map<String, dynamic>>? _cur;
  int _imgK = -1;
  Uint8List? _jpeg;
  bool _imgBusy = false;
  Timer? _tick;
  DateTime _lastUi = DateTime(0);
  bool _detecting = false;

  double get _now => _clock.isRunning ? _base + _clock.elapsedMicroseconds / 1e6 : _base;
  bool get _playing => _clock.isRunning;

  @override
  void initState() {
    super.initState();
    _scan();
  }

  @override
  void dispose() {
    _tick?.cancel();
    if (_detecting) _svc.endOffline();
    _file?.close();
    super.dispose();
  }

  Future<void> _scan() async {
    try {
      final base = await getExternalStorageDirectory() ?? await getApplicationDocumentsDirectory();
      final dir = Directory('${base.path}/replay');
      if (!await dir.exists()) await dir.create(recursive: true);
      final files = (await dir.list().toList())
          .where((e) => e is File && e.path.toLowerCase().endsWith('.opreplay'))
          .toList()
        ..sort((a, b) => (b as File).lastModifiedSync().compareTo((a as File).lastModifiedSync()));
      if (mounted) setState(() { _dir = dir; _files = files; });
    } catch (e) {
      if (mounted) setState(() => _error = tr('讀取資料夾失敗：$e', 'Failed to read the folder: $e'));
    }
  }

  Future<void> _open(String path) async {
    setState(() { _loading = true; _error = null; });
    try {
      final f = await ReplayFile.open(path);
      if (!mounted) { await f.close(); return; }
      _file = f;
      final calib = f.calib;
      if (calib != null) _st.applyLiveCalibration(calib);
      if (f.sensor != null) _st.applyRoadCameraState({'sensor': f.sensor});
      _seek(0, play: true);
      if (f.hasImages && ObjectDetectionService.supported) {
        _svc.beginOffline(_st, _frameForDetector,
            accel: widget.settings?.detectorAccel, model: widget.settings?.detectorModel);
        _detecting = true;
      }
      _tick = Timer.periodic(const Duration(milliseconds: 20), (_) => _onTick());
      debugPrint('[opview] 重播測試：${f.source}，${f.duration.toStringAsFixed(1)} 秒、畫面資料 ${f.chunks.length} 塊、'
          '影像 ${f.images.length} 張');
      setState(() => _loading = false);
    } catch (e) {
      if (mounted) setState(() { _loading = false; _error = tr('載入失敗：$e', 'Failed to load: $e'); });
    }
  }

  Future<Uint8List> _frameForDetector() async {
    final f = _file;
    if (f == null || !f.hasImages) return Uint8List(0);
    return _jpeg ?? await f.readImage(f.imageAt(_now));
  }

  /// 餵一筆資料（順序同 comma：carState / selfdriveState / radarState 先，modelV2 最後觸發重繪）
  void _apply(Map<String, dynamic> f) {
    Map<String, dynamic>? m(Object? v) => v is Map ? v.cast<String, dynamic>() : null;
    final l = m(f['l']), c = m(f['c']), s = m(f['s']), r = m(f['r']), md = m(f['m']);
    if (l != null) _st.applyLiveCalibration(l);
    if (c != null) _st.applyCarState(c);
    if (s != null) _st.applySelfdriveState(s);
    if (r != null) _st.applyRadarState(r);
    if (md != null) _st.applyModelV2(md);
  }

  void _seek(double t, {bool? play}) {
    final f = _file;
    if (f == null) return;
    final wasPlaying = play ?? _playing;
    _base = t.clamp(0.0, f.duration).toDouble();
    _clock
      ..stop()
      ..reset();
    resetLaneEdgeState();
    // 跳到的時間點：那一塊開始時的校準，再用那一塊裡最後一筆 ≤ t 的資料（每筆都帶當時最新的 carState / radarState…）
    final ci = f.chunkAt(_base);
    final calib = f.chunks[ci].calib;
    if (calib != null) _st.applyLiveCalibration(calib);
    _loadChunk(ci, seekTo: _base);
    _imgK = -1;
    if (wasPlaying) _clock.start();
    _onTick(force: true);
  }

  /// 載入第 [ci] 塊；[seekTo] 有值時餵那一塊裡最後一筆 ≤ seekTo 的資料（跳時間），沒有時從頭開始（接著播）
  void _loadChunk(int ci, {double? seekTo}) {
    final f = _file;
    if (f == null) return;
    final gen = ++_gen;
    _ci = ci;
    _cur = null;
    _j = -1;
    f.chunk(ci).then((list) {
      if (gen != _gen || !mounted) return;
      if (seekTo != null) {
        var j = -1;
        while (j + 1 < list.length && _t(list[j + 1]) <= seekTo) {
          j++;
        }
        for (var k = j; k >= 0; k--) {
          final l = list[k]['l'];
          if (l is Map) { _st.applyLiveCalibration(l.cast<String, dynamic>()); break; }
        }
        if (j >= 0) _apply(list[j]);
        _j = j;
      }
      _cur = list;
      if (ci + 1 < f.chunks.length) f.chunk(ci + 1); // 先解開下一塊
    }, onError: (Object e) {
      if (mounted) setState(() => _error = tr('畫面資料讀取失敗：$e', 'Failed to read frame data: $e'));
    });
  }

  static double _t(Map<String, dynamic> fr) => (fr['t'] as num?)?.toDouble() ?? 0;

  void _toggle() {
    final f = _file;
    if (f == null) return;
    if (_playing) {
      _base = _now;
      _clock
        ..stop()
        ..reset();
    } else {
      if (_base >= f.duration) _seek(0);
      _clock.start();
    }
    setState(() {});
  }

  void _onTick({bool force = false}) {
    final f = _file;
    if (f == null) return;
    var t = _now;
    if (t >= f.duration) {
      t = f.duration;
      if (_playing) {
        _base = t;
        _clock
          ..stop()
          ..reset();
      }
    }
    final cur = _cur;
    if (cur != null) {
      while (_j + 1 < cur.length && _t(cur[_j + 1]) <= t) {
        _j++;
        _apply(cur[_j]);
      }
      // 這一塊播完：換下一塊（已先解開，通常馬上就好）
      if (_j + 1 >= cur.length && _ci + 1 < f.chunks.length && t >= f.chunks[_ci + 1].t0) _loadChunk(_ci + 1);
    }
    if (f.hasImages) {
      final k = f.imageAt(t);
      if (k != _imgK && !_imgBusy) {
        _imgBusy = true;
        f.readImage(k).then((b) {
          _imgBusy = false;
          if (!mounted || b.isEmpty) return;
          _imgK = k;
          _jpeg = b;
          setState(() {});
        }, onError: (Object _) {
          _imgBusy = false;
        });
      }
    }
    final now = DateTime.now();
    if (force || now.difference(_lastUi).inMilliseconds >= 200) {
      _lastUi = now;
      if (mounted) setState(() {});
    }
  }

  static String _mmss(double s) {
    final m = s ~/ 60, r = s - m * 60;
    return '$m:${r.toStringAsFixed(1).padLeft(4, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final f = _file;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: Text(f == null ? tr('重播測試', 'Replay test') : f.path.split('/').last, overflow: TextOverflow.ellipsis),
        actions: [
          if (f == null) IconButton(icon: const Icon(Icons.refresh), tooltip: tr('重新整理', 'Refresh'), onPressed: _scan),
        ],
      ),
      body: f == null ? _picker() : _player(f),
    );
  }

  Widget _picker() {
    const dim = TextStyle(fontSize: 13, color: Color(0xFFB8C4D4));
    return ListView(padding: const EdgeInsets.all(16), children: [
      if (_loading) const LinearProgressIndicator(),
      if (_error != null) Padding(padding: const EdgeInsets.only(bottom: 12),
        child: Text(_error!, style: const TextStyle(color: Color(0xFFFF8A80)))),
      Text(tr('選一個重播測試檔（.opreplay）', 'Choose a replay file (.opreplay)'), style: TextStyle(fontSize: 16, color: Colors.white)),
      const SizedBox(height: 8),
      if (_files.isEmpty) Text(tr('資料夾裡還沒有檔案', 'The folder is empty'), style: dim),
      for (final e in _files)
        Card(color: const Color(0xFF1A2230), child: ListTile(
          leading: const Icon(Icons.movie_outlined, color: Colors.white70),
          title: Text(e.path.split('/').last, style: const TextStyle(color: Colors.white)),
          subtitle: Text('${((e as File).lengthSync() / 1e6).toStringAsFixed(1)} MB · '
              '${e.lastModifiedSync().toString().substring(0, 16)}', style: dim),
          onTap: _loading ? null : () => _open(e.path),
        )),
      const SizedBox(height: 20),
      Text(tr('怎麼產生', 'How to create one'), style: TextStyle(fontSize: 15, color: Colors.white)),
      const SizedBox(height: 6),
      Text(
        tr('在電腦上（Windows）：\n'
        '1. 安裝 Python 3.10 以上（python.org，安裝時勾選 Add python.exe to PATH），再執行 pip install pycapnp zstandard av\n'
        '2. 把 opview 原始碼的 scripts/export_opview_replay.py 和 scripts/cereal 資料夾放在同一個地方\n'
        '3. 整條路線（一分鐘一個資料夾 <路線>--0、--1 …）給路線名稱就會全部接起來：\n'
        '   python export_opview_replay.py D:\\realdata\\00000000--9074e5f675 -o D:\\test.opreplay\n'
        '   只要其中一段時間：加 --start 120 --end 300（秒）\n'
        '4. 用 USB 把 .opreplay 複製到手機的這個資料夾：\n'
        '   ${_dir?.path ?? tr('（讀取中）', ' (loading)')}\n'
        '   （電腦上看到的是「內部儲存空間/Android/data/org.dragonpilot.opview/files/replay」）\n'
        '5. 回到這個畫面按右上角重新整理\n\n'
        '也可以在 comma 上執行（SSH，cd /data/openpilot 後 python3 export_opview_replay.py <路線資料夾>），不用安裝', 'On a computer (Windows):\n'
        '1. Install Python 3.10 or newer (python.org, tick Add python.exe to PATH), then run pip install pycapnp zstandard av\n'
        '2. Put scripts/export_opview_replay.py and the scripts/cereal folder from the opview source in the same place\n'
        '3. For a whole route (one folder per minute: <route>--0, --1 …), give the route name and everything is joined:\n'
        '   python export_opview_replay.py D:\\realdata\\00000000--9074e5f675 -o D:\\test.opreplay\n'
        '   For only a part: add --start 120 --end 300 (seconds)\n'
        '4. Copy the .opreplay file by USB into this folder on the phone:\n'
        '   ${_dir?.path ?? tr('（讀取中）', ' (loading)')}\n'
        '   (on the computer: Internal storage/Android/data/org.dragonpilot.opview/files/replay)\n'
        '5. Come back here and tap Refresh at the top right\n\n'
        'You can also run it on comma (SSH, cd /data/openpilot, then python3 export_opview_replay.py <route folder>) with nothing to install'),
        style: dim),
    ]);
  }

  Widget _player(ReplayFile f) {
    final t = _now.clamp(0.0, f.duration).toDouble();
    final yaw = _st.egoYawRate;
    final info = tr('${_error != null ? '$_error\n' : ''}${_mmss(t)} / ${_mmss(f.duration)}　${(_st.vEgo * 3.6).toStringAsFixed(0)} km/h　'
        '方向盤 ${(_st.steeringAngleDeg ?? 0).toStringAsFixed(0)}°'
        '${_st.leftBlinker ? tr('　◀ 左燈', '  ◀ left') : ''}${_st.rightBlinker ? tr('　右燈 ▶', '  right ▶') : ''}'
        '${yaw == null ? '' : tr('　轉向 ${(yaw * 180 / 3.14159).toStringAsFixed(1)}°/s（${_st.egoYawRateSource}）', '  turn ${(yaw * 180 / 3.14159).toStringAsFixed(1)}°/s (${_st.egoYawRateSource})')}', '${_error != null ? '$_error\n' : ''}${_mmss(t)} / ${_mmss(f.duration)}  ${(_st.vEgo * 3.6).toStringAsFixed(0)} km/h  steering ${(_st.steeringAngleDeg ?? 0).toStringAsFixed(0)}°${_st.leftBlinker ? tr('　◀ 左燈', '  ◀ left') : ''}${_st.rightBlinker ? tr('　右燈 ▶', '  right ▶') : ''}${yaw == null ? '' : tr('　轉向 ${(yaw * 180 / 3.14159).toStringAsFixed(1)}°/s（${_st.egoYawRateSource}）', '  turn ${(yaw * 180 / 3.14159).toStringAsFixed(1)}°/s (${_st.egoYawRateSource})')}');
    return Column(children: [
      Expanded(child: Stack(fit: StackFit.expand, children: [
        ListenableBuilder(listenable: _st, builder: (_, __) => LaneModelView(
          state: _st, stale: false,
          cameraObjects: _detecting ? () => _svc.objects() : () => const <CameraObject>[])),
        Positioned(left: 8, top: 8, right: 8, child: IgnorePointer(child: Row(
          crossAxisAlignment: CrossAxisAlignment.start, children: [
            Expanded(child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(color: const Color(0xCC101722), borderRadius: BorderRadius.circular(8)),
              child: Text(info, style: const TextStyle(fontSize: 13, color: Colors.white)))),
            if (_jpeg != null) ...[
              const SizedBox(width: 8),
              ClipRRect(borderRadius: BorderRadius.circular(6), child: SizedBox(width: 160, height: 90,
                child: Image.memory(_jpeg!, fit: BoxFit.cover, gaplessPlayback: true))),
            ],
          ]))),
      ])),
      Container(color: const Color(0xFF101722), padding: const EdgeInsets.fromLTRB(4, 0, 4, 8), child: Row(children: [
        IconButton(icon: const Icon(Icons.replay_5, color: Colors.white), onPressed: () => _seek(t - 5)),
        IconButton(icon: Icon(_playing ? Icons.pause_rounded : Icons.play_arrow_rounded, color: Colors.white, size: 32),
          onPressed: _toggle),
        IconButton(icon: const Icon(Icons.forward_5, color: Colors.white), onPressed: () => _seek(t + 5)),
        Expanded(child: Slider(
          value: t, min: 0, max: f.duration <= 0 ? 1 : f.duration,
          onChanged: (v) => _seek(v),
        )),
      ])),
    ]);
  }
}
