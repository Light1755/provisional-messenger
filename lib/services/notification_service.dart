import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum NotificationKind { message, typing, readReceipt }

/// Local notifications plus persistent per-chat and quiet-hours settings.
///
/// Chats remain private one-to-one conversations. No mentions or group
/// notifications exist. Message notifications show `username "message"`, or
/// `username "send a photo"` / `username "send a file"`; message bodies are
/// never written to logs.
class NotificationService {
  NotificationService({required SharedPreferences prefs}) : _prefs = prefs;

  static const notificationsEnabledKey = 'notifications_enabled';
  static const notifyNewMessagesKey = 'notify_new_messages';
  static const notifyTypingKey = 'notify_typing';
  static const notifyReadReceiptsKey = 'notify_read_receipts';
  static const quietHoursEnabledKey = 'quiet_hours_enabled';
  static const quietStartMinutesKey = 'quiet_start_minutes';
  static const quietEndMinutesKey = 'quiet_end_minutes';
  static const mutedConversationsKey = 'muted_conversations';

  static const _channelId = 'private_chats';
  static const _channelName = 'Private chats';
  static const _channelDescription =
      'New messages and receipts in private chats';

  final SharedPreferences _prefs;
  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  bool _ready = false;
  final Set<String> _muted = <String>{};

  static String messageNotificationBody({
    required String username,
    required String kind,
    required String? message,
    required String? attachmentMime,
  }) {
    final sender = username.trim().isEmpty ? 'unknown' : username.trim();
    if (kind != 'text') {
      final isPhoto = kind == 'file' &&
          (attachmentMime?.toLowerCase().startsWith('image/') ?? false);
      return '$sender "${isPhoto ? 'send a photo' : 'send a file'}"';
    }
    return '$sender "${message?.trim() ?? ''}"';
  }

  bool get notificationsEnabled =>
      _prefs.getBool(notificationsEnabledKey) ?? true;
  bool get notifyNewMessages => _prefs.getBool(notifyNewMessagesKey) ?? true;
  bool get notifyTyping => _prefs.getBool(notifyTypingKey) ?? false;
  bool get notifyReadReceipts => _prefs.getBool(notifyReadReceiptsKey) ?? false;
  bool get quietHoursEnabled => _prefs.getBool(quietHoursEnabledKey) ?? false;
  int get quietStartMinutes => _prefs.getInt(quietStartMinutesKey) ?? 22 * 60;
  int get quietEndMinutes => _prefs.getInt(quietEndMinutesKey) ?? 7 * 60;
  Set<String> get mutedConversations => Set.unmodifiable(_muted);

  bool isMuted(String conversationId) => _muted.contains(conversationId);

  Future<void> init() async {
    if (_ready) return;
    _muted.addAll(_prefs.getStringList(mutedConversationsKey) ?? const []);
    try {
      const android = AndroidInitializationSettings('@mipmap/ic_launcher');
      const darwin = DarwinInitializationSettings(
        requestAlertPermission: false,
        requestBadgePermission: false,
        requestSoundPermission: false,
      );
      await _plugin.initialize(
        settings: const InitializationSettings(
          android: android,
          iOS: darwin,
          macOS: darwin,
          web: WebInitializationSettings(),
        ),
      );
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
        await _plugin
            .resolvePlatformSpecificImplementation<
                AndroidFlutterLocalNotificationsPlugin>()
            ?.createNotificationChannel(
              const AndroidNotificationChannel(
                _channelId,
                _channelName,
                description: _channelDescription,
                importance: Importance.high,
              ),
            );
      }
      _ready = true;
      // Android 13+ denies notifications until POST_NOTIFICATIONS is granted.
      // Ask once during app startup instead of leaving the system permission off.
      unawaited(requestPermission());
    } catch (_) {
      // Notifications are best-effort; chat still works.
    }
  }

  Future<bool> requestPermission() async {
    try {
      final status = await Permission.notification.request();
      if (status.isGranted) return true;
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
        return await _plugin
                .resolvePlatformSpecificImplementation<
                    AndroidFlutterLocalNotificationsPlugin>()
                ?.requestNotificationsPermission() ??
            false;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  bool isQuietNow(DateTime now) {
    if (!quietHoursEnabled) return false;
    final start = quietStartMinutes;
    final end = quietEndMinutes;
    if (start == end) return false;
    final minutes = now.hour * 60 + now.minute;
    if (start < end) return minutes >= start && minutes < end;
    return minutes >= start || minutes < end;
  }

  Future<void> setNotificationsEnabled(bool value) =>
      _setBool(notificationsEnabledKey, value);
  Future<void> setNotifyNewMessages(bool value) =>
      _setBool(notifyNewMessagesKey, value);
  Future<void> setNotifyTyping(bool value) => _setBool(notifyTypingKey, value);
  Future<void> setNotifyReadReceipts(bool value) =>
      _setBool(notifyReadReceiptsKey, value);
  Future<void> setQuietHoursEnabled(bool value) =>
      _setBool(quietHoursEnabledKey, value);

  Future<void> setQuietHours(
      {int startMinutes = 22 * 60, int endMinutes = 7 * 60}) async {
    await _prefs.setInt(quietStartMinutesKey, startMinutes.clamp(0, 1439));
    await _prefs.setInt(quietEndMinutesKey, endMinutes.clamp(0, 1439));
  }

  Future<void> setQuietStartMinutes(int minutes) =>
      _prefs.setInt(quietStartMinutesKey, minutes.clamp(0, 1439));
  Future<void> setQuietEndMinutes(int minutes) =>
      _prefs.setInt(quietEndMinutesKey, minutes.clamp(0, 1439));

  Future<void> setConversationMuted(String conversationId, bool muted) async {
    if (muted) {
      _muted.add(conversationId);
    } else {
      _muted.remove(conversationId);
    }
    await _prefs.setStringList(mutedConversationsKey, _muted.toList()..sort());
  }

  Future<void> notify({
    required NotificationKind kind,
    required String conversationId,
    required String title,
    required String body,
  }) async {
    if (!notificationsEnabled ||
        isMuted(conversationId) ||
        isQuietNow(DateTime.now())) {
      return;
    }
    if (kind == NotificationKind.message && !notifyNewMessages) {
      return;
    }
    if (kind == NotificationKind.typing && !notifyTyping) {
      return;
    }
    if (kind == NotificationKind.readReceipt && !notifyReadReceipts) {
      return;
    }
    if (!_ready) {
      await init();
    }

    final channelId = switch (kind) {
      NotificationKind.message => _channelId,
      NotificationKind.typing => _channelId,
      NotificationKind.readReceipt => _channelId,
    };

    try {
      await _plugin.show(
        id: _idFor(conversationId, kind),
        title: title,
        body: body,
        notificationDetails: NotificationDetails(
          android: AndroidNotificationDetails(
            channelId,
            _channelName,
            channelDescription: _channelDescription,
            importance: Importance.high,
            priority: Priority.high,
            category: AndroidNotificationCategory.message,
          ),
          iOS: const DarwinNotificationDetails(),
          macOS: const DarwinNotificationDetails(),
          web: const WebNotificationDetails(),
        ),
        payload: conversationId,
      );
    } catch (_) {
      // Notifications must not break messaging.
    }
  }

  Future<void> _setBool(String key, bool value) async {
    await _prefs.setBool(key, value);
  }

  int _idFor(String conversationId, NotificationKind kind) {
    final base = conversationId.hashCode & 0x3fffffff;
    return switch (kind) {
      NotificationKind.message => base + 1,
      NotificationKind.typing => base + 2,
      NotificationKind.readReceipt => base + 3,
    };
  }
}
