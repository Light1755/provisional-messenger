import 'package:flutter_test/flutter_test.dart';
import 'package:provisional_messenger/services/notification_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('NotificationService', () {
    test('quiet hours support daytime and overnight ranges', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final service = NotificationService(prefs: prefs);
      await service.setQuietHoursEnabled(true);
      await service.setQuietHours(startMinutes: 22 * 60, endMinutes: 7 * 60);

      expect(service.isQuietNow(DateTime(2026, 1, 1, 23)), isTrue);
      expect(service.isQuietNow(DateTime(2026, 1, 1, 3)), isTrue);
      expect(service.isQuietNow(DateTime(2026, 1, 1, 12)), isFalse);

      await service.setQuietHours(startMinutes: 9 * 60, endMinutes: 17 * 60);
      expect(service.isQuietNow(DateTime(2026, 1, 1, 10)), isTrue);
      expect(service.isQuietNow(DateTime(2026, 1, 1, 18)), isFalse);
    });

    test('message notification uses username and message or attachment label',
        () {
      expect(
        NotificationService.messageNotificationBody(
          username: 'alice',
          kind: 'text',
          message: 'hello there',
          attachmentMime: null,
        ),
        'alice "hello there"',
      );
      expect(
        NotificationService.messageNotificationBody(
          username: 'alice',
          kind: 'file',
          message: null,
          attachmentMime: 'image/jpeg',
        ),
        'alice "send a photo"',
      );
      expect(
        NotificationService.messageNotificationBody(
          username: 'alice',
          kind: 'file',
          message: null,
          attachmentMime: 'application/pdf',
        ),
        'alice "send a file"',
      );
    });

    test('per-chat mute persists', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final service = NotificationService(prefs: prefs);
      await service.init();

      await service.setConversationMuted('chat-1', true);
      expect(service.isMuted('chat-1'), isTrue);
      expect(service.mutedConversations, contains('chat-1'));

      await service.setConversationMuted('chat-1', false);
      expect(service.isMuted('chat-1'), isFalse);
    });
  });
}
