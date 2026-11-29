import 'package:dio/dio.dart';

import 'diamwall_solver.dart';

/// Solves a DiamWall browser check inside the Dio stack, once, and replays
/// the original request with the clearance cookies.
///
/// This is a pure fast path: the WebView solver stays in place and handles
/// everything this cannot (non-string responses, non-https, a second
/// challenge, unsolvable page shapes). Callers therefore keep seeing the
/// same status codes and errors they saw before — only without paying for
/// a WebView round trip first.
class DiamWallInterceptor extends Interceptor {
  DiamWallInterceptor(this._dio, {this.onSolved});

  final Dio _dio;

  /// Called with the clearance cookies right after a successful solve, so
  /// the owning client can remember them for later hops (a redirected or
  /// retried request would otherwise solve the same challenge again).
  final void Function(Map<String, String> cookies)? onSolved;

  static const _retriedKey = 'zlibx.diamwall_retried';

  @override
  void onResponse(
    Response<dynamic> response,
    ResponseInterceptorHandler handler,
  ) {
    if (!_canSolve(response.requestOptions, response)) {
      handler.next(response);
      return;
    }
    _solveAndRetry(response.requestOptions, response.data as String).then(
      (retried) => handler.resolve(retried ?? response),
      onError: (Object error, StackTrace stackTrace) => handler.reject(
        error is DioException
            ? error
            : DioException(
                requestOptions: response.requestOptions,
                error: error,
                stackTrace: stackTrace,
              ),
      ),
    );
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    final response = err.response;
    if (response == null || !_canSolve(err.requestOptions, response)) {
      handler.next(err);
      return;
    }
    final body = response.data is String
        ? response.data as String
        : '';
    _solveAndRetry(err.requestOptions, body).then(
      (retried) {
        if (retried != null) {
          handler.resolve(retried);
        } else {
          handler.next(err);
        }
      },
      onError: (Object retryError, StackTrace stackTrace) => handler.reject(
        retryError is DioException
            ? retryError
            : DioException(
                requestOptions: err.requestOptions,
                error: retryError,
                stackTrace: stackTrace,
              ),
      ),
    );
  }

  bool _canSolve(RequestOptions options, Response<dynamic> response) {
    if (options.uri.scheme != 'https') return false;
    if (options.extra[_retriedKey] == true) return false;
    final data = response.data;
    if (data is! String) return false;
    return DiamWallSolver.looksLikeChallenge(response.statusCode, data);
  }

  Future<Response<dynamic>?> _solveAndRetry(
    RequestOptions options,
    String html,
  ) async {
    try {
      final cookies = await DiamWallSolver.solve(html);
      if (cookies == null || (options.cancelToken?.isCancelled ?? false)) {
        return null;
      }
      // Remember the clearance for the owning client's later hops.
      onSolved?.call(Map<String, String>.from(cookies));
      final existingCookie = options.headers.entries
          .firstWhere(
            (entry) => entry.key.toLowerCase() == 'cookie',
            orElse: () => const MapEntry('', null),
          )
          .value
          ?.toString();
      final headers = Map<String, dynamic>.from(options.headers)
        ..removeWhere((key, _) => key.toLowerCase() == 'cookie');
      final clearance = cookies.entries
          .map((entry) => '${entry.key}=${entry.value}')
          .join('; ');
      headers['Cookie'] = [
        if (existingCookie != null && existingCookie.isNotEmpty) existingCookie,
        clearance,
      ].join('; ');
      return await _dio.fetch<dynamic>(
        options.copyWith(
          headers: headers,
          extra: {...options.extra, _retriedKey: true},
        ),
      );
    } on DioException {
      rethrow;
    } catch (error, stackTrace) {
      throw DioException(
        requestOptions: options,
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}
