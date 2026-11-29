import 'dart:async';

import 'package:dio/dio.dart';

/// A download attempt made no progress for the guard's idle timeout and was
/// aborted, so the caller can report a retryable failure instead of leaving
/// the user with a frozen progress bar.
class DownloadNoProgressException implements Exception {
  DownloadNoProgressException(this.idleTimeout);

  final Duration idleTimeout;

  @override
  String toString() =>
      'No data received for ${idleTimeout.inSeconds} s — check the '
      'connection and retry.';
}

/// Aborts a transfer that stops making progress without cancelling the
/// user's task.
///
/// Downloads deliberately run with `receiveTimeout: null` so a slow big
/// file is never cut off. The cost is that a half-open connection (mirror
/// gone, CDN dropped the flow, mobile data switched networks) hangs forever
/// with the progress bar frozen. This guard watches bytes instead of total
/// time: every chunk arms a short timer, and only a silent gap of
/// [idleTimeout] cancels the attempt's own child token, leaving the user's
/// [CancelToken] and the partial file untouched (so a retry resumes).
class DownloadStallGuard {
  DownloadStallGuard({
    this.idleTimeout = const Duration(seconds: 30),
    this.timerFactory,
  });

  final Duration idleTimeout;

  /// Injectable clock for tests; defaults to [Timer.new].
  final Timer Function(Duration, void Function())? timerFactory;

  Future<T> run<T>({
    required Future<T> Function(
      CancelToken token,
      void Function(int received) onBytes,
    )
    body,
    CancelToken? parent,
  }) async {
    final token = CancelToken();
    final armWith = timerFactory ?? Timer.new;
    Timer? timer;
    var stalled = false;

    void arm() {
      timer?.cancel();
      timer = armWith(idleTimeout, () {
        stalled = true;
        token.cancel('download stalled');
      });
    }

    if (parent != null) {
      // A user cancel must abort this attempt too; otherwise the child
      // transfer keeps the connection open until the idle timer fires.
      unawaited(parent.whenCancel.then((_) {
        if (!token.isCancelled) token.cancel('user cancelled');
      }));
      if (parent.isCancelled) token.cancel('user cancelled');
    }

    try {
      arm();
      final result = await body(token, (received) {
        if (!token.isCancelled) arm();
      });
      // A body that ignores its cancellation token can still return after
      // the stall fired; never report that as a finished download.
      if (stalled) throw DownloadNoProgressException(idleTimeout);
      return result;
    } catch (error) {
      if (stalled) throw DownloadNoProgressException(idleTimeout);
      rethrow;
    } finally {
      timer?.cancel();
    }
  }
}
