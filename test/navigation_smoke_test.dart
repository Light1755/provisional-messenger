import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'package:provisional_messenger/data/models.dart';
import 'package:provisional_messenger/screens/main_shell.dart';
import 'package:provisional_messenger/state/app_state.dart';

class _TestAppState extends AppState {
  _TestAppState({
    required super.client,
    required super.prefs,
    required super.themeMode,
  });

  @override
  Profile? get me => Profile(
        id: 'test-user',
        username: 'testuser',
        accent: 0,
        createdAt: DateTime.utc(2026, 1, 1),
      );

  @override
  List<ConversationSummary> get conversations => const [];

  @override
  int get unreadTotal => 0;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('main navigation opens chats, discover, and profile tabs',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final client = SupabaseClient('https://example.supabase.co', 'anon');
    final themeMode = ValueNotifier(ThemeMode.system);
    final app = _TestAppState(
      client: client,
      prefs: prefs,
      themeMode: themeMode,
    );

    addTearDown(() async {
      app.dispose();
      themeMode.dispose();
      unawaited(client.dispose());
    });

    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: app,
        child: const MaterialApp(home: MainShell()),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Private conversations, on a timer.'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('nav-discover')));
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      find.text('Find someone by username. Matches start with what you type.'),
      findsOneWidget,
    );

    final profileNav = find.byKey(const ValueKey('nav-profile'));
    await tester.tap(profileNav);
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.widget<Semantics>(profileNav).properties.selected, isTrue);
    expect(find.text('@testuser'), findsOneWidget);

    final profileList = find.byKey(const ValueKey('profile-list'));
    expect(profileList.hitTestable(), findsOneWidget);
    await tester.drag(profileList, const Offset(0, -450));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Appearance'), findsOneWidget);
    expect(find.text('Notifications'), findsNWidgets(2));

    await tester.tap(find.byKey(const ValueKey('nav-chats')));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Private conversations, on a timer.'), findsOneWidget);
  });
}
