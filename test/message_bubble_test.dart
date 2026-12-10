import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provisional_messenger/data/models.dart';
import 'package:provisional_messenger/widgets/message_bubble.dart';

void main() {
  testWidgets('any user can copy another user message', (tester) async {
    final clipboard = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          final arguments = call.arguments as Map<dynamic, dynamic>;
          clipboard.add(arguments['text'] as String);
        }
        return null;
      },
    );

    const body = 'Copy me https://example.com';
    await tester.pumpWidget(_app(_message(isMine: false, body: body)));

    await tester.tap(find.byIcon(Icons.more_horiz_rounded));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy message'));
    await tester.pumpAndSettle();

    expect(clipboard, [body]);
    expect(find.text('Message copied'), findsOneWidget);
  });

  testWidgets('message links are clickable instead of plain text', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        _message(
          isMine: false,
          body: 'Open https://example.com/docs, then www.example.org! '
              'Keep punctuation.',
        ),
      ),
    );

    final selectable = tester.widget<SelectableText>(
      find.byType(SelectableText),
    );
    final spans = <TextSpan>[];
    _collectSpans(selectable.textSpan, spans);

    final httpsLink = spans.singleWhere(
      (span) => span.text == 'https://example.com/docs',
    );
    final wwwLink = spans.singleWhere((span) => span.text == 'www.example.org');

    expect(httpsLink.recognizer, isA<TapGestureRecognizer>());
    expect(wwwLink.recognizer, isA<TapGestureRecognizer>());
    expect(httpsLink.style?.decoration, TextDecoration.underline);
    expect(wwwLink.style?.decoration, TextDecoration.underline);
    expect(spans.any((span) => span.text == ','), isTrue);
    expect(spans.any((span) => span.text == '!'), isTrue);
  });
}

Widget _app(ChatMessage message) {
  return MaterialApp(
    home: Scaffold(
        body: Center(
            child: MessageBubble(
                message: message,
                showAvatar: false,
                showReadReceipt: false,
                isPlaying: false,
                audioLoading: false,
                playbackPosition: Duration.zero))),
  );
}

ChatMessage _message({required bool isMine, required String body}) {
  return ChatMessage(
    id: 'message-1',
    conversationId: 'conversation-1',
    senderId: isMine ? 'me' : 'other-user',
    senderUsername: isMine ? 'me' : 'other',
    senderAccent: 0,
    kind: MessageKind.text,
    body: body,
    clientId: 'client-1',
    createdAt: DateTime.utc(2026, 12, 10),
    isMine: isMine,
  );
}

void _collectSpans(InlineSpan? span, List<TextSpan> output) {
  if (span == null) return;
  if (span is TextSpan) {
    output.add(span);
    for (final child in span.children ?? const <InlineSpan>[]) {
      _collectSpans(child, output);
    }
  }
}
