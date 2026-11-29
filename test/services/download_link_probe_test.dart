import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:olib_api_plugin/olib_api_plugin.dart';

class _Adapter implements HttpClientAdapter {
  _Adapter(this.respond);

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

ResponseBody _body(List<int> bytes, String contentType, {int status = 200}) {
  return ResponseBody.fromBytes(
    bytes,
    status,
    headers: {
      Headers.contentTypeHeader: [contentType],
      Headers.contentLengthHeader: ['${bytes.length}'],
    },
  );
}

ZLibraryApi _api(_Adapter adapter) {
  final dio = Dio(BaseOptions(baseUrl: 'https://mirror.test'));
  dio.httpClientAdapter = adapter;
  return ZLibraryApi(domain: 'mirror.test', dio: dio);
}

void main() {
  late Directory dir;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('probe');
  });
  tearDown(() => dir.delete(recursive: true));

  test('a JSON envelope resolves a bare relative link', () async {
    final epub = <int>[0x50, 0x4B, 0x03, 0x04, 0x01, 0x02, 0x03, 0x04];
    final adapter = _Adapter((options, call) {
      if (call == 1) {
        return _body(
          '{"downloadLink":"dl/1/seed/book.epub"}'.codeUnits,
          'application/json',
        );
      }
      return _body(epub, 'application/epub+zip');
    });
    final savePath = '${dir.path}/book.epub';
    await _api(adapter).downloadBook('7', 'abcdef', savePath);
    expect(adapter.requests, hasLength(2));
    expect(
      adapter.requests[1].uri.toString(),
      'https://mirror.test/dl/1/seed/book.epub',
    );
    expect(await File(savePath).readAsBytes(), epub);
  });

  test('a file endpoint answer is re-fetched by the engine', () async {
    final epub = <int>[0x50, 0x4B, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08];
    final adapter = _Adapter(
      (options, call) => _body(epub, 'application/octet-stream'),
    );
    final savePath = '${dir.path}/book.epub';
    await _api(adapter).downloadBook('7', 'abcdef', savePath);
    expect(adapter.requests, hasLength(2));
    expect(await File(savePath).readAsBytes(), epub);
  });

  test('an HTML interstitial carrying the real link is salvaged', () async {
    final epub = <int>[0x50, 0x4B, 0x03, 0x04, 0x0E, 0x0F];
    final adapter = _Adapter((options, call) {
      if (call == 1) {
        return _body(
          '<!DOCTYPE html><html><body>'
              '<a href="/dl/9/tok/book.epub">Download</a>'
              '</body></html>'
              .codeUnits,
          'text/html; charset=utf-8',
        );
      }
      return _body(epub, 'application/epub+zip');
    });
    final savePath = '${dir.path}/book.epub';
    await _api(adapter).downloadBook('7', 'abcdef', savePath);
    expect(adapter.requests, hasLength(2));
    expect(
      adapter.requests[1].uri.toString(),
      'https://mirror.test/dl/9/tok/book.epub',
    );
    expect(await File(savePath).readAsBytes(), epub);
  });

  test('an HTML wall is rejected, not cached as the book', () async {
    final adapter = _Adapter(
      (options, call) => _body(
        '<!DOCTYPE html><html>checking your browser</html>'.codeUnits,
        'text/html',
      ),
    );
    final savePath = '${dir.path}/book.epub';
    await expectLater(
      _api(adapter).downloadBook('7', 'abcdef', savePath),
      throwsA(isA<StateError>()),
    );
  });

  test('allowDownload=0 surfaces the server message', () async {
    final adapter = _Adapter(
      (options, call) => _body(
        '{"success":0,"allowDownload":0,"error":"quota exceeded"}'
            .codeUnits,
        'application/json',
      ),
    );
    final savePath = '${dir.path}/book.epub';
    await expectLater(
      _api(adapter).downloadBook('7', 'abcdef', savePath),
      throwsA(
        isA<StateError>().having(
          (e) => e.message.toString(),
          'message',
          contains('quota exceeded'),
        ),
      ),
    );
  });

  test('a JSON envelope labelled text/html still resolves', () async {
    final epub = <int>[0x50, 0x4B, 0x03, 0x04, 0x0C, 0x0D];
    final adapter = _Adapter((options, call) {
      if (call == 1) {
        // Real mirrors answer the link envelope as text/html.
        return _body(
          '{"downloadLink":"/dl/1/seed/book.epub"}'.codeUnits,
          'text/html; charset=utf-8',
        );
      }
      return _body(epub, 'application/epub+zip');
    });
    final savePath = '${dir.path}/book.epub';
    await _api(adapter).downloadBook('7', 'abcdef', savePath);
    expect(adapter.requests, hasLength(2));
    expect(
      adapter.requests[1].uri.toString(),
      'https://mirror.test/dl/1/seed/book.epub',
    );
    expect(await File(savePath).readAsBytes(), epub);
  });

  test('a mislabeled JSON envelope is still recognised', () async {
    final epub = <int>[0x50, 0x4B, 0x03, 0x04, 0x0A, 0x0B];
    final adapter = _Adapter((options, call) {
      if (call == 1) {
        // A mirror that labels the envelope as a binary file.
        return _body(
          '{"downloadLink":"https://cdn.test/x.epub"}'.codeUnits,
          'application/octet-stream',
        );
      }
      return _body(epub, 'application/epub+zip');
    });
    final savePath = '${dir.path}/book.epub';
    await _api(adapter).downloadBook('7', 'abcdef', savePath);
    expect(adapter.requests[1].uri.toString(), 'https://cdn.test/x.epub');
    expect(await File(savePath).readAsBytes(), epub);
  });
}
