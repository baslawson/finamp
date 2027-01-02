// Tapping a song in a list: Radio stays on, and the rest of a "Top songs" row follows even when the page is left.
import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:finamp/components/AlbumScreen/track_list_tile.dart';
import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/music_models.dart';
import 'package:finamp/models/music_slices.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/services/current_album_image_provider.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/music_player_background_task.dart';
import 'package:finamp/services/music_providers.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:rxdart/rxdart.dart';

BaseItemDto _item(String name, [String type = 'Audio']) => BaseItemDto(
  id: BaseItemId(name),
  name: name,
  type: type,
  userData: UserItemDataDto(isFavorite: false, playCount: 1, playbackPositionTicks: 0, played: true, key: name),
);

final _track = Track.fromItem(_item('one'));

class _User extends Fake implements FinampUserHelper {
  @override
  FinampUser? get currentUser => null;
}

class _Downloads extends Fake implements DownloadsService {
  @override
  bool? isFavorite(BaseItemDto item) => false;
  @override
  final stateProvider = StreamProvider.family.autoDispose<DownloadItemState?, DownloadStub>(
    (ref, stub) => Stream.value(DownloadItemState.complete),
  );
  @override
  final statusProvider = Provider.family.autoDispose<DownloadItemStatus, (DownloadStub, int?)>(
    (ref, args) => DownloadItemStatus.notNeeded,
  );
}

class _Audio extends Fake implements MusicPlayerBackgroundTask {
  @override
  final mediaItem = BehaviorSubject<MediaItem?>.seeded(null);
  @override
  final playbackState = BehaviorSubject<PlaybackState>.seeded(PlaybackState());
  @override
  final fadeState = BehaviorSubject<FadeState>.seeded(FadeState(fadeVolume: 1.0));
}

class _Server extends Fake implements JellyfinApiHelper {
  late Completer<List<BaseItemDto>?> answer;
  @override
  Future<BaseItemDto> getItemById(BaseItemId itemId) async => _item(itemId.raw);
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      invocation.memberName == #getItems ? answer.future : super.noSuchMethod(invocation);
}

class _Queue extends Fake implements QueueService {
  Completer<void>? starting;
  Object? error;
  bool? radioAtStart;
  final added = <String>[];
  @override
  FinampLoopMode loopMode = FinampLoopMode.all;
  @override
  Future<void> startSlicePlayback(PlayableSlice slice, {bool tapped = false}) async {
    radioAtStart = FinampSettingsHelper.finampSettings.radioEnabled;
    await starting?.future;
    if (error case final error?) throw error;
  }

  @override
  FinampQueueInfo getQueue() => FinampQueueInfo(
    id: 'q',
    previousTracks: [],
    nextUp: [],
    queue: [],
    currentTrack: null,
    source: QueueService.savedQueueSource,
    saveState: SavedQueueState.saving,
    sourceLibrary: null,
  );
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #addListRest) return super.noSuchMethod(invocation);
    added.addAll([for (final track in invocation.positionalArguments[0] as List<BaseItemDto>) track.name!]);
    return Future<void>.value();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final queue = _Queue(), server = _Server();
  late ProviderContainer container;

  setUpAll(() async {
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
    final folder = await Directory.systemTemp.createTemp('finamp-tap-');
    addTearDown(() => folder.delete(recursive: true));
    Hive.init(folder.path);
    await (await Hive.openBox<FinampSettings>('FinampSettings')).put(
      'FinampSettings',
      FinampSettings(
        downloadLocations: [],
        downloadLocationsMap: {},
        tabSortBy: {},
        tabSortOrder: {},
        homeScreenConfiguration: const FinampHomeScreenConfiguration(actions: [], sections: []),
        gridImageSize: 130,
        homeScreenImageSize: 90,
        deviceId: 'test',
      ),
    );
    container = ProviderContainer(
      overrides: [
        currentTrackProvider.overrideWith((ref) => Stream.value(null)),
        QueueService.queueProvider.overrideWithValue(null),
        getPlayableSliceProvider(item: _track, startingOffset: 0, chosen: _track.item.id).overrideWith(
          (ref) async => PlayableSlice.simple([_item('one')], QueueService.savedQueueSource),
        ),
      ],
    );
    GetIt.instance
      ..registerSingleton<ProviderContainer>(container)
      ..registerSingleton<FinampUserHelper>(_User())
      ..registerSingleton<DownloadsService>(_Downloads())
      ..registerSingleton<MusicPlayerBackgroundTask>(_Audio())
      ..registerSingleton<JellyfinApiHelper>(server)
      ..registerSingleton<QueueService>(queue);
    await container.read(finampSettingsProvider.future);
  });

  bool radio() => FinampSettingsHelper.finampSettings.radioEnabled;

  Future<Future<void> Function()> show(WidgetTester tester, {required bool radioOn, bool top = false}) async {
    await tester.runAsync(() async {
      FinampSetters.setRadioEnabled(radioOn);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    queue
      ..starting = null
      ..error = null
      ..radioAtStart = null
      ..added.clear();
    server.answer = Completer();
    final genre = _item('Disco', 'MusicGenre');
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          navigatorKey: GlobalSnackbar.rawMaterialAppNavigatorKey,
          scaffoldMessengerKey: GlobalSnackbar.rawMaterialAppScaffoldKey,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: TrackListTile(
              item: _item('one'),
              index: 0,
              parentItem: top ? genre : null,
              parentPlayable: _track,
              lazyAddMoreTracksToQueue: top,
              selectedFilter: top ? CuratedItemSelectionType.mostPlayed : null,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final onTap = tester.widget<TrackListItem>(find.byType(TrackListItem)).onTap;
    return () async => await ((onTap as dynamic)(true) as Future<void>);
  }

  for (final on in [true, false]) {
    testWidgets('Radio stays ${on ? 'on' : 'off'}', (tester) async {
      final tap = await show(tester, radioOn: on);
      await tester.runAsync(tap);
      expect(queue.radioAtStart, isFalse);
      expect(radio(), on);
    });
  }

  testWidgets("Radio stays on when the song can't be started", (tester) async {
    final tap = await show(tester, radioOn: true);
    queue.error = StateError('no');
    // It says so, instead of failing unseen.
    await tester.runAsync(tap);
    expect(radio(), isTrue);
  });

  testWidgets('the rest of the row follows when the page is left while the first song starts', (tester) async {
    final tap = await show(tester, radioOn: true, top: true);
    queue.starting = Completer();
    late Future<void> tapped;
    await tester.runAsync(() async {
      tapped = tap();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    expect(queue.radioAtStart, isFalse);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() async {
      queue.starting!.complete();
      await tapped;
      expect(radio(), isFalse);
      server.answer.complete([_item('one'), _item('two'), _item('three')]);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    expect(queue.added, unorderedEquals(['two', 'three']));
    expect(radio(), isTrue);
  });

  testWidgets("Radio comes back when the rest can't be loaded", (tester) async {
    final tap = await show(tester, radioOn: true, top: true);
    await tester.runAsync(() async {
      await tap();
      server.answer.completeError(const SocketException('Failed host lookup'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump(const Duration(seconds: 1));
    expect(queue.added, isEmpty);
    expect(radio(), isTrue);
  });
}
