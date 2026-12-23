import 'package:flutter_hbb/desktop/widgets/mrdesk_update_notice.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('pre-download requires a confirmed ordinary process token', () {
    expect(mrDeskAllowsPreDownload(false), isTrue);
    expect(mrDeskAllowsPreDownload(true), isFalse);
    expect(mrDeskAllowsPreDownload(null), isFalse);
  });
}
