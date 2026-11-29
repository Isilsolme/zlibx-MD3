import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:olib_api_plugin/olib_api_plugin.dart';

class _ProfileAdapter implements HttpClientAdapter {
  _ProfileAdapter(this.status, this.body, this.contentType);

  final int status;
  final String body;
  final String contentType;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    return ResponseBody.fromString(
      body,
      status,
      headers: {
        Headers.contentTypeHeader: [contentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

Future<ApiResponse<User>> _profile(
  int status,
  String body, {
  String contentType = 'application/json',
}) {
  final dio = Dio(BaseOptions(baseUrl: 'https://mirror.test'));
  dio.httpClientAdapter = _ProfileAdapter(status, body, contentType);
  return ZLibraryApi(domain: 'mirror.test', dio: dio).getProfile();
}

void main() {
  test('401 is a proven session rejection', () async {
    final res = await _profile(401, '{"success":0,"error":"Unauthorized"}');
    expect(res.success, isFalse);
    expect(res.authRejected, isTrue);
  });

  test('a named session error is a rejection', () async {
    final res = await _profile(200, '{"success":0,"error":"Session expired"}');
    expect(res.authRejected, isTrue);
  });

  test('a wall page is a line problem, not a rejection', () async {
    final res = await _profile(
      503,
      '<html><title>Checking your browser</title></html>',
      contentType: 'text/html',
    );
    expect(res.authRejected, isFalse);
  });

  test('a 5xx JSON error is not a rejection', () async {
    final res = await _profile(500, '{"success":0,"error":"internal"}');
    expect(res.authRejected, isFalse);
  });

  test('a profile with no user is not a rejection', () async {
    final res = await _profile(200, '{"success":1}');
    expect(res.authRejected, isFalse);
  });
}
