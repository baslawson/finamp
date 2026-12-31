// The sort and sleep timer menus: what they keep in the settings.
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:finamp/components/MusicScreen/sort_and_filter_row.dart';
import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/menus/sleep_timer_menu.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/music_player_background_task.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:rxdart/rxdart.dart';

class _Player extends Fake implements MusicPlayerBackgroundTask {
  @override
  final mediaItem = BehaviorSubject<MediaItem?>.seeded(null);
  @override
  final playbackState = BehaviorSubject.seeded(PlaybackState());
  @override
  final fadeState = BehaviorSubject.seeded(FadeState(fadeVolume: 1));
  @override
  double get speed => 1;
  SleepTimer? started;
  @override
  void startSleepTimer(SleepTimer newSleepTimer) => started = newSleepTimer;
}

/// Its position isn't followed until a song is known, by a timer that would outlive the test.
class _Silent extends BaseAudioHandler {
  @override
  // ignore: overridden_fields
  final mediaItem = BehaviorSubject<MediaItem?>();
}

class _Queue extends Fake implements QueueService {
  @override
  BehaviorSubject<FinampQueueInfo?> getQueueStream() => BehaviorSubject();
}

void main() {
  late ProviderContainer providers;
  const inAlbum = ContentType.inPlaylistOrAlbum;

  setUpAll(() async {
    final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('com.ryanheise.audio_service.client.methods'),
      (call) async => <String, Object?>{},
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => Directory.systemTemp.path,
    );
    await AudioService.init(builder: _Silent.new); // the menu follows its position
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
  });

  setUp(() async {
    final box = await Hive.openBox<FinampSettings>('FinampSettings', bytes: Uint8List(0));
    await box.put(
      'FinampSettings',
      FinampSettings(
        downloadLocations: [],
        downloadLocationsMap: {},
        tabSortBy: {inAlbum: SortBy.random, ContentType.albums: SortBy.playCount},
        tabSortOrder: {inAlbum: SortOrder.descending, ContentType.albums: SortOrder.descending},
        homeScreenConfiguration: const FinampHomeScreenConfiguration(actions: [], sections: []),
        gridImageSize: 130,
        homeScreenImageSize: 90,
        deviceId: 'test',
      ),
    );
    providers = ProviderContainer();
    providers.listen(finampSettingsProvider, (_, _) {});
    await providers.read(finampSettingsProvider.future);
    GetIt.instance.registerSingleton<ProviderContainer>(providers);
  });

  tearDown(() async {
    providers.dispose();
    await GetIt.instance.reset();
    await Hive.close();
  });

  (SortBy?, SortOrder?) saved(ContentType type) =>
      (FinampSettingsHelper.finampSettings.tabSortBy[type], FinampSettingsHelper.finampSettings.tabSortOrder[type]);

  Future<void> show(WidgetTester tester, Widget child) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: providers,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: child),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openSortMenu(WidgetTester tester, SortAndFilterController controller) async {
    await show(
      tester,
      Builder(
        builder: (context) => TextButton(
          onPressed: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => Scaffold(
                body: SortAndFilterMenu(
                  childBuilder: (_, slivers) => CustomScrollView(slivers: slivers),
                  tabType: inAlbum,
                  controller: controller,
                  removeOnly: false,
                  allowFilters: null,
                ),
              ),
            ),
          ),
          child: const Text('open'),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  Future<void> close(WidgetTester tester) async {
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();
  }

  testWidgets('cancelling changes in the sort menu keeps the sorting as saved', (tester) async {
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));
    final controller = SortAndFilterController.trackSettings(inAlbum);
    await openSortMenu(tester, controller);
    expect(find.text(l10n.applyChangesOnClose), findsNothing);
    await tester.tap(find.text(ItemFilter(type: ItemFilterType.isFavorite).getName(l10n)));
    await tester.pumpAndSettle();
    expect(find.text(l10n.applyChangesOnClose), findsOneWidget);
    await tester.tap(find.text(l10n.cancelChanges));
    await tester.pumpAndSettle();
    expect(find.text(l10n.applyChangesOnClose), findsNothing);
    await close(tester);
    expect(saved(inAlbum), (SortBy.random, SortOrder.descending));
    expect(controller.resolveConfig().filters, isEmpty);
  });

  testWidgets('a change in the sort menu is kept once it closes', (tester) async {
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));
    final controller = SortAndFilterController.trackSettings(inAlbum);
    await openSortMenu(tester, controller);
    await tester.tap(find.text(ItemFilter(type: ItemFilterType.isFavorite).getName(l10n)));
    await tester.pumpAndSettle();
    await close(tester);
    expect(controller.resolveConfig().filters, {ItemFilter(type: ItemFilterType.isFavorite)});
    expect(saved(inAlbum), (SortBy.random, SortOrder.descending));
  });

  test("a genre filter leaves the saved sorting alone, and isn't lost", () async {
    final controller = SortAndFilterController.trackSettings(inAlbum);
    final genre = BaseItemDto(id: const BaseItemId('g'), name: 'Jazz', type: 'MusicGenre');
    controller.updateGenreFilter(genre);
    expect(saved(inAlbum), (SortBy.random, SortOrder.descending));
    expect(controller.resolveConfig().filters.single.type, ItemFilterType.genreFilter);
    expect(controller.resolveConfig().sortBy, SortBy.random);
    controller.updateGenreFilter(null);
    expect(controller.resolveConfig().filters, isEmpty);
    expect(saved(inAlbum), (SortBy.random, SortOrder.descending));
  });

  testWidgets('turning the order around offline keeps a sorting that only works online', (tester) async {
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));
    FinampSetters.setIsOffline(true);
    FinampSetters.setOnlyShowFavorites(true);
    final controller = SortAndFilterController.trackSettings(ContentType.albums);
    await show(tester, SortAndFilterRow(contentType: ContentType.albums, controller: controller));
    await tester.longPress(find.text(SortBy.sortName.toLocalisedString(l10n)));
    await tester.pumpAndSettle();
    expect(saved(ContentType.albums), (SortBy.playCount, SortOrder.ascending));
    await tester.tap(find.byType(ActiveFilterChip));
    await tester.pumpAndSettle();
    expect(FinampSettingsHelper.finampSettings.onlyShowFavorites, isFalse);
    expect(saved(ContentType.albums), (SortBy.playCount, SortOrder.ascending));
  });

  group('the sleep timer menu', () {
    late _Player player;
    setUp(() {
      GetIt.instance.registerSingleton<MusicPlayerBackgroundTask>(player = _Player());
      GetIt.instance.registerSingleton<QueueService>(_Queue());
    });

    /// Whether the box is ticked, and the timer that started.
    Future<(bool, SleepTimer)> choose(WidgetTester tester, List<String> chips, String start) async {
      await show(tester, const SingleChildScrollView(child: SleepTimerMenu(iconColor: Colors.blue)));
      for (final chip in chips) {
        await tester.tap(find.text(chip));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text(start));
      await tester.pumpAndSettle();
      final ticked = tester.widget<Checkbox>(find.byType(Checkbox)).value!;
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
      return (ticked, player.started!);
    }

    testWidgets('finishes the last song when that is ticked', (tester) async {
      final l10n = await AppLocalizations.delegate.load(const Locale('en'));
      FinampSetters.setSleepTimer(SleepTimer(600, 1));
      final timer = await choose(tester, [l10n.tracks, l10n.minutes], l10n.sleepTimerStartTimer);
      expect(timer.$1, isTrue);
      expect((timer.$2.secondsLength > 0, timer.$2.tracksLength), (true, 1));
    });

    testWidgets("doesn't when it isn't, after a timer of songs", (tester) async {
      final l10n = await AppLocalizations.delegate.load(const Locale('en'));
      FinampSetters.setSleepTimer(SleepTimer(0, 5));
      final timer = await choose(tester, [l10n.minutes], l10n.sleepTimerStartTimer);
      expect(timer.$1, isFalse);
      expect((timer.$2.secondsLength > 0, timer.$2.tracksLength), (true, 0));
    });
  });
}
