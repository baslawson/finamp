// Asking for music by voice, in the car: what plays, and that it stays on.
import 'dart:io';

import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/services/android_auto_helper.dart';
import 'package:finamp/services/audio_service_helper.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';

BaseItemDto _item(String type, String name) => BaseItemDto(id: BaseItemId(name), name: name, type: type);

/// A song on a compilation.
BaseItemDto _by(String artist, [String? title]) => BaseItemDto(
  id: BaseItemId('${title ?? 'song'} by $artist'),
  name: title ?? 'song by $artist',
  type: 'Audio',
  artists: [artist],
  artistItems: [NameIdPair(name: artist, id: BaseItemId(artist))],
  albumArtists: [NameIdPair(name: 'Various Artists', id: const BaseItemId('various'))],
);

class _User extends Fake implements FinampUserHelper {
  @override
  FinampUser? get currentUser => null;
}

class _Server extends Fake implements JellyfinApiHelper {
  /// Song names by playlist.
  Map<String, List<String>> playlists = {};
  List<String> songs = [];

  /// Songs with an artist.
  List<BaseItemDto> credited = [];

  /// A search that fails.
  String? failing;

  @override
  Future<BaseItemDto> getItemById(BaseItemId itemId) async => _item('Audio', itemId.raw);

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
    if (parentItem?.type == 'Playlist') return [for (final song in playlists[parentItem!.name]!) _item('Audio', song)];
    if (searchTerm == failing) throw const SocketException('Connection reset by peer');
    final names = includeItemTypes == 'Playlist' ? playlists.keys : songs;
    return [
      if (includeItemTypes == 'Audio')
        for (final song in credited)
          if (song.name!.toLowerCase().contains(searchTerm!.toLowerCase())) song,
      for (final name in names)
        if (name.toLowerCase().contains(searchTerm!.toLowerCase())) _item(includeItemTypes!, name),
    ].take(limit!).toList();
  }
}

class _Downloads extends Fake implements DownloadsService {
  /// What a search finds, and what's in the list that plays.
  List<String> found = [], all = [];
  List<String> playlists = [];

  @override
  dynamic noSuchMethod(Invocation invocation) => switch (invocation.memberName) {
    #getAllCollections when invocation.namedArguments[#nameFilter] == null => Future.value([
      // Like the real one, without a type also those that have nothing downloaded.
      for (final type in (invocation.namedArguments[#includeItemTypes] as List<BaseItemDtoType>?) ?? [null])
        for (final name in [
          if (type == null) 'Nothing downloaded',
          if (type != BaseItemDtoType.album) ...playlists,
          if (type == BaseItemDtoType.album) 'Compilation',
        ])
          DownloadStub.fromItem(
            type: DownloadItemType.collection,
            item: _item(type == BaseItemDtoType.album ? 'MusicAlbum' : 'Playlist', name),
          ),
    ]),
    #getAllCollections => Future.value([
      for (final name in playlists)
        if (name.toLowerCase().contains((invocation.namedArguments[#nameFilter] as String).toLowerCase()))
          DownloadStub.fromItem(type: DownloadItemType.collection, item: _item('Playlist', name)),
    ]),
    #getCollectionInfo => Future<DownloadStub?>.value(
      DownloadStub.fromItem(
        type: DownloadItemType.collection,
        item: _item('MusicArtist', (invocation.namedArguments[#id] as BaseItemId).raw),
      ),
    ),
    #getCollectionTracks when (invocation.positionalArguments.single as BaseItemDto).name == 'Compilation' =>
      Future.value([for (final artist in ['Adele', 'Other', 'Adele']) _by(artist)]),
    #getCollectionTracks => Future.value([_item('Audio', 'Downloaded')]),
    #getAllTracks => Future.value([
      for (final name in invocation.namedArguments[#nameFilter] == null ? all : found)
        DownloadStub.fromItem(type: DownloadItemType.track, item: _item('Audio', name)),
    ]),
    _ => super.noSuchMethod(invocation),
  };
}

final _played = <String>[];

class _Queue extends Fake implements QueueService {
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #startPlayback) return super.noSuchMethod(invocation);
    final items = invocation.namedArguments[#items] as List<BaseItemDto>;
    final start = invocation.namedArguments[#startingIndex] as int? ?? 0;
    _played.add(
      '${(invocation.namedArguments[#source] as QueueItemSource).type.name}: ${items.isEmpty ? "no songs" : items[start].name}',
    );
    return Future<void>.value();
  }
}

class _Mixes extends Fake implements AudioServiceHelper {
  @override
  Future<void> startInstantMixForItem(BaseItemDto item) async =>
      _played.add('mix: ${item.artists == null ? item.name : item.id.raw}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final server = _Server(), downloads = _Downloads();
  late AndroidAutoHelper car;

  setUpAll(() async {
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
    final folder = await Directory.systemTemp.createTemp('finamp-voice-search-');
    addTearDown(() => folder.delete(recursive: true));
    Hive.init(folder.path);
    await (await Hive.openBox<FinampSettings>('FinampSettings')).put(
      'FinampSettings',
      FinampSettings(
        downloadLocations: [],
        downloadLocationsMap: {},
        tabSortBy: {ContentType.tracks: SortBy.sortName},
        tabSortOrder: {ContentType.tracks: SortOrder.ascending},
        homeScreenConfiguration: const FinampHomeScreenConfiguration(actions: [], sections: []),
        gridImageSize: 130,
        homeScreenImageSize: 90,
        deviceId: 'test',
      ),
    );
    final container = ProviderContainer();
    GetIt.instance
      ..registerSingleton<ProviderContainer>(container)
      ..registerSingleton<FinampUserHelper>(_User())
      ..registerSingleton<JellyfinApiHelper>(server)
      ..registerSingleton<DownloadsService>(downloads)
      ..registerSingleton<QueueService>(_Queue())
      ..registerSingleton<AudioServiceHelper>(_Mixes());
    await container.read(finampSettingsProvider.future);
    car = AndroidAutoHelper();
  });
  setUp(() {
    _played.clear();
    server
      ..songs = ['Chill', 'Yesterday', 'Road to nowhere']
      ..playlists = {
        'Chilled evenings': ['Evening'],
        'Chill': ['First', 'Second'],
        "Yesterday's hits": ['Hit'],
        'Summer party': ['Sun'],
        'Party Playlist': ['Dance'],
        'Empty road': [],
        'Road playlist 2024': ['Drive'],
      };
  });

  Future<List<String>> ask(String what) async {
    await car.playFromSearch(AndroidAutoSearchQuery(what, null));
    return _played;
  }

  test('a playlist by its name plays, and stays on', () async => expect(await ask('chill'), ['playlist: First']));
  test('a song goes before a playlist that only has it in its name', () async {
    expect(await ask('Yesterday'), ['mix: Yesterday']);
  });
  test('without such a song, that playlist plays', () async => expect(await ask('evening'), ['playlist: Evening']));
  test('saying "playlist" means one, even when a song has the same name', () async {
    expect(await ask('playlist yesterday'), ['playlist: Hit']);
  });
  test('saying "playlist" finds the one of exactly that name first', () async {
    expect(await ask('chill playlist'), ['playlist: First']);
    _played.clear();
    expect(await ask('party playlist'), ['playlist: Dance']);
  });
  test('saying "playlist" also finds it within the name', () async {
    expect(await ask('road playlist 2024'), ['playlist: Drive']);
  });
  test('the playlist of exactly that name plays without looking for others', () async {
    server
      ..failing = 'party'
      ..songs = ['Party playlist song'];
    expect(await ask('party playlist'), ['playlist: Dance']);
    server.failing = null;
  });
  test('an empty playlist leaves it to a song', () async {
    server.songs.add('Empty road');
    expect(await ask('empty road'), ['mix: Empty road']);
  });
  test('tapping a song in a list plays it, with songs like it', () async {
    for (final parent in [MediaItemParentType.collection, MediaItemParentType.instantMix]) {
      _played.clear();
      await car.playFromMediaId(
        MediaItemId(
          contentType: ContentType.tracks,
          parentType: parent,
          parentId: const BaseItemId('Album'),
          itemId: const BaseItemId('Yesterday'),
        ),
      );
      expect(_played, ['mix: Yesterday']);
    }
  });
  test('a title and artist find the song, also without its album', () async {
    server.credited = [_by('Lionel Richie', 'Hello'), _by('Adele', 'Hello')];
    addTearDown(() => server.credited = []);
    for (final album in [null, '25']) {
      _played.clear();
      await car.playFromSearch(
        AndroidAutoSearchQuery('hello adele', {
          'android.intent.extra.title': 'Hello',
          'android.intent.extra.artist': 'Adele',
          'android.intent.extra.album': ?album,
        }),
      );
      expect(_played, ['mix: Hello by Adele']);
    }
  });
  test('a search is taken for an earlier voice request only when it asks for the same', () {
    final asked = AndroidAutoSearchQuery('hello adele', {
      'android.intent.extra.title': 'Hello',
      'android.intent.extra.artist': 'Adele',
    });
    for (final same in ['hello adele', 'Hello', 'Hello by Adele']) {
      expect(asked.isAskedBy(same), isTrue, reason: same);
    }
    for (final other in ['Hello Goodbye', 'Adele', '', 'hello adele live']) {
      expect(asked.isAskedBy(other), isFalse, reason: other);
    }
    expect(AndroidAutoSearchQuery('hello', null).isAskedBy('hello'), isFalse);
  });
  test('nothing found plays nothing', () async => expect(await ask('something else'), isEmpty));

  group('offline', () {
    setUp(() => FinampSetters.setIsOffline(true));
    tearDown(() => FinampSetters.setIsOffline(false));

    test("a found song plays, also when it's missing from the list around it", () async {
      downloads
        ..found = ['Yesterday']
        ..all = ['Another', 'Yesterday'];
      expect(await ask('yesterday'), ['allTracks: Yesterday']);
      _played.clear();
      downloads.all = ['Another'];
      expect(await ask('yesterday'), ['allTracks: Yesterday']);
    });

    test('a downloaded playlist by its name plays, and stays on', () async {
      downloads
        ..playlists = ['Chilled evenings', 'Chill']
        ..found = ['Chill'];
      expect(await ask('chill'), ['playlist: Downloaded']);
      downloads.playlists = [];
    });

    Future<List<String?>> browse(ContentType type) async => [
      for (final item in await car.getBaseItems(
        MediaItemId(contentType: type, parentType: MediaItemParentType.rootCollection),
      ))
        item.name,
    ];

    test('the lists in the car have what is downloaded, sorted', () async {
      downloads
        ..all = ['Yesterday', 'Another']
        ..playlists = ['Chilled evenings', 'Chill'];
      expect(await browse(ContentType.tracks), ['Another', 'Yesterday']);
      expect(await browse(ContentType.playlists), ['Chill', 'Chilled evenings']);
      downloads.playlists = [];
    });

    test("an artist's songs are only theirs, also on a compilation", () async {
      final songs = await car.getBaseItems(
        MediaItemId(
          contentType: ContentType.performingArtists,
          parentType: MediaItemParentType.collection,
          itemId: const BaseItemId('Adele'),
        ),
      );
      expect(songs.map((song) => song.name), ['song by Adele', 'song by Adele']);
    });

    test("a song that isn't downloaded doesn't start another", () async {
      downloads.all = ['Another'];
      await car.playFromMediaId(
        MediaItemId(
          contentType: ContentType.tracks,
          parentType: MediaItemParentType.instantMix,
          itemId: const BaseItemId('Yesterday'),
        ),
      );
      expect(_played, isEmpty);
    });
  });
}
