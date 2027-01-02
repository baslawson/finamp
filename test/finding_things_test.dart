import 'dart:io';

import 'package:finamp/components/AddToPlaylistScreen/add_to_playlist_list.dart';
import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/components/load_failed.dart';
import 'package:finamp/components/MusicScreen/sort_and_filter_row.dart';
import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/l10n/app_localizations_en.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/screens/library_search_screen.dart';
import 'package:finamp/screens/smart_playlists_screen.dart';
import 'package:finamp/services/album_screen_provider.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/recent_playlists.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

class _Downloads extends Fake implements DownloadsService {
  final downloaded = <String>{};

  @override
  bool? checkIfInCollection(BaseItemDto collection, BaseItemDto item) => false;

  @override
  DownloadItem? getTrackDownload({BaseItemDto? item, BaseItemId? id}) =>
      downloaded.contains(item!.id.raw) ? _Download() : null;

  @override
  DownloadItem? getImageDownload({BaseItemDto? item, String? blurHash}) => null;
}

class _Server extends Fake implements JellyfinApiHelper {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw const SocketException("Failed host lookup");
}

class _User extends Fake implements FinampUserHelper {
  @override
  FinampUser? get currentUser => null;
  @override
  String? get currentUserId => null;
}

class _Download extends Fake implements DownloadItem {}

BaseItemDto _playlist(String id, String name) =>
    BaseItemDto(id: BaseItemId(id), name: name, type: "Playlist", childCount: 3);

BaseItemDto _song(String id, {bool played = false, String artist = "Someone"}) => BaseItemDto(
  id: BaseItemId(id),
  name: "Song $id",
  type: "Audio",
  artists: [artist],
  userData: UserItemDataDto(playbackPositionTicks: 0, playCount: 0, isFavorite: false, played: played),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final l10n = AppLocalizationsEn();
  late Directory directory;
  late _Downloads downloads;
  late ProviderContainer providers;

  setUpAll(() {
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
  });
  setUp(() async {
    SharedPreferencesAsyncPlatform.instance = InMemorySharedPreferencesAsync.empty();
    RecentPlaylists.scope = () => "me";
    downloads = _Downloads();
    GetIt.instance.registerSingleton<DownloadsService>(downloads);
    directory = await Directory.systemTemp.createTemp("finamp-finding-");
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
    GetIt.instance.registerSingleton<JellyfinApiHelper>(_Server());
    GetIt.instance.registerSingleton<FinampUserHelper>(_User());
    providers = ProviderContainer();
    providers.listen(finampSettingsProvider, (_, _) {});
    await providers.read(finampSettingsProvider.future);
  });
  tearDown(() async {
    providers.dispose();
    await GetIt.instance.reset();
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test("words are found wherever they are, without accents and capitals", () {
    expect(findsWords("beyo cra", ["Crazy in Love", "Beyoncé"]), isTrue);
    expect(findsWords("dont", ["Don't Stop Me Now"]), isTrue);
    expect(findsWords("razy", ["Crazy in Love"]), isFalse);
    expect(findsWords("crazy frog", ["Crazy in Love"]), isFalse);
    expect(findsWords(" ", ["Anything"]), isTrue);
  });

  test("the playlists used last are kept, the newest first", () async {
    for (final id in ["a", "b", "c", "d", "b", "e"]) {
      await RecentPlaylists.note(BaseItemId(id));
    }
    expect(await RecentPlaylists.load(), ["e", "b", "d", "c"]);
    RecentPlaylists.scope = () => "someone else";
    expect(await RecentPlaylists.load(), isEmpty);
    final (recent, others) = RecentPlaylists.split(
      [_playlist("a", "A"), _playlist("b", "B"), _playlist("e", "E")],
      ["e", "gone", "b"],
    );
    expect(recent.map((p) => p.name), ["E", "B"]);
    expect(others.map((p) => p.name), ["A"]);
  });

  test("a search may name the artist and the song in either order", () {
    expect(artistAndTitle("queen"), isEmpty);
    expect(artistAndTitle("queen bohemian"), [
      (artist: "queen", title: "bohemian"),
      (artist: "bohemian", title: "queen"),
    ]);
    expect(artistAndTitle("the beatles - let it be"), contains((artist: "the beatles", title: "let it be")));
    expect(artistAndTitle("let it be the beatles"), contains((artist: "the beatles", title: "let it be")));
    expect(artistAndTitle("stand by me by ben e king").first, (artist: "ben e king", title: "stand by me"));
    expect(artistAndTitle("by queen").first, isNot((artist: "queen", title: "")));
    for (final way in artistAndTitle("one two three four five six seven")) {
      expect(way.artist, isNotEmpty);
      expect(way.title, isNotEmpty);
    }
  });

  test("a playlist shows only its unplayed or downloaded songs when asked to", () async {
    final list = _playlist("list", "List");
    final songs = [_song("1", played: true), _song("2"), _song("3")];
    downloads.downloaded.addAll(["1", "2"]);
    final container = ProviderContainer(
      overrides: [getAlbumOrPlaylistTracksProvider(list).overrideWith((ref) async => (songs, songs))],
    );
    addTearDown(container.dispose);
    Future<List<String>> shown(Set<ItemFilterType> types) async {
      final sort = ResolvedSortConfig.skipResolving(
        SortAndFilterConfiguration(
          sortBy: SortBy.defaultOrder,
          sortOrder: SortOrder.ascending,
          filters: {for (final type in types) ItemFilter(type: type)},
        ),
      );
      final (all, playable) = await container.read(getSortedPlaylistTracksProvider(list, sort).future);
      expect(playable, all);
      return [for (final song in all) song.id.raw];
    }

    expect(await shown({}), ["1", "2", "3"]);
    expect(await shown({ItemFilterType.isUnplayed}), ["2", "3"]);
    expect(await shown({ItemFilterType.isFullyDownloaded}), ["1", "2"]);
    expect(await shown({ItemFilterType.isUnplayed, ItemFilterType.isFullyDownloaded}), ["2"]);
  });

  /// With the settings loaded, as they are in the app.
  Widget app(Widget home) => UncontrolledProviderScope(
    container: providers,
    child: MaterialApp(
      navigatorKey: GlobalSnackbar.rawMaterialAppNavigatorKey,
      scaffoldMessengerKey: GlobalSnackbar.rawMaterialAppScaffoldKey,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      home: Scaffold(body: home),
    ),
  );

  testWidgets("the playlist picker finds playlists, with the last used ones on top", (tester) async {
    await tester.runAsync(() => RecentPlaylists.note(const BaseItemId("6")));
    final playlists = [for (var i = 0; i < 9; i++) _playlist("$i", "List $i")];
    await tester.pumpWidget(
      app(
        CustomScrollView(
          slivers: [
            AddToPlaylistList(itemsToAdd: [_song("x")], playlistsFuture: Future.value(playlists)),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(l10n.recentPlaylists), findsOneWidget);
    double top(String text) => tester.getTopLeft(find.text(text)).dy;
    expect(top(l10n.newPlaylist), lessThan(top("List 6")));
    expect(top("List 6"), lessThan(top("List 0")));

    await tester.enterText(find.byType(TextField), "3");
    await tester.pumpAndSettle();
    expect(find.text("List 3"), findsOneWidget);
    expect(find.text("List 6"), findsNothing);
    await tester.enterText(find.byType(TextField), "nothing");
    await tester.pumpAndSettle();
    expect(find.text(l10n.emptyFilteredListTitle), findsOneWidget);
  });

  testWidgets("what couldn't be loaded says why, and can be tried again", (tester) async {
    var asked = 0;
    await tester.pumpWidget(
      app(LoadFailed(error: const SocketException("Failed host lookup"), onRetry: () => asked++)),
    );
    await tester.pump();
    expect(find.text(l10n.connectionFailed), findsOneWidget);
    await tester.tap(find.text(l10n.retry));
    expect(asked, 1);
  });

  testWidgets("a smart playlist asks before it loses changes", (tester) async {
    await tester.pumpWidget(
      app(
        Builder(
          builder: (context) => TextButton(
            onPressed: () =>
                Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const SmartPlaylistEditorScreen())),
            child: const Text("open"),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> settle() async {
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> back() async {
      await tester.binding.handlePopRoute();
      await settle();
    }

    await tester.tap(find.text("open"));
    await settle();
    expect(find.byType(SmartPlaylistEditorScreen), findsOneWidget);
    await back();
    expect(find.byType(SmartPlaylistEditorScreen), findsNothing, reason: "nothing was changed");

    await tester.tap(find.text("open"));
    await settle();
    await tester.enterText(find.byType(TextField), "Mine");
    await settle();
    await back();
    expect(find.text(l10n.discardChangesDescription), findsOneWidget);
    expect(find.byType(SmartPlaylistEditorScreen), findsOneWidget);
    await tester.tap(find.text(l10n.discardChangesConfirmButton));
    await settle();
    expect(find.byType(SmartPlaylistEditorScreen), findsNothing);
    await tester.pumpAndSettle(const Duration(seconds: 6));
  });

  test("a page says a part failed once nothing is loading anymore", () {
    const loaded = AsyncData<Object?>(1);
    const loading = AsyncLoading<Object?>();
    const failed = AsyncError<Object?>("no", StackTrace.empty);
    expect(loadFailure([loaded, loaded]), isNull);
    expect(loadFailure([loaded, failed]), "no");
    expect(loadFailure([failed, loading]), isNull);
    // What was there before stays.
    expect(loadFailure([failed.copyWithPrevious(loaded)]), isNull);
    // Trying again shows that it's loading.
    expect(loadFailure([loading.copyWithPrevious(failed)]), isNull);
  });
}
