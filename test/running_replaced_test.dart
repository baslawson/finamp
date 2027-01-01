// Running mode ends when something else is played, instead of adding its songs to that.
import 'dart:convert';
import 'dart:io';

import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/music_slices.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:finamp/services/running_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import 'player_harness.dart';

class _Server extends Fake implements JellyfinApiHelper {
  @override
  dynamic noSuchMethod(Invocation invocation) => invocation.memberName == #getItems
      ? Future<List<BaseItemDto>?>.value([
          for (var i = 0; i < 40; i++)
            BaseItemDto(id: BaseItemId('s$i'), name: 's$i', type: 'Audio', artists: ['Artist $i']),
        ])
      : super.noSuchMethod(invocation);
}

class _Queue extends Queue {
  _Queue() : super(() => player);
  QueueItemSource source = QueueService.savedQueueSource;
  FinampQueueItem? current;
  int added = 0;

  @override
  FinampQueueItem? getCurrentTrack() => current;
  @override
  FinampQueueInfo getQueue() => super.getQueue()..source = source;
  @override
  Future<void> replaceUpcoming(PlayableSlice slice, {bool pinFirst = false}) async => added++;
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #startPlayback) return super.noSuchMethod(invocation);
    source = invocation.namedArguments[#source] as QueueItemSource;
    current = song('s0');
    return Future<void>.value();
  }
}

void main() {
  final running = _Queue();

  setUpAll(() async {
    await setUpEverything();
    await GetIt.instance.unregister<QueueService>();
    GetIt.instance
      ..registerSingleton<QueueService>(running)
      ..registerSingleton<JellyfinApiHelper>(_Server());
    File('${folder.path}/tempo_estimates.json').writeAsStringSync(jsonEncode({for (var i = 0; i < 40; i++) 's$i': 160}));
  });
  tearDown(RunningService.stop);
  tearDownAll(() => folder.delete(recursive: true));

  Future<void> start() async {
    await RunningService.start(manualPace: 160);
    await wait(50);
    running.added = 0;
    player.mediaItem.add(song('s1').item);
    await wait(50);
    expect((RunningService.active.value, running.added), (true, 1));
  }

  test('as soon as a song of something else plays', () async {
    await start();
    running.source = QueueService.savedQueueSource;
    player.mediaItem.add(song('other').item);
    await wait(50);
    expect((RunningService.active.value, running.added), (false, 1));
  });

  test('nothing is added while a reload has no song for a moment, and it goes on', () async {
    await start();
    running.current = null;
    player.mediaItem.add(null);
    await wait(50);
    expect((RunningService.active.value, running.added), (true, 1));
    running.current = song('s2');
    player.mediaItem.add(song('s2').item);
    await wait(50);
    expect((RunningService.active.value, running.added), (true, 2));
  });

  test('when playing was stopped it ends after a few seconds', () async {
    RunningService.mostSilentTicks = 2;
    await start();
    running.current = null;
    await wait(7000);
    expect((RunningService.active.value, running.added), (false, 1));
  });
}
