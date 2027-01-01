// What plays is kept while it plays, so closing the app loses at most the last half minute of it.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/offline_listen_helper.dart';
import 'package:finamp/services/playback_history_service.dart';
import 'package:finamp/services/playon_service.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import 'player_harness.dart';

class _Server extends Fake implements JellyfinApiHelper {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw const SocketException('No connection');
}

class _Listens extends Fake implements OfflineListenLogHelper {
  @override
  Future<void> logOfflineListen(MediaItem item, [DateTime? at]) async {}
}

class _PlayOn extends Fake implements PlayOnService {
  @override
  bool get isControlled => false;
}

void main() {
  setUpAll(() async {
    await setUpEverything();
    GetIt.instance
      ..registerSingleton<JellyfinApiHelper>(_Server())
      ..registerSingleton<OfflineListenLogHelper>(_Listens())
      ..registerSingleton<PlayOnService>(_PlayOn());
  });
  tearDownAll(() => folder.delete(recursive: true));

  test('from when it counts for Last.fm, and again when it pauses', () async {
    FinampSetters.setIsOffline(true);
    unawaited(Future(() => runZonedGuarded(PlaybackHistoryService.new, (_, _) {})));
    final kept = File('${folder.path}/listening_log_current.json');
    Duration listened() => Duration(
      milliseconds:
          ((jsonDecode(kept.readAsStringSync()) as Map<String, dynamic>)['listen'] as Map<String, dynamic>)['ms']
              as int,
    );
    // Half of it is 33 seconds.
    final item = FinampQueueItem(
      item: MediaItem(
        id: 'a',
        title: 'a',
        duration: const Duration(seconds: 66),
        extras: {
          'itemJson': <String, dynamic>{'Id': 'a', 'Name': 'a', 'Type': 'Audio', 'RunTimeTicks': 66 * 10000000},
          'downloadedTrackPath': '/music/a.flac',
          'isOffline': true,
          'shouldTranscode': false,
        },
      ),
      source: QueueService.savedQueueSource,
    );
    await player.setQueueItems([item], initialIndex: 0, initialPosition: Duration.zero);
    unawaited(player.play());
    await wait(29000);
    expect(kept.existsSync(), isFalse);
    await wait(2500);
    expect(listened().inSeconds, 30);
    await wait(2500);
    expect(listened().inSeconds, 33);
    await wait(1500);
    await player.pause();
    await wait(200);
    expect(listened().inSeconds, 35);
  }, timeout: const Timeout(Duration(minutes: 1)));
}
