import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:olib_api_plugin/olib_api_plugin.dart';
import 'package:zlibx/providers/download_provider.dart';
import 'package:zlibx/services/download_stall_guard.dart';
import 'package:zlibx/services/resumable_downloader.dart';

DioException _dioError(DioExceptionType type, {int? status}) {
  final options = RequestOptions(path: 'https://mirror.test/x');
  return DioException(
    requestOptions: options,
    type: type,
    response: status == null
        ? null
        : Response<dynamic>(
            requestOptions: options,
            statusCode: status,
          ),
  );
}

void main() {
  test('transient transport failures are retryable', () {
    expect(
      isRetryableDownloadError(
        DownloadNoProgressException(const Duration(seconds: 30)),
      ),
      isTrue,
    );
    expect(
      isRetryableDownloadError(const DownloadTruncatedException(1, 2)),
      isTrue,
    );
    expect(
      isRetryableDownloadError(const SocketException('reset')),
      isTrue,
    );
    expect(
      isRetryableDownloadError(_dioError(DioExceptionType.connectionError)),
      isTrue,
    );
    expect(
      isRetryableDownloadError(_dioError(DioExceptionType.receiveTimeout)),
      isTrue,
    );
    expect(
      isRetryableDownloadError(_dioError(DioExceptionType.badResponse, status: 503)),
      isTrue,
    );
    expect(
      isRetryableDownloadError(
        StateError('download truncated: received 1 of 2 bytes'),
      ),
      isTrue,
    );
  });

  test('terminal failures are never retried', () {
    expect(
      isRetryableDownloadError(_dioError(DioExceptionType.cancel)),
      isFalse,
    );
    expect(
      isRetryableDownloadError(_dioError(DioExceptionType.badResponse, status: 404)),
      isFalse,
    );
    expect(
      isRetryableDownloadError(const DownloadContentException('html')),
      isFalse,
    );
    expect(
      isRetryableDownloadError(const DownloadMagicException('wrong format')),
      isFalse,
    );
    expect(
      isRetryableDownloadError(const DownloadHtmlException('wall')),
      isFalse,
    );
    expect(
      isRetryableDownloadError(
        const DownloadChecksumException('expected', 'actual'),
      ),
      isFalse,
    );
    expect(
      isRetryableDownloadError(const DownloadLimitReachedException()),
      isFalse,
    );
    expect(
      isRetryableDownloadError(StateError('no download link in file response')),
      isFalse,
    );
  });
}
