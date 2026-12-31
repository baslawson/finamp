import 'package:audio_service/audio_service.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/data_source_service.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import 'player_harness.dart' as harness;

class _Queue extends Fake implements QueueService {
  List<FinampQueueItem> songs = [];
  int reloads = 0;
  @override
  FinampQueueInfo getQueue() => FinampQueueInfo(
    id: 'q',
    previousTracks: [],
    currentTrack: songs.firstOrNull,
    nextUp: [],
    queue: songs.skip(1).toList(),
    source: QueueService.savedQueueSource,
    saveState: SavedQueueState.saving,
    sourceLibrary: null,
  );
  @override
  Future<void> reloadQueue({bool archiveQueue = false}) async => reloads++;
  @override
  FinampQueueItem? getCurrentTrack() => songs.firstOrNull;
  @override
  bool isReloadOf(String? before, String id) => false;
}

/// What's downloaded by now, which the queue doesn't know.
class _Downloads extends Fake implements DownloadsService {
  final songs = <String>{};
  @override
  DownloadItem? getTrackDownload({BaseItemDto? item, BaseItemId? id}) => !songs.contains(id!.raw)
      ? null
      : DownloadStub.fromItem(
          type: DownloadItemType.track,
          item: BaseItemDto(id: id, name: id.raw, type: 'Audio'),
        ).asItem(null);
}

FinampQueueItem _song(String name, {required bool downloaded}) => FinampQueueItem(
  item: MediaItem(
    id: name,
    title: name,
    extras: {
      'itemJson': <String, dynamic>{'Id': name, 'Name': name, 'Type': 'Audio'},
      'android.media.extra.DOWNLOAD_STATUS': downloaded ? 2 : 0,
    },
  ),
  source: QueueService.savedQueueSource,
);

void main() {
  final queue = _Queue(), downloads = _Downloads();
  setUpAll(() async {
    await harness.setUpEverything();
    GetIt.instance.unregister<QueueService>();
    GetIt.instance.registerSingleton<QueueService>(queue);
    GetIt.instance.registerSingleton<DownloadsService>(downloads);
    FinampSetters.setAutoReloadQueue(true);
    DataSourceService.create();
    await harness.wait(50);
  });
  tearDownAll(() => harness.folder.delete(recursive: true));

  Future<int> reloadsGoingOffline(List<bool> downloaded, {Set<String> since = const {}}) async {
    FinampSetters.setIsOffline(false);
    await harness.wait(50);
    queue
      ..songs = [for (final (i, is_) in downloaded.indexed) _song('$i', downloaded: is_)]
      ..reloads = 0;
    downloads.songs
      ..clear()
      ..addAll({
        for (final (i, is_) in downloaded.indexed)
          if (is_) '$i',
        ...since,
      });
    FinampSetters.setIsOffline(true);
    await harness.wait(50);
    return queue.reloads;
  }

  test('going offline with none of the queue downloaded keeps the queue', () async {
    expect(await reloadsGoingOffline([false, false, false]), 0, reason: 'it would come back empty');
  });

  test('with some downloaded it goes on with those', () async {
    expect(await reloadsGoingOffline([false, true, false]), 1);
  });

  test('songs downloaded since the queue was made count too', () async {
    expect(await reloadsGoingOffline([false, false, false], since: {'2'}), 1);
  });

  test('with all downloaded there is nothing to reload', () async {
    expect(await reloadsGoingOffline([true, true]), 0);
  });
}
