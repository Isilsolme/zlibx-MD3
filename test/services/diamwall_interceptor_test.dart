import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:olib_api_plugin/olib_api_plugin.dart';

const _seed = '41422B673A3F3952CFB782FA36EDD50B03028CCD';
const _challenge = '<html><head><title>Checking your browser before '
    'accessing</title></head><body><script>'
    'var a=["$_seed","c_token="];</script></body></html>';

class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter({required this.respond});

  final ResponseBody Function(RequestOptions options, int call) respond;
  final List<RequestOptions> requests = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return respond(options, requests.length);
  }

  @override
  void close({bool force = false}) {}
}

String _cookieHeader(RequestOptions options) => options.headers.entries
    .where((entry) => entry.key.toLowerCase() == 'cookie')
    .map((entry) => entry.value?.toString() ?? '')
    .join('; ');

ResponseBody _html503() => ResponseBody.fromString(_challenge, 503, headers: {
      Headers.contentTypeHeader: ['text/html; charset=utf-8'],
    });

void main() {
  test('solves a 503 challenge and replays the request once', () async {
    final adapter = _FakeAdapter(
      respond: (options, call) {
        if (call == 1) return _html503();
        // The replay must carry both the session cookie and the clearance.
        if (!_cookieHeader(options).contains('c_token=')) return _html503();
        // text/plain keeps Dio from decoding the body, so the assertion
        // below sees exactly what the replay returned.
        return ResponseBody.fromString('{"success":1}', 200);
      },
    );
    final dio = Dio(
      BaseOptions(
        baseUrl: 'https://mirror.test',
        validateStatus: (status) => status != null && status < 400,
      ),
    )..httpClientAdapter = adapter;
    Map<String, String>? solved;
    dio.interceptors.add(
      DiamWallInterceptor(dio, onSolved: (cookies) => solved = cookies),
    );

    final response = await dio.get<dynamic>(
      '/book/1',
      options: Options(headers: {'Cookie': 'remix_userid=7'}),
    );

    expect(response.statusCode, 200);
    expect(response.data, '{"success":1}');
    expect(adapter.requests, hasLength(2));
    expect(solved, isNotNull);
    expect(solved!.containsKey('c_token'), isTrue);
    final replayCookie = _cookieHeader(adapter.requests.last);
    expect(replayCookie, contains('remix_userid=7'));
    expect(replayCookie, contains('c_token='));
    expect(adapter.requests.last.extra['zlibx.diamwall_retried'], isTrue);
  });

  test('solves the onResponse path when the challenge is a 200', () async {
    final adapter = _FakeAdapter(
      respond: (options, call) {
        if (!_cookieHeader(options).contains('c_token=')) {
          return ResponseBody.fromString(_challenge, 200, headers: {
            Headers.contentTypeHeader: ['text/html; charset=utf-8'],
          });
        }
        return ResponseBody.fromString('ok', 200);
      },
    );
    final dio = Dio(BaseOptions(baseUrl: 'https://mirror.test'))
      ..httpClientAdapter = adapter;
    dio.interceptors.add(DiamWallInterceptor(dio));

    final response = await dio.get<dynamic>('/x');
    expect(response.statusCode, 200);
    expect(response.data, 'ok');
    expect(adapter.requests, hasLength(2));
  });

  test('leaves a non-challenge 503 as an error', () async {
    final adapter = _FakeAdapter(
      respond: (options, call) => ResponseBody.fromString(
        '<h1>Maintenance</h1>',
        503,
        headers: {
          Headers.contentTypeHeader: ['text/html; charset=utf-8'],
        },
      ),
    );
    final dio = Dio(BaseOptions(baseUrl: 'https://mirror.test'))
      ..httpClientAdapter = adapter;
    dio.interceptors.add(DiamWallInterceptor(dio));

    await expectLater(
      dio.get<dynamic>('/x'),
      throwsA(isA<DioException>()),
    );
    expect(adapter.requests, hasLength(1));
  });
}
