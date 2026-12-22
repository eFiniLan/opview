// 錄影查詢（v2.0.16，顯示設定 →「Gemini 語音助理」→「錄影上限」下方進入）
//   列出 opview 語音助理存的錄影（Movies/opview），點一下用相簿 / 影片 App 開啟，長按可刪除。
//   原生端見 VoiceAssistant.kt 的 listCaptures / captureThumb / openCapture / deleteCapture。
//   （2026-11-27 依使用者：取消主畫面的「錄影查詢」「截圖查詢」按鈕，只保留錄影查詢、移到顯示設定。
//    頁面與原生端仍支援 CaptureKind.image，目前沒有入口。）
//
// 為什麼要這頁：部分手機（例如小米相簿）把 App 建的資料夾收在「其他相簿」裡，使用者常找不到錄影。
// 不需要儲存權限：Android 10 以上只列 opview 自己存的檔案。限制：App 解除安裝重裝後，舊檔不會列在這裡
// （檔案還在，相簿 / 檔案管理看得到）；一般更新不受影響。
// 不上傳、不記錄檔案內容；縮圖只在這頁的記憶體裡快取。

import 'dart:io' show Platform;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:opview/selfdrive/ui/ui_palette.dart';
import 'package:opview/common/i18n.dart';

const _channel = MethodChannel('org.dragonpilot.opview/assistant');

enum CaptureKind { video, image }

extension on CaptureKind {
  String get arg => this == CaptureKind.video ? 'video' : 'image';
  String get label => this == CaptureKind.video ? tr('錄影', 'Recordings') : tr('截圖', 'Screenshots');
}

class CaptureItem {
  final String id; // content:// URI（Android 10+）或完整路徑（Android 9 以下）
  final String name;
  final int bytes;
  final DateTime time;
  final int durationMs;
  const CaptureItem(this.id, this.name, this.bytes, this.time, this.durationMs);

  static CaptureItem? fromMap(Object? o) {
    if (o is! Map) return null;
    final id = o['id'];
    if (id is! String || id.isEmpty) return null;
    return CaptureItem(
      id,
      (o['name'] as String?) ?? '',
      (o['bytes'] as num?)?.toInt() ?? 0,
      DateTime.fromMillisecondsSinceEpoch((o['time'] as num?)?.toInt() ?? 0),
      (o['durationMs'] as num?)?.toInt() ?? 0,
    );
  }
}

/// 容量文字：1.2 MB / 340 KB
String formatCaptureSize(int bytes) {
  if (bytes >= 1024 * 1024) return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  if (bytes >= 1024) return '${(bytes / 1024).round()} KB';
  return '$bytes B';
}

/// 長度文字：45 秒 / 2:05 / 1:02:03
String formatCaptureDuration(int ms) {
  final s = (ms / 1000).round();
  if (s < 60) return tr('$s 秒', '$s s');
  final h = s ~/ 3600, m = (s % 3600) ~/ 60, sec = s % 60;
  String two(int v) => v.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(sec)}' : '$m:${two(sec)}';
}

/// 日期時間文字：今天 14:05 / 11/26 14:05 / 2025/11/26 14:05
String formatCaptureTime(DateTime t, {DateTime? now}) {
  final n = now ?? DateTime.now();
  String two(int v) => v.toString().padLeft(2, '0');
  final hm = '${two(t.hour)}:${two(t.minute)}';
  if (t.year == n.year && t.month == n.month && t.day == n.day) return tr('今天 $hm', 'Today $hm');
  if (t.year == n.year) return '${t.month}/${t.day} $hm';
  return '${t.year}/${t.month}/${t.day} $hm';
}

/// Android 13+ 錄影完成通知的權限：沒有權限且還沒問過就問一次（原生端記住問過，不重複打擾）。
/// 回傳目前是否已有權限（呼叫當下；剛跳出的對話框結果不算）；不支援 / 失敗 = null。
/// 只在設定畫面呼叫（開啟語音助理、打開錄影查詢），不在開車中「開始錄影」時跳系統對話框。
Future<bool?> askCaptureNotifyPermission() async {
  if (kIsWeb || !Platform.isAndroid) return null;
  try {
    final r = await _channel.invokeMapMethod<String, dynamic>('askNotifyPermission');
    return r?['granted'] as bool?;
  } catch (_) {
    return null;
  }
}

class CapturesPage extends StatelessWidget {
  final CaptureKind kind;
  const CapturesPage({super.key, this.kind = CaptureKind.video});

  static Future<void> open(BuildContext context, CaptureKind kind) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => CapturesPage(kind: kind)));

  @override
  Widget build(BuildContext context) {
    final p = UiPalette.current;
    return Scaffold(
      backgroundColor: p.homeBg ?? Colors.black,
      appBar: AppBar(backgroundColor: p.card, title: Text(tr('${kind.label}查詢', '${kind.label}'))),
      body: _CaptureList(kind: kind),
    );
  }
}

class _CaptureList extends StatefulWidget {
  final CaptureKind kind;
  const _CaptureList({required this.kind});

  @override
  State<_CaptureList> createState() => _CaptureListState();
}

class _CaptureListState extends State<_CaptureList> with AutomaticKeepAliveClientMixin {
  List<CaptureItem>? _items;
  String? _where;
  bool _legacy = false;
  String? _error;
  bool _loading = false;
  /// 錄影完成通知權限（Android 13+）：false 時頁首提示；null = 不適用 / 未知
  bool? _notifyGranted;
  final _thumbs = <String, Future<Uint8List?>>{};

  @override
  bool get wantKeepAlive => true;

  bool get _supported => !kIsWeb && Platform.isAndroid;

  @override
  void initState() {
    super.initState();
    _load();
    if (widget.kind == CaptureKind.video) {
      askCaptureNotifyPermission().then((g) { if (mounted) setState(() => _notifyGranted = g); });
    }
  }

  Future<void> _load() async {
    if (!_supported) {
      setState(() => _error = tr('只支援 Android 手機', 'Android phones only'));
      return;
    }
    setState(() => _loading = true);
    try {
      final r = await _channel.invokeMapMethod<String, dynamic>('listCaptures', {'kind': widget.kind.arg});
      if (!mounted) return;
      final err = r?['error'];
      if (err != null) {
        debugPrint('[opview] captures: list ${widget.kind.arg} failed: $err');
        setState(() { _error = tr('讀取失敗', 'Failed to load'); _loading = false; });
        return;
      }
      final list = (r?['items'] as List?) ?? const [];
      setState(() {
        _items = list.map(CaptureItem.fromMap).whereType<CaptureItem>().toList();
        _where = r?['where'] as String?;
        _legacy = r?['legacy'] == true;
        _error = null;
        _loading = false;
      });
    } catch (e) {
      debugPrint('[opview] captures: list ${widget.kind.arg} error: $e');
      if (mounted) setState(() { _error = tr('讀取失敗', 'Failed to load'); _loading = false; });
    }
  }

  Future<Uint8List?> _thumb(CaptureItem it) => _thumbs.putIfAbsent(it.id, () async {
        try {
          return await _channel.invokeMethod<Uint8List>('captureThumb', {'id': it.id, 'kind': widget.kind.arg});
        } catch (_) {
          return null;
        }
      });

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg), duration: const Duration(seconds: 2)));
  }

  Future<void> _open(CaptureItem it) async {
    try {
      final r = await _channel.invokeMapMethod<String, dynamic>('openCapture', {'id': it.id, 'kind': widget.kind.arg});
      final err = r?['error'];
      if (err != null) _snack(err.toString().contains(tr('沒有可以開啟', 'No app can open it')) ? err.toString() : tr('無法開啟這個檔案', 'Can\'t open this file'));
    } catch (_) {
      _snack(tr('無法開啟這個檔案', 'Can\'t open this file'));
    }
  }

  Future<void> _delete(CaptureItem it) async {
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: Text(tr('刪除這個${widget.kind.label}？', 'Delete this file? (${widget.kind.label})')),
      content: Text(tr('${it.name}\n刪除後無法復原。', '${it.name}\nThis can\'t be undone.')),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('取消', 'Cancel'))),
        TextButton(onPressed: () => Navigator.pop(ctx, true),
            child: Text(tr('刪除', 'Delete'), style: TextStyle(color: Colors.redAccent))),
      ],
    ));
    if (ok != true) return;
    try {
      final r = await _channel.invokeMapMethod<String, dynamic>('deleteCapture', {'id': it.id});
      if (!mounted) return; // 刪除期間已離開這頁
      if (r?['ok'] == true) {
        _thumbs.remove(it.id);
        setState(() => _items = [...?_items]..removeWhere((e) => e.id == it.id));
        _snack(tr('已刪除', 'Deleted'));
      } else {
        _snack(tr('刪除失敗', 'Delete failed'));
      }
    } catch (_) {
      _snack(tr('刪除失敗', 'Delete failed'));
    }
  }

  void _menu(CaptureItem it) {
    showModalBottomSheet<void>(context: context, builder: (ctx) => SafeArea(child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ListTile(title: Text(it.name, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text(_detail(it))),
        ListTile(leading: const Icon(Icons.open_in_new), title: Text(tr('開啟', 'Open')),
            onTap: () { Navigator.pop(ctx); _open(it); }),
        ListTile(leading: const Icon(Icons.delete_outline, color: Colors.redAccent),
            title: Text(tr('刪除', 'Delete'), style: TextStyle(color: Colors.redAccent)),
            onTap: () { Navigator.pop(ctx); _delete(it); }),
      ],
    )));
  }

  String _detail(CaptureItem it) => [
        formatCaptureTime(it.time),
        if (widget.kind == CaptureKind.video && it.durationMs > 0) formatCaptureDuration(it.durationMs),
        formatCaptureSize(it.bytes),
      ].join(' · ');

  Widget _header() {
    final where = _where;
    final hint = _legacy
        ? tr('這支手機（Android 9 以下）存在 App 資料夾，相簿看不到，只能在這裡開啟。', 'On this phone (Android 9 or older) files are kept in the app folder. They don\'t show in the gallery and can only be opened here.')
        : tr('相簿裡的「opview」相簿也看得到；小米等手機可能收在「相簿」分頁最下面的「其他相簿」。', 'Also in the "opview" album of your gallery. On Xiaomi and similar phones, look under "Other albums" at the bottom of the Albums tab.');
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (where != null)
          Text(tr('存放位置：$where', 'Location: $where'), style: const TextStyle(fontSize: 13, color: Colors.white70)),
        const SizedBox(height: 2),
        Text(hint, style: const TextStyle(fontSize: 12, color: Colors.white54)),
        const SizedBox(height: 2),
        Text(tr('點一下開啟，長按可刪除。', 'Tap to open, long-press to delete.'), style: TextStyle(fontSize: 12, color: Colors.white54)),
        if (_notifyGranted == false) ...[
          const SizedBox(height: 2),
          Text(tr('通知權限未開啟：錄影存好時不會跳「錄影已儲存」通知（可到系統設定 → 應用程式 → opview → 通知開啟）。', 'Notifications are off, so no "Recording saved" notice will appear (System settings → Apps → opview → Notifications).'),
              style: TextStyle(fontSize: 12, color: Color(0xFFFFB300))),
        ],
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final items = _items;
    if (items == null) {
      return Center(child: _loading
          ? const CircularProgressIndicator()
          : Column(mainAxisSize: MainAxisSize.min, children: [
              Text(_error ?? '', style: const TextStyle(color: Colors.white70)),
              if (_supported) TextButton(onPressed: _load, child: Text(tr('重新讀取', 'Reload'))),
            ]));
    }
    final w = MediaQuery.sizeOf(context).width;
    final cols = (w / 220).floor().clamp(2, 6);
    return RefreshIndicator(
      onRefresh: _load,
      child: CustomScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverToBoxAdapter(child: _header()),
          if (items.isEmpty)
            SliverFillRemaining(hasScrollBody: false, child: Center(child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                widget.kind == CaptureKind.video
                    ? tr('還沒有錄影。\n在 opview 畫面對語音助理說「開始錄影」就會存到這裡。\n\n'
                      '重新安裝過 App 的話，之前的錄影不會列在這裡，請到相簿或檔案管理的 Movies/opview 找。', 'No recordings yet.\n'
        'In the opview view, tell the voice assistant "start recording" and it will be saved here.\n\n'
        'If the app was reinstalled, older recordings are not listed here. Look in Movies/opview in your gallery or file manager.')
                    : tr('還沒有截圖。\n在 opview 畫面對語音助理說「截圖」就會存到這裡。\n\n'
                      '重新安裝過 App 的話，之前的截圖不會列在這裡，請到相簿或檔案管理的 Pictures/opview 找。', 'No screenshots yet.\n'
        'In the opview view, tell the voice assistant "screenshot" and it will be saved here.\n\n'
        'If the app was reinstalled, older screenshots are not listed here. Look in Pictures/opview in your gallery or file manager.'),
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white60, height: 1.5),
              ),
            )))
          else
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(10, 4, 10, 16),
              sliver: SliverGrid(
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: cols, mainAxisSpacing: 10, crossAxisSpacing: 10, childAspectRatio: 1.15),
                delegate: SliverChildBuilderDelegate(
                  (ctx, i) => _tile(items[i]),
                  childCount: items.length,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _tile(CaptureItem it) {
    final p = UiPalette.current;
    final video = widget.kind == CaptureKind.video;
    return Material(
      color: p.card,
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => _open(it),
        onLongPress: () => _menu(it),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Expanded(child: Stack(fit: StackFit.expand, children: [
            FutureBuilder<Uint8List?>(
              future: _thumb(it),
              builder: (_, s) {
                final b = s.data;
                if (b != null && b.isNotEmpty) {
                  return Image.memory(b, fit: BoxFit.cover, gaplessPlayback: true);
                }
                return ColoredBox(color: Colors.black26, child: Icon(
                    video ? Icons.movie_outlined : Icons.image_outlined, color: Colors.white24, size: 36));
              },
            ),
            if (video)
              const Center(child: Icon(Icons.play_circle_fill, color: Colors.white70, size: 38)),
            if (video && it.durationMs > 0)
              Positioned(right: 6, bottom: 6, child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(6)),
                child: Text(formatCaptureDuration(it.durationMs),
                    style: const TextStyle(fontSize: 11, color: Colors.white)),
              )),
          ])),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 6, 8, 7),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(formatCaptureTime(it.time), style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
              Text(formatCaptureSize(it.bytes), style: const TextStyle(fontSize: 11, color: Colors.white54)),
            ]),
          ),
        ]),
      ),
    );
  }
}
