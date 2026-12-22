// comma :5088 設定服務（dp dashy serverd / sp opviewd）要用哪個位址（2026-11-28，三個問題第 2 節）
//
// 手機當熱點、comma 同時有 IPv6 全域位址時，mDNS 解析出來的可能是 IPv6；
// 舊版 comma 的 :5088 只聽 IPv4（0.0.0.0），IPv6 連線直接被拒（errno 111），
// 實驗模式、讀車型、OP 設定網頁都會失敗。
//   - 呼叫 :5088 優先用 IPv4（ConnectionManager.commaApiHost：手上的位址是 IPv6 時改用最近一次看到的 IPv4）
//   - URL 一律用 Uri(host: …) 組，IPv6 會自動加中括號（http://[addr]:5088）
//   - 用 IPv6 被拒 / 連不到時，自動改試已知的 IPv4（withCommaHost）

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;

bool isIPv4Host(String host) => InternetAddress.tryParse(host)?.type == InternetAddressType.IPv4;
bool isIPv6Host(String host) => host.contains(':');

/// 最近一次看到的 comma IPv4（由 ConnectionManager 設定；沒有時回傳 null）
String? Function()? commaIPv4Fallback;

/// 呼叫 :5088 時依序嘗試的位址：傳入的是 IPv6 而且知道 IPv4 時，IPv4 先試、IPv6 後試
List<String> commaApiHostOrder(String host) {
  if (!isIPv6Host(host)) return [host];
  final v4 = commaIPv4Fallback?.call();
  if (v4 == null || v4.isEmpty || v4 == host) return [host];
  return [v4, host];
}

/// 換下一個位址還有機會成功的錯誤（被拒、沒有路由、逾時）；comma 有回應（HTTP 錯誤碼）時不換
bool isCommaUnreachable(Object e) {
  if (e is TimeoutException || e is SocketException) return true;
  final t = e.toString();
  return t.contains('Connection refused') || t.contains('errno = 111') || t.contains('No route to host') ||
      t.contains('Network is unreachable') || t.contains('Connection timed out');
}

/// 依 [commaApiHostOrder] 呼叫 [call]；前一個位址連不到時改試下一個
Future<T> withCommaHost<T>(String host, Future<T> Function(String host) call) async {
  final hosts = commaApiHostOrder(host);
  for (var i = 0;; i++) {
    try {
      return await call(hosts[i]);
    } catch (e) {
      if (i >= hosts.length - 1 || !isCommaUnreachable(e)) rethrow;
      debugPrint('[opview] :5088 用 ${hosts[i]} 連不到（$e），改試 ${hosts[i + 1]}');
    }
  }
}
