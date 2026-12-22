// App 自動更新（2026-11-19）
//
// APK 與 opview-update.json 直接放在這個 repo 的 Release，App 不需要任何 GitHub token。
//
// 流程：
//   1. 下載最新 Release 的 opview-update.json（版本、versionCode、APK 網址、SHA256、更新說明）
//      網址用 releases/latest/download/...，不經 GitHub API，沒有每小時 60 次的限制
//   2. versionCode 比目前大 → 顯示「有新版」
//   3. 下載 APK，核對 SHA256，不符就刪除、不安裝。
//      v2.0.12 起交給 Android 系統的 DownloadManager（files/updates/）：原本 App 自己用 HTTP 下載，
//      一離開前景（切到別的 App）系統就凍結 App / 切斷網路，下載失敗。系統下載在背景照常進行，通知列有進度；
//      回到 App 時進度接著顯示。沒有 DownloadManager（測試、非 Android、系統停用）才用 App 內下載（cache/updates/）
//   4. 呼叫 Android 系統安裝畫面（FileProvider），使用者按「安裝」完成；設定與資料保留
//
// 自動檢查（v2.0.16）：
//   - 打開 App 約 10 秒後、以及每次回到前景時檢查；兩次自動檢查至少隔 6 小時（不浪費流量、不打擾）
//   - 有新版 → notice 設成那一版，畫面上方顯示提醒（UpdateNoticeBanner）；行車中（車速 > 2 km/h）不顯示，停下來才出現
//   - 提醒可按「稍後」（這次打開 App 不再提醒）或「略過此版」（這一版不再提醒，有更新的版本才提醒）
//   - 自動檢查失敗不顯示錯誤（狀態恢復成原本的），只有手動按「檢查更新」才顯示錯誤
//   - 顯示設定「App 更新」可關閉自動檢查（預設開啟）
//
// 限制：Android 不允許 App 靜默安裝，一定要使用者確認；第一次需允許「安裝未知應用程式」。
// 新舊版必須用同一把金鑰簽章（CI 的 ANDROID_KEYSTORE_* secrets），否則系統拒絕覆蓋安裝。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener, AppLifecycleState, WidgetsBinding;
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:opview/common/i18n.dart';

/// APK 發佈在這個 repo 自己的 Release
const updateReleasesRepo = 'eFiniLan/opview';
const updateManifestUrl = 'https://github.com/$updateReleasesRepo/releases/latest/download/opview-update.json';

const _logChannel = MethodChannel('org.dragonpilot.opview/log');

/// 自動檢查的偏好設定
const _prefAutoCheck = 'update_auto_check';
const _prefLastAutoCheck = 'update_last_auto_check_ms';
const _prefSkipCode = 'update_skip_version_code';
/// 兩次自動檢查的最短間隔
const updateAutoCheckInterval = Duration(hours: 6);
const _systemChannel = MethodChannel('org.dragonpilot.opview/system');

class UpdateInfo {
  final String versionName;
  final int versionCode;
  final String url;
  final String sha256;
  final int size;
  final String notes;
  const UpdateInfo({required this.versionName, required this.versionCode, required this.url,
      required this.sha256, this.size = 0, this.notes = ''});

  /// 解析 opview-update.json；欄位不齊、網址不是 https 的 github.com、SHA256 格式不對 → null（不信任）
  static UpdateInfo? fromJson(Object? j) {
    if (j is! Map) return null;
    final name = j['versionName'], code = j['versionCode'], url = j['url'], sha = j['sha256'];
    if (name is! String || code is! int || url is! String || sha is! String) return null;
    final u = Uri.tryParse(url);
    if (u == null || u.scheme != 'https' || u.host != 'github.com' ||
        !u.path.startsWith('/$updateReleasesRepo/releases/download/') || !u.path.endsWith('.apk')) {
      return null;
    }
    if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(sha)) return null;
    return UpdateInfo(versionName: name, versionCode: code, url: url, sha256: sha.toLowerCase(),
        size: (j['size'] as num?)?.toInt() ?? 0, notes: (j['notes'] as String?) ?? '');
  }
}

enum UpdatePhase { idle, checking, upToDate, available, downloading, installing, error }

class UpdateState {
  final UpdatePhase phase;
  final UpdateInfo? info;
  final double? progress; // 0–1；未知總大小時 null
  final String? message;
  const UpdateState(this.phase, {this.info, this.progress, this.message});
}

class AppUpdater {
  AppUpdater._();
  static final instance = AppUpdater._();

  /// 測試用可替換
  @visibleForTesting
  http.Client Function() clientFactory = http.Client.new;
  @visibleForTesting
  Future<int?> Function() currentBuild = _currentBuild;

  final state = ValueNotifier(const UpdateState(UpdatePhase.idle));
  String currentVersion = '';

  /// 自動檢查找到、還沒被關掉的新版（畫面上方提醒用）；null = 不提醒
  final notice = ValueNotifier<UpdateInfo?>(null);
  /// 自動檢查開關（預設開）
  final autoCheckEnabled = ValueNotifier<bool>(true);
  bool _prefsLoaded = false;
  bool _autoChecking = false;
  /// 這次打開 App 按過「稍後」的版本（不寫入偏好設定）
  int? _laterCode;
  @visibleForTesting
  DateTime Function() now = DateTime.now;

  Future<SharedPreferences> _prefs() async {
    final p = await SharedPreferences.getInstance();
    if (!_prefsLoaded) {
      _prefsLoaded = true;
      autoCheckEnabled.value = p.getBool(_prefAutoCheck) ?? true;
    }
    return p;
  }

  /// 讀取自動檢查開關（設定畫面顯示用）
  Future<void> loadPrefs() async => _prefs();

  Future<void> setAutoCheck(bool on) async {
    final p = await _prefs();
    autoCheckEnabled.value = on;
    await p.setBool(_prefAutoCheck, on);
    if (!on) notice.value = null;
  }

  /// 自動檢查：開關關閉、距上次自動檢查不到 [updateAutoCheckInterval]、正在下載 / 安裝時不檢查。
  /// 回傳是否真的去檢查了。失敗不顯示錯誤（狀態恢復成原本的）。
  Future<bool> autoCheck({bool force = false}) async {
    if (_autoChecking) return false;
    final p = await _prefs();
    if (!autoCheckEnabled.value) return false;
    final ph = state.value.phase;
    if (ph == UpdatePhase.checking || ph == UpdatePhase.downloading || ph == UpdatePhase.installing) return false;
    final t = now();
    final last = p.getInt(_prefLastAutoCheck);
    if (!force && last != null) {
      final since = t.difference(DateTime.fromMillisecondsSinceEpoch(last));
      if (!since.isNegative && since < updateAutoCheckInterval) return false;
    }
    _autoChecking = true;
    final before = state.value;
    try {
      await p.setInt(_prefLastAutoCheck, t.millisecondsSinceEpoch);
      final r = await check();
      if (r.phase == UpdatePhase.error) {
        state.value = before; // 自動檢查失敗：不打擾，下次再試
        await p.remove(_prefLastAutoCheck); // 失敗不算一次，下次回到前景再試
        debugPrint('[opview] 自動檢查更新失敗：${r.message}');
        return true;
      }
      final info = r.info;
      if (r.phase == UpdatePhase.available && info != null) {
        final skip = p.getInt(_prefSkipCode) ?? 0;
        if (info.versionCode > skip && info.versionCode != _laterCode) {
          notice.value = info;
          debugPrint('[opview] 自動檢查更新：有新版 v${info.versionName}');
        }
      } else {
        notice.value = null;
      }
      return true;
    } finally {
      _autoChecking = false;
    }
  }

  /// 關掉提醒：skipVersion = 這一版不再提醒（寫入偏好設定）；否則只是這次打開 App 不再提醒
  Future<void> dismissNotice({bool skipVersion = false}) async {
    final info = notice.value;
    notice.value = null;
    if (info == null) return;
    if (skipVersion) {
      final p = await _prefs();
      await p.setInt(_prefSkipCode, info.versionCode);
    } else {
      _laterCode = info.versionCode;
    }
  }
  bool _cancel = false;

  /// 用系統 DownloadManager 下載（Android）；測試設 false 走 App 內下載
  @visibleForTesting
  bool useSystemDownloader = true;
  /// 查詢系統下載進度的間隔
  @visibleForTesting
  Duration pollInterval = const Duration(milliseconds: 500);
  /// App 是否在前景（開安裝畫面前檢查）；測試可替換
  @visibleForTesting
  bool Function() isForeground = () {
    final life = WidgetsBinding.instance.lifecycleState;
    return life == null || life == AppLifecycleState.resumed;
  };

  static Future<int?> _currentBuild() async {
    try {
      final m = await _logChannel.invokeMapMethod<String, Object?>('info');
      AppUpdater.instance.currentVersion = (m?['version'] as String?) ?? '';
      return (m?['build'] as num?)?.toInt();
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  Future<UpdateState> check() async {
    if (state.value.phase == UpdatePhase.downloading || state.value.phase == UpdatePhase.installing) {
      return state.value;
    }
    state.value = const UpdateState(UpdatePhase.checking);
    final client = clientFactory();
    try {
      final cur = await currentBuild();
      final r = await client.get(Uri.parse(updateManifestUrl)).timeout(const Duration(seconds: 15));
      if (r.statusCode == 404) {
        return state.value = UpdateState(UpdatePhase.error, message: tr('更新來源還沒有任何版本', 'No version has been published yet'));
      }
      if (r.statusCode != 200) {
        return state.value = UpdateState(UpdatePhase.error, message: tr('檢查失敗：HTTP ${r.statusCode}', 'Check failed: HTTP ${r.statusCode}'));
      }
      final info = UpdateInfo.fromJson(jsonDecode(utf8.decode(r.bodyBytes)));
      if (info == null) return state.value = UpdateState(UpdatePhase.error, message: tr('更新資訊格式不正確，已略過', 'Invalid update info, skipped'));
      if (cur == null || info.versionCode > cur) {
        return state.value = UpdateState(UpdatePhase.available, info: info);
      }
      return state.value = UpdateState(UpdatePhase.upToDate, info: info);
    } on TimeoutException {
      return state.value = UpdateState(UpdatePhase.error, message: tr('檢查逾時，請確認網路', 'Timed out, check your network'));
    } catch (e) {
      return state.value = UpdateState(UpdatePhase.error, message: tr('檢查失敗：$e', 'Check failed: $e'));
    } finally {
      client.close();
    }
  }

  void cancel() => _cancel = true;

  /// 下載 → 核對 SHA256 → 開啟系統安裝畫面
  Future<void> downloadAndInstall(UpdateInfo info) async {
    if (state.value.phase == UpdatePhase.downloading || state.value.phase == UpdatePhase.installing) return;
    _cancel = false;
    state.value = UpdateState(UpdatePhase.downloading, info: info, progress: 0);
    if (useSystemDownloader && await _systemDownload(info)) return;
    await _appDownload(info);
  }

  /// 系統 DownloadManager 下載。回傳 false = 這支手機不能用（改用 App 內下載）；true = 已處理完（成功、失敗或取消）
  Future<bool> _systemDownload(UpdateInfo info) async {
    final int id;
    final String path;
    try {
      final r = await _systemChannel.invokeMapMethod<String, Object?>('updateDownloadStart', {
        'url': info.url, 'name': 'opview-${info.versionName}.apk', 'title': 'opview v${info.versionName}',
      });
      final i = r?['id'], p = r?['path'];
      if (i is! num || p is! String) return false;
      id = i.toInt();
      path = p;
    } on MissingPluginException {
      return false;
    } on PlatformException catch (e) {
      debugPrint('[opview] App 更新：系統下載無法使用（${e.message}），改用 App 內下載');
      return false;
    }
    var missing = 0;
    try {
      while (true) {
        await Future<void>.delayed(pollInterval);
        if (_cancel) {
          try { await _systemChannel.invokeMethod('updateDownloadCancel', {'id': id}); } catch (_) {}
          state.value = UpdateState(UpdatePhase.available, info: info, message: tr('已取消下載', 'Download canceled'));
          return true;
        }
        final q = await _systemChannel.invokeMapMethod<String, Object?>('updateDownloadQuery', {'id': id});
        final status = q?['status'];
        final got = (q?['got'] as num?)?.toInt() ?? 0;
        final t = (q?['total'] as num?)?.toInt() ?? -1;
        final total = t > 0 ? t : (info.size > 0 ? info.size : null);
        final progress = total != null && got >= 0 ? (got / total).clamp(0.0, 1.0).toDouble() : null;
        switch (status) {
          case 'successful':
            await _verifyAndInstall(File(path), info);
            return true;
          case 'failed':
            try { await _systemChannel.invokeMethod('updateDownloadCancel', {'id': id}); } catch (_) {}
            state.value = UpdateState(UpdatePhase.error, info: info,
                message: tr('下載失敗（${_failReason((q?['reason'] as num?)?.toInt() ?? 0)}），請再按一次「下載並安裝」', 'Download failed (${_failReason((q?['reason'] as num?)?.toInt() ?? 0)}). Tap "Download and install" again'));
            return true;
          case 'missing':
            // 剛排入時偶爾查不到；連續 10 次（約 5 秒）才算被取消（例如在通知列 / 系統下載管理員取消）
            // （Dart 的 switch 裡不能用沒有標籤的 continue，所以用 if）
            missing++;
            if (missing >= 10) {
              state.value = UpdateState(UpdatePhase.available, info: info, message: tr('下載已在系統下載管理員中取消', 'Canceled in the system download manager'));
              return true;
            }
          case 'paused':
            missing = 0;
            state.value = UpdateState(UpdatePhase.downloading, info: info, progress: progress,
                message: _pauseReason((q?['reason'] as num?)?.toInt() ?? 0));
          default: // pending / running
            missing = 0;
            state.value = UpdateState(UpdatePhase.downloading, info: info, progress: progress);
        }
      }
    } on PlatformException catch (e) {
      state.value = UpdateState(UpdatePhase.error, info: info, message: tr('下載失敗：${e.message}', 'Download failed: ${e.message}'));
      return true;
    }
  }

  /// DownloadManager.PAUSED_*：1 等待重試、2 等待網路、3 等待 Wi-Fi
  static String _pauseReason(int r) => switch (r) {
        2 => tr('等待網路恢復，恢復後自動續傳', 'Waiting for the network, will resume automatically'),
        3 => tr('等待 Wi-Fi', 'Waiting for Wi-Fi'),
        _ => tr('連線中斷，稍後自動續傳', 'Connection lost, will resume soon'),
      };

  /// DownloadManager.ERROR_* 與 HTTP 狀態碼
  static String _failReason(int r) => switch (r) {
        1006 => tr('手機空間不足', 'Not enough storage'),
        1004 || 1002 => tr('連線錯誤', 'Connection error'),
        1001 => tr('寫入檔案失敗', 'Failed to write the file'),
        1009 => tr('檔案已存在', 'File already exists'),
        1005 => tr('重新導向太多次', 'Too many redirects'),
        >= 100 && < 600 => 'HTTP $r',
        _ => tr('錯誤碼 $r', 'Error code $r'),
      };

  /// 核對 SHA256 → 開啟系統安裝畫面
  Future<void> _verifyAndInstall(File file, UpdateInfo info) async {
    try {
      final digest = (await sha256.bind(file.openRead()).first).toString();
      if (digest != info.sha256) {
        try { file.deleteSync(); } catch (_) {}
        state.value = UpdateState(UpdatePhase.error, info: info, message: tr('檔案檢查碼不符，已刪除（可能下載不完整）', 'Checksum mismatch, file deleted (the download may be incomplete)'));
        return;
      }
      await _install(file, info);
    } on FileSystemException catch (e) {
      state.value = UpdateState(UpdatePhase.error, info: info, message: tr('讀取下載檔失敗：${e.message}', 'Failed to read the download: ${e.message}'));
    }
  }

  Future<void> _install(File file, UpdateInfo info) async {
    // 在背景下載完：Android 10 起不允許背景的 App 開啟畫面（安裝畫面不會出現），等回到 opview 再開
    if (!isForeground()) {
      state.value = UpdateState(UpdatePhase.installing, info: info, message: tr('下載完成，回到 opview 後開啟安裝畫面', 'Downloaded. The installer opens when you return to opview'));
      final back = Completer<void>();
      final l = AppLifecycleListener(onResume: () { if (!back.isCompleted) back.complete(); });
      await back.future;
      l.dispose();
    }
    state.value = UpdateState(UpdatePhase.installing, info: info);
    try {
      final r = await _systemChannel.invokeMethod<String>('installApk', {'path': file.path});
      state.value = switch (r) {
        'needPermission' => UpdateState(UpdatePhase.available, info: info,
            message: tr('請允許 opview「安裝未知應用程式」，返回後再按一次「下載並安裝」', 'Allow opview to "Install unknown apps", then come back and tap "Download and install" again')),
        _ => UpdateState(UpdatePhase.available, info: info, message: tr('已開啟系統安裝畫面，請按「安裝」', 'The system installer is open, tap "Install"')),
      };
    } on PlatformException catch (e) {
      state.value = UpdateState(UpdatePhase.error, info: info, message: tr('無法開啟安裝畫面：${e.message}', 'Can\'t open the installer: ${e.message}'));
    }
  }

  /// App 內下載（沒有系統 DownloadManager 時；App 要留在前景）
  Future<void> _appDownload(UpdateInfo info) async {
    final client = clientFactory();
    File? file;
    try {
      final dir = Directory('${(await getTemporaryDirectory()).path}/updates');
      if (dir.existsSync()) dir.deleteSync(recursive: true); // 清掉舊的下載
      dir.createSync(recursive: true);
      file = File('${dir.path}/opview-${info.versionName}.apk');
      final resp = await client.send(http.Request('GET', Uri.parse(info.url)));
      if (resp.statusCode != 200) throw HttpException(tr('下載失敗：HTTP ${resp.statusCode}', 'Download failed: HTTP ${resp.statusCode}'));
      final total = resp.contentLength ?? (info.size > 0 ? info.size : null);
      final sink = file.openWrite();
      final digestSink = _DigestSink();
      final hasher = sha256.startChunkedConversion(digestSink);
      var got = 0;
      try {
        await for (final chunk in resp.stream) {
          if (_cancel) throw const _Cancelled();
          sink.add(chunk);
          hasher.add(chunk);
          got += chunk.length;
          state.value = UpdateState(UpdatePhase.downloading, info: info,
              progress: total != null && total > 0 ? (got / total).clamp(0.0, 1.0).toDouble() : null);
        }
      } finally {
        await sink.close();
        hasher.close();
      }
      final digest = digestSink.value.toString();
      if (digest != info.sha256) {
        file.deleteSync();
        state.value = UpdateState(UpdatePhase.error, info: info, message: tr('檔案檢查碼不符，已刪除（可能下載不完整）', 'Checksum mismatch, file deleted (the download may be incomplete)'));
        return;
      }
      await _install(file, info);
    } on _Cancelled {
      try { file?.deleteSync(); } catch (_) {}
      state.value = UpdateState(UpdatePhase.available, info: info, message: tr('已取消下載', 'Download canceled'));
    } catch (e) {
      try { file?.deleteSync(); } catch (_) {}
      state.value = UpdateState(UpdatePhase.error, info: info, message: '$e');
    } finally {
      client.close();
    }
  }
}

class _Cancelled implements Exception {
  const _Cancelled();
}

class _DigestSink implements Sink<Digest> {
  late Digest value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}
