// 尋找愛車（2026-12-02）
//
// 車輛打 P 檔時（carState.gearShifter 由 P 以外的已知檔位變成 park，見 UIState.parkEvents）
// 用手機 GPS 記錄停車位置，存在 SharedPreferences（App 重開、手機重開都還在）。
// 主畫面「尋找愛車」按鈕：用記錄的座標開 Google Maps 標點。
//
// 注意：
//   - 檔位只在 opview 畫面串流中才收得到（主畫面不建立 WebRTC），所以要在 opview 畫面打 P 檔才會記錄；
//     App 在背景但串流沒斷（背景保持）也可以。
//   - 只記錄最新一筆，新的覆蓋舊的。
//   - 座標只存在手機本機，不寫 log（log 只寫有沒有成功、誤差）。

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:opview/common/i18n.dart';

class ParkedSpot {
  final double lat, lon;
  /// GPS 誤差（公尺）；null = 不知道
  final double? accuracy;
  final DateTime time;
  const ParkedSpot(this.lat, this.lon, this.accuracy, this.time);

  Map<String, dynamic> toJson() => {
        'lat': lat,
        'lon': lon,
        if (accuracy != null) 'acc': accuracy,
        't': time.millisecondsSinceEpoch,
      };

  static ParkedSpot? fromJson(Object? j) {
    if (j is! Map) return null;
    final lat = (j['lat'] as num?)?.toDouble(), lon = (j['lon'] as num?)?.toDouble();
    final t = (j['t'] as num?)?.toInt();
    if (!validLatLon(lat, lon) || t == null) return null;
    return ParkedSpot(lat!, lon!, (j['acc'] as num?)?.toDouble(),
        DateTime.fromMillisecondsSinceEpoch(t));
  }

  /// Google Maps 在停車位置標點（不自動導航；要導航可在 Google Maps 自己按「路線」）
  Uri get mapsUri => Uri.https('www.google.com', '/maps/search/', {
        'api': '1',
        'query': '${lat.toStringAsFixed(7)},${lon.toStringAsFixed(7)}',
      });

  /// 「12/01 22:15」；同一天只顯示時間
  String timeText(DateTime now) {
    String two(int v) => v.toString().padLeft(2, '0');
    final hm = '${two(time.hour)}:${two(time.minute)}';
    final sameDay = time.year == now.year && time.month == now.month && time.day == now.day;
    return sameDay ? tr('今天 $hm', 'Today $hm') : '${two(time.month)}/${two(time.day)} $hm';
  }
}

bool validLatLon(double? lat, double? lon) =>
    lat != null && lon != null && lat.isFinite && lon.isFinite &&
    lat.abs() <= 90 && lon.abs() <= 180 && !(lat == 0 && lon == 0);

class ParkedCar extends ChangeNotifier {
  static final instance = ParkedCar();
  static const prefKey = 'parked_car_spot';

  ParkedSpot? _spot;
  ParkedSpot? get spot => _spot;
  bool _loaded = false;
  bool _recording = false;
  bool get recording => _recording;
  /// 上次記錄失敗的原因（主畫面顯示一行）；成功後清掉
  String? lastError;

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(prefKey);
      if (raw != null) _spot = ParkedSpot.fromJson(jsonDecode(raw));
      notifyListeners();
    } catch (e) {
      debugPrint('[parked-car] load failed: ${e.runtimeType}');
    }
  }

  @visibleForTesting
  Future<void> save(ParkedSpot s) async {
    _spot = s;
    lastError = null;
    notifyListeners();
    final p = await SharedPreferences.getInstance();
    await p.setString(prefKey, jsonEncode(s.toJson()));
  }

  /// 打 P 檔時呼叫：取得手機目前位置並記錄。記錄中再呼叫會略過（P 檔訊號抖動）。
  Future<void> record() async {
    if (_recording) return;
    _recording = true;
    notifyListeners();
    try {
      await load();
      final pos = await _position();
      await save(ParkedSpot(pos.latitude, pos.longitude,
          pos.accuracy.isFinite && pos.accuracy >= 0 ? pos.accuracy : null, DateTime.now()));
      debugPrint('[parked-car] P 檔：已記錄停車位置（誤差 ${pos.accuracy.round()} m）');
    } catch (e) {
      lastError = e is StateError ? e.message : tr('無法取得定位', 'Can\'t get a location');
      debugPrint('[parked-car] P 檔：記錄停車位置失敗 $lastError');
    } finally {
      _recording = false;
      notifyListeners();
    }
  }

  Future<Position> _position() async {
    if (!await Geolocator.isLocationServiceEnabled()) throw StateError(tr('手機定位未開啟', 'phone location is off'));
    var perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied) perm = await Geolocator.requestPermission();
    if (perm == LocationPermission.denied || perm == LocationPermission.deniedForever) {
      throw StateError(tr('沒有位置權限', 'no location permission'));
    }
    try {
      final p = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 20),
        ),
      );
      if (validLatLon(p.latitude, p.longitude)) return p;
    } catch (e) {
      debugPrint('[parked-car] getCurrentPosition failed: ${e.runtimeType}');
    }
    // 室內停車場等收不到衛星：退回系統最後已知位置（2 分鐘內，剛開進來的位置）
    final last = await Geolocator.getLastKnownPosition();
    if (last != null &&
        validLatLon(last.latitude, last.longitude) &&
        DateTime.now().difference(last.timestamp).inSeconds.abs() <= 120) {
      return last;
    }
    throw StateError(tr('收不到 GPS 定位', 'no GPS signal'));
  }

  /// 開 Google Maps；沒有記錄或開不了回傳 false
  Future<bool> openInMaps() async {
    final s = _spot;
    if (s == null) return false;
    try {
      return await launchUrl(s.mapsUri, mode: LaunchMode.externalApplication);
    } catch (_) {
      return false;
    }
  }
}
