import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/home_feed_cache.dart';
import 'booklists_provider.dart';
import 'books_provider.dart';
import 'home_feed_provider.dart';

/// Invalidate every provider that caches account-scoped data.
///
/// This used to be a six-line `ref.invalidate(...)` block hand-copied
/// into logout / switchAccount / domain-switch — and the copies had
/// already drifted: none of them cleared the per-book favorites family
/// or the download-history cover map, so after switching accounts the
/// detail page showed the previous account's cached hearts and covers.
/// Keep the list here so it can never drift again.
void invalidateAccountScopedProviders(Ref ref) {
  unawaited(HomeFeedCache.clear());
  ref.invalidate(homeFeedProvider);
  ref.invalidate(bookDetailsProvider);
  ref.invalidate(mostPopularBooksProvider);
  ref.invalidate(recentBooksProvider);
  ref.invalidate(downloadedBooksProvider);
  ref.invalidate(savedBooksProvider);
  // The booklists screen's own-lists tab is account-scoped too (the same
  // URL serves another account's lists after a switch, and the controller
  // does not watch authProvider): without this, switching accounts leaves
  // the previous account's lists on screen until a manual refresh.
  // Invalidating the autoDispose controller reloads it under the new
  // account (its build() kicks off loadFirst).
  ref.invalidate(booklistsControllerProvider);
  // Family providers must be invalidated as a whole (no member arg):
  // each cached (bookId -> bool / cover) entry belongs to the old
  // account's storage.
  ref.invalidate(isBookFavoritedProvider);
  ref.invalidate(historyCoverProvider);
  // Search state is account- and line-scoped: the query results (and the
  // selected source's external results) still belong to the account that
  // ran the search, and the server answers differ per line. Keeping them
  // showed the previous account's hits after a switch.
  ref.invalidate(searchProvider);
  ref.invalidate(externalSearchProvider);
}
