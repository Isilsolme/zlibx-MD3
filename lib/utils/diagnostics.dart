// Release-safe diagnostics for exceptions that are deliberately swallowed.
//
// Before this helper, ~28 `catch` blocks only called `debugPrint(...)`,
// which prints nothing useful in release builds: a swallowed failure left
// no trace at all. [logIgnored] keeps the same "do not crash, do not
// bother the user" behaviour but also records a bounded, in-memory trail
// that Settings / bug reports can dump.
//
// Privacy: only the tag, the exception TYPE and a timestamp are kept —
// never the message, URL or stack arguments, because exception text from
// the network layer can contain query strings, cookies or book links.
import 'dart:collection';

import 'package:flutter/foundation.dart';

class Diagnostics {
  Diagnostics._();

  /// Upper bound on retained entries (oldest are dropped first).
  static const int maxEntries = 200;

  static final Queue<String> _entries = Queue<String>();

  /// Records one swallowed failure. [stack] adds the innermost
  /// `package:zlibx/` frame (file:line only — never arguments, which can
  /// carry URLs or cookies).
  static void record(String tag, Object error, {StackTrace? stack}) {
    final frame = _innermostFrame(stack);
    final line =
        '${DateTime.now().toIso8601String()} [$tag] ${error.runtimeType}'
        '${frame == null ? '' : ' @$frame'}';
    _entries.addLast(line);
    while (_entries.length > maxEntries) {
      _entries.removeFirst();
    }
    if (kDebugMode) debugPrint(line);
  }

  static String? _innermostFrame(StackTrace? stack) {
    if (stack == null) return null;
    String? found;
    for (final line in stack.toString().split('\n')) {
      final idx = line.indexOf('package:zlibx/');
      if (idx < 0) continue;
      final trimmed = line.substring(idx).trim();
      final close = trimmed.indexOf(')');
      found = close > 0 ? trimmed.substring(0, close) : trimmed;
    }
    return found;
  }

  /// Snapshot, oldest first.
  static List<String> snapshot() => List<String>.unmodifiable(_entries);

  /// All entries as one text blob (for "copy diagnostics").
  static String dump() => _entries.join('\n');

  @visibleForTesting
  static void clear() => _entries.clear();
}

/// Shorthand used by `catch` blocks that intentionally swallow [error].
void logIgnored(String tag, Object error, {StackTrace? stack}) =>
    Diagnostics.record(tag, error, stack: stack);
