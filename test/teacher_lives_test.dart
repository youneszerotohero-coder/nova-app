import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nova_mobile/core/state/app_state.dart';
import 'package:nova_mobile/core/theme/nova_theme.dart';
import 'package:nova_mobile/data/account_store.dart';
import 'package:nova_mobile/data/catalog_store.dart';
import 'package:nova_mobile/data/commerce_store.dart';
import 'package:nova_mobile/data/learning_store.dart';
import 'package:nova_mobile/data/session_store.dart';
import 'package:nova_mobile/features/teacher/teacher_lives_screen.dart';

import 'fixtures/fake_api.dart';

/// D-228 (owner, 2026-11-30): the Teacher space of the app lists the Teacher's open studios and opens one in the
/// browser, where the studio's camera and microphone run.
void main() {
  Future<void> pump(WidgetTester tester, FakeBackend backend, {Future<void> Function(Uri url)? open}) async {
    final api = fakeApi(backend);
    final AppState state = AppState.seeded(
      session: SessionStore(api),
      catalog: CatalogStore(api),
      learning: LearningStore(api),
      commerce: CommerceStore(api),
      account: AccountStore(api),
      lang: NovaLang.en,
    );
    AppState.instance = state;
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(AppScope(state: state, child: MaterialApp(theme: NovaTheme.light, home: TeacherLivesScreen(openStudio: open))));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pumpAndSettle();
  }

  testWidgets('lists the open studios and opens one in the browser', (tester) async {
    final List<Uri> opened = <Uri>[];
    await pump(
      tester,
      FakeBackend(<String, FakeResponse>{
        'GET /teacher/lives': const FakeResponse(200, <String, Object?>{
          'home_studio_enabled': true,
          'opens_minutes_before': 60,
          'data': <Object?>[
            <String, Object?>{
              'id': 143, 'title': 'Philosophy 02', 'status': 'scheduled', 'scheduled_at': '2026-12-01T17:30:00Z',
              'expected_duration_minutes': 60,
              'courses': <Object?>[<String, Object?>{'id': 8, 'title': 'Philosophy 3AS'}],
            },
          ],
        }),
      }),
      open: (Uri url) async => opened.add(url),
    );

    expect(find.text('Philosophy 02'), findsOneWidget);
    expect(find.text('Philosophy 3AS'), findsOneWidget);
    await tester.tap(find.text('Open the studio'));
    await tester.pumpAndSettle();
    expect(opened.single.path, '/live/143');
    expect(opened.single.hasQuery, isFalse);
  });

  testWidgets('says when the home studio is off or when no Live opens soon', (tester) async {
    await pump(tester, FakeBackend(<String, FakeResponse>{
      'GET /teacher/lives': const FakeResponse(200, <String, Object?>{'home_studio_enabled': false, 'opens_minutes_before': 60, 'data': <Object?>[]}),
    }));
    expect(find.textContaining('home studio is not enabled'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await pump(tester, FakeBackend(<String, FakeResponse>{
      'GET /teacher/lives': const FakeResponse(200, <String, Object?>{'home_studio_enabled': true, 'opens_minutes_before': 60, 'data': <Object?>[]}),
    }));
    expect(find.text('No Live opens in the coming hour.'), findsOneWidget);
  });
}
