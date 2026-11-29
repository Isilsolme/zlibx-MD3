import 'dart:async';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:olib_api_plugin/olib_api_plugin.dart';
import 'package:zlibx/utils/diagnostics.dart';
import '../services/auth_storage.dart';
import '../services/challenge_html_cache.dart';
import '../services/cookie_import.dart';
import '../services/hive_service.dart';
import 'cache_invalidation.dart';
import 'domain_provider.dart';
import 'zlibrary_provider.dart';

class AuthState {
  final User? user;
  final bool isLoading;
  final String? error;

  /// True when auth init couldn't reach the current line (cf_blocked / network error).
  /// User is treated as logged in via cached credentials, but UI should suggest switching.
  final bool lineUnavailable;

  AuthState({
    this.user,
    this.isLoading = false,
    this.error,
    this.lineUnavailable = false,
  });

  bool get isAuthenticated => user != null;

  AuthState copyWith({
    User? user,
    bool? isLoading,
    String? error,
    bool? lineUnavailable,
    // copyWith cannot express "set error to null" (copyWith(user: x) must
    // keep a previous failure visible), so the start of a new login needs
    // an explicit flag — otherwise the previous attempt's message hung on
    // the new form.
    bool clearError = false,
  }) {
    return AuthState(
      user: user ?? this.user,
      isLoading: isLoading ?? this.isLoading,
      error: clearError ? null : (error ?? this.error),
      lineUnavailable: lineUnavailable ?? this.lineUnavailable,
    );
  }
}

/// Auth state notifier
class AuthNotifier extends Notifier<AuthState> {
  late final ZLibraryApi _api;
  final AuthStorage _storage = AuthStorage();

  /// Request generation counter. Every async flow captures the epoch
  /// before its first await and re-checks it before writing state:
  /// without this, a slow-boot `_init` can "resurrect" a user who
  /// logged out while it was in flight (and a stale login result can
  /// overwrite a fresh one the same way).
  int _epoch = 0;
  bool _isCurrent(int epoch) => epoch == _epoch;

  /// Completes when the [_init] started by the current build() settles
  /// (success, auth failure, or line error — every path). Splash awaits
  /// this instead of polling `isLoading` every 500ms with a 10s cap,
  /// which misrouted logged-in users on slow lines to the login page.
  /// A fresh completer per build(): invalidate() re-runs build() on the
  /// same notifier instance, so the old (already completed) one must
  /// not be reused. [_init] captures its own completer, so a stale
  /// _init superseded by logout/login can never settle the new one.
  Completer<void> _readyCompleter = Completer<void>();
  Future<void> get ready => _readyCompleter.future;

  @override
  AuthState build() {
    _api = ref.read(zlibraryApiProvider);
    _readyCompleter = Completer<void>();
    _init();
    return AuthState(isLoading: true);
  }

  Future<void> _init() async {
    // No `state = state.copyWith(isLoading: true)` here: build() already
    // returns AuthState(isLoading: true) as the initial state, and reading
    // state inside build() would throw (not yet initialized).
    final epoch = _epoch;
    final completer = _readyCompleter;
    try {
      final credentials = await _storage.getCredentials();
      if (!_isCurrent(epoch)) return;
      final userId = credentials['userId'];
      final userKey = credentials['userKey'];

      if (userId == null || userKey == null) {
        state = AuthState();
        return;
      }

      // Build a fallback User from cached fields so we can stay logged in
      // even when the current line is unreachable.
      User cachedUser() => User(
        id: userId,
        email: credentials['email'] ?? '',
        name: credentials['name'] ?? 'User',
        remixUserkey: userKey,
      );

      // A custom (non built-in) line persisted from a previous run must
      // never receive the stored session automatically at boot.
      final savedDomain =
          (HiveService.settingsBox.get('domain') as String?) ?? defaultDomain;
      if (!DomainNotifier.isBuiltInDomain(savedDomain)) {
        state = AuthState(user: cachedUser(), lineUnavailable: true);
        return;
      }

      try {
        // Use loginWithToken — it sets remix_userid/remix_userkey cookies on
        // Dio and hits /eapi/user/profile directly, so it works even on a
        // fresh boot when the api's internal _loggedIn flag is still false.
        final response = await _api.loginWithToken(userId, userKey);
        if (!_isCurrent(epoch)) return;

        if (response.success && response.data != null) {
          state = AuthState(user: response.data);
        } else if (response.error == 'cf_blocked' ||
            _isTransientError(response.error)) {
          // Line is unreachable — keep credentials, suggest switching.
          state = AuthState(user: cachedUser(), lineUnavailable: true);
        } else if (response.authRejected) {
          // The server proved this pair is rejected — drop THAT account's
          // creds, and make sure the plugin instance no longer holds the
          // rejected pair. The other saved accounts keep their sessions.
          _api.clearSession();
          await _storage.clearAccount(userId);
          if (!_isCurrent(epoch)) return;
          state = AuthState();
        } else {
          // Not a rejection we can prove (a 5xx, an unparsable answer):
          // keep the pair and treat the line as unavailable. Deleting on
          // anything but a proven rejection is what made one bad network
          // moment log the user out.
          state = AuthState(user: cachedUser(), lineUnavailable: true);
        }
      } catch (e) {
        if (!_isCurrent(epoch)) return;
        // Network exception — assume line issue, keep using cached creds.
        state = AuthState(user: cachedUser(), lineUnavailable: true);
      }
    } catch (e) {
      if (!_isCurrent(epoch)) return;
      state = AuthState(error: e.toString());
    } finally {
      // Every path settles `ready`, including early returns above
      // (finally runs on return too) and the epoch guard: a stale _init
      // completes only the completer it captured, never the current one.
      if (!completer.isCompleted) completer.complete();
    }
  }

  /// Heuristic: treat connection/timeout errors as transient line problems,
  /// not auth failures. We don't want to wipe credentials over a network blip.
  bool _isTransientError(String? error) {
    if (error == null) return false;
    final e = error.toLowerCase();
    return e.contains('line_error') ||
        e.contains('timeout') ||
        e.contains('socket') ||
        e.contains('connection') ||
        e.contains('network') ||
        e.contains('handshake') ||
        e.contains('unreachable') ||
        e.contains('failed host lookup') ||
        e.contains('request failed');
  }

  Future<bool> login(String email, String password) async {
    ChallengeHtmlCache.clear();
    // A new login invalidates any in-flight init/previous flow: from here
    // on only this flow may write auth state.
    final epoch = ++_epoch;
    // Drop any session still held from a previous account BEFORE trying:
    // otherwise the plugin's rpc-login fallback could mistake the old
    // in-memory pair for a successful login and "log in" the wrong user.
    _api.clearSession();
    state = state.copyWith(isLoading: true, clearError: true);

    try {
      final response = await _api.login(email, password);
      if (!_isCurrent(epoch)) return false;

      if (response.success && response.data != null) {
        final user = response.data!;

        await _storage.saveCredentials(
          userId: user.id,
          userKey: user.remixUserkey,
          email: user.email,
          name: user.name,
        );
        if (!_isCurrent(epoch)) return false;

        state = AuthState(user: user);
        return true;
      } else {
        state = AuthState(error: response.error ?? 'Login failed');
        return false;
      }
    } catch (e) {
      if (!_isCurrent(epoch)) return false;
      state = AuthState(error: e.toString());
      return false;
    }
  }

  Future<bool> loginWithToken(String userId, String userKey) async {
    ChallengeHtmlCache.clear();
    final epoch = ++_epoch;
    _api.clearSession();
    state = state.copyWith(isLoading: true, clearError: true);

    try {
      final response = await _api.loginWithToken(userId, userKey);
      if (!_isCurrent(epoch)) return false;

      if (response.success && response.data != null) {
        state = AuthState(user: response.data);
        return true;
      } else {
        state = AuthState(error: response.error ?? 'Token login failed');
        return false;
      }
    } catch (e) {
      if (!_isCurrent(epoch)) return false;
      state = AuthState(error: e.toString());
      return false;
    }
  }

  /// Log in with a Cookie the user pasted on the login page: an account
  /// whose email/password login is refused by the site can often still
  /// call the API with its browser session.
  ///
  /// Throws [CookieImportException] when the pasted text has no usable
  /// pair. Otherwise the pair is validated exactly like a token login
  /// ([loginWithToken] hits the live profile) and, on success, saved the
  /// normal way — encrypted store + saved-accounts list, no password
  /// anywhere.
  Future<bool> loginWithCookie(String rawCookie) async {
    final parsed = parseImportedCookie(rawCookie);
    final ok = await loginWithToken(parsed.userId, parsed.userKey);
    if (!ok) return false;
    final user = state.user;
    if (user == null) return false;
    await _storage.saveCredentials(
      userId: user.id,
      userKey: user.remixUserkey,
      email: user.email,
      name: user.name,
    );
    invalidateAccountScopedProviders(ref);
    return true;
  }

  Future<void> logout() async {
    // Only this account leaves the device; the other saved accounts keep
    // their session keys.
    final accountId = state.user?.id.toString();
    // Kill every in-flight auth flow first: a slow _init/profile fetch
    // must not resurrect the user right after logout.
    _epoch++;
    ChallengeHtmlCache.clear();
    // The plugin holds the session pair in memory and appends it to every
    // request's Cookie header. Without this the app is "logged out" in the
    // UI but keeps sending the logged-out account's remix_* cookies on
    // every search/detail call until the process restarts.
    _api.clearSession();
    await _storage.clearAccount(accountId);
    // Session cookies installed for the online reader live in the WebView
    // cookie store; clear them too so logout really logs out everywhere.
    try {
      await CookieManager.instance().deleteAllCookies();
    } catch (error) {
      logIgnored('auth_provider', error);
      // WebView never initialized — nothing to clear.
    }
    try {
      await WebStorageManager.instance().deleteAllData();
    } catch (error) { logIgnored('auth_provider', error); }
    try {
      await InAppWebViewController.clearAllCache();
    } catch (error) { logIgnored('auth_provider', error); }
    state = AuthState();
    // Same account-scoped caches as an account switch: a later login
    // as a different account must not see the old account's data.
    invalidateAccountScopedProviders(ref);
  }

  /// Mark the current line unavailable without sending any credentials:
  /// used after switching to a custom domain, where the stored session
  /// must not be auto-sent until the user explicitly logs in again.
  void flagLineUnavailable() {
    state = state.copyWith(lineUnavailable: true);
  }

  Future<void> refreshProfile() async {
    if (!state.isAuthenticated) return;
    final epoch = _epoch;

    try {
      final response = await _api.getProfile();
      if (!_isCurrent(epoch)) return;
      if (response.success && response.data != null) {
        state = AuthState(user: response.data);
      }
    } catch (e) {
      // Keep existing state on error
    }
  }

  /// Re-verify the current line/credentials. Used after the user switches
  /// network line to refresh the lineUnavailable flag and pick up real profile.
  Future<void> reverify() async {
    final epoch = _epoch;
    final credentials = await _storage.getCredentials();
    if (!_isCurrent(epoch)) return;
    final userId = credentials['userId'];
    final userKey = credentials['userKey'];
    if (userId == null || userKey == null) return;

    try {
      final response = await _api.loginWithToken(userId, userKey);
      if (!_isCurrent(epoch)) return;
      if (response.success && response.data != null) {
        state = AuthState(user: response.data);
      } else if (response.authRejected) {
        // A proven rejection mid-session: that account leaves the device.
        _api.clearSession();
        await _storage.clearAccount(userId);
        if (!_isCurrent(epoch)) return;
        state = AuthState();
      } else {
        // Wall/timeout/5xx — keep current user, mark the line unavailable.
        state = state.copyWith(lineUnavailable: true);
      }
    } catch (error) {
      if (!_isCurrent(epoch)) return;
      logIgnored('auth_provider', error);
      state = state.copyWith(lineUnavailable: true);
    }
  }

  Future<List<Map<dynamic, dynamic>>> getSavedAccounts() async {
    return await _storage.getStoredAccounts();
  }

  Future<bool> switchAccount(Map<String, dynamic> account) async {
    final userId = account['userId']?.toString();
    final userKey = account['userKey']?.toString();
    final email = account['email']?.toString();

    if (userId != null && userKey != null) {
      final success = await loginWithToken(userId, userKey);
      if (success) {
        await _storage.saveCredentials(
          userId: userId,
          userKey: userKey,
          email: state.user?.email ?? email,
          name: state.user?.name ?? account['name']?.toString(),
        );
        // Bust caches for anything that depends on the account, like
        // the line change does (see domain_provider): otherwise the
        // library keeps showing the previous account's books until a
        // manual refresh.
        invalidateAccountScopedProviders(ref);
      }
      return success;
    }
    // No session keys and no stored password (passwords are never persisted):
    // this account cannot be switched to without logging in again.
    return false;
  }

  Future<void> removeAccount(String userId) async {
    await _storage.removeAccount(userId);
  }
}

/// Auth state provider
final authProvider =
    NotifierProvider<AuthNotifier, AuthState>(AuthNotifier.new);
