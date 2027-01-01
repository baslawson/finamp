// The pages with the alarms, over a stand-in for what Android keeps.
import 'dart:convert';

import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/screens/alarm_screen.dart';
import 'package:finamp/services/alarm_service.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_tabler_icons/flutter_tabler_icons.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import 'player_harness.dart';

const _music = (source: AlarmSource.favorites, playlistId: null, playlistName: null, aiPrompt: '', fadeMinutes: 5);

/// Keeps the alarms like MusicAlarm.kt does.
class _Phone {
  List<Alarm> alarms = [];
  Map<Object?, Object?> options = {'snoozeMinutes': 10, 'volume': 50};
  Map<int, DateTime> snoozes = {};
  final next = DateTime.now().add(const Duration(hours: 7, seconds: 30));

  Map<String, Object?> get state => {
    'alarms': jsonEncode(alarms),
    ...options.cast<String, Object?>(),
    'next': {
      for (final alarm in alarms)
        alarm.id: alarm.enabled ? next.add(Duration(days: alarm.skipDay == 0 ? 0 : 1)).millisecondsSinceEpoch : null,
    },
    'skipped': {for (final alarm in alarms) alarm.id: alarm.skipDay == 0 ? null : next.millisecondsSinceEpoch},
    'snoozes': {for (final MapEntry(:key, :value) in snoozes.entries) key: value.millisecondsSinceEpoch},
  };

  Future<Object?> call(MethodCall call) async {
    switch (call.method) {
      case 'save':
        final arguments = call.arguments as Map;
        var alarm = jsonDecode(arguments['alarm'] as String) as Map<String, dynamic>;
        final index = alarms.indexWhere((old) => old.id == alarm['id']);
        if (index < 0) {
          alarm = {...alarm, 'id': alarms.length + 1};
          alarms.add(Alarm.fromJson(alarm));
        } else {
          expect(arguments['wasEnabled'], alarms[index].enabled);
          alarms[index] = Alarm.fromJson(alarm);
        }
      case 'delete':
        alarms.removeWhere((alarm) => alarm.id == call.arguments);
      case 'saveOptions':
        (call.arguments as Map).forEach((key, value) => options[key] = value ?? options[key]);
      case 'cancelSnooze':
        snoozes.remove(call.arguments);
      case 'canUseFullScreenIntent':
        return true;
    }
    return state;
  }
}

class _Server extends Fake implements JellyfinApiHelper {
  List<BaseItemDto>? playlists;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      Future<List<BaseItemDto>?>.sync(() => playlists ?? (throw Exception('no connection')));
}

class _Downloads extends Fake implements DownloadsService {
  List<String> playlists = [];
  @override
  dynamic noSuchMethod(Invocation invocation) => Future.value([
    for (final name in playlists)
      DownloadStub.fromItem(
        type: DownloadItemType.collection,
        item: BaseItemDto(id: BaseItemId(name), name: name, type: 'Playlist'),
      ),
  ]);
}

void main() {
  late _Phone phone;
  final server = _Server(), downloads = _Downloads();

  setUpAll(() async {
    await setUpEverything();
    GetIt.instance
      ..registerSingleton<JellyfinApiHelper>(server)
      ..registerSingleton<DownloadsService>(downloads);
  });
  tearDownAll(() => folder.delete(recursive: true));
  setUp(() {
    phone = _Phone();
    server.playlists = null;
    downloads.playlists = [];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('com.unicornsonlsd.finamp/alarm'), (call) => phone(call));
    messenger.setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/permissions/methods'),
      (call) async => call.method == 'checkPermissionStatus' ? 1 : {17: 1},
    );
  });

  Future<void> show(WidgetTester tester) async {
    tester.view
      ..physicalSize = const Size(1000, 2600)
      ..devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: GlobalSnackbar.rawMaterialAppNavigatorKey,
        scaffoldMessengerKey: GlobalSnackbar.rawMaterialAppScaffoldKey,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: const [Locale('en')],
        home: const AlarmScreen(),
      ),
    );
    await tester.pumpAndSettle();
    // Left by a message.
    addTearDown(() => tester.pumpAndSettle(const Duration(seconds: 10)));
  }

  testWidgets('shows every alarm, and turns one off', (tester) async {
    phone.alarms = [
      const Alarm(id: 1, enabled: true, hour: 6, minute: 30, days: 31, music: _music),
      const Alarm(id: 2, hour: 9, days: 96, music: _music),
      const Alarm(id: 3, hour: 10, days: 5, music: _music),
    ];
    await show(tester);
    expect(find.text('6:30 AM'), findsOneWidget);
    expect(find.text('Weekdays · Your favorites, shuffled'), findsOneWidget);
    expect(find.text('Weekend · Your favorites, shuffled'), findsOneWidget);
    expect(find.text('Mon, Wed · Your favorites, shuffled'), findsOneWidget);
    expect(find.text('Rings in 7 h 0 min'), findsOneWidget);
    expect(find.text('Off'), findsNWidgets(2));
    await tester.tap(find.byType(Switch).first);
    await tester.pumpAndSettle();
    expect(phone.alarms.map((alarm) => alarm.enabled), [false, false, false]);
    expect(find.text('Off'), findsNWidgets(3));
  });

  testWidgets('the alarm from before keeps what it plays', (tester) async {
    phone.alarms = [const Alarm(id: 1, enabled: true)];
    await show(tester);
    expect(find.text('Once · Your favorites, shuffled'), findsOneWidget);
    await tester.tap(find.text('7:00 AM'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Your whole library, shuffled'));
    await tester.pumpAndSettle();
    expect(phone.alarms.single.music?.source, AlarmSource.shuffleAll);
    expect(phone.alarms.single.enabled, isTrue);
  });

  testWidgets('adds one, and deletes it again', (tester) async {
    await show(tester);
    expect(find.text('No alarms yet.'), findsOneWidget);
    await tester.tap(find.text('Add alarm'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    final added = phone.alarms.single;
    expect((added.id, added.enabled, added.hour, added.days), (1, true, 7, 0));
    await tester.tap(find.text('Sat'));
    await tester.pumpAndSettle();
    expect(phone.alarms.single.days, 32);
    await tester.tap(find.byIcon(TablerIcons.trash));
    await tester.pumpAndSettle();
    expect(phone.alarms, isEmpty);
    expect(find.text('No alarms yet.'), findsOneWidget);
  });

  testWidgets('skips the next one, until the days change', (tester) async {
    phone.alarms = [const Alarm(id: 1, enabled: true, days: 127, music: _music)];
    await show(tester);
    await tester.tap(find.text('7:00 AM'));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining(RegExp('^Skip ')));
    await tester.pumpAndSettle();
    final day = phone.next;
    expect(phone.alarms.single.skipDay, day.year * 10000 + day.month * 100 + day.day);
    expect(find.textContaining(RegExp('^Skips ')), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(phone.alarms.single.skipDay, 0);
    await tester.tap(find.textContaining(RegExp('^Skip ')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Mon'));
    await tester.pumpAndSettle();
    expect((phone.alarms.single.skipDay, phone.alarms.single.days), (0, 126));
  });

  testWidgets('without a connection the downloaded playlists can be picked', (tester) async {
    phone.alarms = [const Alarm(id: 1, enabled: true, music: _music)];
    await show(tester);
    await tester.tap(find.text('7:00 AM'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('A playlist'));
    await tester.pumpAndSettle();
    expect(find.text("Couldn't connect, and no playlists are downloaded."), findsOneWidget);
    expect(phone.alarms.single.music!.source, AlarmSource.favorites);
    downloads.playlists = ['Waking', 'Early'];
    for (final offline in [false, true]) {
      FinampSetters.setIsOffline(offline);
      await tester.tap(find.text('A playlist'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(offline ? 'Waking' : 'Early').last);
      await tester.pumpAndSettle();
      expect(phone.alarms.single.music!.playlistName, offline ? 'Waking' : 'Early');
      if (!offline) {
        await tester.tap(find.text('Your favorites, shuffled'));
        await tester.pumpAndSettle();
      }
    }
    FinampSetters.setIsOffline(false);
  });

  testWidgets('what is typed for an AI mix is saved, also when the page closes at once', (tester) async {
    phone.alarms = [
      const Alarm(
        id: 1,
        enabled: true,
        music: (source: AlarmSource.aiDj, playlistId: null, playlistName: null, aiPrompt: 'old', fadeMinutes: 5),
      ),
    ];
    await show(tester);
    await tester.tap(find.text('7:00 AM'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'sunny');
    await tester.pump(const Duration(seconds: 1));
    expect(phone.alarms.single.music!.aiPrompt, 'sunny');
    await tester.tap(find.text('Mon'));
    await tester.pumpAndSettle();
    expect((phone.alarms.single.music!.aiPrompt, phone.alarms.single.days), ('sunny', 1));
    await tester.enterText(find.byType(TextField), 'rainy');
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(phone.alarms.single.music!.aiPrompt, 'rainy');
  });

  testWidgets('snooze length, volume and a snoozed alarm', (tester) async {
    phone.snoozes = {1: DateTime(2027, 1, 1, 7, 10), 2: DateTime(2027, 1, 1, 7, 15)};
    await show(tester);
    expect(find.text('Snoozed until 7:15 AM'), findsOneWidget);
    await tester.tap(find.text('Cancel').first);
    await tester.pumpAndSettle();
    expect(phone.snoozes.keys, [2]);
    expect(find.text('Cancel'), findsOneWidget);
    await tester.tap(find.text('20 min'));
    await tester.pumpAndSettle();
    expect(phone.options['snoozeMinutes'], 20);
    await tester.drag(find.byType(Slider), const Offset(1000, 0));
    await tester.pumpAndSettle();
    expect(phone.options['volume'], 100);
    expect(find.text('Wake up at 100% volume'), findsOneWidget);
  });

  testWidgets("an alarm that rang meanwhile isn't switched on again", (tester) async {
    phone.alarms = [const Alarm(id: 1, enabled: true, music: _music)];
    await show(tester);
    await tester.tap(find.text('7:00 AM'));
    await tester.pumpAndSettle();
    phone.alarms = [const Alarm(id: 1, music: _music)];
    await tester.tap(find.text('Your whole library, shuffled'));
    await tester.pumpAndSettle();
    expect((phone.alarms.single.enabled, phone.alarms.single.music!.source), (false, AlarmSource.shuffleAll));
    expect(find.text('Off'), findsOneWidget);
    // For a backup that's read by an older version.
    expect((await AlarmService.musicOf(null)).source, AlarmSource.shuffleAll);
    // Two changes at once both count.
    await Future.wait([
      for (final day in [1, 2]) AlarmService.change(1, (alarm) => alarm.copyWith(days: alarm.days ^ day)),
    ]);
    expect(phone.alarms.single.days, 3);
  });

  testWidgets('a server without playlists is not a lost connection', (tester) async {
    phone.alarms = [const Alarm(id: 1, enabled: true, music: _music)];
    server.playlists = [];
    await show(tester);
    await tester.tap(find.text('7:00 AM'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('A playlist'));
    await tester.pumpAndSettle();
    expect(find.text('You have no playlists yet.'), findsOneWidget);
  });
}
