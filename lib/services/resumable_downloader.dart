// Single-stream resumable file download with integrity checks.
//
// Extracted from DownloadNotifier._downloadResumable. The external-source
// path (LibGen / Anna's Archive / LAN transfer) used to lack two checks
// that the Z-Library plugin path already had, so a challenge or error page
// could be saved as a "successfully downloaded" book:
//
//  * an HTML answer to a file request is rejected before anything is
//    written (by Content-Type, and by sniffing the first bytes when the
//    server mislabels it);
//  * a stream that ends before Content-Length is reported as truncated
//    (the partial file is kept so the next attempt resumes from it).
//
// Resume safety: the validator (ETag, else Last-Modified) seen when the
// partial file was started is stored next to it (`<part>.meta`) and sent
// back as `If-Range`. If the remote file changed, the server answers 200
// with the full body and we restart from zero instead of appending to a
// stale prefix (which would produce a corrupt book).
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:olib_api_plugin/olib_api_plugin.dart';

/// The server answered with something that is not the requested file
/// (challenge / error page). Never retried automatically.
class DownloadContentException implements Exception {
  final String message;
  const DownloadContentException(this.message);
  @override
  String toString() => message;
}

/// The downloaded bytes do not match the MD5 the source advertised
/// (external mirrors sometimes answer a different file). The destination
/// is never published.
class DownloadChecksumException implements Exception {
  final String expected;
  final String actual;
  const DownloadChecksumException(this.expected, this.actual);
  @override
  String toString() =>
      'download checksum mismatch: expected $expected, got $actual';
}

/// Collects the single digest produced by [Hash.startChunkedConversion].
class _Md5Sink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

/// The stream ended before the advertised length. The partial file is
/// kept so a retry can resume.
class DownloadTruncatedException implements Exception {
  final int received;
  final int expected;
  const DownloadTruncatedException(this.received, this.expected);
  @override
  String toString() =>
      'download truncated: received $received of $expected bytes';
}

class ResumableDownloader {
  ResumableDownloader._();

  /// Sidecar file holding the resume validator for [savePath].
  static String metaPathFor(String savePath) => '$savePath.meta';

  /// True when [bytes] (the start of a body) look like an HTML document.
  static bool looksLikeHtml(List<int> bytes) {
    if (bytes.isEmpty) return false;
    final head = utf8
        .decode(bytes.take(512).toList(), allowMalformed: true)
        .replaceFirst('\uFEFF', '')
        .trimLeft()
        .toLowerCase();
    return head.startsWith('<!doctype html') ||
        head.startsWith('<html') ||
        head.startsWith('<head') ||
        head.startsWith('<body');
  }

  /// Downloads [url] into [savePath], resuming from bytes already on disk
  /// when the server honours Range. See the library comment for the
  /// integrity rules. Throws [DownloadContentException],
  /// [DownloadTruncatedException] or a [DioException].
  ///
  /// When [pendingWriter] is given, bytes stream into its pending
  /// MediaStore entry instead of [savePath]; [savePath] is then only the
  /// key for the `.meta` validator and `.pending.json` sidecars.
  static Future<void> download(
    Dio dio,
    String url,
    String savePath, {
    Map<String, String>? headers,
    void Function(int received, int total)? onProgress,
    CancelToken? cancelToken,
    PendingDownloadWriter? pendingWriter,
    String? expectedMd5,
  }) async {
    // At most one forced restart (after a 416): bounded, never recursive.
    for (var attempt = 0; attempt < 2; attempt++) {
      final restarted = await _attempt(
        dio,
        url,
        savePath,
        headers: headers,
        onProgress: onProgress,
        cancelToken: cancelToken,
        pendingWriter: pendingWriter,
        expectedMd5: expectedMd5,
      );
      if (!restarted) return;
    }
    throw const DownloadContentException(
      'server keeps rejecting the resume range (HTTP 416)',
    );
  }

  /// Returns true when the caller must retry from scratch (416).
  static Future<bool> _attempt(
    Dio dio,
    String url,
    String savePath, {
    Map<String, String>? headers,
    void Function(int received, int total)? onProgress,
    CancelToken? cancelToken,
    PendingDownloadWriter? pendingWriter,
    String? expectedMd5,
  }) async {
    final file = File(savePath);
    final meta = File(metaPathFor(savePath));
    var start = pendingWriter != null
        ? pendingWriter.bytesWritten
        : await file.exists()
            ? await file.length()
            : 0;
    final validator = start > 0 ? await _readValidator(meta) : null;
    // No validator (the mirror sends no ETag/Last-Modified) used to throw the
    // partial away and download the whole book again. Keep it and ask with
    // Range: only a 206 whose Content-Range proves it starts at our offset is
    // appended, so a stale prefix can still not corrupt the file.
    // A pending entry cannot be truncated, only recreated: when the
    // resume offset is dropped, reset the writer before the request.
    if (pendingWriter != null &&
        start == 0 &&
        pendingWriter.bytesWritten > 0) {
      if (!await pendingWriter.reset()) {
        throw const DownloadContentException(
          'cannot recreate the pending MediaStore entry',
        );
      }
    }

    // MD5 of a fresh body is computed while streaming: the source's md5 is
    // the only proof the mirror served the requested book, and a wrong file
    // must never reach the path the user opens. Resumed downloads skip it
    // (the existing prefix predates this call; the caller logs that).
    final digestSink = (expectedMd5 != null && start == 0) ? _Md5Sink() : null;
    final digestInput = digestSink == null
        ? null
        : md5.startChunkedConversion(digestSink);

    final reqHeaders = <String, String>{...?headers};
    // A compressed Range response makes Content-Length and the byte count
    // disagree: progress and the truncation check would both be wrong.
    reqHeaders['Accept-Encoding'] = 'identity';
    if (start > 0) {
      reqHeaders['Range'] = 'bytes=$start-';
      // Without a validator there is no If-Range to send; the 206's own
      // Content-Range is the proof instead (see below).
      if (validator != null) reqHeaders['If-Range'] = validator;
    }

    final res = await dio.get<ResponseBody>(
      url,
      options: Options(
        headers: reqHeaders,
        responseType: ResponseType.stream,
        followRedirects: true,
        validateStatus: (status) =>
            status != null &&
            ((status >= 200 && status < 300) || (status == 416 && start > 0)),
      ),
      cancelToken: cancelToken,
    );
    final code = res.statusCode ?? 0;
    if (code == 416) {
      await res.data?.stream.drain<void>();
      // Unsatisfiable Range can mean "our partial is already the whole
      // file" (the process died between finishing the bytes and publishing).
      // Content-Range: bytes */N names the true size; when N == our offset
      // there is nothing left to download, so keep the bytes instead of
      // truncating and re-downloading the whole book.
      final cr = res.headers.value('content-range') ?? '';
      final totalMatch = RegExp(r'bytes\s+\*/(\d+)').firstMatch(cr);
      final total = totalMatch == null
          ? null
          : int.tryParse(totalMatch.group(1)!);
      if (start > 0 && total != null && total == start) {
        if (await meta.exists()) await meta.delete();
        return true;
      }
      if (pendingWriter != null) {
        if (!await pendingWriter.reset()) {
          throw const DownloadContentException(
            'cannot recreate the pending MediaStore entry',
          );
        }
      } else {
        await file.writeAsBytes(const []);
      }
      if (await meta.exists()) await meta.delete();
      return true;
    }

    // A 206 must continue exactly where our partial file ends. A server
    // (or proxy) that answers a different range would otherwise get its
    // bytes appended at the wrong offset: a silently corrupt book. When
    // Content-Range is present and disagrees, restart from zero.
    if (code == 206 && start > 0) {
      final cr = res.headers.value('content-range');
      final m = cr == null
          ? null
          : RegExp(r'^\s*bytes\s+(\d+)-', caseSensitive: false).firstMatch(cr);
      // A 206 with no Content-Range and no validator cannot be proven to
      // continue OUR bytes, and a Content-Range for another offset proves it
      // does not: both restart from zero instead of appending blind.
      final unprovable = cr == null && validator == null;
      if (unprovable ||
          (cr != null && (m == null || int.parse(m.group(1)!) != start))) {
        await res.data?.stream.drain<void>();
        if (pendingWriter != null) {
          if (!await pendingWriter.reset()) {
            throw const DownloadContentException(
              'cannot recreate the pending MediaStore entry',
            );
          }
        } else {
          await file.writeAsBytes(const []);
        }
        if (await meta.exists()) await meta.delete();
        return true;
      }
    }

    final contentType =
        (res.headers.value(HttpHeaders.contentTypeHeader) ?? '').toLowerCase();
    if (contentType.contains('text/html')) {
      await res.data?.stream.drain<void>();
      throw DownloadContentException(
        'download answered an HTML page (HTTP $code) — the source is '
        'likely serving a challenge or error page instead of the file',
      );
    }

    final contentLength = int.tryParse(
          res.headers.value(HttpHeaders.contentLengthHeader) ?? '',
        ) ??
        -1;
    final resumed = code == 206 && start > 0;
    final base = resumed ? start : 0;
    final total = contentLength >= 0 ? base + contentLength : -1;

    final newValidator = res.headers.value(HttpHeaders.etagHeader) ??
        res.headers.value(HttpHeaders.lastModifiedHeader);

    final body = res.data;
    if (body == null) {
      // The server sent no body at all. Treat it as an empty download
      // (same end state as an empty stream below): clear a stale prefix
      // on a fresh download, report truncation when a length was
      // advertised, and drop the validator.
      if (!resumed) {
        if (pendingWriter != null) {
          if (!await pendingWriter.reset()) {
            throw const DownloadContentException(
              'cannot recreate the pending MediaStore entry',
            );
          }
        } else {
          await file.writeAsBytes(const []);
        }
      }
      if (total > 0 && base < total) {
        throw DownloadTruncatedException(base, total);
      }
      if (await meta.exists()) await meta.delete();
      return false;
    }

    if (pendingWriter != null && !resumed && start > 0) {
      // The server restarted the body (200 to a resume request):
      // recreate the pending entry — appending would corrupt it.
      if (!await pendingWriter.reset()) {
        throw const DownloadContentException(
          'cannot recreate the pending MediaStore entry',
        );
      }
    }

    IOSink? sink;
    var received = base;
    var firstChunk = true;
    var lastFlush = 0;
    Object? closeError;
    try {
      await for (final chunk in body.stream) {
        if (firstChunk) {
          firstChunk = false;
          // A fresh body that is really an HTML page (mislabelled
          // Content-Type) must not touch the disk.
          if (looksLikeHtml(chunk)) {
            // A wall/error page can arrive mid-resume too (the mirror starts
            // answering HTML at some offset); appending it to the .part
            // corrupted the book. The exception type makes the engine
            // discard the partial and start over.
            throw DownloadContentException(
              resumed
                  ? 'resumed download answered an HTML page; the partial '
                      'file was discarded'
                  : 'download body is an HTML page, not a book file',
            );
          }
          // Wrong binary under the right name, or a resumed prefix that
          // belongs to a different file: both would publish a corrupt book.
          if (!resumed && DownloadMagic.mismatchFor(file.path, chunk)) {
            throw DownloadContentException(
              'downloaded bytes do not look like a '
              '${DownloadMagic.extensionOf(file.path)} file',
            );
          }
          if (resumed) {
            final head = await DownloadMagic.readHead(file.path);
            if (DownloadMagic.mismatchFor(file.path, head)) {
              throw const DownloadContentException(
                'the partial file has the wrong format; delete it and retry',
              );
            }
          }
          if (!resumed) {
            // New file: remember its validator for future resumes.
            if (newValidator != null) {
              await meta.writeAsString(newValidator);
            } else if (await meta.exists()) {
              await meta.delete();
            }
          }
          if (pendingWriter == null) {
            sink = file.openWrite(
              mode: resumed ? FileMode.append : FileMode.write,
            );
          }
        }
        if (sink != null) {
          sink.add(chunk);
        } else {
          await pendingWriter!.add(chunk);
        }
        digestInput?.add(chunk);
        received += chunk.length;
        // Backpressure: a fast mirror into a slow disk used to buffer the
        // whole book in memory. Flush every 4 MB of written bytes.
        if (sink != null && received - lastFlush >= 4 * 1024 * 1024) {
          await sink.flush();
          lastFlush = received;
        }
        onProgress?.call(received, total);
      }
    } finally {
      if (sink != null) {
        try {
          await sink.close();
        } catch (error) {
          // A close failure means the tail never reached the disk; report
          // it instead of publishing a file that looks complete.
          closeError = error;
        }
      }
    }
    if (closeError != null) {
      throw StateError('could not finish writing the download: $closeError');
    }
    if (firstChunk && !resumed) {
      // Empty body: make sure a stale partial prefix does not survive.
      if (pendingWriter != null) {
        if (!await pendingWriter.reset()) {
          throw const DownloadContentException(
            'cannot recreate the pending MediaStore entry',
          );
        }
      } else {
        await file.writeAsBytes(const []);
      }
    }

    if (total > 0 && received < total) {
      throw DownloadTruncatedException(received, total);
    }
    if (digestInput != null) {
      digestInput.close();
      final actual = digestSink!.value?.toString().toLowerCase() ?? '';
      if (actual != expectedMd5!.toLowerCase()) {
        // The bytes are not the requested book: drop them so a retry from
        // the UI cannot resume into a corrupt file. A MediaStore pending
        // entry is discarded by the caller (it owns the writer).
        if (pendingWriter == null) {
          try {
            if (await file.exists()) await file.delete();
            if (await meta.exists()) await meta.delete();
          } catch (_) {
            // Best effort; the caller still reports the failure.
          }
        }
        throw DownloadChecksumException(expectedMd5.toLowerCase(), actual);
      }
    }
    if (await meta.exists()) await meta.delete();
    return false;
  }

  static Future<String?> _readValidator(File meta) async {
    try {
      if (!await meta.exists()) return null;
      final v = (await meta.readAsString()).trim();
      return v.isEmpty ? null : v;
    } on FileSystemException {
      return null;
    }
  }
}
