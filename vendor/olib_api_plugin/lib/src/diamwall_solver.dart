import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

// DiamWall browser-check solver.
//
// Algorithm and challenge format adapted from warreth/OpenlibExtended
// (AGPL-3.0), via minglaiyo/zlibx. The challenge page carries a 40-hex
// seed inside an obfuscated JS array; the browser has to find a counter
// `i` such that SHA1(seed + str(i)) has the bytes `0xB0 0x0B` at the
// offset named by the seed's first hex digit. Solving it here instead of
// in a headless WebView turns a multi-second (sometimes 60 s) challenge
// into a sub-second background-isolate computation; the WebView path is
// untouched and still handles everything this cannot.
class DiamWallSolver {
  DiamWallSolver._();

  static const maxIterations = 1 << 20;
  static const _digestByteLength = 20;
  static const _titleMarker = 'checking your browser';

  /// Floor for the reported solve time. The page reports
  /// `performance.now() - start` in seconds; a value far below what a
  /// browser could manage is itself a non-browser fingerprint.
  static const minSolveSeconds = 0.5;

  // Shell-style quote matching without backreferences: the seed sits in
  // an array right before the literal "c_token=", e.g.
  //   var a=['4142...','c_token=','array']
  static final _seedPattern = RegExp(
    r'''([0-9a-fA-F]{40})['"]\s*,\s*['"]c_token=''',
  );

  /// True when [html] is a DiamWall challenge we can actually solve.
  ///
  /// [statusCode] may be anything (the interceptor passes the real code;
  /// some mirrors answer the challenge with 200 after an internal reload).
  static bool looksLikeChallenge(int? statusCode, String html) {
    if (statusCode != 503 && !html.toLowerCase().contains(_titleMarker)) {
      return false;
    }
    return extractSeed(html) != null;
  }

  static String? extractSeed(String html) =>
      _seedPattern.firstMatch(html)?.group(1);

  /// Runs the search in a background isolate: the UI never blocks.
  static Future<Map<String, String>?> solve(String html) =>
      Isolate.run(() => solveSync(html));

  /// Synchronous core; exposed for tests.
  static Map<String, String>? solveSync(String html) {
    final seed = extractSeed(html);
    if (seed == null) return null;

    final n1 = int.tryParse(seed[0], radix: 16) ?? -1;
    if (n1 < 0 || n1 + 1 >= _digestByteLength) return null;

    final stopwatch = Stopwatch()..start();
    final input = Uint8List(47)..setRange(0, 40, seed.codeUnits);
    for (var i = 0; i <= maxIterations; i++) {
      final counter = i.toString().codeUnits;
      if (40 + counter.length > input.length) return null;
      input.setRange(40, 40 + counter.length, counter);
      final length = 40 + counter.length;
      final digest = crypto.sha1
          .convert(Uint8List.view(input.buffer, 0, length))
          .bytes;
      if (digest[n1] == 0xB0 && digest[n1 + 1] == 0x0B) {
        stopwatch.stop();
        final seconds =
            stopwatch.elapsedMicroseconds / Duration.microsecondsPerSecond;
        return {
          'c_token': seed + i.toString(),
          'c_time': (seconds < minSolveSeconds ? minSolveSeconds : seconds)
              .toString(),
        };
      }
    }
    return null;
  }
}
