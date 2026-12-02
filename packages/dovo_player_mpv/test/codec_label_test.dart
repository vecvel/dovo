// The stats show plain codec names, never this libmpv build's "((null))" descriptions.
import 'package:dovo_player_mpv/dovo_player_mpv.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('short names win; null descriptions are dropped', () {
    expect(codecLabel('hevc', 'hevc ((null))'), 'hevc');
    expect(codecLabel(null, 'hevc ((null))'), 'hevc');
    expect(codecLabel('', 'aac (null)'), 'aac');
    expect(codecLabel(null, 'h264 (H.264 / AVC)'), 'h264 (H.264 / AVC)');
    expect(codecLabel(null, null), isNull);
    expect(codecLabel('null', '((null))'), isNull);
  });
}
