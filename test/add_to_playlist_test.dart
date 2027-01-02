import 'dart:async';
import 'dart:io';

import 'package:chopper/chopper.dart' show ChopperHttpException, Response;
import 'package:finamp/components/AddToPlaylistScreen/add_to_playlist_list.dart';
import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/l10n/app_localizations_en.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_tabler_icons/flutter_tabler_icons.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:http/http.dart' as http;
import 'package:rxdart/rxdart.dart';

class _Account extends Fake implements FinampUser {
  @override
  String get id => 'user';
}

class _User extends Fake implements FinampUserHelper {
  @override
  final FinampUser currentUser = _Account();
}

class _Downloads extends Fake implements DownloadsService {
  @override
  Future<void> resync(DownloadStub stub, BaseItemId? viewId, {bool keepSlow = false, bool forceSync = false}) async {}
  @override
  bool? checkIfInCollection(BaseItemDto collection, BaseItemDto item) => included;
  bool? included = true;
  @override
  DownloadItem? getImageDownload({BaseItemDto? item, String? blurHash}) => null;
}

class _Queue extends Fake implements QueueService {
  @override
  BehaviorSubject<FinampQueueItem?> getCurrentTrackStream() => BehaviorSubject();
}

class _Api extends Fake implements JellyfinApi {
  int asked = 0, status = 204;
  @override
  Future<Response<dynamic>> addItemsToPlaylist({required BaseItemId playlistId, String? ids, String? userId}) async {
    asked++;
    return Response(http.Response('', status), null);
  }
}

class _Server extends Fake implements JellyfinApiHelper {
  /// Each answer waits for this.
  late final answer = Completer<void>();
  Object? failure;
  final removed = <String>[], added = <String>[];

  /// Why nothing can be looked up.
  Object? lookupFailure;
  Object? creationFailure;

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
    await answer.future;
    if (lookupFailure case final failure?) throw failure;
    return [BaseItemDto(id: const BaseItemId('song'), name: 'Song', type: 'Audio', playlistItemId: 'entry')];
  }

  @override
  Future<BaseItemDto> getItemById(BaseItemId itemId) async {
    if (lookupFailure case final failure?) throw failure;
    return BaseItemDto(id: itemId, name: 'As the server has it', type: 'Playlist', childCount: 1);
  }

  @override
  Future<NewPlaylistResponse> createNewPlaylist(NewPlaylist newPlaylist) async {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    if (creationFailure case final failure?) throw failure;
    return NewPlaylistResponse(id: const BaseItemId('new'));
  }

  @override
  Future<void> removeItemsFromPlaylist({required BaseItemId playlistId, List<String>? entryIds}) async {
    if (failure case final failure?) throw failure;
    removed.addAll(entryIds!);
  }

  @override
  Future<void> addItemstoPlaylist({required BaseItemId playlistId, required List<BaseItemId> ids}) async {
    await answer.future;
    if (failure case final failure?) throw failure;
    added.addAll(ids.map((id) => id.raw));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final l10n = AppLocalizationsEn();
  final song = BaseItemDto(id: const BaseItemId('song'), name: 'Song', type: 'Audio');
  late _Server server;
  late _Downloads downloads;
  late ProviderContainer container;

  setUpAll(() async {
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
    final folder = await Directory.systemTemp.createTemp('finamp-add-to-playlist-');
    addTearDown(() => folder.delete(recursive: true));
    Hive.init(folder.path);
    final box = await Hive.openBox<FinampSettings>('FinampSettings');
    await box.put(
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
  });

  setUp(() async {
    server = _Server();
    container = ProviderContainer();
    GetIt.instance
      ..registerSingleton<ProviderContainer>(container)
      ..registerSingleton<FinampUserHelper>(_User())
      ..registerSingleton<DownloadsService>(downloads = _Downloads())
      ..registerSingleton<QueueService>(_Queue())
      ..registerSingleton<JellyfinApiHelper>(server);
    await container.read(finampSettingsProvider.future);
  });

  tearDown(() async {
    await GetIt.instance.reset();
    container.dispose();
  });

  Widget app(Widget home) => UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      navigatorKey: GlobalSnackbar.rawMaterialAppNavigatorKey,
      scaffoldMessengerKey: GlobalSnackbar.rawMaterialAppScaffoldKey,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      home: Scaffold(body: home),
    ),
  );

  Widget playlist() => AddToPlaylistTile(
    playlist: BaseItemDto(id: const BaseItemId('list'), name: 'List', type: 'Playlist', childCount: 3),
    itemsToBeAdded: [song],
  );

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// Leaves no message on its way out for the next test.
  Future<void> finish(WidgetTester tester) => tester.pumpAndSettle(const Duration(seconds: 6));

  for (final closed in [false, true]) {
    final how = closed ? ", with the menu closed meanwhile" : "";

    testWidgets("unticking a playlist takes the song out of it$how", (tester) async {
      await tester.pumpWidget(app(playlist()));
      await tester.tap(find.text('List'));
      await tester.pump();
      if (closed) await tester.pumpWidget(app(const SizedBox()));
      server.answer.complete();
      await settle(tester);
      expect(server.removed, ['entry']);
      expect(find.text(l10n.removedFromPlaylist), findsOneWidget);
      if (!closed) expect(find.text(l10n.trackCount(2)), findsOneWidget);
      expect(tester.takeException(), isNull);
      await finish(tester);
    });

    testWidgets("a song that couldn't be removed says so$how", (tester) async {
      server.failure = const SocketException('Failed host lookup');
      await tester.pumpWidget(app(playlist()));
      await tester.tap(find.text('List'));
      await tester.pump();
      if (closed) await tester.pumpWidget(app(const SizedBox()));
      server.answer.complete();
      await settle(tester);
      expect(find.text(l10n.connectionFailed), findsOneWidget);
      if (!closed) expect(find.text(l10n.trackCount(3)), findsOneWidget);
      expect(tester.takeException(), isNull);
      await finish(tester);
    });

    for (final fails in [false, true]) {
      testWidgets("adding a song shows ${fails ? "that it failed" : "that it's there"}$how", (tester) async {
        downloads.included = false;
        if (fails) server.failure = const SocketException('Failed host lookup');
        await tester.pumpWidget(app(playlist()));
        await tester.tap(find.text('List'));
        await tester.pump();
        if (closed) await tester.pumpWidget(app(const SizedBox()));
        server.answer.complete();
        await settle(tester);
        expect(find.text(fails ? l10n.connectionFailed : l10n.confirmAddedToPlaylist), findsOneWidget);
        expect(server.added, fails ? isEmpty : ['song']);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(tester.takeException(), isNull);
        await finish(tester);
      });
    }
  }

  final refused = ChopperHttpException(Response(http.Response('', 500, request: http.Request('GET', Uri())), null));

  testWidgets("a song that's been added stays ticked when looking up its place fails", (tester) async {
    downloads.included = false;
    server.lookupFailure = const SocketException('Failed host lookup');
    await tester.pumpWidget(app(playlist()));
    await tester.tap(find.text('List'));
    server.answer.complete();
    await settle(tester);
    expect(server.added, ['song']);
    expect(find.text(l10n.confirmAddedToPlaylist), findsOneWidget);
    expect(find.byIcon(TablerIcons.circle_check_filled), findsOneWidget);
    await tester.pumpAndSettle(const Duration(seconds: 6));
    expect(find.text(l10n.connectionFailed), findsNothing);
  });

  testWidgets("a server that can't look a song up says so, as the song isn't removed", (tester) async {
    server.lookupFailure = refused;
    await tester.pumpWidget(app(playlist()));
    await tester.tap(find.text('List'));
    server.answer.complete();
    await settle(tester);
    expect(server.removed, isEmpty);
    expect(find.text(l10n.anErrorHasOccured), findsOneWidget);
    await finish(tester);
  });

  testWidgets("a playlist ticked just before searching on can't get the song twice", (tester) async {
    downloads.included = null;
    final lists = [
      for (var i = 0; i < 9; i++) BaseItemDto(id: BaseItemId('$i'), name: 'List $i', type: 'Playlist', childCount: 0),
    ];
    await tester.pumpWidget(
      app(
        CustomScrollView(
          slivers: [AddToPlaylistList(itemsToAdd: [song], playlistsFuture: Future.value(lists))],
        ),
      ),
    );
    await settle(tester);
    await tester.tap(find.text('List 1'));
    await tester.pump();
    Future<void> search(String text) async {
      await tester.enterText(find.byType(TextField), text);
      await settle(tester);
    }

    await search('2');
    expect(find.text('List 1'), findsNothing);
    await search('1');
    await tester.tap(find.text('List 1'));
    await settle(tester);
    // It's added while the list isn't shown.
    await search('2');
    server.answer.complete();
    await settle(tester);
    expect(server.added, ['song']);
    await search('1');
    expect(find.byIcon(TablerIcons.circle_check_filled), findsOneWidget);
    expect(server.added, ['song']);
    await finish(tester);
  });

  testWidgets("playlists that can't be loaded say why, and can be asked for again", (tester) async {
    await tester.pumpWidget(
      app(
        CustomScrollView(
          slivers: [
            AddToPlaylistList(
              itemsToAdd: [song],
              playlistsFuture: Future.delayed(
                const Duration(milliseconds: 1),
                () => throw const SocketException('Failed host lookup'),
              ),
              reload: () async => [BaseItemDto(id: const BaseItemId('1'), name: 'Mine', type: 'Playlist')],
            ),
          ],
        ),
      ),
    );
    await settle(tester);
    expect(find.text(l10n.connectionFailed), findsOneWidget);
    await tester.tap(find.text(l10n.retry));
    await settle(tester);
    expect(find.text('Mine'), findsOneWidget);
    expect(find.text(l10n.connectionFailed), findsNothing);
    await finish(tester);
  });

  group("a new playlist", () {
    Future<void> create(WidgetTester tester, {String type = 'Audio'}) async {
      server.answer.complete();
      await tester.pumpWidget(
        app(
          CustomScrollView(
            slivers: [
              AddToPlaylistList(
                itemsToAdd: [BaseItemDto(id: const BaseItemId('song'), name: 'Song', type: type)],
                playlistsFuture: Future.value([]),
              ),
            ],
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text(l10n.newPlaylist));
      await settle(tester);
      if (find.byType(TextFormField).evaluate().isEmpty) return;
      await tester.enterText(find.byType(TextFormField), 'Mine');
      await tester.tap(find.text(l10n.createButtonLabel));
      await settle(tester);
    }

    testWidgets("that couldn't be made says so, and isn't listed", (tester) async {
      server.creationFailure = const SocketException('Failed host lookup');
      await create(tester);
      expect(find.text(l10n.connectionFailed), findsOneWidget);
      expect(find.byType(AddToPlaylistTile), findsNothing);
      await finish(tester);
    });

    testWidgets("is listed, also when nothing more can be found out about it", (tester) async {
      downloads.included = null;
      server.lookupFailure = const SocketException('Failed host lookup');
      await create(tester);
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(find.text(l10n.playlistCreated), findsOneWidget);
      final tile = tester.widget<AddToPlaylistTile>(find.byType(AddToPlaylistTile));
      expect([tile.playlist.id.raw, tile.playlist.name, tile.isLoading], ['new', 'Mine', false]);
      expect(find.byIcon(TablerIcons.circle_check_filled), findsOneWidget, reason: 'the song is in it');
      await finish(tester);
      expect(find.text(l10n.connectionFailed), findsNothing);

      server.lookupFailure = null;
      await tester.tap(find.text('Mine'));
      await settle(tester);
      expect(
        [server.added, server.removed],
        [
          <String>[],
          ['entry'],
        ],
      );
      await finish(tester);
    });

    testWidgets("isn't asked for when the album's songs couldn't be loaded, which says so", (tester) async {
      server.lookupFailure = refused;
      await create(tester, type: 'MusicAlbum');
      expect(find.text(l10n.anErrorHasOccured), findsOneWidget);
      expect(find.byType(TextFormField), findsNothing);
      await finish(tester);
    });
  });

  test("songs the server refuses to add aren't reported as added", () async {
    final api = _Api();
    final ids = [for (var i = 0; i < 201; i++) BaseItemId('$i')];
    await JellyfinApiHelper.addInSlices(api, const BaseItemId('list'), ids);
    expect(api.asked, 2);
    api.status = 403;
    await expectLater(
      JellyfinApiHelper.addInSlices(api, const BaseItemId('list'), ids),
      throwsA(isA<ChopperHttpException>()),
    );
    expect(api.asked, 3);
  });
}
