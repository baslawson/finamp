import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:finamp/components/AlbumScreen/track_list_tile.dart';
import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/l10n/app_localizations_en.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/screens/playlist_edit_screen.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/music_player_background_task.dart';
import 'package:finamp/services/permission_providers.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_tabler_icons/flutter_tabler_icons.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:rxdart/rxdart.dart';

class _User extends Fake implements FinampUserHelper {
  @override
  FinampUser? get currentUser => null;
  @override
  String? get currentUserId => 'user';
}

class _Downloads extends Fake implements DownloadsService {
  @override
  final stateProvider = StreamProvider.family.autoDispose<DownloadItemState?, DownloadStub>(
    (ref, stub) => Stream.value(null),
  );
  @override
  DownloadItem? getImageDownload({BaseItemDto? item, String? blurHash}) => null;
  @override
  Future<void> resync(DownloadStub stub, BaseItemId? viewId, {bool keepSlow = false, bool forceSync = false}) async {}
}

class _Player extends Fake implements MusicPlayerBackgroundTask {
  @override
  final BehaviorSubject<PlaybackState> playbackState = BehaviorSubject.seeded(PlaybackState());
  @override
  final BehaviorSubject<MediaItem?> mediaItem = BehaviorSubject.seeded(null);
  @override
  final fadeState = BehaviorSubject.seeded(FadeState(fadeVolume: 1));
}

class _Queue extends Fake implements QueueService {
  @override
  BehaviorSubject<FinampQueueItem?> getCurrentTrackStream() => BehaviorSubject();
}

class _Server extends Fake implements JellyfinApiHelper {
  final songs = <String>[];
  Object? failure;
  int loaded = 0;
  final saved = <NewPlaylist>[];
  Completer<void>? saving;
  Object? refusal;
  Completer<PlaylistInfo>? info;

  @override
  Future<List<BaseItemDto>?> getItems({
    BaseItemDto? parentItem,
    BaseItemId? libraryFilter,
    String? includeItemTypes,
    String? sortBy,
    String? sortOrder,
    String? searchTerm,
    List<BaseItemId>? itemIds,
    List<BaseItemId>? albumIds,
    String? filters,
    String? fields,
    bool? recursive,
    ArtistType? artistType,
    BaseItemId? genreFilter,
    bool? isFavorite,
    String? nameStartsWith,
    String? nameStartsWithOrGreater,
    String? nameLessThan,
    int? startIndex,
    int? limit,
    List<int>? years,
    List<BaseItemId>? genreFilters,
  }) async {
    loaded++;
    if (failure case final failure?) throw failure;
    return [for (final name in songs) BaseItemDto(id: BaseItemId(name), name: name, type: 'Audio')];
  }

  @override
  Future<PlaylistInfo> getPlaylist(BaseItemId playlistId) async =>
      info == null ? PlaylistInfo(openAccess: false) : await info!.future;

  @override
  Future<void> updatePlaylist({required BaseItemId itemId, required NewPlaylist newPlaylist}) async {
    await saving?.future;
    if (refusal case final refusal?) throw refusal;
    saved.add(newPlaylist);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final l10n = AppLocalizationsEn();
  late _Server server;
  late ProviderContainer container;

  setUpAll(() async {
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
    final folder = await Directory.systemTemp.createTemp('finamp-playlist-edit-');
    addTearDown(() => folder.delete(recursive: true));
    Hive.init(folder.path);
    final box = await Hive.openBox<FinampSettings>('FinampSettings');
    await box.put(
      'FinampSettings',
      FinampSettings(
        downloadLocations: [],
        downloadLocationsMap: {},
        // Playlists are looked at sorted by name, backwards.
        tabSortBy: {ContentType.inPlaylistOrAlbum: SortBy.sortName},
        tabSortOrder: {ContentType.inPlaylistOrAlbum: SortOrder.descending},
        homeScreenConfiguration: const FinampHomeScreenConfiguration(actions: [], sections: []),
        gridImageSize: 130,
        homeScreenImageSize: 90,
        deviceId: 'test',
      ),
    );
  });

  setUp(() async {
    server = _Server()..songs.addAll(['Bravo', 'Delta', 'Alpha', 'Charlie']);
    container = ProviderContainer(overrides: [canEditMetadataProvider.overrideWith((ref) => true)]);
    GetIt.instance
      ..registerSingleton<ProviderContainer>(container)
      ..registerSingleton<FinampUserHelper>(_User())
      ..registerSingleton<DownloadsService>(_Downloads())
      ..registerSingleton<QueueService>(_Queue())
      ..registerSingleton<MusicPlayerBackgroundTask>(_Player())
      ..registerSingleton<JellyfinApiHelper>(server);
    await container.read(finampSettingsProvider.future);
  });

  tearDown(() async {
    await GetIt.instance.reset();
    container.dispose();
  });

  Future<void> open(WidgetTester tester) async {
    tester.view
      ..physicalSize = const Size(1200, 3000)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          navigatorKey: GlobalSnackbar.rawMaterialAppNavigatorKey,
          scaffoldMessengerKey: GlobalSnackbar.rawMaterialAppScaffoldKey,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => PlaylistEditScreen(
                      playlist: BaseItemDto(
                        id: const BaseItemId('list'),
                        name: 'List',
                        type: 'Playlist',
                        childCount: 4,
                      ),
                    ),
                  ),
                ),
                child: const Text('Below'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Below'));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  List<String?> shown(WidgetTester tester) =>
      tester.widgetList<EditListTile>(find.byType(EditListTile)).map((tile) => tile.item.name).toList();

  Future<void> remove(WidgetTester tester, String song) async {
    tester
        .widget<EditListTile>(find.byWidgetPredicate((w) => w is EditListTile && w.item.name == song))
        .onRemoveOrRestore!();
    await tester.pump();
  }

  Future<void> save(WidgetTester tester) async {
    // The button still has to come up.
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.byType(FloatingActionButton));
    await tester.pump();
  }

  Future<void> finish(WidgetTester tester) async {
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
  }

  List<String> savedSongs() => server.saved.single.ids!.map((id) => id.raw).toList();

  testWidgets("removing a song keeps the playlist's own order, however playlists are sorted", (tester) async {
    await open(tester);
    expect(shown(tester), ['Bravo', 'Delta', 'Alpha', 'Charlie']);
    await remove(tester, 'Alpha');
    await save(tester);
    await finish(tester);
    expect(savedSongs(), ['Bravo', 'Delta', 'Charlie']);
    expect(find.byType(PlaylistEditScreen), findsNothing, reason: 'it closes by itself');
    expect(find.text('Below'), findsOneWidget);
  });

  testWidgets("going offline while editing changes nothing in the list", (tester) async {
    await open(tester);
    await remove(tester, 'Alpha');
    addTearDown(() => FinampSetters.setIsOffline(false));
    FinampSetters.setIsOffline(true);
    await finish(tester);
    expect(shown(tester), ['Bravo', 'Delta', 'Charlie', 'Alpha'], reason: 'the last one is under removed songs');
    expect(server.loaded, 1);
    await save(tester);
    await finish(tester);
    expect(savedSongs(), ['Bravo', 'Delta', 'Charlie']);
  });

  testWidgets("songs that couldn't be loaded show why, and can be asked for again", (tester) async {
    server.failure = const SocketException('Failed host lookup');
    await open(tester);
    expect(find.text(l10n.connectionFailed), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    server.failure = null;
    await tester.tap(find.text(l10n.retry));
    await tester.pump();
    await tester.pump();
    expect(find.text(l10n.connectionFailed), findsNothing);
    expect(shown(tester), ['Bravo', 'Delta', 'Alpha', 'Charlie']);
    expect(find.byType(FloatingActionButton), findsNothing, reason: 'nothing has been changed');
  });

  testWidgets("a new name can be saved without the songs, which stay as they are", (tester) async {
    server.failure = const SocketException('Failed host lookup');
    await open(tester);
    await tester.enterText(find.byType(TextFormField), 'New name');
    await tester.pump();
    await save(tester);
    await finish(tester);
    expect([server.saved.single.name, server.saved.single.ids], ['New name', null]);
  });

  for (final (moment, wait) in [("just after saving", 100), ("as it closes by itself", 650)]) {
    testWidgets("leaving $moment shows no error, and closes only the editor", (tester) async {
      await open(tester);
      await remove(tester, 'Alpha');
      await save(tester);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byIcon(TablerIcons.check), findsOneWidget);
      await tester.pump(Duration(milliseconds: wait - 100));
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(find.text(l10n.discardChangesTitle), findsNothing, reason: "it's all saved");
      for (var i = 0; i < 15; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.byType(SnackBar), findsNothing);
      }
      expect(find.byType(PlaylistEditScreen), findsNothing);
      expect(find.text('Below'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await finish(tester);
    });
  }

  testWidgets("leaving while it's still saving shows no error either", (tester) async {
    await open(tester);
    server.saving = Completer();
    await remove(tester, 'Alpha');
    await save(tester);
    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text(l10n.discardChangesConfirmButton));
    await finish(tester);
    expect(find.byType(PlaylistEditScreen), findsNothing);
    server.saving!.complete();
    for (var i = 0; i < 15; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(SnackBar), findsNothing);
    }
    expect(savedSongs(), ['Bravo', 'Delta', 'Charlie']);
    expect(tester.takeException(), isNull);
    await finish(tester);
  });

  testWidgets("nothing can be changed while it's saving, as that wouldn't be saved", (tester) async {
    await open(tester);
    await remove(tester, 'Alpha');
    server.saving = Completer();
    await save(tester);
    final delta = find.byWidgetPredicate((w) => w is EditListTile && w.item.name == 'Delta');
    await tester.tap(find.descendant(of: delta, matching: find.byIcon(TablerIcons.x)), warnIfMissed: false);
    await tester.tap(find.byType(CheckboxListTile), warnIfMissed: false);
    // Nor by keyboard.
    for (var i = 0; i < 12; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(tester.state<EditableTextState>(find.byType(EditableText)).widget.focusNode.hasFocus, isFalse);
    }
    expect(shown(tester), ['Bravo', 'Delta', 'Charlie', 'Alpha']);
    expect(tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value, isFalse);
    server.saving!.complete();
    await finish(tester);
    expect(savedSongs(), ['Bravo', 'Delta', 'Charlie']);
  });

  testWidgets("without a connection, saving says so and keeps what was changed", (tester) async {
    await open(tester);
    server.refusal = const SocketException('Failed host lookup');
    await remove(tester, 'Alpha');
    await save(tester);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text(l10n.connectionFailed), findsOneWidget);
    server.refusal = null;
    await finish(tester);
    await save(tester);
    await finish(tester);
    expect(savedSongs(), ['Bravo', 'Delta', 'Charlie']);
  });

  testWidgets("who may see it stays as chosen, also when that was still loading", (tester) async {
    server.info = Completer();
    await open(tester);
    await tester.tap(find.byType(CheckboxListTile));
    await tester.pump();
    server.info!.complete(PlaylistInfo(openAccess: false));
    await tester.pump();
    await tester.pump();
    expect(tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value, isTrue);
    await save(tester);
    await finish(tester);
    expect(server.saved.single.isPublic, isTrue);
  });
}
