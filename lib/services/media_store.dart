// MediaStore bridge: publish finished downloads into the public
// Downloads/zlibx folder (Android 10+), and handle the content://
// locations that come back from it (open / exists / delete / share).
//
// The download engine still writes to the app-specific dir first;
// DownloadNotifier publishes the finished file and records the
// content URI. Old history entries keep plain file paths and keep
// working — every helper below routes on the `content://` prefix.
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:meta/meta.dart';
import 'package:open_filex/open_filex.dart';

import '../utils/app_log.dart';

class MediaStoreFiles {
  static const _channel = MethodChannel('zlibx/media_store');

  /// Test seam: the Android-only methods below return early on other
  /// platforms. Tests set [forceAndroidForTesting] to drive the
  /// platform-channel path on the host; production always reads
  /// [Platform.isAndroid], so behaviour is unchanged.
  @visibleForTesting
  static bool forceAndroidForTesting = false;

  /// True on Android, or when a test forces the Android path.
  static bool get _onAndroid => forceAndroidForTesting || Platform.isAndroid;

  static bool isContentUri(String location) =>
      location.startsWith('content://');

  /// MIME type for a book extension (used for the MediaStore insert).
  static String mimeTypeForExtension(String? extension) {
    switch ((extension ?? '').toLowerCase()) {
      case 'epub':
        return 'application/epub+zip';
      case 'pdf':
        return 'application/pdf';
      case 'mobi':
        return 'application/x-mobipocket-ebook';
      case 'azw3':
        return 'application/vnd.amazon.ebook';
      case 'azw':
        return 'application/vnd.amazon.mobi8-ebook';
      case 'fb2':
        return 'application/x-fictionbook+xml';
      case 'cbz':
        return 'application/x-cbz';
      case 'cbr':
        return 'application/x-cbr';
      case 'txt':
        return 'text/plain';
      case 'docx':
        return 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
      case 'doc':
        return 'application/msword';
      case 'rtf':
        return 'application/rtf';
      case 'zip':
        return 'application/zip';
      case 'chm':
        return 'application/vnd.ms-htmlhelp';
      case 'lit':
        return 'application/x-ms-reader';
      case 'djvu':
      case 'djv':
        return 'image/vnd.djvu';
      default:
        return 'application/octet-stream';
    }
  }

  /// MIME type for a stored path or MediaStore content URI. The display name
  /// survives in the URI's last segment, so the last dot still names the
  /// format. Used where the platform would otherwise fall back to
  /// `*`/`*` (or octet-stream) and no reader claims the file.
  static String mimeTypeForPath(String? path) {
    if (path == null || path.isEmpty) return 'application/octet-stream';
    final clean = path.split('?').first;
    final dot = clean.lastIndexOf('.');
    if (dot < 0 || dot == clean.length - 1) {
      return 'application/octet-stream';
    }
    return mimeTypeForExtension(clean.substring(dot + 1));
  }

  /// Copy [sourcePath] into the public Downloads/zlibx folder via
  /// MediaStore (Android 10+ only). Returns the content URI string,
  /// or null when MediaStore is unavailable or the publish fails —
  /// the caller then keeps the app-specific file and reports success
  /// with that location.
  static Future<String?> publishToDownloads({
    required String sourcePath,
    required String displayName,
    required String mimeType,
  }) async {
    if (!_onAndroid) return null;
    try {
      final uri = await _channel.invokeMethod<String>(
        'publishToDownloads',
        <String, Object>{
          'sourcePath': sourcePath,
          'displayName': displayName,
          'mimeType': mimeType,
        },
      );
      return (uri != null && uri.isNotEmpty) ? uri : null;
    } on PlatformException catch (e) {
      AppLog.report(
        'MediaStore publish failed: ${e.code} ${e.message}',
        tag: 'media_store',
      );
      return null;
    }
  }

  /// Create a pending MediaStore entry in the public Downloads/zlibx
  /// folder (Android 10+ only), to be filled by [writePendingChunk]
  /// and published by [finishPendingDownload]. Returns the content
  /// URI string, or null when unavailable — the caller then falls
  /// back to the staged .part flow.
  static Future<String?> createPendingDownload({
    required String displayName,
    required String mimeType,
  }) async {
    if (!_onAndroid) return null;
    try {
      final uri = await _channel.invokeMethod<String>(
        'createPendingDownload',
        <String, Object>{
          'displayName': displayName,
          'mimeType': mimeType,
        },
      );
      return (uri != null && uri.isNotEmpty) ? uri : null;
    } on PlatformException catch (e) {
      AppLog.report(
        'MediaStore createPendingDownload failed: ${e.code} ${e.message}',
        tag: 'media_store',
      );
      return null;
    }
  }

  /// Append one batch of bytes to a pending entry. [bytes] must be a
  /// contiguous block (the writer coalesces to 256 KB before calling).
  static Future<bool> writePendingChunk(String uri, List<int> bytes) async {
    if (!_onAndroid) return false;
    try {
      // Uint8List crosses the channel as a byte[]; a plain List<int>
      // would arrive as ArrayList<Integer> on the Kotlin side. Reuse
      // the buffer when it already is one (no extra 256 KB copy).
      final payload =
          bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
      return await _channel.invokeMethod<bool>(
            'writePendingChunk',
            <String, Object>{
              'uri': uri,
              'bytes': payload,
            },
          ) ??
          false;
    } on PlatformException {
      return false;
    }
  }

  /// Publish a pending entry (clear IS_PENDING). False on failure.
  static Future<bool> finishPendingDownload(String uri) async {
    if (!_onAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'finishPendingDownload',
            <String, Object>{'uri': uri},
          ) ??
          false;
    } on PlatformException {
      return false;
    }
  }

  /// Delete a pending entry. False on failure.
  static Future<bool> abortPendingDownload(String uri) async {
    if (!_onAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'abortPendingDownload',
            <String, Object>{'uri': uri},
          ) ??
          false;
    } on PlatformException {
      return false;
    }
  }

  /// Actual byte size of a pending entry, read from its file
  /// descriptor. Used on resume to reconcile the persisted byte count
  /// (see PendingUriWriter.resume). Returns -1 when the size cannot be
  /// determined (non-Android, entry gone, platform error).
  static Future<int> pendingEntrySize(String uri) async {
    if (!_onAndroid) return -1;
    try {
      return await _channel.invokeMethod<int>(
            'pendingEntrySize',
            <String, Object>{'uri': uri},
          ) ??
          -1;
    } on PlatformException {
      return -1;
    }
  }

  /// Existence check that understands both plain paths and the
  /// content:// URIs publishToDownloads returns.
  static Future<bool> exists(String location) async {
    if (isContentUri(location)) {
      if (!_onAndroid) return false;
      try {
        final found = await _channel.invokeMethod<bool>(
              'contentExists',
              <String, Object>{'uri': location},
            ) ??
            false;
        if (found) return true;
      } on PlatformException {
        return false;
      }
      // A stored content URI can stop opening (the row is disowned after
      // the app's data is cleared) while the file is still on disk. Resolve
      // the real path and stat it before calling the record missing.
      final real = await realPath(location);
      if (real != null) return File(real).exists();
      return false;
    }
    return File(location).exists();
  }

  /// Open with the system default app. Content URIs go through the
  /// platform channel (ACTION_VIEW with a read grant); plain paths
  /// keep using OpenFilex as before.
  static Future<bool> open(String location) async {
    if (isContentUri(location)) {
      if (!_onAndroid) return false;
      try {
        return await _channel.invokeMethod<bool>(
              'openContent',
              <String, Object>{'uri': location},
            ) ??
            false;
      } on PlatformException {
        return false;
      }
    }
    final result = await OpenFilex.open(
      location,
      type: mimeTypeForPath(location),
    );
    return result.type == ResultType.done;
  }

  /// Delete. Content URIs go through ContentResolver; plain paths
  /// are deleted as files, as before.
  static Future<bool> delete(String location) async {
    if (isContentUri(location)) {
      if (!_onAndroid) return false;
      try {
        return await _channel.invokeMethod<bool>(
              'deleteContent',
              <String, Object>{'uri': location},
            ) ??
            false;
      } on PlatformException {
        return false;
      }
    }
    final file = File(location);
    if (await file.exists()) {
      await file.delete();
      return true;
    }
    return false;
  }

  /// Resolve a location to the real filesystem path: content:// URIs are
  /// resolved through MediaStore (RELATIVE_PATH + DISPLAY_NAME under the
  /// external storage root), plain paths pass through unchanged. Returns
  /// null when it cannot be resolved — callers fall back to the stored
  /// location.
  static Future<String?> realPath(String? location) async {
    if (location == null || location.isEmpty) return null;
    if (!isContentUri(location)) return location;
    if (!_onAndroid) return null;
    try {
      final path = await _channel.invokeMethod<String>(
        'realPathForContent',
        <String, Object>{'uri': location},
      );
      return (path != null && path.isNotEmpty) ? path : null;
    } on PlatformException {
      return null;
    }
  }

  /// Resolve a location to a plain file path share_plus can hand to the
  /// system share sheet.
  ///
  /// Both forms are copied into the app cache first: a content:// URI
  /// cannot be shared directly, and a relinked orphan's real path sits in
  /// the public Downloads folder, which share_plus' FileProvider does not
  /// own — sharing it raw fails on device. Returns null when the copy
  /// fails.
  static Future<String?> shareablePath(String location) async {
    if (!_onAndroid) return isContentUri(location) ? null : location;
    try {
      final content = isContentUri(location);
      final path = await _channel.invokeMethod<String>(
        content ? 'copyContentToCache' : 'copyFileToCache',
        content
            ? <String, Object>{'uri': location}
            : <String, Object>{'path': location},
      );
      return (path != null && path.isNotEmpty) ? path : null;
    } on PlatformException {
      return null;
    }
  }
}
