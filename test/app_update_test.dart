// App 更新：更新資訊驗證與版本比對（不實際下載、不開安裝畫面）
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:opview/services/app_update.dart';

const _sha = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

Map<String, Object?> _manifest({int code = 207, String? url, String sha = _sha}) => {
      'versionName': '2.0.7',
      'versionCode': code,
      'url': url ?? 'https://github.com/$updateReleasesRepo/releases/download/v2.0.7/opview-2.0.7.apk',
      'sha256': sha,
      'size': 1234,
      'notes': '- 修正',
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('manifest: only https github.com download links of the releases repo are trusted', () {
    expect(UpdateInfo.fromJson(_manifest())?.versionCode, 207);
    expect(UpdateInfo.fromJson(_manifest(url: 'http://github.com/$updateReleasesRepo/releases/download/v1/a.apk')), isNull);
    expect(UpdateInfo.fromJson(_manifest(url: 'https://evil.example/opview.apk')), isNull);
    expect(UpdateInfo.fromJson(_manifest(url: 'https://github.com/someone/else/releases/download/v1/a.apk')), isNull);
    expect(UpdateInfo.fromJson(_manifest(sha: 'abc')), isNull);
    expect(UpdateInfo.fromJson({'versionName': '2.0.7'}), isNull);
    expect(UpdateInfo.fromJson('not a map'), isNull);
  });

  group('check', () {
    final up = AppUpdater.instance;
    void serve(int status, Object? body) {
      up.clientFactory = () => MockClient((req) async {
            expect(req.url.toString(), updateManifestUrl);
            return http.Response.bytes(utf8.encode(body is String ? body : jsonEncode(body)), status);
          });
    }

    test('newer versionCode → available; same or older → up to date', () async {
      up.currentBuild = () async => 206;
      serve(200, _manifest(code: 207));
      expect((await up.check()).phase, UpdatePhase.available);
      serve(200, _manifest(code: 206));
      expect((await up.check()).phase, UpdatePhase.upToDate);
      serve(200, _manifest(code: 100));
      expect((await up.check()).phase, UpdatePhase.upToDate);
    });

    test('404 / bad json / untrusted url → error, never available', () async {
      up.currentBuild = () async => 206;
      serve(404, 'Not Found');
      expect((await up.check()).phase, UpdatePhase.error);
      serve(200, '{oops');
      expect((await up.check()).phase, UpdatePhase.error);
      serve(200, _manifest(url: 'https://evil.example/x.apk'));
      expect((await up.check()).phase, UpdatePhase.error);
    });
  });

  // v2.0.16：自動檢查更新，有新版就提醒
  group('autoCheck', () {
    final up = AppUpdater.instance;
    void serve(int status, Object? body) {
      up.clientFactory = () => MockClient((req) async =>
          http.Response.bytes(utf8.encode(body is String ? body : jsonEncode(body)), status));
    }
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      up.currentBuild = () async => 216;
      up.state.value = const UpdateState(UpdatePhase.idle);
      up.notice.value = null;
    });

    test('有新版 → 提醒；6 小時內不再自動檢查；force 可以', () async {
      await up.setAutoCheck(true);
      var t = DateTime(2026, 11, 26, 8);
      up.now = () => t;
      serve(200, _manifest(code: 300));
      expect(await up.autoCheck(), isTrue);
      expect(up.notice.value?.versionCode, 300);
      t = t.add(const Duration(hours: 5));
      expect(await up.autoCheck(), isFalse);
      t = t.add(const Duration(hours: 2));
      expect(await up.autoCheck(), isTrue);
      expect(await up.autoCheck(force: true), isTrue);
    });

    test('略過此版 / 稍後', () async {
      await up.setAutoCheck(true);
      up.now = DateTime.now;
      serve(200, _manifest(code: 301));
      await up.autoCheck(force: true);
      expect(up.notice.value?.versionCode, 301);
      await up.dismissNotice(skipVersion: true);
      await up.autoCheck(force: true);
      expect(up.notice.value, isNull); // 略過的這一版不再提醒
      serve(200, _manifest(code: 302));
      await up.autoCheck(force: true);
      expect(up.notice.value?.versionCode, 302); // 更新的版本照樣提醒
      await up.dismissNotice(); // 稍後：這次打開 App 不再提醒這一版
      await up.autoCheck(force: true);
      expect(up.notice.value, isNull);
    });

    test('已是最新版 → 不提醒；檢查失敗不顯示錯誤，也不算一次', () async {
      await up.setAutoCheck(true);
      up.now = DateTime.now;
      serve(200, _manifest(code: 216));
      await up.autoCheck(force: true);
      expect(up.notice.value, isNull);
      expect(up.state.value.phase, UpdatePhase.upToDate);
      up.state.value = const UpdateState(UpdatePhase.idle);
      serve(500, 'oops');
      // 上面那次成功的檢查剛記下時間，所以這裡要 force（不然 6 小時內不會再檢查）
      expect(await up.autoCheck(force: true), isTrue);
      expect(up.state.value.phase, UpdatePhase.idle); // 恢復原本狀態，不跳錯誤
      // 失敗不算一次：不用 force 也馬上可以再試
      expect(await up.autoCheck(), isTrue);
      // 再試成功後就記下時間：6 小時內不再自動檢查
      serve(200, _manifest(code: 216));
      expect(await up.autoCheck(), isTrue);
      expect(await up.autoCheck(), isFalse);
    });

    test('關閉自動檢查 → 不檢查、清掉提醒', () async {
      up.notice.value = UpdateInfo.fromJson(_manifest(code: 400));
      await up.setAutoCheck(false);
      expect(up.notice.value, isNull);
      expect(await up.autoCheck(force: true), isFalse);
      await up.setAutoCheck(true);
    });
  });

  // v2.0.12：下載交給系統 DownloadManager（切到其他 App 也繼續），App 內下載只在沒有 DownloadManager 時用
  group('download', () {
    final up = AppUpdater.instance;
    const ch = MethodChannel('org.dragonpilot.opview/system');
    final bytes = List<int>.generate(5000, (i) => i % 251);
    final good = sha256.convert(bytes).toString();
    late Directory tmp;
    late List<String> calls;

    UpdateInfo info(String sha) => UpdateInfo.fromJson(_manifest(sha: sha))!;

    /// 模擬系統下載：[statuses] 依序回報，最後一個一直重複；successful 時檔案已寫好
    void mockSystem(List<Map<String, Object?>> statuses) {
      var i = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, (call) async {
        calls.add(call.method);
        switch (call.method) {
          case 'updateDownloadStart':
            final f = File('${tmp.path}/${(call.arguments as Map)['name']}');
            f.writeAsBytesSync(bytes);
            return {'id': 7, 'path': f.path};
          case 'updateDownloadQuery':
            final q = statuses[i < statuses.length ? i : statuses.length - 1];
            i++;
            return q;
          case 'installApk':
            return 'started';
          case 'updateDownloadCancel':
            return true;
        }
        return null;
      });
    }

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('opview_update_test');
      calls = [];
      up.pollInterval = const Duration(milliseconds: 1);
      up.useSystemDownloader = true;
      up.isForeground = () => true;
      up.state.value = const UpdateState(UpdatePhase.idle);
    });
    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, null);
      tmp.deleteSync(recursive: true);
    });

    test('system download: progress, pause for network, then checksum and install', () async {
      mockSystem([
        {'status': 'pending', 'got': 0, 'total': -1, 'reason': 0},
        {'status': 'running', 'got': 2500, 'total': 5000, 'reason': 0},
        {'status': 'paused', 'got': 2500, 'total': 5000, 'reason': 2},
        {'status': 'successful', 'got': 5000, 'total': 5000, 'reason': 0},
      ]);
      final seen = <String>[];
      void l() => seen.add('${up.state.value.phase.name}:${up.state.value.progress}:${up.state.value.message}');
      up.state.addListener(l);
      await up.downloadAndInstall(info(good));
      up.state.removeListener(l);
      expect(seen, contains('downloading:0.5:null'));
      expect(seen.any((s) => s.startsWith('downloading:0.5:等待網路恢復')), isTrue);
      expect(calls, containsAllInOrder(['updateDownloadStart', 'updateDownloadQuery', 'installApk']));
      expect(up.state.value.phase, UpdatePhase.available);
      expect(up.state.value.message, contains('已開啟系統安裝畫面'));
    });

    test('system download: wrong checksum deletes the file and never installs', () async {
      mockSystem([{'status': 'successful', 'got': 5000, 'total': 5000, 'reason': 0}]);
      await up.downloadAndInstall(info(_sha));
      expect(up.state.value.phase, UpdatePhase.error);
      expect(calls, isNot(contains('installApk')));
      expect(File('${tmp.path}/opview-2.0.7.apk').existsSync(), isFalse);
    });

    test('system download: failure is reported with the reason; cancel removes the download', () async {
      mockSystem([{'status': 'failed', 'got': 0, 'total': -1, 'reason': 1006}]);
      await up.downloadAndInstall(info(good));
      expect(up.state.value.phase, UpdatePhase.error);
      expect(up.state.value.message, contains('手機空間不足'));

      calls.clear();
      mockSystem([{'status': 'running', 'got': 100, 'total': 5000, 'reason': 0}]);
      final f = up.downloadAndInstall(info(good));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      up.cancel();
      await f;
      expect(calls, contains('updateDownloadCancel'));
      expect(up.state.value.message, '已取消下載');
    });

    test('no DownloadManager (no native handler): falls back to the in-app download', () async {
      // 沒有 mock handler → MissingPluginException → 改走 App 內下載（建立 HTTP client）；
      // 測試環境沒有 path_provider，App 內下載會停在錯誤，不會開安裝畫面
      var appDownload = false;
      up.clientFactory = () {
        appDownload = true;
        return MockClient((req) async => http.Response.bytes(bytes, 200));
      };
      await up.downloadAndInstall(info(_sha));
      expect(appDownload, isTrue);
      expect(up.state.value.phase, UpdatePhase.error);
    });
  });
}
