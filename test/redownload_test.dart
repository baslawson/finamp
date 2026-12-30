// Over the real database, so what's read and written is what the app would.
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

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

class _User extends Fake implements FinampUserHelper {
  @override
  FinampUser? get currentUser => null;
}

class _Server extends Fake implements JellyfinApiHelper {}

/// Only writes down what it was to download again, in place of asking the server for it.
class _Downloads extends DownloadsService {
  final resynced = <int>[];

  @override
  Future<void> resync(DownloadStub stub, BaseItemId? viewId, {bool keepSlow = false, bool forceSync = false}) async {
    resynced.add(stub.isarId);
  }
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
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory folder;
  late Isar isar;
  late _Downloads downloads;

  DownloadStub track(String id) => DownloadStub.fromItem(
    type: DownloadItemType.track,
    item: BaseItemDto(id: BaseItemId(id), name: id, type: 'Audio'),
  );
  DownloadStub collection(String id, String type) => DownloadStub.fromItem(
    type: DownloadItemType.collection,
    item: BaseItemDto(id: BaseItemId(id), name: id, type: type),
  );

  void put(DownloadStub stub, DownloadItemState state, [List<DownloadStub> requires = const []]) {
    isar.writeTxnSync(() {
      final item = stub.asItem(null)..state = state;
      isar.downloadItems.putSync(item);
      item.requires.addAll(requires.map((it) => isar.downloadItems.getSync(it.isarId)!));
      item.requires.saveSync();
    });
  }

  int count(DownloadItemState state) =>
      isar.downloadItems.filter().typeEqualTo(DownloadItemType.track).stateEqualTo(state).countSync();

  DownloadItemState state(DownloadStub stub) => isar.downloadItems.getSync(stub.isarId)!.state;

  // One for all of them: the downloader underneath can only be listened to once.
  setUpAll(() async {
    await Isar.initializeIsarCore(libraries: {Abi.linuxX64: _library()});
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
    folder = await Directory.systemTemp.createTemp('finamp-redownload-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('com.bbflight.background_downloader'),
      (_) async => null,
    );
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
    isar = await Isar.open([DownloadItemSchema, IsarTaskDataSchema, DownloadedLyricsSchema], directory: folder.path);
    GetIt.instance
      ..registerSingleton<Isar>(isar)
      ..registerSingleton<ProviderContainer>(ProviderContainer())
      ..registerSingleton<FinampUserHelper>(_User())
      ..registerSingleton<JellyfinApiHelper>(_Server());
    await GetIt.instance<ProviderContainer>().read(finampSettingsProvider.future);
    downloads = _Downloads();
  });

  setUp(() {
    isar.writeTxnSync(isar.clearSync);
    downloads.resynced.clear();
    put(track('cover'), DownloadItemState.complete);
    put(track('one'), DownloadItemState.complete, [track('cover')]);
    put(track('two'), DownloadItemState.failed, [track('cover')]);
    put(track('three'), DownloadItemState.notDownloaded);
    put(track('elsewhere'), DownloadItemState.complete);
    put(collection('album', 'MusicAlbum'), DownloadItemState.complete, [track('one'), track('two')]);
    put(collection('playlist', 'Playlist'), DownloadItemState.complete, [
      collection('album', 'MusicAlbum'),
      track('one'),
      track('three'),
    ]);
    for (final it in DownloadItemState.values) {
      downloads.downloadStatuses[it] = count(it);
    }
  });

  tearDownAll(() async {
    GetIt.instance<ProviderContainer>().dispose();
    await GetIt.instance.reset();
    await isar.close(deleteFromDisk: true);
    await Hive.close();
    await folder.delete(recursive: true);
  });

  /// The songs waiting to be downloaded, going by what's queued.
  Set<int> queued() => {
    for (final task in isar.isarTaskDatas.where().typeEqualTo(IsarTaskDataType.syncNode).findAllSync())
      (jsonDecode(task.jsonData) as Map<String, dynamic>)['stubIsarId'] as int,
  };

  test('downloading a playlist again takes every file in it, also through an album, and nothing else', () async {
    final playlist = collection('playlist', 'Playlist');
    await downloads.redownload(playlist, stillPossible: () async => true);
    expect(state(track('one')), DownloadItemState.needsRedownloadComplete, reason: 'plays until it is replaced');
    expect(state(track('cover')), DownloadItemState.needsRedownloadComplete);
    expect(state(track('two')), DownloadItemState.needsRedownload);
    expect(state(track('three')), DownloadItemState.notDownloaded);
    expect(state(track('elsewhere')), DownloadItemState.complete);
    expect(queued(), {
      for (final id in ['one', 'two', 'cover']) track(id).isarId,
    });
    expect(downloads.resynced, [playlist.isarId]);
  });

  test('one song is only that song, with its cover', () async {
    await downloads.redownload(track('one'), stillPossible: () async => true);
    expect(queued(), {track('one').isarId, track('cover').isarId});
    expect(state(track('two')), DownloadItemState.failed);
  });

  test('the counts on the downloads screen still add up', () async {
    await downloads.redownload(collection('playlist', 'Playlist'), stillPossible: () async => true);
    for (final it in [
      DownloadItemState.complete,
      DownloadItemState.failed,
      DownloadItemState.needsRedownloadComplete,
    ]) {
      expect(downloads.downloadStatuses[it], count(it), reason: it.name);
    }
  });

  test('a long playlist is marked in moments', () async {
    final songs = [for (var i = 0; i < 2000; i++) track('song$i')];
    isar.writeTxnSync(
      () => isar.downloadItems.putAllSync([
        for (final song in songs) song.asItem(null)..state = DownloadItemState.complete,
      ]),
    );
    put(collection('long', 'Playlist'), DownloadItemState.complete, songs);
    final took = Stopwatch()..start();
    await downloads.redownload(collection('long', 'Playlist'), stillPossible: () async => true);
    expect(took.elapsed, lessThan(const Duration(seconds: 10)));
    expect(queued(), hasLength(2000));
  });
}
