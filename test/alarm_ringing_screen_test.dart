// The page of an alarm goes when it's dealt with elsewhere or the next one rings, and only that page.
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/screens/alarm_ringing_screen.dart';
import 'package:finamp/services/alarm_service.dart';
import 'package:finamp/services/current_track_metadata_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'player_harness.dart';

void main() {
  setUpAll(setUpEverything);
  tearDownAll(() => folder.delete(recursive: true));

  testWidgets('the next alarm replaces the page, whatever lies over it', (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('com.unicornsonlsd.finamp/alarm'),
      (call) async {
        return call.method == 'load' ? {'snoozeMinutes': 15} : null;
      },
    );
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [currentTrackProvider.overrideWith((ref) => const Stream.empty())],
        child: MaterialApp(
          navigatorKey: navigator,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: const [Locale('en')],
          routes: {AlarmRingingScreen.routeName: (_) => const AlarmRingingScreen()},
          home: const Text('home'),
        ),
      ),
    );
    navigator.currentState!.pushNamed(AlarmRingingScreen.routeName);
    await tester.pumpAndSettle();
    expect(find.text('Snooze 15 min'), findsOneWidget);
    navigator.currentState!.push(MaterialPageRoute<void>(builder: (_) => const Text('over it')));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      final ringing = AlarmService.ring(navigator.currentState!, id: 1, at: 7);
      await AlarmService.stop();
      await ringing;
      // Android opens the app twice for the same alarm.
      await AlarmService.ring(navigator.currentState!, id: 1, at: 7);
    });
    await tester.pumpAndSettle();
    expect(find.byType(AlarmRingingScreen), findsOneWidget);
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(find.text('over it'), findsOneWidget);
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(find.text('home'), findsOneWidget, reason: 'the page of the first alarm is gone');
  });
}
