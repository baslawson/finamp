import 'dart:io';

import 'package:finamp/components/SettingsScreen/app_places.dart';
import 'package:finamp/components/SettingsScreen/settings_places.dart';
import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/components/HomeScreen/finamp_music_screen_header.dart';
import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/l10n/app_localizations_en.dart';
import 'package:finamp/menus/music_screen_drawer.dart';
import 'package:finamp/menus/side_menu_places.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/screens/analyzer_settings_screen.dart';
import 'package:finamp/screens/crossfade_settings_screen.dart';
import 'package:finamp/screens/mixes_settings_screen.dart';
import 'package:finamp/screens/offline_reserve_screen.dart';
import 'package:finamp/screens/server_hub_screen.dart';
import 'package:finamp/screens/settings_screen.dart';
import 'package:finamp/screens/skipped_songs_screen.dart';
import 'package:finamp/screens/songs_to_leave_out_screen.dart';
import 'package:finamp/screens/sound_profiles_screen.dart';
import 'package:finamp/services/crossfade_service.dart';
import 'package:finamp/services/device_sound_profiles.dart';
import 'package:finamp/services/dj_transition_service.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/list_duplicates.dart';
import 'package:finamp/services/listening_preferences.dart';
import 'package:finamp/services/music_player_background_task.dart';
import 'package:finamp/services/played_recently.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:finamp/services/radio_tuning.dart';
import 'package:finamp/services/rolling_reserve_service.dart';
import 'package:finamp/services/server_info_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:rxdart/rxdart.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

class _User extends Fake implements FinampUserHelper {
  @override
  final FinampUser currentUser = FinampUser(
    id: "me",
    publicAddress: "https://music.example",
    localAddress: "",
    preferLocalNetwork: false,
    isLocal: false,
    accessToken: "",
    serverId: "server",
  );
}

class _Downloads extends Fake implements DownloadsService {}

class _Queue extends Fake implements QueueService {
  @override
  BehaviorSubject<FinampQueueInfo?> getQueueStream() => BehaviorSubject();
}

class _Player extends Fake implements MusicPlayerBackgroundTask {
  @override
  Stream<bool> get playerPlaying => const Stream.empty();
}

final AppLocalizations l = AppLocalizationsEn();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  final opened = <String>[];

  setUpAll(() {
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
    // The page for songs kept ready listens for the network coming and going.
    for (final name in ["connectivity", "connectivity_status"]) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        MethodChannel("dev.fluttercommunity.plus/$name"),
        (call) async => call.method == "check" ? ["wifi"] : null,
      );
    }
    GetIt.instance.registerSingleton<FinampUserHelper>(_User());
    GetIt.instance.registerSingleton<DownloadsService>(_Downloads());
    GetIt.instance.registerSingleton<QueueService>(_Queue());
    GetIt.instance.registerSingleton<MusicPlayerBackgroundTask>(_Player());
  });
  setUp(() async {
    opened.clear();
    SharedPreferencesAsyncPlatform.instance = InMemorySharedPreferencesAsync.empty();
    directory = await Directory.systemTemp.createTemp("finamp-settings-");
    Hive.init(directory.path);
    final box = await Hive.openBox<FinampSettings>("FinampSettings");
    await box.put(
      "FinampSettings",
      FinampSettings(
        downloadLocations: [],
        downloadLocationsMap: {},
        tabSortBy: {},
        tabSortOrder: {},
        homeScreenConfiguration: const FinampHomeScreenConfiguration(actions: [], sections: []),
        gridImageSize: 130,
        homeScreenImageSize: 90,
        deviceId: "test",
      ),
    );
  });
  tearDown(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  /// Shows [screen] on a phone, tall enough for all of it unless [height] says otherwise.
  Future<void> show(WidgetTester tester, Widget screen, {double height = 6000, double textScale = 1}) async {
    tester.view.physicalSize = Size(360, height);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final container = ProviderContainer(
      overrides: [
        currentServerInfoProvider.overrideWith((ref) => const AsyncData(null)),
        packageNameProvider.overrideWith((ref) => "Finamp+"),
        isDownloadingOrSyncingPollingProvider.overrideWith((ref) => false),
      ],
    );
    addTearDown(container.dispose);
    // The app has its settings loaded before it shows a screen.
    container.listen(finampSettingsProvider, (_, _) {});
    await tester.pump();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          scaffoldMessengerKey: GlobalSnackbar.rawMaterialAppScaffoldKey,
          navigatorKey: GlobalSnackbar.rawMaterialAppNavigatorKey,
          locale: const Locale("en"),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!,
          ),
          home: screen,
          onGenerateRoute: (settings) {
            opened.add(settings.name!);
            return MaterialPageRoute<void>(
              builder: (_) => Scaffold(appBar: AppBar(title: const Text("opened"))),
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  double top(WidgetTester tester, String text) => tester.getTopLeft(find.text(text).first).dy;

  group("Settings", () {
    testWidgets("shows every group and row in order, and each row opens its page", (tester) async {
      await show(tester, const SettingsScreen());
      var above = 0.0;
      for (final group in settingsGroups(l)) {
        for (final title in [?group.title, for (final place in group.places) place.title]) {
          final here = top(tester, title);
          expect(here, greaterThan(above), reason: title);
          above = here;
        }
      }
      for (final place in settingsGroups(l).expand((group) => group.places).where((place) => place.route != null)) {
        await tester.tap(find.widgetWithText(ListTile, place.title).first);
        await tester.pumpAndSettle();
        expect(opened.removeLast(), place.route, reason: place.title);
        await tester.pageBack();
        await tester.pumpAndSettle();
      }
      expect(find.text(l.karaokeDashboard), findsNothing);
      expect(find.text(l.libraryHealth), findsNothing);
      expect(find.text(l.serverHub), findsNothing);
    });

    testWidgets("the search opens the page an option is on, and is still there on the way back", (tester) async {
      await show(tester, const SettingsScreen(), height: 700);
      await tester.enterText(find.byType(TextField), "blocked artists");
      await tester.pumpAndSettle();
      expect(find.text("Playback & transitions › Songs to leave out"), findsOneWidget);
      expect(find.text(l.settingsGroupSound), findsNothing);
      await tester.tap(find.text(l.listeningResting));
      await tester.pumpAndSettle();
      expect(opened, [SongsToLeaveOutScreen.routeName]);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text(l.listeningResting), findsOneWidget);

      await tester.tap(find.byTooltip(l.clear));
      await tester.pumpAndSettle();
      expect(find.text(l.settingsGroupSound), findsOneWidget);
      expect(find.byTooltip(l.clear), findsNothing);
    });

    testWidgets("the keyboard stays away on returning from a search result", (tester) async {
      await show(tester, const SettingsScreen(), height: 700);
      // A page that opens from a plain row, and a row that opens one itself.
      for (final (query, result) in [("blocked artists", l.listeningResting), ("libraries", l.selectMusicLibraries)]) {
        await tester.tap(find.byType(TextField));
        await tester.enterText(find.byType(TextField), query);
        await tester.pumpAndSettle();
        expect(tester.testTextInput.isVisible, isTrue);
        await tester.tap(find.text(result));
        await tester.pumpAndSettle();
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(find.text(result), findsOneWidget);
        expect(tester.testTextInput.isVisible, isFalse, reason: query);
      }
    });

    testWidgets("nor when a screen reader opens the result", (tester) async {
      final semantics = tester.ensureSemantics();
      await show(tester, const SettingsScreen(), height: 700);
      for (final (query, result) in [
        ("blocked artists", l.listeningResting),
        ("libraries", l.selectMusicLibraries),
        ("language", l.language),
      ]) {
        await tester.tap(find.byType(TextField));
        await tester.enterText(find.byType(TextField), query);
        await tester.pumpAndSettle();
        expect(tester.testTextInput.isVisible, isTrue);
        opened.clear();
        tester.semantics.tap(find.semantics.byLabel(RegExp("^${RegExp.escape(result)}")).first);
        await tester.pumpAndSettle();
        expect(opened, hasLength(1), reason: query);
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(tester.testTextInput.isVisible, isFalse, reason: query);
      }
      semantics.dispose();
    });

    testWidgets("the search says so when nothing is found, and finds features in the side menu", (tester) async {
      await show(tester, const SettingsScreen(), height: 700);
      await tester.enterText(find.byType(TextField), "zzzz");
      await tester.pumpAndSettle();
      expect(find.text('Nothing found for "zzzz"'), findsOneWidget);
      await tester.enterText(find.byType(TextField), "library health");
      await tester.pumpAndSettle();
      expect(find.text("Side menu › Library tools"), findsOneWidget);
    });

    testWidgets("a found row that does something itself still does", (tester) async {
      await show(tester, const SettingsScreen(), height: 700);
      await tester.enterText(find.byType(TextField), "music libraries");
      await tester.pumpAndSettle();
      await tester.tap(find.text(l.selectMusicLibraries));
      await tester.pumpAndSettle();
      expect(opened, ["/settings/views"]);
    });

    testWidgets("fits a small phone with large text", (tester) async {
      await show(tester, const SettingsScreen(), height: 500, textScale: 2);
      await tester.enterText(find.byType(TextField), "media notification");
      await tester.pumpAndSettle();
      expect(find.textContaining("Customization"), findsWidgets);
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets("the side menu shows its features in groups, and each opens its page", (tester) async {
    await show(tester, const Scaffold(body: MusicScreenDrawer()));
    var above = 0.0;
    for (final group in sideMenuGroups(l)) {
      for (final title in [group.title!, for (final place in group.places) place.title]) {
        final here = top(tester, title);
        expect(here, greaterThan(above), reason: title);
        above = here;
      }
    }
    for (final place in sideMenuGroups(l).expand((group) => group.places).where((place) => place.route != null)) {
      await tester.tap(find.widgetWithText(ListTile, place.title).first);
      await tester.pumpAndSettle();
      expect(opened.removeLast(), place.route, reason: place.title);
      await tester.pageBack();
      await tester.pumpAndSettle();
    }
    expect(find.text(l.settings), findsOneWidget);
    expect(find.text(l.logs), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  group("the options that moved", () {
    /// The options [settingsGroups] says are on the page with [route].
    List<String> optionsOf(String route) {
      AppPlace? found;
      void look(AppPlace place) {
        if (place.route == route) found = place;
        place.pages.forEach(look);
      }

      for (final group in settingsGroups(l)) {
        group.places.forEach(look);
      }
      return found!.options;
    }

    void expectOptions(String route) {
      for (final option in optionsOf(route)) {
        expect(find.text(option), findsWidgets, reason: option);
      }
    }

    testWidgets("repeats, versions and blocked artists are on Songs to leave out", (tester) async {
      await show(tester, const SongsToLeaveOutScreen());
      await tester.tap(find.widgetWithText(SwitchListTile, l.noRepeatsTitle));
      await tester.pumpAndSettle();
      expect(PlayedRecently.isOn, isTrue);
      expectOptions(SongsToLeaveOutScreen.routeName);
      await tester.tap(find.widgetWithText(ChoiceChip, l.oneVersionPlaylists));
      await tester.pumpAndSettle();
      expect(ListDuplicates.mode, ListDuplicatesMode.playlists);
      await tester.tap(find.widgetWithText(ChoiceChip, l.listeningBlockEverything));
      await tester.pumpAndSettle();
      expect(ListeningPreferences.everywhere, isTrue);
      await tester.tap(find.text(l.skippedSongs));
      await tester.pumpAndSettle();
      expect(opened, [SkippedSongsScreen.routeName]);
    });

    testWidgets("sound profiles have their own page", (tester) async {
      await show(tester, const SoundProfilesScreen());
      expectOptions(SoundProfilesScreen.routeName);
      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();
      expect(DeviceSoundProfiles.enabled, isTrue);
      expect(await SharedPreferencesAsync().getBool("deviceSoundEnabled"), isTrue);
    });

    testWidgets("the songs kept ready have their own page", (tester) async {
      await show(tester, const OfflineReserveScreen());
      await tester.tap(find.widgetWithText(SwitchListTile, l.listeningReserve));
      await tester.pumpAndSettle();
      expect(RollingReserveService.enabled, isTrue);
      expectOptions(OfflineReserveScreen.routeName);
      expect(await SharedPreferencesAsync().getBool("queueReserveEnabled"), isTrue);
      await tester.tap(find.widgetWithText(SwitchListTile, l.listeningReserve));
      await tester.pumpAndSettle();
      expect(RollingReserveService.enabled, isFalse);
    });

    testWidgets("harmonic mixing and learning are on Radio & mixes", (tester) async {
      await show(tester, const MixesSettingsScreen());
      await tester.tap(find.widgetWithText(SwitchListTile, l.harmonicMixingRadio));
      await tester.pumpAndSettle();
      expect(HarmonicMixing.enabled, isTrue);
      expectOptions(MixesSettingsScreen.routeName);
      await tester.tap(find.widgetWithText(SwitchListTile, l.listeningDontLearn));
      await tester.pumpAndSettle();
      expect(ListeningSession.excludeFromLearning.value, isTrue);
      ListeningSession.excludeFromLearning.value = false;
    });

    testWidgets("crossfade and DJ transitions are on Song transitions", (tester) async {
      await show(tester, const CrossfadeSettingsScreen());
      expectOptions(CrossfadeSettingsScreen.routeName);
      expect(await CrossfadeService.loadSettings(), isNotNull);
      await tester.tap(find.widgetWithText(SwitchListTile, l.djTransitions));
      await tester.pumpAndSettle();
      expect(await DjTransitionService.isEnabled(), isTrue);
    });

    testWidgets("the analyzer page leads to what it's used for", (tester) async {
      await show(tester, const AnalyzerSettingsScreen());
      expectOptions(AnalyzerSettingsScreen.routeName);
      for (final (title, route) in [
        (l.songTransitions, CrossfadeSettingsScreen.routeName),
        (l.radioAndMixes, MixesSettingsScreen.routeName),
        (l.serverHub, ServerHubScreen.routeName),
      ]) {
        await tester.tap(find.text(title));
        await tester.pumpAndSettle();
        expect(opened.removeLast(), route);
        await tester.pageBack();
        await tester.pumpAndSettle();
      }
    });
  });
}
