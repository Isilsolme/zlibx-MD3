import 'dart:io';

/// Byte-level sanity check for downloaded books: does the file head look
/// like the format its extension claims?
///
/// The engines already reject an HTML answer, but a mirror can also serve
/// the wrong binary (a PDF under an EPUB name, a truncated tag page) or a
/// corrupted partial prefix. Those used to be published as a
/// "successfully downloaded" book; this check turns them into a retryable
/// failure before the bytes are kept. Formats without a magic pass — the
/// check only ever rejects a positive mismatch.
class DownloadMagic {
  DownloadMagic._();

  /// How many leading bytes a check may need (MOBI's magic sits at 60).
  static const int probeBytes = 68;

  static const _zip = <int>[0x50, 0x4B];
  static const _pdf = <int>[0x25, 0x50, 0x44, 0x46];
  static const _djvu = <int>[0x41, 0x54, 0x26, 0x54];
  static const _bookMobi = <int>[
    0x42, 0x4F, 0x4F, 0x4B, 0x4D, 0x4F, 0x42, 0x49, // BOOKMOBI
  ];
  static const int _mobiMagicOffset = 60;
  static const _bom = <int>[0xEF, 0xBB, 0xBF];

  /// Lowercase extension of [path], ignoring a trailing `.part`.
  ///
  /// The staging names are `<book>.ext.part`; reading the extension from
  /// the raw name yields `part` and makes every check silently skip (the
  /// upstream plugin shipped that bug and its tests missed it because the
  /// fixtures were not named like real staging files).
  static String extensionOf(String path) {
    var name = path;
    final slash = name.lastIndexOf('/');
    if (slash >= 0) name = name.substring(slash + 1);
    if (name.toLowerCase().endsWith('.part')) {
      name = name.substring(0, name.length - 5);
    }
    final dot = name.lastIndexOf('.');
    if (dot < 0 || dot == name.length - 1) return '';
    return name.substring(dot + 1).toLowerCase();
  }

  /// True when [head] cannot belong to a `.<ext>` file. An unknown
  /// extension, an empty head or a head too short to carry the magic all
  /// pass: there is nothing to prove a mismatch with.
  static bool mismatchFor(String path, List<int> head) {
    final ext = extensionOf(path);
    if (ext.isEmpty || head.isEmpty) return false;
    switch (ext) {
      case 'epub':
      case 'docx':
      case 'zip':
      case 'cbz':
      case 'apk':
        return !_startsWith(head, _zip);
      case 'pdf':
        return !_startsWith(head, _pdf);
      case 'fb2':
        final at = _startsWith(head, _bom) ? _bom.length : 0;
        return head.length <= at || head[at] != 0x3C; // '<'
      case 'mobi':
      case 'azw':
      case 'azw3':
        return !_matchesAt(head, _mobiMagicOffset, _bookMobi);
      case 'djvu':
      case 'djv':
        return !_startsWith(head, _djvu);
      default:
        return false;
    }
  }

  /// The first [probeBytes] bytes of [path]; empty when unreadable.
  static Future<List<int>> readHead(String path) async {
    try {
      final file = File(path);
      if (!await file.exists()) return const <int>[];
      final raf = await file.open();
      try {
        return await raf.read(probeBytes);
      } finally {
        await raf.close();
      }
    } catch (_) {
      return const <int>[];
    }
  }

  static bool _startsWith(List<int> head, List<int> magic) {
    if (head.length < magic.length) return false;
    for (var i = 0; i < magic.length; i++) {
      if (head[i] != magic[i]) return false;
    }
    return true;
  }

  static bool _matchesAt(List<int> head, int offset, List<int> magic) {
    if (head.length < offset + magic.length) return false;
    for (var i = 0; i < magic.length; i++) {
      if (head[offset + i] != magic[i]) return false;
    }
    return true;
  }
}
