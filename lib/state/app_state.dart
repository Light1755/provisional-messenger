import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../data/api.dart';
import '../data/models.dart';
import '../core/env.dart';
import '../services/notification_service.dart';

enum AppStatus { starting, needsProfile, ready, error }

/// Holds the session, profile, chat list, theme, and live subscriptions.
class AppState extends ChangeNotifier with WidgetsBindingObserver {
  AppState({
    required this.client,
    required this.prefs,
    required this.themeMode,
  }) : api = Api(client), notifications = NotificationService(prefs: prefs) {
    WidgetsBinding.instance.addObserver(this);
  }

  static const _themeKey = 'theme_mode';

  final SupabaseClient client;
  final SharedPreferences prefs;
  final ValueNotifier<ThemeMode> themeMode;
  final Api api;
  final NotificationService notifications;

  AppStatus _status = AppStatus.starting;
  Profile? _me;
  String? _errorMessage;
  List<ConversationSummary> _conversations = const [];
  bool _loadingConversations = false;
  String? _conversationsError;
  bool _initializing = false;
  bool _disposed = false;
  bool _sessionUnusable = false;

  Timer? _pollTimer;
  Timer? _presenceTimer;
  Timer? _refreshDebounce;
  RealtimeChannel? _inboxChannel;
  int _conversationRequest = 0;

  /// Best-effort presence reported by open conversation screens, keyed by the
  /// partner's user id. It is display data only and never affects the profile.
  final Map<String, PartnerPresence> _presenceById = {};

  AppStatus get status => _status;
  Profile? get me => _me;
  String? get errorMessage => _errorMessage;
  List<ConversationSummary> get conversations =>
      List.unmodifiable(_conversations);
  bool get loadingConversations => _loadingConversations;
  String? get conversationsError => _conversationsError;
  bool get isReady => _status == AppStatus.ready && _me != null;

  /// True only after an authenticated request failed in a way that suggests the
  /// anonymous session itself cannot be refreshed.
  bool get sessionUnusable => _sessionUnusable;

  int get unreadTotal => _conversations.fold<int>(
        0,
        (sum, c) => sum + (c.isExpired ? 0 : c.unreadCount),
      );

  ConversationSummary? conversationById(String id) {
    for (final conversation in _conversations) {
      if (conversation.id == id) return conversation;
    }
    return null;
  }

  PartnerPresence? presenceFor(String userId) => _presenceById[userId];

  /// Records a partner's presence so chat tiles can show an online dot.
  void setPartnerPresence(PartnerPresence? presence) {
    if (_disposed || presence == null) return;
    final previous = _presenceById[presence.userId];
    if (previous != null &&
        previous.isOnline == presence.isOnline &&
        previous.lastSeen == presence.lastSeen) {
      return;
    }
    _presenceById[presence.userId] = presence;
    _safeNotify();
  }

  Future<void> initialize() async {
    if (_disposed || _initializing) return;
    if (_status == AppStatus.ready && _me != null) {
      await refreshConversations(silent: true);
      return;
    }

    _initializing = true;
    _status = AppStatus.starting;
    _errorMessage = null;
    _sessionUnusable = false;
    _safeNotify();

    try {
      if (client.auth.currentSession == null) {
        await client.auth.signInAnonymously();
      } else {
        // A saved session can point at an auth user that no longer exists.
        // Only a definite session failure causes renewal. A timeout or other
        // network error must not throw away access to an existing profile.
        try {
          await client.auth.getUser();
        } catch (e) {
          if (_isSessionAuthFailure(e)) await _renewSession();
        }
      }
      if (_disposed) return;

      Profile? profile;
      try {
        profile = await api.getMyProfile();
      } on ApiException catch (e) {
        if (!Api.isDefiniteSessionError(e)) rethrow;
        _sessionUnusable = true;
        try {
          if (e.code == 'orphan_session') {
            await _renewSession();
          } else {
            await client.auth.refreshSession();
          }
        } catch (_) {
          // The next call reports the real error.
        }
        if (_disposed) return;
        try {
          profile = await api.getMyProfile();
          _sessionUnusable = false;
        } catch (retryError) {
          if (retryError is! ApiException ||
              !Api.isDefiniteSessionError(retryError)) {
            _sessionUnusable = false;
          }
          rethrow;
        }
      }

      if (_disposed) return;
      _me = profile;
      if (profile == null) {
        _teardownLive();
        _status = AppStatus.needsProfile;
      } else {
        _status = AppStatus.ready;
        _startLive();
      }
    } catch (e) {
      _errorMessage = _messageFor(e);
      _status = AppStatus.error;
    } finally {
      _initializing = false;
      _safeNotify();
    }
  }

  Future<Profile> createProfile(String username) async {
    Profile profile;
    try {
      profile = await api.createProfile(username);
    } on ApiException catch (e) {
      final raw = e.raw?.toLowerCase() ?? '';
      if (e.code == 'orphan_session' || raw.contains('profiles_id_fkey')) {
        // The profile insert failed its auth.users foreign key, so this
        // onboarding session has no recoverable profile. Replace only this
        // confirmed orphaned identity; never do this for a transient refresh.
        if (!await _replaceOrphanedSession()) rethrow;
        if (_disposed) throw StateError('AppState disposed');
        profile = await api.createProfile(username);
      } else if (raw.contains('profile_exists') || raw.contains('username_taken')) {
        // The insert can commit even when its response is lost. If the retry is
        // told the profile already exists, adopt it instead of leaving onboarding
        // stuck on an error until an app restart. If another session owns the
        // username, getMyProfile() is null and the username_taken error stands.
        final existing = await api.getMyProfile();
        if (_disposed) throw StateError('AppState disposed');
        if (existing == null) rethrow;
        profile = existing;
      } else {
        rethrow;
      }
    }
    if (_disposed) throw StateError('AppState disposed');
    _me = profile;
    _status = AppStatus.ready;
    _errorMessage = null;
    _startLive();
    _safeNotify();
    return profile;
  }

  Future<List<SearchResult>> searchUsers(String query) =>
      api.searchProfiles(query);

  Future<String> startConversation(
    String otherUserId, {
    int expirySeconds = Env.defaultExpirySeconds,
  }) async {
    final id = await api.startConversation(
      otherUserId,
      expirySeconds: expirySeconds,
    );
    unawaited(refreshConversations(silent: true));
    return id;
  }

  Future<void> refreshConversations({bool silent = false}) async {
    if (_me == null || _disposed) return;
    final request = ++_conversationRequest;

    if (!silent) {
      _loadingConversations = true;
      _conversationsError = null;
      _safeNotify();
    }

    try {
      final list = await api.listConversations();
      _applyConversationList(list, request);
    } on ApiException catch (e) {
      if (_disposed || request != _conversationRequest) return;
      if (!Api.isDefiniteSessionError(e)) {
        _conversationsError = e.message;
      } else {
        // A session can expire while the app is open. Try one clean renewal;
        // if that fails, show the recovery action instead of "Offline" forever.
        final renewed = await _renewSession();
        if (_disposed || request != _conversationRequest) return;
        if (renewed) {
          try {
            _applyConversationList(await api.listConversations(), request);
            return;
          } on ApiException catch (retryError) {
            if (_disposed || request != _conversationRequest) return;
            _conversationsError = retryError.message;
          }
        }
        _sessionUnusable = true;
        _status = AppStatus.error;
        _errorMessage = 'This session is no longer valid. Tap Retry to '
            'reconnect. Your old profile cannot be recovered.';
      }
    } catch (e) {
      if (_disposed || request != _conversationRequest) return;
      _conversationsError = 'Could not refresh your conversations.';
    } finally {
      if (!_disposed && request == _conversationRequest) {
        _loadingConversations = false;
        _safeNotify();
      }
    }
  }

  void _applyConversationList(
    List<ConversationSummary> list,
    int request,
  ) {
    if (_disposed || request != _conversationRequest) return;
    _conversations = list.where((c) => !c.isExpired).toList()
      ..sort((a, b) => b.sortTime.compareTo(a.sortTime));
    _conversationsError = null;
  }

  Future<DateTime> changeExpiry(
    String conversationId,
    int expirySeconds,
  ) async {
    final expiresAt = await api.setConversationExpiry(
      conversationId,
      expirySeconds,
    );
    applyExpiry(conversationId, expiresAt, expirySeconds);
    return expiresAt;
  }

  void applyExpiry(String conversationId, DateTime expiresAt, int seconds) {
    final index = _conversations.indexWhere((c) => c.id == conversationId);
    if (index < 0) return;
    _conversations[index] = _conversations[index].copyWith(
      expiresAt: expiresAt,
      expirySeconds: seconds,
    );
    _safeNotify();
  }

  Future<void> burnConversation(String conversationId) async {
    await api.burnConversation(conversationId);
    removeConversation(conversationId);
  }

  void removeConversation(String conversationId) {
    _conversations = _conversations
        .where((c) => c.id != conversationId)
        .toList(growable: false);
    _safeNotify();
  }

  /// Marks a conversation read on the server before clearing the local badge.
  /// Returns false when the receipt failed so the chat can retry it later.
  Future<bool> markRead(String conversationId) async {
    try {
      await api.markConversationRead(conversationId);
    } catch (_) {
      return false;
    }
    if (_disposed) return false;
    final index = _conversations.indexWhere((c) => c.id == conversationId);
    if (index >= 0 && _conversations[index].unreadCount != 0) {
      _conversations[index] = _conversations[index].copyWith(unreadCount: 0);
      _safeNotify();
    }
    return true;
  }

  Future<void> burnProfile() async {
    if (_me == null) return;
    await api.burnProfile();

    _me = null;
    _conversations = const [];
    _presenceById.clear();
    _teardownLive();
    _status = AppStatus.starting;
    _errorMessage = null;
    _safeNotify();

    try {
      await client.auth.signOut();
    } catch (_) {
      // The local session is removed before the network call.
    }

    try {
      await client.auth.signInAnonymously();
      _status = AppStatus.needsProfile;
      _errorMessage = null;
    } catch (e) {
      _status = AppStatus.error;
      _errorMessage =
          'Your profile and conversations were burned, but a new anonymous '
          'session could not be created. ${_messageFor(e)}';
    }
    _safeNotify();
  }

  /// Replaces an anonymous session only after create_profile has proved
  /// that its auth.users row is missing. This is safe in onboarding because
  /// no profile exists to preserve for that orphaned user id.
  Future<bool> _replaceOrphanedSession() async {
    if (_disposed) return false;
    try {
      await client.auth.signOut();
      if (_disposed) return false;
      await client.auth.signInAnonymously();
      return client.auth.currentSession != null;
    } catch (_) {
      return false;
    }
  }

  /// Refreshes the persisted session without discarding it.
  ///
  /// A transient failure, an expired access token, or a temporary network
  /// problem must never sign out or replace the anonymous auth user: doing so
  /// orphans the existing profile and its username. `burnProfile` is the only
  /// user action that intentionally removes the session.
  Future<bool> _renewSession() async {
    if (_disposed) return false;
    try {
      final refreshed = await client.auth.refreshSession();
      if (refreshed.session != null) return true;
    } catch (_) {
      // Do not clear persisted credentials. Return whether a usable session
      // is already present; the caller can surface a retryable error instead.
    }
    return client.auth.currentSession != null;
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    themeMode.value = mode;
    unawaited(prefs.setString(_themeKey, mode.name));
  }

  void _startLive() {
    if (_disposed || _me == null) return;
    unawaited(notifications.init());
    _initInbox();
    _pollTimer ??= Timer.periodic(const Duration(seconds: 20), (_) {
      if (!_disposed) refreshConversations(silent: true);
    });
    _startPresence();
    unawaited(refreshConversations());
  }

  /// Presence is best-effort: failures are ignored and never alter the session
  /// or the profile, which stay owned by initialize/createProfile/burnProfile.
  void _startPresence() {
    if (_disposed || _me == null) return;
    unawaited(_touchPresence());
    _presenceTimer ??= Timer.periodic(const Duration(seconds: 20), (_) {
      unawaited(_touchPresence());
    });
  }

  /// Clears local state after the inactivity job has released this profile.
  /// The anonymous auth session can remain valid so the user may claim a new
  /// username on the same device.
  void _handleProfileExpired() {
    if (_disposed || _me == null) return;
    _me = null;
    _conversationRequest++;
    _conversations = const [];
    _loadingConversations = false;
    _conversationsError = null;
    _presenceById.clear();
    _teardownLive();
    _status = AppStatus.needsProfile;
    _errorMessage = null;
    _sessionUnusable = false;
    _safeNotify();
  }

  Future<void> _touchPresence() async {
    if (_disposed || _me == null) return;
    try {
      await api.touchPresence();
    } on ApiException catch (e) {
      if (e.code == 'profile_not_found') {
        _handleProfileExpired();
      }
    } catch (_) {
      // Keep the last known profile and session untouched on network failures.
    }
  }

  void _teardownLive() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _presenceTimer?.cancel();
    _presenceTimer = null;
    _refreshDebounce?.cancel();
    _refreshDebounce = null;
    final channel = _inboxChannel;
    _inboxChannel = null;
    if (channel != null) unawaited(channel.unsubscribe());
  }

  void _initInbox() {
    final me = _me;
    if (_disposed || me == null) return;
    final previous = _inboxChannel;
    _inboxChannel = null;
    if (previous != null) unawaited(previous.unsubscribe());

    final channel = client.channel('inbox:${me.id}');
    channel.onPostgresChanges(
      event: PostgresChangeEvent.insert,
      schema: 'public',
      table: 'messages',
      callback: (payload) {
        _scheduleRefresh();
        _notifyIncomingMessage(payload.newRecord);
      },
    );
    channel.onPostgresChanges(
      event: PostgresChangeEvent.update,
      schema: 'public',
      table: 'conversations',
      callback: (_) => _scheduleRefresh(),
    );
    channel.onPostgresChanges(
      event: PostgresChangeEvent.delete,
      schema: 'public',
      table: 'conversations',
      callback: (_) => _scheduleRefresh(),
    );
    // The DELETE row fails RLS once its members are cascaded away, so a
    // short-lived tombstone carries the member ids for a reliable refresh.
    channel.onPostgresChanges(
      event: PostgresChangeEvent.insert,
      schema: 'public',
      table: 'conversation_deletions',
      callback: (payload) {
        final ids = payload.newRecord['member_ids'];
        if (ids is List && ids.contains(me.id)) _scheduleRefresh();
      },
    );
    channel.onPostgresChanges(
      event: PostgresChangeEvent.update,
      schema: 'public',
      table: 'conversation_members',
      callback: (payload) {
        _scheduleRefresh();
        _notifyReadReceipt(payload.newRecord);
      },
    );
    channel.subscribe();
    _inboxChannel = channel;
  }

  void _notifyIncomingMessage(Map<String, dynamic> record) {
    final me = _me;
    final conversationId = record['conversation_id']?.toString();
    final senderId = record['sender_id']?.toString();
    if (me == null || conversationId == null || senderId == null || senderId == me.id) return;
    unawaited(notifications.notify(
      kind: NotificationKind.message,
      conversationId: conversationId,
      title: 'New message',
      body: 'Private one-to-one chat',
    ));
  }

  void _notifyReadReceipt(Map<String, dynamic> record) {
    final me = _me;
    final conversationId = record['conversation_id']?.toString();
    final userId = record['user_id']?.toString();
    final lastReadAt = record['last_read_at'];
    if (me == null || conversationId == null || userId == null) return;
    if (userId == me.id || lastReadAt == null) return;
    unawaited(notifications.notify(
      kind: NotificationKind.readReceipt,
      conversationId: conversationId,
      title: 'Read receipt',
      body: 'Your message was read',
    ));
  }

  void _scheduleRefresh([Duration delay = const Duration(milliseconds: 450)]) {
    if (_disposed) return;
    _refreshDebounce?.cancel();
    _refreshDebounce = Timer(delay, () {
      if (!_disposed) refreshConversations(silent: true);
    });
  }

  /// Re-check the profile on resume because the server releases profiles
  /// after 48 hours without presence. A suspended app may not run its periodic
  /// heartbeat, so it must not keep showing a profile the server has removed.
  Future<void> _resumeFromBackground() async {
    if (_disposed || !isReady) return;

    try {
      final profile = await api.getMyProfile();
      if (_disposed) return;
      if (profile == null) {
        _handleProfileExpired();
        return;
      }
      _me = profile;
    } on ApiException catch (e) {
      if (_disposed) return;
      if (Api.isDefiniteSessionError(e)) {
        _status = AppStatus.error;
        _errorMessage = _messageFor(e);
        _sessionUnusable = true;
        _safeNotify();
        await initialize();
        return;
      }
      // A transient network failure must not discard the local profile.
    } catch (_) {
      // Profile validation is best-effort while the network is unavailable.
    }

    if (_disposed || !isReady) return;
    await _touchPresence();
    await refreshConversations(silent: true);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && isReady) {
      unawaited(_resumeFromBackground());
    }
  }

  /// True for definite auth failures. Network exceptions have no status and
  /// must leave a valid local session alone.
  bool _isSessionAuthFailure(Object e) {
    if (e is AuthRetryableFetchException) return false;
    if (e is! AuthException) return false;
    final status = e.statusCode;
    if (status == '401' || status == '403' || status == '404') return true;
    final lower = e.message.toLowerCase();
    return lower.contains('user not found') ||
        lower.contains('user_not_found') ||
        lower.contains('session not found') ||
        lower.contains('auth session missing');
  }

  String _messageFor(Object error) {
    if (error is ApiException) return error.message;
    if (error is AuthException) return error.message;
    return 'Something went wrong. Check your connection and try again.';
  }

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _presenceTimer?.cancel();
    _presenceTimer = null;
    _teardownLive();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
}
