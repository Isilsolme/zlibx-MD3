import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zlibx/services/download_stall_guard.dart';

void main() {
  test('no bytes for the idle window raises a no-progress error', () async {
    final guard = DownloadStallGuard(
      idleTimeout: const Duration(milliseconds: 80),
    );
    var attempts = 0;
    await expectLater(
      guard.run<void>(
        body: (token, onBytes) async {
          attempts++;
          onBytes(1);
          await Future<void>.delayed(const Duration(milliseconds: 400));
        },
      ),
      throwsA(isA<DownloadNoProgressException>()),
    );
    expect(attempts, 1);
  });

  test('regular progress keeps a slow attempt alive', () async {
    final guard = DownloadStallGuard(
      idleTimeout: const Duration(milliseconds: 120),
    );
    var chunks = 0;
    await guard.run<void>(
      body: (token, onBytes) async {
        for (var i = 0; i < 5; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 40));
          chunks++;
          onBytes(chunks);
        }
      },
    );
    expect(chunks, 5);
  });

  test('a body that ignores its token cannot report a false success',
      () async {
    final guard = DownloadStallGuard(
      idleTimeout: const Duration(milliseconds: 50),
    );
    await expectLater(
      guard.run<int>(
        body: (token, onBytes) async {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          return 42;
        },
      ),
      throwsA(isA<DownloadNoProgressException>()),
    );
  });

  test('cancelling the parent aborts the attempt immediately', () async {
    final parent = CancelToken();
    final guard = DownloadStallGuard(
      idleTimeout: const Duration(seconds: 5),
    );
    final future = guard.run<void>(
      parent: parent,
      body: (token, onBytes) async {
        await token.whenCancel;
        throw StateError('cancelled');
      },
    );
    unawaited(
      Future<void>.delayed(
        const Duration(milliseconds: 30),
        parent.cancel,
      ),
    );
    await expectLater(future, throwsA(isA<StateError>()));
  });
}
