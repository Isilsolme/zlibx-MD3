import 'package:flutter_test/flutter_test.dart';
import 'package:zlibx/services/cookie_import.dart';

void main() {
  test('parses a raw Cookie header', () {
    final parsed = parseImportedCookie(
      'remix_userid=123; remix_userkey=abcDEF%3D; other=x',
    );
    expect(parsed.userId, '123');
    expect(parsed.userKey, 'abcDEF%3D');
  });

  test('parses a flat JSON object and unquotes values', () {
    final parsed = parseImportedCookie(
      '{"remix_userid":"42","remix_userkey":"\\"key==\\""}',
    );
    expect(parsed.userId, '42');
    expect(parsed.userKey, 'key==');
  });

  test('parses a browser cookie-export array', () {
    final parsed = parseImportedCookie(
      '[{"name":"remix_userid","value":"7"},'
      '{"name":"REMIX_USERKEY","value":"k1"}]',
    );
    expect(parsed.userId, '7');
    expect(parsed.userKey, 'k1');
  });

  test('parses a Netscape cookies.txt, skipping comments', () {
    final parsed = parseImportedCookie(
      '# Netscape HTTP Cookie File\n'
      '.z-library.sk\tTRUE\t/\tTRUE\t0\tremix_userid\t99\n'
      '.z-library.sk\tTRUE\t/\tTRUE\t0\tremix_userkey\tsecret\n',
    );
    expect(parsed.userId, '99');
    expect(parsed.userKey, 'secret');
  });

  test('names are case-insensitive', () {
    final parsed = parseImportedCookie('Remix_UserId=5; Remix_UserKey=k');
    expect(parsed.userId, '5');
    expect(parsed.userKey, 'k');
  });

  test('a missing pair names the missing key', () {
    expect(
      () => parseImportedCookie('remix_userkey=k'),
      throwsA(
        isA<CookieImportException>().having(
          (e) => e.kind,
          'kind',
          CookieImportError.missingUserId,
        ),
      ),
    );
    expect(
      () => parseImportedCookie('remix_userid=5'),
      throwsA(
        isA<CookieImportException>().having(
          (e) => e.kind,
          'kind',
          CookieImportError.missingUserKey,
        ),
      ),
    );
  });

  test('empty and unrelated text is unrecognised', () {
    expect(
      () => parseImportedCookie('   '),
      throwsA(isA<CookieImportException>()),
    );
    expect(
      () => parseImportedCookie('hello world'),
      throwsA(isA<CookieImportException>()),
    );
  });
}
