// 天氣查詢（2026-11-24，Gemini 語音助理的 get_weather）
// 資料來源：Open-Meteo（https://open-meteo.com，免金鑰；個人非商業使用）
//   https://api.open-meteo.com/v1/forecast?latitude=..&longitude=..&current=..&hourly=..&daily=..&timezone=auto
// 位置：
//   沒指定地點 → 手機定位（最近 2 分鐘內的定位直接用，否則重新定位最多 8 秒）
//   指定地點（「台中天氣」）→ 手機系統的地名查詢（geocoding 套件）
// 隱私：座標只送 Open-Meteo，不送 Gemini；送給 Gemini 的只有地名（鄉鎮）與天氣數字。
// 結果快取 10 分鐘（同一地點約 3 公里內），不重複查詢。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:geocoding/geocoding.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:opview/common/i18n.dart';

class WeatherException implements Exception {
  /// 念給使用者聽的一句話
  final String spoken;
  final String detail;
  const WeatherException(this.spoken, [this.detail = '']);
  @override
  String toString() => 'WeatherException($spoken${detail.isEmpty ? '' : ': $detail'})';
}

/// WMO 天氣代碼 → 中文
String wmoText(int? code) => switch (code) {
      0 => tr('晴', 'clear'),
      1 => tr('大致晴朗', 'mostly clear'),
      2 => tr('多雲', 'partly cloudy'),
      3 => tr('陰', 'overcast'),
      45 || 48 => tr('有霧', 'foggy'),
      51 || 53 || 55 => tr('毛毛雨', 'drizzle'),
      56 || 57 => tr('凍毛毛雨', 'freezing drizzle'),
      61 => tr('小雨', 'light rain'),
      63 => tr('中雨', 'rain'),
      65 => tr('大雨', 'heavy rain'),
      66 || 67 => tr('凍雨', 'freezing rain'),
      71 || 73 || 75 || 77 => tr('下雪', 'snow'),
      80 => tr('短暫陣雨', 'brief showers'),
      81 => tr('陣雨', 'showers'),
      82 => tr('強烈陣雨', 'heavy showers'),
      85 || 86 => tr('陣雪', 'snow showers'),
      95 => tr('雷雨', 'thunderstorms'),
      96 || 99 => tr('雷雨伴隨冰雹', 'thunderstorms with hail'),
      _ => tr('不明', 'unknown'),
    };

class WeatherService {
  WeatherService._();
  static final instance = WeatherService._();
  http.Client client = http.Client();

  ({double lat, double lon, DateTime at, Map<String, dynamic> data})? _cache;
  static const cacheFor = Duration(minutes: 10);

  /// [place]：使用者說的地名（null / 空 = 目前位置）
  Future<Map<String, dynamic>> query({String? place}) async {
    final p = place?.trim() ?? '';
    final ({double lat, double lon, String name}) loc = p.isEmpty ? await _here() : await _named(p);
    final c = _cache;
    Map<String, dynamic> raw;
    if (c != null && DateTime.now().difference(c.at) < cacheFor &&
        Geolocator.distanceBetween(c.lat, c.lon, loc.lat, loc.lon) < 3000) {
      raw = c.data;
    } else {
      raw = await _fetch(loc.lat, loc.lon);
      _cache = (lat: loc.lat, lon: loc.lon, at: DateTime.now(), data: raw);
    }
    return summarize(raw, place: loc.name, now: DateTime.now());
  }

  Future<({double lat, double lon, String name})> _here() async {
    final pos = await _position();
    return (lat: pos.latitude, lon: pos.longitude, name: await _placeName(pos.latitude, pos.longitude));
  }

  Future<Position> _position() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) throw WeatherException(tr('請開啟手機定位', 'Please turn on location on your phone'));
      var perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied) perm = await Geolocator.requestPermission();
      if (perm == LocationPermission.denied || perm == LocationPermission.deniedForever) {
        throw WeatherException(tr('沒有位置權限，無法查目前位置的天氣', 'No location permission, so I can\'t check the weather here'));
      }
      final last = await Geolocator.getLastKnownPosition();
      if (last != null && DateTime.now().difference(last.timestamp) < const Duration(minutes: 2)) return last;
      try {
        return await Geolocator.getCurrentPosition(
            locationSettings: const LocationSettings(accuracy: LocationAccuracy.medium, timeLimit: Duration(seconds: 8)));
      } catch (_) {
        if (last != null) return last; // 重新定位失敗：用比較舊的定位（天氣不需要很準）
        throw WeatherException(tr('定位失敗', 'Location failed'));
      }
    } on WeatherException {
      rethrow;
    } catch (e) {
      throw WeatherException(tr('定位失敗', 'Location failed'), '${e.runtimeType}');
    }
  }

  /// 最近一次的手機定位（10 分鐘內），不主動定位、不跳權限；沒有回 null（附近地點搜尋用）
  Future<({double lat, double lon})?> lastKnown() async {
    try {
      final perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied || perm == LocationPermission.deniedForever) return null;
      final p = await Geolocator.getLastKnownPosition();
      if (p == null || DateTime.now().difference(p.timestamp) > const Duration(minutes: 10)) return null;
      return (lat: p.latitude, lon: p.longitude);
    } catch (_) {
      return null;
    }
  }

  /// 目前位置的路名與縣市（語音助理「現在在哪條路」用）；[heading] 移動中才有（度，北 = 0）
  Future<({String street, String? city, double? heading})> locate() async {
    final pos = await _position();
    try {
      await setLocaleIdentifier(AppLang.isEn ? 'en_US' : 'zh_TW');
      final marks = await placemarkFromCoordinates(pos.latitude, pos.longitude).timeout(const Duration(seconds: 6));
      var street = '';
      String? city;
      for (final m in marks) {
        if (street.isEmpty) street = (m.thoroughfare ?? '').trim();
        final c = (m.administrativeArea ?? '').trim();
        if (city == null && c.isNotEmpty) city = c;
      }
      final moving = pos.speed.isFinite && pos.speed > 2 && pos.heading.isFinite && pos.heading >= 0;
      return (street: street, city: city, heading: moving ? pos.heading : null);
    } catch (e) {
      throw WeatherException(tr('查不到目前的路名', 'Can\'t find the current road name'), '${e.runtimeType}');
    }
  }

  /// 鄉鎮名稱（「台中市西屯區」）；查不到就「目前位置」
  Future<String> _placeName(double lat, double lon) async {
    try {
      await setLocaleIdentifier(AppLang.isEn ? 'en_US' : 'zh_TW');
      final marks = await placemarkFromCoordinates(lat, lon).timeout(const Duration(seconds: 5));
      if (marks.isNotEmpty) {
        final m = marks.first;
        final city = (m.administrativeArea ?? '').trim();
        final town = [m.subAdministrativeArea, m.locality]
            .map((s) => (s ?? '').trim())
            .firstWhere((s) => s.isNotEmpty && s != city, orElse: () => '');
        final name = AppLang.isEn ? [town, city].where((s) => s.isNotEmpty).join(', ') : '$city$town';
        if (name.isNotEmpty) return name;
      }
    } catch (_) {}
    return tr('目前位置', 'your location');
  }

  Future<({double lat, double lon, String name})> _named(String place) async {
    try {
      final locs = await locationFromAddress(place).timeout(const Duration(seconds: 6));
      if (locs.isEmpty) throw WeatherException(tr('找不到「$place」這個地方', 'Can\'t find a place called "$place"'));
      return (lat: locs.first.latitude, lon: locs.first.longitude, name: place);
    } on WeatherException {
      rethrow;
    } catch (e) {
      throw WeatherException(tr('找不到「$place」這個地方', 'Can\'t find a place called "$place"'), '${e.runtimeType}');
    }
  }

  static Uri forecastUri(double lat, double lon) => Uri.https('api.open-meteo.com', '/v1/forecast', {
        'latitude': lat.toStringAsFixed(3),
        'longitude': lon.toStringAsFixed(3),
        'current': 'temperature_2m,apparent_temperature,relative_humidity_2m,precipitation,weather_code,wind_speed_10m',
        'hourly': 'precipitation_probability,weather_code',
        'daily': 'weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max',
        'timezone': 'auto',
        'forecast_days': '2',
      });

  Future<Map<String, dynamic>> _fetch(double lat, double lon) async {
    final t0 = DateTime.now();
    try {
      final res = await client.get(forecastUri(lat, lon)).timeout(const Duration(seconds: 10));
      if (res.statusCode != 200) throw WeatherException(tr('天氣資料暫時查不到', 'Weather data is unavailable right now'), 'HTTP ${res.statusCode}');
      final d = jsonDecode(utf8.decode(res.bodyBytes));
      if (d is! Map<String, dynamic>) throw WeatherException(tr('天氣資料格式不對', 'The weather data format is invalid'));
      debugPrint('[opview] 語音助理：天氣查詢 ${DateTime.now().difference(t0).inMilliseconds} ms');
      return d;
    } on WeatherException {
      rethrow;
    } on TimeoutException {
      throw WeatherException(tr('天氣查詢逾時', 'The weather request timed out'));
    } on SocketException {
      throw WeatherException(tr('目前沒有網路，查不到天氣', 'No network right now, can\'t check the weather'));
    } on http.ClientException {
      throw WeatherException(tr('目前沒有網路，查不到天氣', 'No network right now, can\'t check the weather'));
    } on FormatException {
      throw WeatherException(tr('天氣資料格式不對', 'The weather data format is invalid'));
    }
  }

  /// Open-Meteo 回應 → 給 Gemini 的精簡內容（拆出來方便測試）
  static Map<String, dynamic> summarize(Map<String, dynamic> raw, {required String place, required DateTime now}) {
    int? r(Object? v) => v is num && v.isFinite ? v.round() : null;
    double? f1(Object? v) => v is num && v.isFinite ? double.parse(v.toStringAsFixed(1)) : null;
    final cur = raw['current'] is Map ? raw['current'] as Map : const {};
    final out = <String, dynamic>{
      'place': place,
      'source': 'Open-Meteo',
      'now': {
        'weather': wmoText(r(cur['weather_code'])),
        'temperature_c': r(cur['temperature_2m']),
        'feels_like_c': r(cur['apparent_temperature']),
        'humidity_percent': r(cur['relative_humidity_2m']),
        'precipitation_mm': f1(cur['precipitation']),
        'wind_kmh': r(cur['wind_speed_10m']),
      },
    };
    // 未來 3 小時：最高降雨機率、會不會下雨
    final hourly = raw['hourly'];
    if (hourly is Map && hourly['time'] is List) {
      final times = (hourly['time'] as List).cast<Object?>();
      final probs = hourly['precipitation_probability'] is List ? hourly['precipitation_probability'] as List : const [];
      final codes = hourly['weather_code'] is List ? hourly['weather_code'] as List : const [];
      final hourNow = DateTime(now.year, now.month, now.day, now.hour);
      int? maxProb;
      final kinds = <String>{};
      for (var i = 0; i < times.length; i++) {
        final t = DateTime.tryParse('${times[i]}');
        if (t == null || t.isBefore(hourNow) || !t.isBefore(hourNow.add(const Duration(hours: 3)))) continue;
        final pr = i < probs.length ? r(probs[i]) : null;
        if (pr != null && (maxProb == null || pr > maxProb)) maxProb = pr;
        final c = i < codes.length ? r(codes[i]) : null;
        if (c != null && c >= 51) kinds.add(wmoText(c));
      }
      out['next_3_hours'] = {
        if (maxProb != null) 'max_rain_probability_percent': maxProb,
        'rain_types': kinds.isEmpty ? tr('無', 'none') : kinds.join(tr('、', ', ')),
      };
    }
    final daily = raw['daily'];
    if (daily is Map && daily['time'] is List) {
      Map<String, dynamic> day(int i) {
        Object? at(String k) => daily[k] is List && (daily[k] as List).length > i ? (daily[k] as List)[i] : null;
        return {
          'weather': wmoText(r(at('weather_code'))),
          'max_c': r(at('temperature_2m_max')),
          'min_c': r(at('temperature_2m_min')),
          'rain_probability_percent': r(at('precipitation_probability_max')),
        };
      }
      final n = (daily['time'] as List).length;
      if (n > 0) out['today'] = day(0);
      if (n > 1) out['tomorrow'] = day(1);
    }
    return out;
  }

  /// 沒有 Gemini（沒金鑰 / 額度用完）時直接念的一句話
  static String spokenSummary(Map<String, dynamic> w, {bool tomorrow = false}) {
    final tm = w['tomorrow'] as Map?;
    if (tomorrow && tm != null) {
      final b = StringBuffer(tr('${w['place']}明天${tm['weather']}', '${w['place']} tomorrow: ${tm['weather']}'));
      if (tm['min_c'] != null && tm['max_c'] != null) b.write(tr('，${tm['min_c']}到${tm['max_c']}度', ', ${tm['min_c']} to ${tm['max_c']} degrees'));
      final p = tm['rain_probability_percent'];
      if (p is int) b.write(p >= 30 ? tr('，降雨機率$p%', ', $p% chance of rain') : tr('，不太會下雨', ', rain unlikely'));
      return b.toString();
    }
    final now = w['now'] as Map? ?? const {};
    final today = w['today'] as Map?;
    final next = w['next_3_hours'] as Map?;
    final b = StringBuffer(tr('${w['place']}現在${now['weather']}', '${w['place']} now: ${now['weather']}'));
    if (now['temperature_c'] != null) b.write(tr('，${now['temperature_c']}度', ', ${now['temperature_c']} degrees'));
    if (today != null && today['max_c'] != null && today['min_c'] != null) {
      b.write(tr('，今天${today['min_c']}到${today['max_c']}度', ', today ${today['min_c']} to ${today['max_c']} degrees'));
    }
    final p = next?['max_rain_probability_percent'];
    if (p is int) b.write(p >= 30 ? tr('，未來三小時降雨機率$p%', ', $p% chance of rain in the next three hours') : tr('，未來三小時不太會下雨', ', rain unlikely in the next three hours'));
    return b.toString();
  }
}
