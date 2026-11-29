part of 'download_provider.dart';

/// The download execution cluster: startDownload plus the resumable
/// transport and its failure cleanup.
mixin _DownloadEngineMixin on _DownloadPathsMixin {
  /// Start a download.
  ///
  /// 默认走 ZLibraryApi（用户自己账号查 URL + 下载）。
  /// [presetUrl] 传入时跳过 URL 获取，直接用此 URL 下文件 —
  /// 用于 LAN 传书（电脑直连下载）。
  /// [presetHeaders] 随 presetUrl 请求发送的 header（LAN token 走
  /// `X-Olib-Token`，绝不拼进 URL）。
  Future<void> startDownload(
    Book book, {
    String? presetUrl,
    Map<String, String>? presetHeaders,
  }) async {
    final id = book.id.toString();
    // A fresh download of the same book must not inherit an earlier
    // removal mark, or its finalize tail would delete its own result.
    _removedIds.remove(id);

    // Check if already downloading
    if (state.any(
      (t) =>
          t.id == id &&
          (t.status == DownloadStatus.downloading ||
              t.status == DownloadStatus.pending),
    )) {
      return;
    }

    // Add or update task to pending
    final cancelToken = CancelToken();
    _cancelTokens[id] = cancelToken;
    _updateOrAddTask(
      DownloadTask(
        id: id,
        book: book,
        status: DownloadStatus.pending,
        needsFreshLink: presetUrl != null,
        external: presetUrl != null,
      ),
    );

    String? temporaryPath;
    // Pending MediaStore entry for this download (Android 10+ only).
    // Null = staging fallback (.part file + publish copy).
    PendingUriWriter? pendingWriter;
    try {
      // Downloads go to the app-specific external dir: no storage
      // permission is needed on any Android version.
      final finalPath =
          '${await _resolveSaveDir()}/${_buildSafeFileName(book)}';

      if (cancelToken.isCancelled) return;

      temporaryPath = '$finalPath.part';
      // Remember where the bytes live so a restart can claim the partial
      // file (the persisted task record carries this path).
      _updateTask(id, (t) => t.copyWith(partPath: temporaryPath));
      // A promoted copy: the download bodies below are closures, and a
      // captured nullable local is not promoted inside them.
      final partPath = temporaryPath;

      // Update to downloading
      _updateTask(
        id,
        // Do not reset progress: a resume keeps the bytes already on disk,
          // and zeroing the bar made it jump back to 0%.
          (t) => t.copyWith(status: DownloadStatus.downloading),
      );

      // Write to a task-specific temporary file so cancellation never leaves
      // a partial book under its final name.
      final alreadyExists = await File(finalPath).exists();
      // Pending MediaStore entry (Android 10+): only when actually
      // downloading. An already-present file needs no writer — creating
      // one would publish an empty entry and record its URI instead of
      // the real file. Any failure here keeps the staging flow
      // (pendingWriter stays null).
      if (Platform.isAndroid && !alreadyExists) {
        pendingWriter = await PendingUriWriter.resume(savePath: temporaryPath);
        if (pendingWriter != null &&
            !await MediaStoreFiles.exists(pendingWriter.uri)) {
          // The pending entry vanished (user deleted it in Files);
          // the sidecar is stale — drop it and start a fresh entry.
          await pendingWriter.discard();
          pendingWriter = null;
        }
        pendingWriter ??= await PendingUriWriter.create(
          displayName: _buildSafeFileName(book),
          mimeType: MediaStoreFiles.mimeTypeForExtension(book.extension),
          savePath: temporaryPath,
        );
      }
      if (!alreadyExists && presetUrl != null) {
        // presetUrl 路径（LAN 传书 / 外部源解析链接）：直接 stream 到本地
        // 用独立 Dio，不带 z站 cookie / auth；LAN token 走 header。
        // followRedirects 必须为 true：LibGen get.php 307 跳到 CDN 文件，
        // 不跟随会把重定向响应本身存成文件。LAN 不发重定向，不受影响；
        // 外部下载不带 presetHeaders，不存在 token 外泄问题。
        // receiveTimeout: null = 不限接收超时：大文件慢速网络不能被打断。
        final dio = createDio(receiveTimeout: null);
        // Anna's Archive / LibGen put the file's md5 on the synthesized
        // book's hash; verify it so a mirror answering the wrong file is
        // reported instead of published. z-library and LAN books carry no
        // md5-shaped hash and skip the check.
        try {
        await _downloadWithRetry(
          cancelToken: cancelToken,
          attempt: () => DownloadStallGuard().run<void>(
          parent: cancelToken,
          body: (attemptToken, onBytes) => _downloadResumable(
            dio,
            presetUrl,
            partPath,
            headers: presetHeaders,
            expectedMd5: _expectedMd5Of(book),
            onProgress: (received, total) {
              onBytes(received);
              // `total` can be 0 (empty body / CDN without length): only a
              // positive total yields a valid fraction — 0/0 would push a
              // NaN into the state and straight into the progress bar.
              if (total > 0) {
                final progress = received / total;
                _updateProgress(id, progress);
              }
            },
            cancelToken: attemptToken,
            pendingWriter: pendingWriter,
          ),
          ),
        );
        } finally {
          dio.close();
        }
      } else if (!alreadyExists) {
        // 默认路径：用户自己 z站 账号查 URL + 下载
        await _downloadWithRetry(
          cancelToken: cancelToken,
          attempt: () async {
        try {
          await DownloadStallGuard().run<void>(
            parent: cancelToken,
            body: (attemptToken, onBytes) => _api.downloadBook(
              book.id.toString(),
              book.hash ?? '',
              partPath,
              onProgress: (received, total) {
                onBytes(received);
                // Same NaN guard as the preset branch above.
                if (total > 0) {
                  final progress = received / total;
                  _updateProgress(id, progress);
                }
              },
              cancelToken: attemptToken,
              title: book.title,
              pendingWriter: pendingWriter,
            ),
          );
        } on DownloadLimitReachedException {
          rethrow;
        } on DownloadNoProgressException {
          // The stall guard already said what happened; a quota probe
          // would only add a pointless request on a dead connection.
          rethrow;
        } catch (e) {
          // Z 站额度用尽的返回形态不稳定，失败后再查一次资料兜底识别
          if (!cancelToken.isCancelled && await _isOwnQuotaExhausted()) {
            throw DownloadLimitReachedException();
          }
          rethrow;
        }
          },
        );
      }

      if (cancelToken.isCancelled) return;
      if (identical(_cancelTokens[id], cancelToken)) _cancelTokens.remove(id);

      final completedAt = DateTime.now();
      int fileSize;

      // The final location, and where the history records it.
      var recordedPath = finalPath;
      if (pendingWriter != null) {
        // Flush the writer's buffer and publish the pending entry
        // (clear IS_PENDING): the book is already in Downloads/zlibx.
        await pendingWriter.flush();
        if (!await pendingWriter.finish()) {
          // Publishing failed (e.g. the entry was removed): the book
          // never reached Downloads — fail, don't record a dead URI.
          await pendingWriter.discard();
          pendingWriter = null;
          throw StateError(
            'could not publish the download into Downloads/zlibx',
          );
        }
        recordedPath = pendingWriter.uri;
        // After flush() the buffer is empty, so bytesWritten is the
        // total committed size — the file size for the task record.
        fileSize = pendingWriter.bytesWritten;
        pendingWriter = null;
      } else {
        if (await File(temporaryPath).exists()) {
          await File(temporaryPath).rename(finalPath);
        }
        fileSize = await File(finalPath).length();

        // Publish into the public Downloads/zlibx folder (MediaStore,
        // Android 10+). On failure keep the app-specific file and
        // report success with that location — the download itself
        // still counts.
        if (Platform.isAndroid) {
          final uri = await MediaStoreFiles.publishToDownloads(
            sourcePath: finalPath,
            displayName: _buildSafeFileName(book),
            mimeType: MediaStoreFiles.mimeTypeForExtension(book.extension),
          );
          if (uri != null) {
            recordedPath = uri;
            try {
              await File(finalPath).delete();
            } catch (e) {
              AppLog.report(
                'Could not remove staged download: $e',
                tag: 'download_provider',
              );
            }
          } else {
            AppLog.report(
              'MediaStore publish failed, keeping app-specific file',
              tag: 'download_provider',
            );
          }
        }
      }

      if (_isRemoved(id)) {
        // The task was deleted while the publish tail was running: drop
        // the file we just published and leave history untouched.
        await MediaStoreFiles.delete(recordedPath);
        return;
      }

      // Save to download history (with cover and extension for persistence).
      // A MediaStore download is recorded as a content:// URI, which stops
      // opening after the app's data is cleared; remember the real path too
      // so the history loader can relink to the surviving file.
      String? downloadRealPath;
      if (Platform.isAndroid && MediaStoreFiles.isContentUri(recordedPath)) {
        downloadRealPath = await MediaStoreFiles.realPath(recordedPath);
      }
      await _storage.addToDownloadHistory(
        book.id.toString(),
        book.title,
        book.author,
        recordedPath,
        cover: book.cover,
        extension: book.extension,
        realPath: downloadRealPath,
      );
      if (_isRemoved(id)) {
        // Deleted while the history write was in flight: undo the row and
        // the file, otherwise a deleted download reappears after restart.
        await _storage.removeFromDownloadHistory(id);
        await MediaStoreFiles.delete(recordedPath);
        return;
      }
      _updateTask(
        id,
        (t) => t.copyWith(
          status: DownloadStatus.completed,
          progress: 1.0,
          filePath: recordedPath,
          downloadedAt: completedAt,
          fileSize: fileSize,
        ),
      );
      _clearProgressThrottle(id);
    } on DownloadLimitReachedException catch (e) {
      if (!cancelToken.isCancelled) {
        _updateTask(
          id,
          (t) => t.copyWith(
            status: DownloadStatus.error,
            error: e.toString(),
            quotaExceeded: true,
          ),
        );
        _clearProgressThrottle(id);
      }
    } catch (e) {
      // HTML rejection — typed by both engines (DownloadContentException
      // from ResumableDownloader, DownloadHtmlException from the vendor
      // plugin): the destination is useless, never resume it. The
      // publish failure above already discarded before throwing.
      if (e is DownloadContentException ||
          e is DownloadHtmlException ||
          e is DownloadMagicException ||
          e is DownloadChecksumException) {
        if (pendingWriter != null) {
          await pendingWriter.discard();
          pendingWriter = null;
        }
      }
      if (!cancelToken.isCancelled) {
        _updateTask(
          id,
          (t) => t.copyWith(status: DownloadStatus.error, error: e.toString()),
        );
        _clearProgressThrottle(id);
      }
    } finally {
      // Keep the partial file after a failure so the next retry resumes
      // from it instead of starting over; only an explicit user cancel
      // drops it. On success the file was already renamed away.
      if (temporaryPath != null && cancelToken.isCancelled) {
        if (pendingWriter != null) {
          await pendingWriter.discard();
          pendingWriter = null;
        } else {
          await _deletePartial(temporaryPath);
        }
      }
      if (identical(_cancelTokens[id], cancelToken)) _cancelTokens.remove(id);
    }
  }

  /// Download [url] to [savePath] through [ResumableDownloader]: resume
  /// with `Range` + `If-Range`, reject HTML answers, flag truncated
  /// streams. Redirects are followed by Dio (no auth headers travel on
  /// this path).
  Future<void> _downloadResumable(
    Dio dio,
    String url,
    String savePath, {
    Map<String, String>? headers,
    void Function(int received, int total)? onProgress,
    CancelToken? cancelToken,
    PendingDownloadWriter? pendingWriter,
    String? expectedMd5,
  }) async {
    try {
      await ResumableDownloader.download(
        dio,
        url,
        savePath,
        headers: headers,
        onProgress: onProgress,
        cancelToken: cancelToken,
        pendingWriter: pendingWriter,
        expectedMd5: expectedMd5,
      );
    } on DownloadChecksumException {
      // The mirror served a different file: the bytes are useless and a
      // retry must not resume into them.
      if (pendingWriter != null) {
        await pendingWriter.discard();
      } else {
        await _deletePartial(savePath);
      }
      rethrow;
    } on DownloadContentException {
      // Not a book: the partial (if any) is useless, never resume it.
      if (pendingWriter != null) {
        await pendingWriter.discard();
      } else {
        await _deletePartial(savePath);
      }
      rethrow;
    }
  }

  /// Delays between transient retries. Tuned so a mirror hiccup is
  /// ridden out while a genuinely broken link still fails quickly.
  static const List<Duration> _retryDelays = <Duration>[
    Duration(seconds: 2),
    Duration(seconds: 4),
    Duration(seconds: 8),
  ];

  /// Run one download attempt, retrying a transient failure with backoff.
  ///
  /// A retry keeps the partial file and the same task: both transports
  /// resume from the bytes on disk, so the second attempt only transfers
  /// what is missing. Content, format, checksum, quota and cancellation
  /// failures are terminal — [isRetryableDownloadError] decides.
  Future<void> _downloadWithRetry({
    required Future<void> Function() attempt,
    required CancelToken cancelToken,
  }) async {
    var retries = 0;
    while (true) {
      try {
        await attempt();
        return;
      } catch (error) {
        if (cancelToken.isCancelled) rethrow;
        if (retries >= _retryDelays.length ||
            !isRetryableDownloadError(error)) {
          rethrow;
        }
        final delay = _retryDelays[retries];
        retries++;
        AppLog.report(
          'download attempt failed (\${error.runtimeType}); retrying in '
          '\${delay.inSeconds}s',
          tag: 'download_provider',
        );
        await Future<void>.delayed(delay);
        if (cancelToken.isCancelled) return;
      }
    }
  }

  /// The source's md5 when the book carries one (Anna/LibGen set it on
  /// `Book.hash`); null for z-library / LAN books.
  static String? _expectedMd5Of(Book book) {
    final hash = book.hash;
    if (hash == null || !RegExp(r'^[0-9a-fA-F]{32}$').hasMatch(hash)) {
      return null;
    }
    return hash.toLowerCase();
  }

  Future<void> _deletePartial(String partPath) async {
    for (final path in [partPath, ResumableDownloader.metaPathFor(partPath)]) {
      try {
        final f = File(path);
        if (await f.exists()) await f.delete();
      } catch (error) {
        logIgnored('download_partial', error);
      }
    }
  }

  Future<bool> _isOwnQuotaExhausted() async {
    try {
      final profile = await _api.getProfile();
      return profile.success &&
          profile.data != null &&
          profile.data!.downloadsLeft != null &&
          profile.data!.downloadsLeft! <= 0;
    } catch (e) {
      AppLog.report(
        'Could not check download quota: ${e.runtimeType}',
        tag: 'download_provider',
      );
      return false;
    }
  }
  /// Delete every on-disk (and MediaStore) trace a removed task may have
  /// left behind. A failed or cancelled task never gets a filePath, so the
  /// published-file delete in `removeTask` cannot reach its `.part` bytes,
  /// the `ResumableDownloader` `.meta` or the pending-URI sidecar — they
  /// used to stay on disk until uninstall (a 200 MB interrupted download
  /// kept its bytes forever).
  @override
  Future<void> _deleteStagingTraces(DownloadTask task) async {
    final candidates = <String>{};
    final partPath = task.partPath;
    if (partPath != null && partPath.isNotEmpty) candidates.add(partPath);
    try {
      final finalPath =
          '${await _resolveSaveDir()}/${_buildSafeFileName(task.book)}';
      candidates.add('$finalPath.part');
    } catch (error) {
      logIgnored('download_staging_path', error);
    }
    for (final path in candidates) {
      final sidecar = File(PendingUriWriter.statePathFor(path));
      String? pendingUri;
      try {
        if (await sidecar.exists()) {
          final decoded = jsonDecode(await sidecar.readAsString());
          final uri = decoded is Map ? decoded['uri'] : null;
          if (uri is String && uri.isNotEmpty) pendingUri = uri;
        }
      } catch (error) {
        logIgnored('download_staging_sidecar', error);
      }
      await _deletePartial(path);
      try {
        if (await sidecar.exists()) await sidecar.delete();
      } catch (error) {
        logIgnored('download_staging_sidecar', error);
      }
      if (pendingUri != null) {
        try {
          await MediaStoreFiles.abortPendingDownload(pendingUri);
        } catch (error) {
          logIgnored('download_pending_abort', error);
        }
      }
    }
  }
}
/// True when a failed download attempt may succeed on a retry into the
/// same destination: transient transport failures that leave the partial
/// file usable. Content, format, checksum, quota and cancellation failures
/// are terminal — retrying cannot change the bytes or the user's intent.
bool isRetryableDownloadError(Object error) {
  if (error is DownloadNoProgressException) return true;
  if (error is DownloadTruncatedException) return true;
  if (error is SocketException) return true;
  if (error is HandshakeException) return true;
  if (error is DioException) {
    if (error.type == DioExceptionType.cancel) return false;
    final status = error.response?.statusCode;
    if (status != null) return status >= 500;
    switch (error.type) {
      case DioExceptionType.connectionError:
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
      case DioExceptionType.unknown:
        return true;
      case DioExceptionType.badCertificate:
      case DioExceptionType.badResponse:
      case DioExceptionType.cancel:
        return false;
    }
  }
  // The vendor plugin reports a short read as this StateError string; the
  // local transport has its own DownloadTruncatedException.
  if (error is StateError &&
      error.message.toString().startsWith('download truncated:')) {
    return true;
  }
  return false;
}
