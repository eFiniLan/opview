import 'package:flutter_test/flutter_test.dart';
import 'package:opview/selfdrive/ui/home/captures_page.dart';

void main() {
  test('capture size / duration / time formatting', () {
    expect(formatCaptureSize(512), '512 B');
    expect(formatCaptureSize(340 * 1024), '340 KB');
    expect(formatCaptureSize((1.25 * 1024 * 1024).round()), '1.3 MB');
    expect(formatCaptureDuration(45000), '45 秒');
    expect(formatCaptureDuration(125000), '2:05');
    expect(formatCaptureDuration(3723000), '1:02:03');
    final now = DateTime(2026, 11, 27, 10, 0);
    expect(formatCaptureTime(DateTime(2026, 11, 27, 9, 5), now: now), '今天 09:05');
    expect(formatCaptureTime(DateTime(2026, 11, 26, 14, 5), now: now), '11/26 14:05');
    expect(formatCaptureTime(DateTime(2025, 1, 2, 3, 4), now: now), '2025/1/2 03:04');
  });

  test('capture item parsing ignores bad entries', () {
    final it = CaptureItem.fromMap({'id': 'content://media/external/video/media/12', 'name': 'opview_1.mp4',
        'bytes': 1000, 'time': 1764200000000, 'durationMs': 5000});
    expect(it, isNotNull);
    expect(it!.name, 'opview_1.mp4');
    expect(it.durationMs, 5000);
    expect(CaptureItem.fromMap({'name': 'x'}), isNull);
    expect(CaptureItem.fromMap('bad'), isNull);
  });
}
