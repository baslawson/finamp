// Search, artist and genre pages opened without a connection: they load by themselves once there is one.
import 'dart:async';
import 'dart:io';

import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/screens/library_search_screen.dart';
import 'package:finamp/services/artist_content_provider.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/genre_screen_provider.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/network_status.dart';
import 'package:finamp/services/self_repair.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';

BaseItemDto _item(String name, String type) => BaseItemDto(id: BaseItemId(name), name: name, type: type);

class _User extends Fake implements FinampUserHelper {
  @override
  FinampUser? get currentUser => null;
}

class _Downloads extends Fake implements DownloadsService {
  @override
  Stream<void> get catalogChanges => const Stream.empty();
  @override
  Stream<void> get offlineDeletesStream => const Stream.empty();
}

class _Server extends Fake implements JellyfinApiHelper {
  /// The types that fail, or all of them.
  bool Function(String? type) fails = (_) => false;
  int asked = 0;

  Future<List<BaseItemDto>> _answer(Invocation invocation) async {
    asked++;
    final type = invocation.namedArguments[#includeItemTypes] as String?;
    if (fails(type)) throw const SocketException('Failed host lookup');
    return [_item('Found', type ?? 'Audio')];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => switch (invocation.memberName) {
    #getItems => _answer(invocation).then<List<BaseItemDto>?>((items) => items),
    #getItemsWithTotalRecordCount => _answer(
      invocation,
    ).then((items) => QueryResult_BaseItemDto(items: items, totalRecordCount: 1, startIndex: 0)),
    _ => super.noSuchMethod(invocation),
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final server = _Server();
  late ProviderContainer container;

  setUpAll(() async {
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
    final folder = await Directory.systemTemp.createTemp('finamp-pages-');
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
    container = ProviderContainer();
    GetIt.instance
      ..registerSingleton<ProviderContainer>(container)
      ..registerSingleton<FinampUserHelper>(_User())
      ..registerSingleton<DownloadsService>(_Downloads())
      ..registerSingleton<JellyfinApiHelper>(server);
    await container.read(finampSettingsProvider.future);
    NetworkStatus.hasNetwork = () async => true;
    NetworkStatus.changes = () => const Stream.empty();
    SelfRepair.firstPause = const Duration(milliseconds: 200);
    SelfRepair.longestPause = const Duration(milliseconds: 200);
  });
  setUp(() {
    server
      ..asked = 0
      ..fails = (_) => true;
  });

  Future<void> comesBack<T>(ProviderListenable<AsyncValue<T>> provider) async {
    final page = container.listen(provider, (_, _) {});
    addTearDown(page.close);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(page.read().hasError, isTrue);
    server.fails = (_) => false;
    await Future<void>.delayed(const Duration(milliseconds: 900));
    expect(page.read().error, isNull);
    expect(page.read().hasValue, isTrue);
  }

  test("an artist's top songs", () => comesBack(getArtistTracksSectionProvider(artist: _item('A', 'MusicArtist'))));
  for (final type in [BaseItemDtoType.track, BaseItemDtoType.album, BaseItemDtoType.artist]) {
    test('the ${type.name}s of a genre', () => comesBack(genreCuratedItemsProvider(_item('G', 'MusicGenre'), type, null)));
  }
  for (final category in [null, ...LibrarySearchCategory.values]) {
    test('a search in ${category?.name ?? 'everything'}', () async {
      await comesBack(librarySearchProvider((query: 'found', category: category)));
    });
  }

  test('a search of which a part failed shows the rest', () async {
    server.fails = (type) => type == BaseItemDtoType.playlist.jellyfinName;
    final search = container.listen(librarySearchProvider((query: 'found it', category: null)).future, (_, _) {});
    addTearDown(search.close);
    final results = (await search.read()).byCategory;
    expect(results[LibrarySearchCategory.playlists], isEmpty);
    expect(results[LibrarySearchCategory.albums], hasLength(1));
  });

  test("a failed search isn't kept once nobody looks at it", () async {
    final provider = librarySearchProvider((query: 'gone', category: null));
    final search = container.listen(provider, (_, _) {});
    await Future<void>.delayed(const Duration(milliseconds: 50));
    search.close();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(container.exists(provider), isFalse);
  });
}
