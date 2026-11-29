part of 'download_provider.dart';

/// Startup history load: reads persisted completed downloads and turns
/// each entry into a task.
mixin _DownloadHistoryMixin on _DownloadPathsMixin {
  /// Load completed downloads from storage on app startup
  Future<void> _loadDownloadHistory() async {
    try {
      final history = await _storage.getDownloadHistory();
      // Entries are independent, so they load in parallel; Future.wait
      // keeps the result order, so the task order matches the old
      // serial loop exactly.
      // Bounded batches: every entry costs a MediaStore platform-channel
      // call, and an unbounded fan-out over a long history floods the
      // channel and the IO worker at startup. Order is preserved.
      const batchSize = 8;
      final entries = history.entries.toList();
      final tasks = <DownloadTask?>[];
      for (var i = 0; i < entries.length; i += batchSize) {
        final batch = entries.skip(i).take(batchSize);
        tasks.addAll(
          await Future.wait(
            batch.map(
              (entry) => _taskFromHistoryEntry(
                entry.key,
                entry.value as Map<String, dynamic>,
              ),
            ),
          ),
        );
      }
      final loadedTasks = [for (final task in tasks) if (task != null) task];

      // Merge by id instead of overwriting: the user may already have
      // started a new download while this async history load was in
      // flight — `state = loadedTasks` would erase it and its progress
      // bar would silently disappear (the download keeps running but
      // _updateTask can no longer find the row).
      if (loadedTasks.isNotEmpty) {
        final loadedIds = loadedTasks.map((t) => t.id).toSet();
        state = [
          ...state.where((t) => !loadedIds.contains(t.id)),
          ...loadedTasks,
        ];
      }
    } catch (e) {
      // History failure should not break new downloads.
      AppLog.report(
        'Could not load download history: ${e.runtimeType}',
        tag: 'download_provider',
      );
    }
  }

  /// Builds one history task from its stored entry, or null when the
  /// entry has no file path. Kept separate so [_loadDownloadHistory]
  /// can load entries in parallel with [Future.wait]; within one entry
  /// the order is unchanged (existence is checked before measuring the
  /// file, and the length is only measured for a non-content URI that
  /// exists).
  Future<DownloadTask?> _taskFromHistoryEntry(
    String bookId,
    Map<String, dynamic> data,
  ) async {
    final filePath = data['filePath'] as String?;
    if (filePath == null) return null;

    // Create a minimal Book object from stored data
    final book = Book(
      id: int.tryParse(bookId) ?? 0,
      title: data['title'] as String? ?? 'Unknown',
      author: data['author'] as String?,
      cover: data['cover'] as String?,
      extension: data['extension'] as String?,
    );

    var resolvedPath = filePath;
    var fileExists = await MediaStoreFiles.exists(filePath);
    if (!fileExists) {
      // Orphaned MediaStore row: clearing the app's data disowns the row,
      // so the stored content:// URI no longer opens although the file is
      // still in Download/zlibx/. Relink by real path instead of dropping
      // the record: the path recorded at publish time first, then the
      // filename rebuilt under Download/zlibx/. Clearing data never changes
      // the app UID, so the file itself still opens.
      final candidates = orphanRelinkCandidates(
        storedRealPath: data['realPath'] as String?,
        externalRoot: await _externalStorageRoot(),
        displayName: _buildSafeFileName(book),
      );
      for (final candidate in candidates) {
        if (await File(candidate).exists()) {
          resolvedPath = candidate;
          fileExists = true;
          break;
        }
      }
      if (fileExists) {
        // Persist the recovery so the next load reads the real path
        // directly instead of relinking again. Best-effort: a storage
        // failure must not un-complete the task in memory.
        try {
          await _storage.updateDownloadHistoryLocation(
            bookId,
            resolvedPath,
            realPath: resolvedPath,
          );
        } on Object catch (error) {
          logIgnored('download_relink_persist', error);
        }
      }
    }

    final file = File(resolvedPath);
    return DownloadTask(
      id: bookId,
      book: book,
      progress: 1.0,
      status: fileExists ? DownloadStatus.completed : DownloadStatus.error,
      filePath: resolvedPath,
      error: fileExists ? null : 'File not found',
      downloadedAt: DateTime.tryParse(data['downloadTime']?.toString() ?? ''),
      // MediaStore content URIs have no local File to measure,
      // so the size stays unknown for history-loaded entries.
      fileSize: fileExists && !MediaStoreFiles.isContentUri(resolvedPath)
          ? await file.length()
          : null,
      missingFile: !fileExists,
    );
  }

  /// External storage root (`/storage/emulated/<user>`) used to rebuild a
  /// Download/zlibx path; null when the platform has no external dir.
  Future<String?> _externalStorageRoot() async {
    if (!Platform.isAndroid) return null;
    try {
      final dir = await getExternalStorageDirectory();
      if (dir == null) return null;
      const marker = '/Android/data/';
      final i = dir.path.indexOf(marker);
      return i > 0 ? dir.path.substring(0, i) : null;
    } catch (error) {
      logIgnored('download_external_root', error);
      return null;
    }
  }
}

/// Candidate real paths for a history record whose stored location no
/// longer opens. The path recorded at publish time wins; the filename
/// rebuilt under Download/zlibx/ is the fallback for records written
/// before this fix.
List<String> orphanRelinkCandidates({
  String? storedRealPath,
  String? externalRoot,
  required String displayName,
}) {
  final candidates = <String>[];
  if (storedRealPath != null && storedRealPath.isNotEmpty) {
    candidates.add(storedRealPath);
  }
  if (externalRoot != null && externalRoot.isNotEmpty) {
    candidates.add('$externalRoot/Download/zlibx/$displayName');
  }
  return candidates;
}
