// 有新版提醒（v2.0.16）
//
// AppUpdater.autoCheck 找到新版時，畫面上方顯示一條提醒：
//   「有新版 opview vX」＋更新說明第一行，按鈕「更新」「略過此版」，右邊 × = 稍後（這次打開 App 不再提醒）。
// 按「更新」直接下載並安裝（同設定裡的「下載並安裝」），提醒條改成顯示下載進度；開安裝畫面後消失。
// 行車中（車速超過 2 km/h）不顯示，停下來才出現，避免開車時分心；子母畫面不顯示。
// 放在 MaterialApp 的 builder（主畫面、opview 畫面都看得到）；這裡在 Navigator 上面，不能用 Tooltip。
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:opview/services/app_update.dart';
import 'package:opview/common/i18n.dart';

/// 車速超過這個值（m/s）不顯示提醒
const updateNoticeMaxSpeed = 2 / 3.6;

class UpdateNoticeBanner extends StatelessWidget {
  /// 目前車速（m/s）；沒連上 comma 時傳 0
  final ValueListenable<double> speed;
  const UpdateNoticeBanner({super.key, required this.speed});

  @override
  Widget build(BuildContext context) {
    final up = AppUpdater.instance;
    return ListenableBuilder(
      listenable: Listenable.merge([up.notice, up.state, speed]),
      builder: (context, _) {
        final info = up.notice.value;
        final st = up.state.value;
        final downloading = st.phase == UpdatePhase.downloading && st.info?.versionCode == info?.versionCode;
        if (info == null || st.phase == UpdatePhase.installing) return const SizedBox.shrink();
        if (speed.value > updateNoticeMaxSpeed && !downloading) return const SizedBox.shrink();
        final accent = Theme.of(context).colorScheme.primary;
        final firstNote = info.notes.split('\n').map((l) => l.replaceFirst(RegExp(r'^[-*・#\s]+'), '').trim())
            .firstWhere((l) => l.isNotEmpty, orElse: () => '');
        final cur = up.currentVersion.isEmpty ? '' : tr('目前 v${up.currentVersion}', 'Current v${up.currentVersion}');
        final String sub;
        if (downloading) {
          final p = st.progress;
          sub = p == null ? tr('下載中…可切到其他 App', 'Downloading… you can use other apps') : tr('下載中 ${(p * 100).round()}%｜可切到其他 App', 'Downloading ${(p * 100).round()}% | you can use other apps');
        } else if (st.phase == UpdatePhase.error && st.message != null && st.info?.versionCode == info.versionCode) {
          sub = st.message!;
        } else {
          sub = [if (firstNote.isNotEmpty) firstNote, if (cur.isNotEmpty) cur].join(tr('｜', ' | '));
        }
        return Positioned(
          top: 0, left: 0, right: 0,
          child: SafeArea(
            child: Align(
              alignment: Alignment.topCenter,
              child: Padding(
                padding: const EdgeInsets.all(8),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 440),
                  child: Material(
                    key: const ValueKey('update-notice-banner'),
                    color: const Color(0xEE1E1E1E),
                    elevation: 6,
                    borderRadius: BorderRadius.circular(12),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(14, 8, 4, 6),
                      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Row(children: [
                          Icon(Icons.system_update_outlined, color: accent, size: 22),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                              Text(tr('有新版 opview v${info.versionName}', 'New version: opview v${info.versionName}'), maxLines: 1, overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 14, color: Colors.white, fontWeight: FontWeight.w600)),
                              if (sub.isNotEmpty) ...[
                                const SizedBox(height: 2),
                                Text(sub, maxLines: 2, overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 11, color: Colors.white60)),
                              ],
                            ]),
                          ),
                          if (!downloading)
                            IconButton(
                              key: const ValueKey('update-notice-later'),
                              icon: const Icon(Icons.close, size: 18, color: Colors.white54),
                              onPressed: () => up.dismissNotice(),
                            ),
                        ]),
                        if (downloading)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(0, 6, 10, 2),
                            child: LinearProgressIndicator(value: st.progress, minHeight: 4,
                                color: accent, backgroundColor: Colors.white12),
                          ),
                        Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                          if (downloading)
                            TextButton(onPressed: up.cancel, child: Text(tr('取消下載', 'Cancel download')))
                          else ...[
                            TextButton(
                              key: const ValueKey('update-notice-skip'),
                              onPressed: () => up.dismissNotice(skipVersion: true),
                              child: Text(tr('略過此版', 'Skip this version'), style: TextStyle(color: Colors.white60)),
                            ),
                            const SizedBox(width: 4),
                            FilledButton.icon(
                              key: const ValueKey('update-notice-install'),
                              icon: const Icon(Icons.download, size: 18),
                              label: Text(tr('更新', 'Update')),
                              onPressed: () => up.downloadAndInstall(info),
                            ),
                          ],
                          const SizedBox(width: 6),
                        ]),
                      ]),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
