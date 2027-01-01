// Smart playlists by play count, in a library so large that the first songs the server gives are all others.
import 'dart:io';

import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/smart_playlist_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

late Directory _folder;

class _Paths extends PathProviderPlatform {
  @override
  Future<String?> getApplicationSupportPath() async => _folder.path;
}

class _User extends Fake implements FinampUserHelper {
  @override
  String? get currentUserId => 'me';
  @override
  FinampUser? get currentUser => null;
}

/// Sorts and pages as Jellyfin does.
class _Server extends Fake implements JellyfinApiHelper {
  List<BaseItemDto> songs = [];
  int asked = 0;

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
    asked++;
    final found = [
      for (final song in songs)
        if (filters != 'IsUnplayed' || song.userData!.playCount == 0) song,
    ];
    if (sortBy == 'Random') {
      found.shuffle();
    } else {
      final down = sortOrder == 'Descending' ? -1 : 1;
      Comparable<Object> by(BaseItemDto song) =>
          (sortBy!.startsWith('PlayCount') ? song.userData!.playCount : song.premiereDate ?? '') as Comparable<Object>;
      found.sort((a, b) => down * by(a).compareTo(by(b)));
    }
    return found.skip(startIndex ?? 0).take(limit!).toList();
  }
}

BaseItemDto _song(int number, int plays) => BaseItemDto(
  id: BaseItemId('$number'),
  name: 'Song $number',
  type: 'Audio',
  artists: ['Artist $number'],
  premiereDate: '${1000 + number}-01-01T00:00:00Z',
  userData: UserItemDataDto(
    isFavorite: false,
    playCount: plays,
    playbackPositionTicks: 0,
    played: plays > 0,
    key: '$number',
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final server = _Server();

  setUpAll(() async {
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
    _folder = await Directory.systemTemp.createTemp('finamp-counts-');
    addTearDown(() => _folder.delete(recursive: true));
    PathProviderPlatform.instance = _Paths();
    SharedPreferencesAsyncPlatform.instance = InMemorySharedPreferencesAsync.empty();
    Hive.init(_folder.path);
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
    final container = ProviderContainer();
    GetIt.instance
      ..registerSingleton<ProviderContainer>(container)
      ..registerSingleton<JellyfinApiHelper>(server)
      ..registerSingleton<FinampUserHelper>(_User());
    await container.read(finampSettingsProvider.future);
    FinampSetters.setShuffleRandomness(0);
  });
  setUp(() => server.asked = 0);

  Future<List<int>> found(PlayCountRule rule, SmartPlaylistOrder order, {int size = 25}) async => [
    for (final track in await SmartPlaylistService.tracks(
      SmartPlaylist(id: '1', name: 'Mine', playCount: rule, order: order, size: size),
    ))
      int.parse(track.id.raw),
  ];

  // Songs 0-4 were never played, 5-1999 five times, 2000-2029 twenty times or more.
  void library() => server.songs = [
    for (var number = 0; number < 2030; number++)
      _song(
        number,
        number < 5
            ? 0
            : number < 2000
            ? 5
            : number - 1980,
      ),
  ];

  for (final order in SmartPlaylistOrder.values) {
    test('all songs that were never played are found, ${order.name}', () async {
      library();
      expect(await found(PlayCountRule.never, order), unorderedEquals([0, 1, 2, 3, 4]));
    });

    test('those rarely played too, ${order.name}', () async {
      library();
      // At random is a new draw each time, so all five may take longer than it's worth.
      final songs = await found(PlayCountRule.rarely, order);
      if (order == SmartPlaylistOrder.random) {
        expect(songs.toSet().difference({0, 1, 2, 3, 4}), isEmpty);
      } else {
        expect(songs, unorderedEquals([0, 1, 2, 3, 4]));
      }
    });

    test('those often played too, ${order.name}', () async {
      library();
      final songs = await found(PlayCountRule.often, order, size: 30);
      expect(songs, unorderedEquals([for (var number = 2000; number < 2030; number++) number]));
      expect(server.asked, 1);
    });
  }

  test('the ones often played come in the order asked for', () async {
    library();
    expect((await found(PlayCountRule.often, SmartPlaylistOrder.mostPlayed)).take(3), [2029, 2028, 2027]);
    expect((await found(PlayCountRule.often, SmartPlaylistOrder.leastPlayed)).take(3), [2000, 2001, 2002]);
    expect((await found(PlayCountRule.often, SmartPlaylistOrder.newestRelease)).take(3), [2029, 2028, 2027]);
    expect((await found(PlayCountRule.often, SmartPlaylistOrder.oldestRelease)).take(3), [2000, 2001, 2002]);
  });

  test('more than a page of songs played often', () async {
    server.songs = [for (var number = 0; number < 1200; number++) _song(number, 1300 - number)];
    expect((await found(PlayCountRule.often, SmartPlaylistOrder.leastPlayed)).first, 1199);
    expect(server.asked, 3);
  });

  test('songs with only a year are in place', () async {
    final songs = [_song(1, 30), _song(2, 20), _song(3, 10)];
    songs[0].premiereDate = null;
    songs[0].productionYear = 1999;
    songs[1].premiereDate = '2005-05-01T00:00:00Z';
    songs[2].premiereDate = null;
    songs[2].productionYear = 2020;
    server.songs = songs;
    expect(await found(PlayCountRule.often, SmartPlaylistOrder.newestRelease), [3, 2, 1]);
    expect(await found(PlayCountRule.often, SmartPlaylistOrder.oldestRelease), [1, 2, 3]);
  });

  test('the newest of very many songs played often is found', () async {
    server.songs = [for (var number = 0; number < 6000; number++) _song(number, 7000 - number)];
    expect((await found(PlayCountRule.often, SmartPlaylistOrder.newestRelease)).first, 5999);
  });

  test('shuffling picks from the first songs of the order, not from all', () async {
    server.songs = [for (var number = 0; number < 3000; number++) _song(number, 5000 - number)];
    FinampSetters.setShuffleRandomness(100);
    addTearDown(() => FinampSetters.setShuffleRandomness(0));
    expect(await found(PlayCountRule.often, SmartPlaylistOrder.mostPlayed), everyElement(lessThan(100)));
    server.songs = [for (var number = 0; number < 3000; number++) _song(number, 2)];
    expect(await found(PlayCountRule.rarely, SmartPlaylistOrder.oldestRelease), everyElement(lessThan(100)));
  });

  test('at random, it is not the same songs each time', () async {
    server.songs = [for (var number = 0; number < 400; number++) _song(number, 20)];
    final first = await found(PlayCountRule.often, SmartPlaylistOrder.random);
    expect(first, hasLength(25));
    expect(await found(PlayCountRule.often, SmartPlaylistOrder.random), isNot(unorderedEquals(first)));
  });

  test('without a rule it asks once, for no more than it needs', () async {
    library();
    expect(await found(PlayCountRule.any, SmartPlaylistOrder.oldestRelease, size: 3), [0, 1, 2]);
    expect(server.asked, 1);
  });
}
