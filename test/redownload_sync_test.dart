// Downloading again with the real sync and database: only the server and the downloader underneath are stand-ins.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart' show DownloadTask;
import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/downloads_service_backend.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:isar/isar.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

BaseItemDto _item(String id, String type) => BaseItemDto(id: BaseItemId(id), name: id, type: type, sortName: id);

final _me = FinampUser(
  id: 'me',
  publicAddress: 'http://server',
  localAddress: 'http://server',
  preferLocalNetwork: false,
  isLocal: false,
  accessToken: 'token',
  serverId: 'server',
  currentViewId: const BaseItemId('Music'),
  views: {
    for (final id in ['Music', 'Kids']) BaseItemId(id): _item(id, 'CollectionFolder'),
  },
);

class _User extends Fake implements FinampUserHelper {
  @override
  FinampUser? get currentUser => _me;
  @override
  String get authorizationHeader => '';
}

/// Has the songs a, b and c, and playlists with all of them.
class _Server extends Fake implements JellyfinApiHelper {
  /// Until when it answers nothing.
  Future<void> busy = Future.value();

  BaseItemDto _byId(BaseItemId id) => _item(id.raw, id.raw.length == 1 ? 'Audio' : 'Playlist');

  @override
  String get defaultFields => '';

  @override
  Future<BaseItemDto?> getItemByIdBatched(BaseItemId itemId, [String? fields]) async {
    await busy;
    return _byId(itemId);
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
  }) async {
    await busy;
    return itemIds?.map(_byId).toList() ?? [for (final id in 'abc'.split('')) _item(id, 'Audio')];
  }

  @override
  Uri getTrackDownloadUrl({required BaseItemDto item, required DownloadProfile? transcodingProfile}) =>
      Uri.parse('http://server/${item.id}');
}

/// The database's own library, as the app for Linux has it.
String _library() {
  final config = jsonDecode(File('.dart_tool/package_config.json').readAsStringSync()) as Map<String, dynamic>;
  final package = (config['packages'] as List).cast<Map<String, dynamic>>().firstWhere(
    (it) => it['name'] == 'isar_flutter_libs',
  );
  return File.fromUri(Uri.parse('${package['rootUri']}/linux/libisar.so')).path;
}

void main() {
  var possible = true;
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory folder;
  late Isar isar;
  late DownloadsService downloads;
  final server = _Server();
  final profile = DownloadProfile(transcodeCodec: FinampTranscodingCodec.original, downloadLocationId: 'here');

  DownloadStub track(String id) => DownloadStub.fromItem(type: DownloadItemType.track, item: _item(id, 'Audio'));
  DownloadStub collection(String id, String type) =>
      DownloadStub.fromItem(type: DownloadItemType.collection, item: _item(id, type));
  File fileOf(String id) => File('${folder.path}/songs/$id.mp3');
  DownloadItem item(DownloadStub stub) => isar.downloadItems.getSync(stub.isarId)!;

  void put(DownloadStub stub, {List<DownloadStub> requires = const [], List<DownloadStub> info = const []}) {
    isar.writeTxnSync(() {
      final item = stub.asItem(profile)
        ..state = DownloadItemState.complete
        ..isarViewId = stub.type == DownloadItemType.track ? 'Kids' : null;
      if (stub.type == DownloadItemType.track) {
        item
          ..path = 'songs/${stub.id}.mp3'
          ..fileTranscodingProfile = profile;
        fileOf(stub.id)
          ..createSync(recursive: true)
          ..writeAsStringSync('old');
      }
      isar.downloadItems.putSync(item);
      item.requires.addAll(requires.map((it) => isar.downloadItems.getSync(it.isarId)!));
      item.requires.saveSync();
      item.info.addAll(info.map((it) => isar.downloadItems.getSync(it.isarId)!));
      item.info.saveSync();
    });
  }

  Future<void> until(bool Function() done) async {
    final waited = Stopwatch()..start();
    while (!done()) {
      if (waited.elapsed > const Duration(seconds: 10)) fail('nothing happened');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  final songs = [for (final id in 'abc'.split('')) track(id)];

  setUpAll(() async {
    SharedPreferencesAsyncPlatform.instance = InMemorySharedPreferencesAsync.empty();
    await Isar.initializeIsarCore(libraries: {Abi.linuxX64: _library()});
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
    folder = await Directory.systemTemp.createTemp('finamp-redownload-sync-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('com.bbflight.background_downloader'),
      (_) async => null,
    );
    Hive.init(folder.path);
    final here = DownloadLocation(
      name: 'here',
      relativePath: folder.path,
      id: 'here',
      baseDirectory: DownloadLocationType.external,
    );
    await here.updateCurrentPath();
    final box = await Hive.openBox<FinampSettings>('FinampSettings');
    await box.put(
      'FinampSettings',
      FinampSettings(
        downloadLocations: [],
        downloadLocationsMap: {'here': here},
        tabSortBy: {},
        tabSortOrder: {},
        homeScreenConfiguration: const FinampHomeScreenConfiguration(actions: [], sections: []),
        gridImageSize: 130,
        homeScreenImageSize: 90,
        deviceId: 'test',
      ),
    );
    isar = await Isar.open([DownloadItemSchema, IsarTaskDataSchema, DownloadedLyricsSchema], directory: folder.path);
    GetIt.instance
      ..registerSingleton<Isar>(isar)
      ..registerSingleton<ProviderContainer>(ProviderContainer())
      ..registerSingleton<FinampUserHelper>(_User())
      ..registerSingleton<JellyfinApiHelper>(server);
    await GetIt.instance<ProviderContainer>().read(finampSettingsProvider.future);
    downloads = DownloadsService();
  });

  setUp(() {
    isar.writeTxnSync(isar.clearSync);
    for (final it in DownloadItemState.values) {
      downloads.downloadStatuses[it] = 0;
    }
    songs.forEach(put);
    put(collection('other', 'Playlist'));
    put(collection('playlist', 'Playlist'), requires: songs, info: songs);
    put(
      DownloadStub.fromId(id: const BaseItemId('Anchor'), type: DownloadItemType.anchor, name: null),
      requires: [collection('playlist', 'Playlist'), collection('other', 'Playlist')],
    );
  });

  // Nothing downloads here, nor can it be cancelled: to the next test they're done.
  tearDown(() async {
    await until(() => !downloads.syncBuffer.isRunning && !downloads.downloadTaskQueue.isRunning);
    for (final song in songs) {
      downloads.downloadTaskQueue.taskFinished(DownloadTask(taskId: '${song.isarId}', url: 'http://server'));
    }
  });

  tearDownAll(() async {
    GetIt.instance<ProviderContainer>().dispose();
    await GetIt.instance.reset();
    await isar.close(deleteFromDisk: true);
    await Hive.close();
    await folder.delete(recursive: true);
  });

  bool replaced(DownloadStub song) =>
      !fileOf(song.id).existsSync() && item(song).state != DownloadItemState.needsRedownloadComplete;

  test("a playlist's songs are all downloaded again, and stay in their own library", () async {
    unawaited(downloads.redownload(collection('playlist', 'Playlist'), stillPossible: () async => possible));
    await until(() => songs.every(replaced));
    await until(() => !downloads.syncBuffer.isRunning);
    expect([for (final song in songs) item(song).isarViewId], everyElement('Kids'));
  });

  test('asked for during a sync that has had the song already, it is done after that', () async {
    final answers = Completer<void>();
    server.busy = answers.future;
    isar.writeTxnSync(
      () => downloads.syncBuffer.addAll([track('a').isarId], [collection('other', 'Playlist').isarId], null),
    );
    unawaited(downloads.syncBuffer.executeSyncs());
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(downloads.syncBuffer.isRunning, isTrue);
    unawaited(downloads.redownload(track('a'), stillPossible: () async => possible));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(fileOf('a').existsSync(), isTrue, reason: 'it plays until its turn');
    expect(item(track('a')).state, DownloadItemState.complete);
    answers.complete();
    await until(() => replaced(track('a')));
    expect(fileOf('b').existsSync(), isTrue);
  });

  test('nothing is deleted if the server or Wi-Fi went away while it waited for a sync', () async {
    final answers = Completer<void>();
    server.busy = answers.future;
    isar.writeTxnSync(() => downloads.syncBuffer.addAll([], [collection('other', 'Playlist').isarId], null));
    unawaited(downloads.syncBuffer.executeSyncs());
    possible = false;
    addTearDown(() => possible = true);
    final asked = downloads.redownload(collection('playlist', 'Playlist'), stillPossible: () async => possible);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    answers.complete();
    await asked;
    expect([for (final song in songs) fileOf(song.id).existsSync()], everyElement(isTrue));
    expect([for (final song in songs) item(song).state], everyElement(DownloadItemState.complete));
  });

  test('an album that is there for a playlist with all of its songs has something to download again too', () async {
    final album = collection('album', 'MusicAlbum');
    put(album, info: [track('a')]);
    expect(downloads.getStatus(album, null).isDownloaded, isTrue);
    expect(await downloads.filesOf(album.isarId), [track('a').isarId]);
  });
}
