import 'package:flutter_test/flutter_test.dart';
import 'package:zlibx/utils/error_text.dart';

void main() {
  test('maps the failures the app actually shows', () {
    expect(
      friendlyErrorText(StateError('cf_blocked')),
      contains('Switch lines'),
    );
    expect(
      friendlyErrorText(
        StateError('No data received for 30 s — check the connection'),
      ),
      contains('stopped receiving data'),
    );
    expect(
      friendlyErrorText(StateError('download truncated: received 1 of 2')),
      contains('stopped early'),
    );
    expect(
      friendlyErrorText(Exception('SocketException: reset')),
      contains('Cannot reach the server'),
    );
  });

  test('strips the exception prefix and clamps long messages', () {
    expect(
      friendlyErrorText(StateError('booklist is gone')),
      'booklist is gone',
    );
    final long = friendlyErrorText(Exception('x' * 500));
    expect(long.length, lessThanOrEqualTo(201));
    expect(long.endsWith('…'), isTrue);
    expect(friendlyErrorText(null), '');
  });
}
