import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:opview/selfdrive/ui/ui_state.dart';
import 'package:opview/services/parked_car.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('park event only on known non-P gear → P', () async {
    final s = UIState();
    var n = 0;
    s.parkEvents.listen((_) => n++);
    s.applyCarState({'gearShifter': 'park'}); // 剛連上就在 P（unknown → park）：不算
    s.applyCarState({'gearShifter': 'park'});
    await Future<void>.delayed(Duration.zero);
    expect(n, 0);
    s.applyCarState({'gearShifter': 'drive'});
    s.applyCarState({'gearShifter': 'park'}); // D → P
    s.applyCarState({'gearShifter': 'park'}); // 持續 P 不重複
    await Future<void>.delayed(Duration.zero);
    expect(n, 1);
    s.applyCarState({'gearShifter': 4}); // reverse（數字列舉）
    s.applyCarState({'gearShifter': 1}); // park
    await Future<void>.delayed(Duration.zero);
    expect(n, 2);
  });

  test('spot json round-trip, maps url and time text', () async {
    SharedPreferences.setMockInitialValues({});
    final spot = ParkedSpot(25.0330, 121.5654, 8.4, DateTime(2026, 12, 1, 22, 5));
    final back = ParkedSpot.fromJson(jsonDecode(jsonEncode(spot.toJson())))!;
    expect(back.lat, spot.lat);
    expect(back.lon, spot.lon);
    expect(back.accuracy, 8.4);
    expect(back.time, spot.time);
    final u = back.mapsUri;
    expect(u.host, 'www.google.com');
    expect(u.path, '/maps/search/');
    expect(u.queryParameters['query'], '25.0330000,121.5654000');
    expect(u.queryParameters.containsKey('travelmode'), isFalse);
    expect(back.timeText(DateTime(2026, 12, 1, 23)), '今天 22:05');
    expect(back.timeText(DateTime(2026, 12, 2, 8)), '12/01 22:05');
    expect(ParkedSpot.fromJson({'lat': 0, 'lon': 0, 't': 1}), isNull);
    expect(ParkedSpot.fromJson({'lat': 95, 'lon': 10, 't': 1}), isNull);

    final car = ParkedCar();
    await car.save(spot);
    final p = await SharedPreferences.getInstance();
    expect(p.getString(ParkedCar.prefKey), isNotNull);
    final car2 = ParkedCar();
    await car2.load();
    expect(car2.spot?.lat, spot.lat);
  });
}
