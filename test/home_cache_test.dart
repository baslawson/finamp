import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:chopper/chopper.dart' as chopper;
import 'package:finamp/components/MusicScreen/sort_and_filter_row.dart';
import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/music_models.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/home_cache.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/music_providers.dart';
import 'package:finamp/services/music_screen_provider.dart';
import 'package:finamp/services/network_status.dart';
import 'package:finamp/services/self_repair.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:http/http.dart' as http;
import 'package:infinite_scroll_pagination/infinite_scroll_pagination.dart';
import 'package:logging/logging.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.folder);
  final Directory folder;
  @override
  Future<String?> getApplicationCachePath() async => folder.path;
}

BaseItemDto _album(String name, {bool favorite = false}) => BaseItemDto(
  id: BaseItemId(name),
  name: name,
  type: 'MusicAlbum',
  childCount: 7,
  // Nested, as everything from the server is.
  albumArtists: [NameIdPair(name: 'Artist', id: const BaseItemId('artist'))],
  genreItems: [NameLongIdPair(name: 'Disco', id: const BaseItemId('disco'))],
  userData: UserItemDataDto(isFavorite: favorite, playCount: 3, playbackPositionTicks: 0, played: true, key: name),
);

/// Answers with [albums], each request waiting for its turn when [slow].
class _Server extends Fake implements JellyfinApiHelper {
  List<BaseItemDto> albums = [];
  Object? error;
  bool slow = false;
  final waiting = <Completer<void>>[];
  int asked = 0;
  final itemsAsked = <BaseItemId>[];

  Future<T> _answer<T>(T Function() answer) async {
    if (slow) {
      final turn = Completer<void>();
      waiting.add(turn);
      await turn.future;
    }
    if (error case final error?) throw error;
    return answer();
  }

  @override
  Future<QueryResult_BaseItemDto> getItemsWithTotalRecordCount({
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
    String? nameLessThan,
    int? startIndex,
    int? limit,
  }) {
    asked++;
    this.sortBy = sortBy;
    if (drawn case final pages?) {
      final items = pages.isEmpty ? <BaseItemDto>[] : pages.removeAt(0).take(limit ?? 1000).toList();
      return _answer(() => QueryResult_BaseItemDto(items: items, totalRecordCount: albums.length, startIndex: 0));
    }
    return _answer(() {
      final items = albums.skip(startIndex ?? 0).take(limit ?? 1000).toList();
      return QueryResult_BaseItemDto(items: items, totalRecordCount: albums.length, startIndex: startIndex ?? 0);
    });
  }

  /// What each page of a random order has, as it's drawn.
  List<List<BaseItemDto>>? drawn;
  String? sortBy;

  /// The type of an item asked for by its id.
  String type = 'Audio';

  @override
  Future<BaseItemDto> getItemById(BaseItemId itemId) {
    itemsAsked.add(itemId);
    return _answer(() => BaseItemDto(id: itemId, name: 'Item $itemId', type: type));
  }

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
    List<BaseItemId>? genreFilters,
    List<int>? years,
  }) {
    asked++;
    return _answer(() => List.of(albums));
  }
}

class _Users extends Fake implements FinampUserHelper {
  @override
  FinampUser? get currentUser => _userOf('me');
}

class _NoDownloads extends Fake implements DownloadsService {
  @override
  Stream<void> get catalogChanges => const Stream.empty();
}

final _user = StateProvider<FinampUser?>((ref) => null);

FinampUser _userOf(String id, {String library = 'A'}) => FinampUser(
  id: id,
  publicAddress: 'http://server',
  localAddress: 'http://server',
  preferLocalNetwork: false,
  isLocal: false,
  accessToken: 'token',
  serverId: 'server',
  currentViewId: BaseItemId(library),
  views: {
    for (final id in ['A', 'B']) BaseItemId(id): BaseItemDto(id: BaseItemId(id), name: id, type: 'CollectionFolder'),
  },
);

const _lost = SocketException("Failed host lookup: 'server'");

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory folder;
  late File file;
  late ProviderContainer container;
  final problems = <String>[];
  late _Server server;
  late PagedContentProvider recent, random;

  setUpAll(() {
    Logger.root.onRecord.where((it) => it.loggerName == 'HomeCache').listen((it) => problems.add(it.message));
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
  });

  setUp(() async {
    problems.clear();
    folder = await Directory.systemTemp.createTemp('finamp-home-');
    file = File('${folder.path}/home.json');
    PathProviderPlatform.instance = _Paths(folder);
    HomeCache.writeAfter = const Duration(milliseconds: 1);
    NetworkStatus.hasNetwork = () async => true;
    NetworkStatus.changes = () => const Stream.empty();
    SelfRepair.firstPause = const Duration(minutes: 1);
    SelfRepair.inFront = () async {};
    Hive.init(folder.path);
    await Hive.openBox<FinampSettings>('FinampSettings');
    await Hive.box<FinampSettings>('FinampSettings').put(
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

  PagedContentProvider section(SortBy sortBy) => pagedContentProvider(
    MusicScreenPlayable(
      tab: ContentType.albums,
      library: currentLibraryPlaceholder,
      source: QueueItemSource.rawId(
        type: QueueItemSourceType.homeScreenSection,
        name: const QueueItemSourceName(type: QueueItemSourceNameType.preTranslated, pretranslatedName: 'Albums'),
        id: 'albums',
      ),
      sortConfig: ResolvedSortConfig.skipResolving(
        SortAndFilterConfiguration(sortBy: sortBy, sortOrder: SortOrder.ascending, filters: {}),
      ),
    ),
  );

  /// The app started: nothing is left of the last time but the file.
  Future<void> start({String user = 'me', String library = 'A'}) async {
    server = _Server();
    container = ProviderContainer(
      overrides: [FinampUserHelper.finampCurrentUserProvider.overrideWith((ref) => ref.watch(_user))],
    );
    container.read(_user.notifier).state = _userOf(user, library: library);
    GetIt.instance.registerSingleton<ProviderContainer>(container);
    GetIt.instance.registerSingleton<DownloadsService>(_NoDownloads());
    GetIt.instance.registerSingleton<JellyfinApiHelper>(server);
    await container.read(finampSettingsProvider.future);
    await container.read(homeCacheProvider.future);
    recent = section(SortBy.dateCreated);
    random = section(SortBy.random);
  }

  Future<void> stop() async {
    // What's still to be saved.
    await container.read(homeCacheProvider).valueOrNull?.write();
    container.dispose();
    await GetIt.instance.reset();
  }

  tearDown(() async {
    await stop();
    await Hive.close();
    await folder.delete(recursive: true);
  });

  List<String?>? names(PagedContentProvider section) =>
      container.read(section).items?.map((it) => (it as FinampPlayableDto).item.name).toList();

  Future<void> show(PagedContentProvider section) async {
    container.listen(section, (_, _) {});
    container.read(section.notifier).fetchHomeScreenItems();
    await pumpEventQueue();
  }

  Future<void> answer() async {
    server.slow = false;
    for (final turn in server.waiting) {
      if (!turn.isCompleted) turn.complete();
    }
    await pumpEventQueue();
  }

  group('a list on Home', () {
    /// Home as it was shown before, with [albums].
    Future<void> shownBefore(List<String> albums) async {
      await start();
      server.albums = [for (final name in albums) _album(name, favorite: true)];
      await show(recent);
      expect(names(recent), albums);
      await stop();
    }

    test('is there at once, and replaced as soon as the new one is', () async {
      await shownBefore(['Old', 'Both']);
      await start();
      server
        ..albums = [_album('New'), _album('Both')]
        ..slow = true;
      await show(recent);
      expect(problems, isEmpty);
      expect(names(recent), ['Old', 'Both']);
      expect(container.read(recent).isLoading, isTrue, reason: 'it still says more is coming');
      await answer();
      expect(names(recent), ['New', 'Both']);
      expect(container.read(recent).isLoading, isFalse);
    });

    test("doesn't pass off old favorites and plays as the current ones", () async {
      await shownBefore(['Old']);
      await start();
      server.slow = true;
      await show(recent);
      final item = (container.read(recent).items!.single as FinampPlayableDto).item;
      expect(item.userData, isNull);
      expect(item.childCount, 7);
      expect(item.albumArtists!.single.name, 'Artist');
      expect(item.genreItems!.single.id.raw, 'disco');
      await answer();
    });

    test('stays when the server is out of reach, and is replaced once it is back', () async {
      await shownBefore(['Old']);
      SelfRepair.firstPause = const Duration(milliseconds: 30);
      await start();
      server
        ..albums = [_album('New')]
        ..error = _lost;
      await show(recent);
      expect(names(recent), ['Old']);
      expect(container.read(recent).error, _lost);
      server.error = null;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await pumpEventQueue();
      expect(names(recent), ['New']);
      expect(container.read(recent).error, isNull);
    });

    test('playing it waits for the new one, or plays the old one if that fails', () async {
      for (final fails in [false, true]) {
        await shownBefore(['Old']);
        await start();
        server
          ..albums = [_album('New')]
          ..slow = true;
        await show(recent);
        final (now, later) = container.read(recent.notifier).loadSlice(0, 1);
        expect(now, isEmpty);
        if (fails) server.error = _lost;
        await answer();
        final playing = await later!.timeout(const Duration(seconds: 5));
        expect(playing.map((it) => (it as FinampPlayableDto).item.name), [fails ? 'Old' : 'New']);
        if (!fails) await stop();
      }
    });

    test('is the one of the same library and the same user', () async {
      await shownBefore(['Mine']);
      await start(library: 'B');
      server.slow = true;
      await show(recent);
      expect(names(recent), isNull);
      await answer();
      await stop();

      await start(user: 'someone else');
      server.slow = true;
      await show(recent);
      expect(names(recent), isNull);
      await answer();
    });

    test("isn't there for a moment as another user logs in", () async {
      await shownBefore(['Mine']);
      await start();
      server.slow = true;
      await show(recent);
      expect(names(recent), ['Mine']);
      final seen = <List<String?>?>[];
      container.listen(recent, (_, _) => seen.add(names(recent)));
      container.read(_user.notifier).state = _userOf('someone else');
      await pumpEventQueue();
      expect(seen, isNotEmpty);
      expect(seen, everyElement(isNull));
      await answer();
    });

    test('played while the server is out of reach is only what is shown, as the rest may not follow on', () async {
      await shownBefore([for (var i = 0; i < homeScreenSectionItemLimit; i++) 'Old $i']);
      await start();
      server.error = _lost;
      await show(recent);
      server.error = null;
      final asked = server.asked;
      final (now, later) = container.read(recent.notifier).loadSlice(0, 100);
      expect(now, hasLength(homeScreenSectionItemLimit));
      expect(later, isNull);
      expect(server.asked, asked);
    });

    test('is not used offline, where the downloads are', () async {
      await shownBefore(['Old']);
      await start();
      server.slow = true;
      await show(recent);
      expect(names(recent), ['Old']);
      FinampSetters.setIsOffline(true);
      await pumpEventQueue();
      expect(names(recent) ?? [], isNot(contains('Old')));
      FinampSetters.setIsOffline(false);
      await answer();
    });

    test('is asked for right away, without asking for the library first', () async {
      await start();
      await show(recent);
      expect(server.asked, 1);
      expect(server.itemsAsked, isEmpty);
    });
  });

  group("a playlist's section on Home", () {
    final section = HomeScreenSectionConfiguration(
      base: CollectionHomeSection(
        itemId: const BaseItemId('playlist'),
        libraryId: currentLibraryPlaceholder,
        contentType: ContentType.inPlaylistOrAlbum,
      ),
      sortConfig: const SortAndFilterConfiguration(
        sortBy: SortBy.defaultOrder,
        sortOrder: SortOrder.ascending,
        filters: {},
      ),
    );

    BaseItemDto song(String name) => BaseItemDto(id: BaseItemId(name), name: name, type: 'Audio');

    /// The names of the songs Home shows for it, or null if there are none to show.
    Future<List<String?>?> shown() async {
      container.listen(resolveSectionProvider(section), (_, _) {});
      await pumpEventQueue();
      final displayable = container.read(resolveSectionProvider(section)).valueOrNull;
      if (displayable == null) return null;
      final paged = pagedContentProvider(displayable);
      await show(paged);
      return names(paged);
    }

    setUp(() async {
      await start();
      server
        ..type = 'Playlist'
        ..albums = [for (var i = 0; i < 40; i++) song('Old $i')];
      expect(await shown(), hasLength(40));
      await stop();
      await start();
      server.type = 'Playlist';
    });

    test('is there at once too, and replaced as soon as the new one is', () async {
      server
        ..albums = [song('New')]
        ..slow = true;
      expect(await shown(), [for (var i = 0; i < homeScreenSectionItemLimit; i++) 'Old $i']);
      await answer();
      await answer();
      expect(await shown(), ['New']);
    });

    test("in random order isn't shown from last time and then shuffled, unless there's nothing newer", () async {
      final shuffled = HomeScreenSectionConfiguration(
        base: section.base,
        sortConfig: const SortAndFilterConfiguration(
          sortBy: SortBy.random,
          sortOrder: SortOrder.ascending,
          filters: {},
        ),
      );
      Future<PagedContentProvider> open() async {
        container.listen(resolveSectionProvider(shuffled), (_, _) {});
        await pumpEventQueue();
        final paged = pagedContentProvider(container.read(resolveSectionProvider(shuffled)).valueOrNull!);
        await show(paged);
        return paged;
      }

      server.albums = [for (var i = 0; i < 40; i++) song('Old $i')];
      final before = names(await open())!.take(homeScreenSectionItemLimit).toList();
      await stop();

      await start();
      server
        ..type = 'Playlist'
        ..albums = [song('New')]
        ..slow = true;
      final paged = await open();
      expect(names(paged), isNull);
      server.error = _lost;
      await answer();
      expect(names(paged), before);
      server
        ..error = null
        ..slow = true;
      SelfRepair.instance.retryNow();
      await pumpEventQueue();
      expect(names(paged), before, reason: 'no flicker while it tries again');
      await answer();
      await answer();
      expect(names(paged), ['New']);
    });

    test('repairs itself when the server was out of reach, down to what it is made from', () async {
      SelfRepair.firstPause = const Duration(milliseconds: 30);
      // Nothing saved either, as the first time.
      await stop();
      file.deleteSync();
      await start();
      server
        ..type = 'Playlist'
        ..albums = [song('New')]
        ..error = _lost;
      expect(await shown(), isNull);
      expect(container.read(resolveSectionProvider(section)).hasError, isTrue);
      server.error = null;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(await shown(), ['New']);
    });

    test("isn't shown from last time once the playlist is gone", () async {
      server.error = chopper.ChopperHttpException(chopper.Response<Object>(http.Response('', 404), null));
      await shown();
      await pumpEventQueue();
      expect(container.read(resolveSectionProvider(section)).hasError, isTrue);
    });
  });

  group('a list in random order', () {
    test("opens with another selection than last time, which doesn't change under the finger", () async {
      await start();
      server.albums = [_album('First')];
      await show(random);
      await stop();

      await start();
      server.albums = [_album('Second')];
      await show(random);
      expect(names(random), ['First'], reason: 'the only one there is');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await pumpEventQueue();
      expect(names(random), ['First'], reason: 'the new selection is for the next time');
      expect(server.asked, 1);
      await stop();

      await start();
      server.albums = [_album('Third')];
      await show(random);
      expect(names(random), ['Second']);
    });

    test("stays while it's tried again, refreshed without a connection", () async {
      await start();
      server.albums = [_album('First')];
      await show(random);
      server.error = _lost;
      container.read(random.notifier).refresh(byHand: true);
      await pumpEventQueue();
      await show(random);
      expect(names(random), ['First']);
      server
        ..error = null
        ..albums = [_album('Second')]
        ..slow = true;
      SelfRepair.instance.retryNow();
      await pumpEventQueue();
      expect(names(random), ['First']);
      await answer();
      expect(names(random), ['Second']);
    });

    test('is a new one when refreshed by hand', () async {
      await start();
      server.albums = [_album('First')];
      await show(random);
      await stop();

      await start();
      server.albums = [_album('Second')];
      await show(random);
      expect(names(random), ['First']);
      server.albums = [_album('Third')];
      container.read(random.notifier).refresh(byHand: true);
      await pumpEventQueue();
      await show(random);
      expect(names(random), ['Third']);
    });
  });

  group('the file', () {
    test('is gone once nobody is logged in', () async {
      await start();
      container.read(homeCacheProvider).value!.saveItem(_album('Mine'));
      await container.read(homeCacheProvider).value!.write();
      expect(file.existsSync(), isTrue);
      container.read(_user.notifier).state = null;
      await container.read(homeCacheProvider.future);
      expect(file.existsSync(), isFalse);
    });

    test('isn\'t written by the last user once another is logged in', () async {
      await start();
      final mine = container.read(homeCacheProvider).value!;
      mine.saveItem(_album('Mine'));
      container.read(_user.notifier).state = _userOf('someone else');
      await container.read(homeCacheProvider.future);
      await mine.write();
      if (file.existsSync()) expect(file.readAsStringSync(), isNot(contains('Mine')));
    });

    test('damaged, or from another version, is like none', () async {
      for (final text in [
        '{"version": 1, "us',
        '[]',
        '{"version": 99, "user": "server me", "lists": {}, "items": {}}',
      ]) {
        file.writeAsStringSync(text);
        final cache = await HomeCache.open(file, 'server me');
        expect(cache.item(const BaseItemId('Mine')), isNull);
        cache.saveItem(_album('Mine'));
        await cache.write();
        expect((await HomeCache.open(file, 'server me')).item(const BaseItemId('Mine'))!.item.name, 'Mine');
      }
      await start();
    });

    test('a list in it that can\'t be read is left out, and the rest is kept', () async {
      final cache = await HomeCache.open(file, 'server me')
        ..saveList('good', [_album('Good')])
        ..saveList('bad', [_album('Bad')]);
      await cache.write();
      final json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      ((json['lists'] as Map)['bad'] as Map)['items'] = [
        {'Id': 5},
      ];
      file.writeAsStringSync(jsonEncode(json));
      final read = await HomeCache.open(file, 'server me');
      expect(read.list('bad'), isNull);
      expect(read.list('good')!.single.name, 'Good');
      await start();
    });

    test("doesn't grow: the oldest lists and items go", () async {
      final cache = await HomeCache.open(file, 'server me');
      for (var i = 0; i < 100; i++) {
        cache
          ..saveList('list$i', [_album('$i')])
          ..saveItem(_album('$i'));
      }
      await cache.write();
      final json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      expect((json['lists'] as Map).keys, [for (var i = 100 - HomeCache.maxLists; i < 100; i++) 'list$i']);
      expect(json['items'] as Map, hasLength(HomeCache.maxItems));
      await start();
    });
  });

  group("a queue's song on Home", () {
    const song = BaseItemId('song');

    test('is asked for once a day, not at every start', () async {
      await start();
      container.listen(homeItemProvider(song), (_, _) {});
      await pumpEventQueue();
      expect(container.read(homeItemProvider(song))!.name, 'Item song');
      await stop();

      await start();
      container.listen(homeItemProvider(song), (_, _) {});
      expect(container.read(homeItemProvider(song))!.name, 'Item song');
      await pumpEventQueue();
      expect(server.itemsAsked, isEmpty);
      await stop();

      // Two days later.
      final json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      final saved = (json['items'] as Map)['song'] as Map;
      saved['at'] = (saved['at'] as int) - const Duration(days: 2).inMilliseconds;
      file.writeAsStringSync(jsonEncode(json));
      await start();
      server.slow = true;
      container.listen(homeItemProvider(song), (_, _) {});
      await pumpEventQueue();
      expect(container.read(homeItemProvider(song))!.name, 'Item song', reason: 'until the new one is there');
      expect(server.itemsAsked, [song]);

      // And it's been deleted.
      server.error = chopper.ChopperHttpException(chopper.Response<Object>(http.Response('', 404), null));
      await answer();
      expect(container.read(homeItemProvider(song)), isNull);
    });
  });

  test('a random order shows nothing twice, and ends once a page has nothing new', () async {
    await start();
    final all = [for (var i = 0; i < 150; i++) _album('$i')];
    server.drawn = [all.sublist(0, 100), all.sublist(50), all.sublist(20, 120), all];
    container.listen(random, (_, _) {});
    final pages = container.read(random.notifier);
    for (final (shown, more) in [(100, true), (150, true), (150, false)]) {
      pages.newPage();
      await pumpEventQueue();
      expect(names(random), hasLength(shown));
      expect(names(random)!.toSet(), hasLength(shown));
      expect(container.read(random).hasNextPage, more);
    }
    server.drawn = null;
  });

  test('some songs of a genre are drawn from all of it', () async {
    await start();
    GetIt.instance.registerSingleton<FinampUserHelper>(_Users());
    final genre = Genre<Track>(
      BaseItemDto(id: const BaseItemId('disco'), name: 'Disco', type: 'MusicGenre'),
      sortConfig: ResolvedSortConfig.defaultSort,
      type: GenreChildType.tracks,
      library: currentLibraryPlaceholder,
    );
    final shuffled = toShuffle(genre);
    container.listen(getPlayableSliceProvider(item: shuffled, startingOffset: 0), (_, _) {});
    await container.read(getPlayableSliceProvider(item: shuffled, startingOffset: 0).future);
    expect(server.sortBy, 'Random');
    expect((shuffled as Genre).getMusicScreenRequest().sortConfig.genreFilter?.id, genre.item.id);
    // Anything else plays as it's shown.
    final album = Album.fromItem(_album('x'));
    expect(toShuffle(album), same(album));
  });

  for (final count in [7, 19, 20, 25]) {
    test('a row of $count genres plays all of them, each its share', () async {
      await start();
      GetIt.instance.registerSingleton<FinampUserHelper>(_Users());
      final row = MusicScreenPlayable(
        tab: ContentType.genres,
        library: currentLibraryPlaceholder,
        source: QueueItemSource.rawId(
          type: QueueItemSourceType.homeScreenSection,
          name: const QueueItemSourceName(type: QueueItemSourceNameType.preTranslated, pretranslatedName: 'Genres'),
          id: 'genres',
        ),
        sortConfig: ResolvedSortConfig.defaultSort,
      );
      BaseItemDto song(int genre, int i) =>
          BaseItemDto(id: BaseItemId('$genre-$i'), name: 'Song', type: 'Audio', artists: ['$genre']);
      server.drawn = [
        [for (var i = 0; i < count; i++) BaseItemDto(id: BaseItemId('genre$i'), name: 'Genre $i', type: 'MusicGenre')],
        for (var genre = 0; genre < count; genre++) [for (var i = 0; i < 400; i++) song(genre, i)],
      ];
      final provider = getPlayableSliceProvider(item: row as FinampPlayable, startingOffset: 0);
      container.listen(provider, (_, _) {});
      final played = (await (await container.read(provider.future)).resolve()).items;
      expect(played.map((song) => song.artists!.single).toSet(), hasLength(count));
      expect(played.length, inInclusiveRange(200, 300));
      server.drawn = null;
    });
  }
}
