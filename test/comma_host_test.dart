// :5088 位址選擇（lib/services/comma_host.dart）
import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:opview/services/comma_host.dart';

void main() {
  tearDown(() => commaIPv4Fallback = null);

  test('IPv4 / IPv6 判斷', () {
    expect(isIPv4Host('172.20.10.11'), isTrue);
    expect(isIPv4Host('2001:b400::f90d'), isFalse);
    expect(isIPv6Host('2001:b400::f90d'), isTrue);
    expect(isIPv6Host('fe80::1%wlan0'), isTrue);
    expect(isIPv6Host('comma-1234.local'), isFalse);
  });

  test('位址順序：IPv6 時已知 IPv4 先試；IPv4 不改', () {
    expect(commaApiHostOrder('2001:b400::f90d'), ['2001:b400::f90d']);
    commaIPv4Fallback = () => '172.20.10.11';
    expect(commaApiHostOrder('2001:b400::f90d'), ['172.20.10.11', '2001:b400::f90d']);
    expect(commaApiHostOrder('192.168.1.5'), ['192.168.1.5']);
  });

  test('只有連不到才換下一個位址', () {
    expect(isCommaUnreachable(TimeoutException('t')), isTrue);
    expect(isCommaUnreachable(Exception('ClientException with SocketException: Connection refused (errno = 111)')), isTrue);
    expect(isCommaUnreachable(Exception('切換失敗（500）')), isFalse);
  });
}
