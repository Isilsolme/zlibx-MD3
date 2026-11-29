// Downloads domain of [ZLibraryApi]: resolving the file link and
// streaming the file to disk or into a pending MediaStore entry.
// Split out of `zlibrary_api.dart` (item 7, step 4, final) as a mixin
// in the same library, `on ZLibraryApiBase`, so it can use the base
// class's private HTTP helpers (`_dio`, `_headers`, `_base`,
// `_fromError`) and session fields directly. The hash-resolution
// helper (`resolveEapiHash`) lives in the base class because both
// this mixin (`_resolveDownloadLink`) and the search mixin
// (`getBookInfo`) call it. A mixin in a separate library could not
// see those privates without changing the public interface (which
// the six test fakes implement).
part of 'zlibrary_api.dart';

/// Download methods for [ZLibraryApi].
mixin ZLibraryDownloads on ZLibraryApiBase {
  // ── Download ───────────────────────────────────────────────────────

  /// Resolve the file link via `/eapi/book/{id}/{hash}/file` and stream
  /// the file to [savePath]. Throws on failure (the app catches it and
  /// re-checks the download quota via getProfile).
  ///
  /// Link safety: an absolute link must be `https`; anything else is
  /// refused outright. The session Cookie is only sent to our own domain —
  /// a cross-domain link (e.g. a storage CDN) is fetched without it, and
  /// redirects are followed manually for the same reason (Dio would
  /// re-send the Cookie header to whatever host a 302 points at).
  ///
  /// `onProgress` receives `(received, total)`; `cancelToken` is the
  /// caller's Dio token (the app checks `isCancelled` itself).
  ///
  /// [title] is the book title, used only when the stored hash turns
  /// out to be a webpage short hash: the file endpoint rejects it
  /// with "Invalid hash", and the real hash is then resolved with
  /// [resolveEapiHash] (see getBookInfo).
  Future<void> downloadBook(
    String bookId,
    String hash,
    String savePath, {
    void Function(int received, int total)? onProgress,
    CancelToken? cancelToken,
    String? title,
    PendingDownloadWriter? pendingWriter,
  }) async {
    var link = await _resolveDownloadLink(
      bookId,
      hash,
      title: title,
      cancelToken: cancelToken,
    );
    var headers = Map<String, String>.from(_headers);
    if (Uri.parse(link).host != Uri.parse(_base).host) {
      headers.remove('Cookie');
    }
    for (var hop = 0; hop < 5; hop++) {
      final res = await _downloadOnce(
        link,
        savePath,
        headers,
        onProgress: onProgress,
        cancelToken: cancelToken,
        pendingWriter: pendingWriter,
      );
      final code = res.statusCode ?? 0;
      if (code != 301 &&
          code != 302 &&
          code != 303 &&
          code != 307 &&
          code != 308) {
        return;
      }
      final location = res.headers.value(HttpHeaders.locationHeader);
      if (location == null || location.isEmpty) {
        throw StateError('download redirect without location');
      }
      final next = Uri.parse(link).resolveUri(Uri.parse(location));
      if (next.scheme != 'https') {
        throw StateError('download redirect to non-https URL');
      }
      link = next.toString();
      if (next.host != Uri.parse(_base).host) {
        headers = Map<String, String>.from(headers)..remove('Cookie');
      }
    }
    throw StateError('too many download redirects');
  }

  /// Download one hop of [link] into [savePath], resuming from the bytes
  /// already on disk when the server honours Range.
  ///
  /// A 3xx writes nothing (the caller follows the Location); a 200
  /// restarts the file from zero (the server ignored Range); a 206
  /// appends. A 416 (our partial file is longer than the server's file)
  /// truncates and restarts once. Progress reports the true position
  /// (resumed bytes + bytes received in this request) against the full
  /// size, so a resumed download does not restart the progress bar.
  Future<Response<ResponseBody>> _downloadOnce(
    String link,
    String savePath,
    Map<String, String> headers, {
    void Function(int received, int total)? onProgress,
    CancelToken? cancelToken,
    PendingDownloadWriter? pendingWriter,
  }) async {
    final file = File(savePath);
    var start = pendingWriter != null
        ? pendingWriter.bytesWritten
        : await file.exists()
            ? await file.length()
            : 0;
    final reqHeaders = Map<String, String>.from(headers);
    reqHeaders['Accept-Encoding'] = 'identity';
    if (start > 0) reqHeaders['Range'] = 'bytes=$start-';
    final res = await _dio.get<ResponseBody>(
      link,
      options: Options(
        headers: reqHeaders,
        responseType: ResponseType.stream,
        receiveTimeout: const Duration(seconds: 300),
        followRedirects: false,
        validateStatus: (status) =>
            status != null && (status < 400 || (status == 416 && start > 0)),
      ),
      cancelToken: cancelToken,
    );
    final code = res.statusCode ?? 0;
    if (code >= 300 && code < 400) {
      // Redirect body is empty; drain it so the connection is released.
      await res.data?.stream.drain<void>();
      return res;
    }
    if (code == 416 && start > 0) {
      await res.data?.stream.drain<void>();
      // Complete file already on disk (interrupted before publishing): the
      // unsatisfiable Range with total == our offset means nothing is left.
      final cr = res.headers.value('content-range') ?? '';
      final totalMatch = RegExp(r'bytes\s+\*/(\d+)').firstMatch(cr);
      final total = totalMatch == null
          ? null
          : int.tryParse(totalMatch.group(1)!);
      if (total != null && total == start) {
        return res;
      }
      if (pendingWriter != null) {
        // Recreate the pending entry empty; the recursive call then
        // restarts with start == 0 and no Range header.
        if (!await pendingWriter.reset()) {
          throw StateError('cannot restart the pending MediaStore entry');
        }
      } else {
        await file.writeAsBytes(const []);
      }
      return _downloadOnce(
        link,
        savePath,
        headers,
        onProgress: onProgress,
        cancelToken: cancelToken,
        pendingWriter: pendingWriter,
      );
    }
    final contentLength = int.tryParse(
          res.headers.value(HttpHeaders.contentLengthHeader) ?? '',
        ) ??
        -1;
    final resumed = code == 206 && start > 0;
    final total = resumed ? start + contentLength : contentLength;

    // An HTML answer to a file request is a challenge/error page, not a
    // book: saving it would produce a tiny, "successfully downloaded"
    // corrupted file. Reject before anything is written.
    final contentType =
        res.headers.value(HttpHeaders.contentTypeHeader) ?? '';
    if (contentType.toLowerCase().contains('text/html')) {
      await res.data?.stream.drain<void>();
      throw DownloadHtmlException(
        'download answered an HTML page '
        '(HTTP $code, content-type $contentType) — the mirror is likely '
        'serving a challenge or error page instead of the file',
      );
    }

    // With a pending writer there is no file sink at all; bytes go
    // through the writer's buffered channel. When the server answered
    // 200 to a resume request (restarting the body), the pending entry
    // must be recreated — appending would corrupt the file.
    IOSink? sink;
    var received = resumed ? start : 0;
    if (pendingWriter == null) {
      sink = file.openWrite(
        mode: resumed ? FileMode.append : FileMode.write,
      );
    } else if (!resumed && start > 0) {
      if (!await pendingWriter.reset()) {
        throw StateError('cannot restart the pending MediaStore entry');
      }
      received = 0;
    }
    var firstChunk = true;
    try {
      await for (final chunk in res.data!.stream) {
        if (firstChunk) {
          firstChunk = false;
          // A mirror can serve the wrong binary under the right name (a PDF
          // as EPUB), and a resumed file can carry a prefix from a
          // different copy. Both used to be published as a valid book.
          if (!resumed && DownloadMagic.mismatchFor(savePath, chunk)) {
            throw DownloadMagicException(
              'downloaded bytes do not look like a '
              '${DownloadMagic.extensionOf(savePath)} file',
            );
          }
          if (resumed) {
            final head = await DownloadMagic.readHead(savePath);
            if (DownloadMagic.mismatchFor(savePath, head)) {
              throw const DownloadMagicException(
                'the partial file has the wrong format; delete it and retry',
              );
            }
          }
          // A wall/error page can arrive mid-transfer (a mirror that starts
          // answering HTML at some offset); saving it produced a corrupt
          // book and the next resume appended after it.
          if (_looksLikeHtmlChunk(chunk)) {
            throw DownloadHtmlException(
              'download answered an HTML page mid-transfer — the mirror is '
              'likely serving a challenge or error page',
            );
          }
        }
        if (sink != null) {
          sink.add(chunk);
        } else {
          await pendingWriter!.add(chunk);
        }
        received += chunk.length;
        onProgress?.call(received, total);
      }
    } finally {
      await sink?.close();
    }
    // Length check: a stream that ends early (connection dropped and
    // silently closed by a proxy, truncated CDN answer) must not count
    // as a finished download.
    if (total > 0 && received < total) {
      throw StateError(
        'download truncated: received $received of $total bytes',
      );
    }
    return res;
  }

  Future<String> _resolveDownloadLink(
    String bookId,
    String hash, {
    String? title,
    CancelToken? cancelToken,
  }) async {
    try {
      return await _fetchDownloadLink(bookId, hash, cancelToken: cancelToken);
    } on StateError catch (e) {
      // Same short-hash trap as getBookInfo: the file endpoint
      // rejects a webpage short hash with "Invalid hash". Resolve the
      // real hash once and retry; anything else is rethrown unchanged.
      if (title != null &&
          title.isNotEmpty &&
          ZLibraryApiBase._isInvalidHashError(e.message.toString())) {
        final resolved = await resolveEapiHash(bookId, title);
        if (resolved != null && resolved != hash) {
          return _fetchDownloadLink(
            bookId,
            resolved,
            cancelToken: cancelToken,
          );
        }
      }
      rethrow;
    }
  }

  /// Upper bound for a link envelope. Real answers are a few hundred
  /// bytes; anything larger is the file itself, which must not be pulled
  /// here.
  static const int _linkEnvelopeMaxBytes = 256 * 1024;

  /// Resolve the file endpoint's answer to a download URL.
  ///
  /// The endpoint answers either a small JSON envelope (link / error /
  /// allowDownload) or the file body itself. This used to be read as a
  /// plain String, so every download transferred the whole book once for
  /// the probe and then again for the real download: a big PDF cost
  /// hundreds of MB of traffic and an OOM risk, and tapping download sat
  /// waiting before the progress bar even appeared. Now the answer is
  /// streamed: a bounded prefix decides whether it is an envelope or the
  /// file, and a file answer cancels the transfer after that prefix.
  Future<String> _fetchDownloadLink(
    String bookId,
    String hash, {
    CancelToken? cancelToken,
  }) async {
    final path = '/eapi/book/$bookId/$hash/file';
    final probe = CancelToken();
    if (cancelToken != null) {
      if (cancelToken.isCancelled) probe.cancel('user cancelled');
      unawaited(cancelToken.whenCancel.then((_) {
        if (!probe.isCancelled) probe.cancel('user cancelled');
      }));
    }
    try {
      final res = await _dio.get<ResponseBody>(
        '$_base$path',
        options: Options(
          headers: _headers,
          responseType: ResponseType.stream,
          followRedirects: false,
        ),
        cancelToken: probe,
      );
      final status = res.statusCode ?? 0;
      final contentType =
          (res.headers.value(HttpHeaders.contentTypeHeader) ?? '')
              .toLowerCase();
      final body = res.data;
      // A redirect: hand the target to the download hop loop.
      if (status >= 300 && status < 400) {
        final location = res.headers.value(HttpHeaders.locationHeader);
        await _discardProbeBody(body, probe);
        final target = location?.trim() ?? '';
        if (target.isEmpty) {
          throw StateError('file endpoint redirected without a Location');
        }
        return _absoluteLinkFromRaw(target);
      }
      if (body == null) {
        throw StateError('file endpoint answered HTTP $status with no body');
      }
      // Do not trust Content-Type on its own: mirrors mislabel a JSON
      // envelope as octet-stream, and a wall page can arrive with a
      // generic type — the first bytes decide.
      final (prefix, complete) =
          await _readBoundedProbe(body, _linkEnvelopeMaxBytes, probe);
      final text = utf8.decode(prefix, allowMalformed: true);
      final trimmed = text.trimLeft();
      final lower = trimmed.toLowerCase();
      // Some mirrors label the JSON link answer as text/html (or omit the
      // type entirely): the BODY decides, not the header. Check for an
      // envelope before rejecting an HTML answer — otherwise those mirrors
      // look like a challenge page and the book can never be downloaded.
      if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
        if (!complete) {
          throw StateError(
            'file endpoint answer is too large to be a link envelope',
          );
        }
        return _linkFromEnvelope(trimmed);
      }
      if (contentType.contains('text/html') ||
          lower.startsWith('<!doctype html') ||
          lower.startsWith('<html')) {
        // Some mirrors answer the endpoint with an HTML interstitial that
        // carries the real file link in an anchor or a script; salvage it
        // before calling the page a wall.
        final fromPage = _downloadLinkFromHtml(text);
        if (fromPage != null) return fromPage;
        throw StateError(
          'file endpoint answered an HTML page '
          '(HTTP $status, content-type '
          '${contentType.isEmpty ? 'none' : contentType}) — the mirror is '
          'likely serving a challenge or error page',
        );
      }
      // The endpoint is streaming the file itself: drop the probe transfer
      // and let the download engine request it again with progress/Range.
      if (prefix.isEmpty) {
        throw StateError('file endpoint returned an empty body (HTTP $status)');
      }
      probe.cancel('probe complete');
      return '$_base$path';
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) rethrow;
      throw StateError(_fromError(e).error ?? 'download link lookup failed');
    }
  }

  /// Best-effort extraction of the real file link from an HTML interstitial
  /// (an anchor or a script URL pointing at `/dl/...`). Returns null when the
  /// page carries no such link — a challenge/error page usually does not.
  String? _downloadLinkFromHtml(String html) {
    final candidates = <String>[];
    final hrefRe = RegExp(
      r'''href\s*=\s*["']([^"']+)["']''',
      caseSensitive: false,
    );
    for (final match in hrefRe.allMatches(html)) {
      candidates.add(match.group(1)!);
    }
    final urlRe = RegExp(r'''(https?://[^\s"'<>]+/dl/[^\s"'<>]+)''');
    for (final match in urlRe.allMatches(html)) {
      candidates.add(match.group(1)!);
    }
    for (final raw in candidates) {
      final link = raw.replaceAll('&amp;', '&').trim();
      if (link.isEmpty || link.startsWith('#') || !link.contains('/dl/')) {
        continue;
      }
      try {
        return _absoluteLinkFromRaw(link);
      } on StateError {
        continue;
      }
    }
    return null;
  }

  /// Parse a small JSON envelope into a download URL.
  String _linkFromEnvelope(String text) {
    final Map<String, dynamic> decoded;
    try {
      final raw = jsonDecode(text);
      if (raw is! Map<String, dynamic>) {
        throw StateError('file endpoint answer is not a JSON object');
      }
      decoded = raw;
    } on FormatException {
      throw StateError(
        'file endpoint answer looked like JSON but did not parse',
      );
    }
    // The endpoint answers a perfectly valid-looking envelope with
    // allowDownload: 0 when this account/copy may not download; taking a
    // URL out of it would hand the engine an unrelated page.
    final allow = decoded['allowDownload'] ?? decoded['allow_download'];
    if (allow == 0 || allow == '0' || allow == false) {
      final err = (decoded['error'] ?? decoded['message'] ?? decoded['reason'])
          ?.toString();
      throw StateError(err ?? 'this copy is not downloadable');
    }
    final link = _findLink(decoded);
    if (link != null && link.isNotEmpty) return _absoluteLinkFromRaw(link);
    final err = (decoded['error'] ?? decoded['message'])?.toString();
    throw StateError(err ?? 'no download link in file response');
  }

  /// Read at most [maxBytes] of [body]; returns the bytes and whether the
  /// body ended inside the cap. Cancels [probe] when the cap is reached, so
  /// a file answer is never transferred past the sniffing window.
  static Future<(List<int>, bool)> _readBoundedProbe(
    ResponseBody body,
    int maxBytes,
    CancelToken probe,
  ) async {
    final bytes = <int>[];
    final done = Completer<(List<int>, bool)>();
    var capped = false;
    late StreamSubscription<Uint8List> subscription;
    subscription = body.stream.listen(
      (chunk) {
        if (capped) return;
        bytes.addAll(chunk);
        if (bytes.length >= maxBytes) {
          capped = true;
          probe.cancel('probe cap reached');
          if (!done.isCompleted) done.complete((bytes, false));
        }
      },
      onDone: () {
        if (!done.isCompleted) done.complete((bytes, true));
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!done.isCompleted) done.completeError(error, stackTrace);
      },
      cancelOnError: true,
    );
    try {
      return await done.future.timeout(const Duration(seconds: 20));
    } on TimeoutException {
      probe.cancel('probe timeout');
      if (!done.isCompleted) done.complete((bytes, false));
      return (bytes, false);
    } finally {
      await subscription.cancel();
    }
  }

  /// Drain a tiny redirect body; the token aborts whatever is left.
  static Future<void> _discardProbeBody(
    ResponseBody? body,
    CancelToken probe,
  ) async {
    if (body == null) return;
    try {
      await body.stream.drain<void>().timeout(const Duration(seconds: 5));
    } catch (_) {
      // Best effort: probe.cancel() below aborts the connection.
    }
    probe.cancel('done with body');
  }

  /// Turn whatever the file endpoint handed back into an absolute https
  /// URL. Mirrors answer a path (`/dl/1/x`), a path without the leading
  /// slash (`dl/1/x`), a protocol-relative URL (`//cdn/x`) or a full one.
  /// Only accepting a leading `/` made the first two unusable downstream:
  /// the engine joined them against the host again and 404'd, or stored the
  /// error page as the book.
  String _absoluteLinkFromRaw(String raw) {
    final link = raw.trim();
    final uri = Uri.tryParse(link);
    if (uri != null && uri.hasScheme) {
      if (uri.scheme != 'https') {
        throw StateError('download link is not https');
      }
      return link;
    }
    if (link.startsWith('//')) return 'https:$link';
    return '$_base/${link.replaceFirst(RegExp(r'^/+'), '')}';
  }

  /// True when the first bytes of [chunk] look like an HTML document.
  static bool _looksLikeHtmlChunk(List<int> chunk) {
    final head = utf8
        .decode(chunk.take(1024).toList(), allowMalformed: true)
        .trimLeft()
        .toLowerCase();
    return head.startsWith('<!doctype html') ||
        head.startsWith('<html') ||
        head.startsWith('<head') ||
        head.startsWith('<title');
  }

  static String? _findLink(Map<String, dynamic> json) {
    for (final key in const [
      'downloadLink',
      'download_url',
      'downloadUrl',
      'url',
      'link',
      'file',
    ]) {
      final v = json[key];
      if (v is String && v.isNotEmpty) return v;
      if (v is Map<String, dynamic>) {
        final nested = _findLink(v);
        if (nested != null) return nested;
      }
    }
    final data = json['data'];
    if (data is Map<String, dynamic>) return _findLink(data);
    return null;
  }
}
