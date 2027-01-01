// The alarm always makes a sound: without a connection that's what is downloaded, or else the phone's own alarm sound.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/alarm_service.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import 'player_harness.dart';

const _lost = SocketException('Failed host lookup');

class _Server extends Fake implements JellyfinApiHelper {
  Future<List<BaseItemDto>?> Function() answer = () async => [];
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      invocation.memberName == #getItems ? answer() : super.noSuchMethod(invocation);
}

BaseItemDto _song(String name) => BaseItemDto(id: BaseItemId(name), name: name, type: 'Audio');

class _Downloads extends Fake implements DownloadsService {
  List<String> all = [], favorites = [], playlist = [];
  @override
  dynamic noSuchMethod(Invocation invocation) => switch (invocation.memberName) {
    #getAllTracks => Future.value([
      for (final name in invocation.namedArguments[#onlyFavorites] == true ? favorites : all)
        DownloadStub.fromItem(type: DownloadItemType.track, item: _song(name)),
    ]),
    #getCollectionInfo => Future<DownloadStub?>.value(
      playlist.isEmpty
          ? null
          : DownloadStub.fromItem(
              type: DownloadItemType.collection,
              item: BaseItemDto(id: const BaseItemId('list'), name: 'list', type: 'Playlist'),
            ),
    ),
    #getCollectionTracks => Future.value([for (final name in playlist) _song(name)]),
    _ => super.noSuchMethod(invocation),
  };
}

/// Starts what it's given in the real player.
class _Queue extends Queue {
  _Queue() : super(() => player);
  final started = <List<String>>[];
  QueueItemSource source = QueueService.savedQueueSource;
  @override
  FinampQueueInfo getQueue() => super.getQueue()..source = source;
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #startPlayback) return super.noSuchMethod(invocation);
    final names = [for (final item in invocation.namedArguments[#items] as List<BaseItemDto>) item.name!];
    started.add(names);
    source = invocation.namedArguments[#source] as QueueItemSource;
    return load(names);
  }
}

void main() {
  final server = _Server(), downloads = _Downloads();
  late _Queue queues;
  final sounds = <String>[];
  // Which alarm Android was told about.
  final times = <int?>[];
  // Android taking its time to finish one.
  var finishing = Duration.zero;
  var musics = <AlarmMusic>[];

  setUpAll(() async {
    await setUpEverything();
    await GetIt.instance.unregister<QueueService>();
    GetIt.instance
      ..registerSingleton<QueueService>(queues = _Queue())
      ..registerSingleton<JellyfinApiHelper>(server)
      ..registerSingleton<DownloadsService>(downloads);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('com.unicornsonlsd.finamp/alarm'),
      (call) async {
        if (call.method == 'load') {
          return {
            'alarms': jsonEncode([for (final (index, music) in musics.indexed) Alarm(id: index + 1, music: music)]),
          };
        }
        final awake = call.arguments is Map && (call.arguments as Map)['awake'] == true;
        sounds.add([call.method, if (awake) 'awake', if (call.method == 'snooze') call.arguments].join(' '));
        if (call.method == 'heard' || call.method == 'finish') times.add((call.arguments as Map)['at'] as int?);
        if (call.method == 'finish') await Future<void>.delayed(finishing);
        return switch (call.method) {
          'playSound' => true,
          'snooze' => 1234,
          _ => null,
        };
      },
    );
  });
  tearDownAll(() => folder.delete(recursive: true));
  setUp(() async {
    server.answer = () async => throw _lost;
    downloads
      ..all = ['one', 'two']
      ..favorites = []
      ..playlist = [];
    queues.started.clear();
    sounds.clear();
    times.clear();
    musics = [(source: AlarmSource.shuffleAll, playlistId: null, playlistName: null, aiPrompt: '', fadeMinutes: 0)];
  });
  tearDown(() async {
    await AlarmService.stop();
    FinampSetters.setIsOffline(false);
    await player.clearFinampQueueItems();
    await player.stopPlayback();
    await wait(50);
  });

  test('with a connection it plays from the server', () async {
    server.answer = () async => [_song('streamed')];
    await AlarmService.wake();
    expect(queues.started, [
      ['streamed'],
    ]);
    expect(sounds, ['waking', 'heard']);
  });

  test('without one it plays what is downloaded', () async {
    await AlarmService.wake();
    expect(queues.started.single, unorderedEquals(['one', 'two']));
    expect(sounds, ['waking', 'heard']);
  });

  test("in offline mode the server isn't asked", () async {
    server.answer = () async => fail('asked');
    FinampSetters.setIsOffline(true);
    await AlarmService.wake();
    expect(queues.started.single, unorderedEquals(['one', 'two']));
  });

  test('favorites and a playlist are preferred when downloaded', () async {
    downloads.favorites = ['favorite'];
    void set(AlarmSource source) =>
        musics = [(source: source, playlistId: 'list', playlistName: 'list', aiPrompt: '', fadeMinutes: 0)];
    set(AlarmSource.favorites);
    await AlarmService.wake();
    expect(queues.started.last, ['favorite']);
    downloads.playlist = ['first', 'second'];
    FinampSetters.setIsOffline(true);
    set(AlarmSource.playlist);
    await AlarmService.wake();
    expect(queues.started.last, ['first', 'second']);
    downloads.playlist = [];
    await AlarmService.wake();
    expect(queues.started.last, unorderedEquals(['one', 'two']));
  });

  test("without downloads it's the phone's alarm sound, until stopped", () async {
    downloads.all = [];
    await AlarmService.wake();
    expect(queues.started, isEmpty);
    expect(sounds, ['waking', 'playSound']);
    await AlarmService.stop();
    expect(sounds, ['waking', 'playSound', 'finish']);
  }, timeout: const Timeout(Duration(seconds: 40)));

  test("the phone's alarm sound stops once there is music", () async {
    downloads.all = [];
    await AlarmService.wake();
    expect(sounds, ['waking', 'playSound']);
    await load(['late']);
    expect(sounds, ['waking', 'playSound', 'heard']);
  }, timeout: const Timeout(Duration(seconds: 40)));

  test("music from the server that can't be loaded is replaced by what is downloaded", () async {
    server.answer = () async => [_song('streamed')];
    native.broken[0] = error('IO_BAD_HTTP_STATUS');
    unawaited(wait(5000).then((_) => native.broken.clear()));
    await AlarmService.wake();
    expect(queues.started, [
      ['streamed'],
      unorderedEquals(['one', 'two']),
    ]);
    expect(sounds, ['waking', 'heard']);
  }, timeout: const Timeout(Duration(seconds: 50)));

  test("what's put on after stopping the alarm isn't paused by it", () async {
    final slow = Completer<List<BaseItemDto>?>();
    server.answer = () => slow.future;
    unawaited(AlarmService.wake());
    await wait(50);
    await AlarmService.stop();
    queues.source = QueueService.savedQueueSource;
    await load(['own']);
    slow.complete([_song('late')]);
    await wait(200);
    expect(queues.started, isEmpty);
    expect(player.playbackState.value.playing, isTrue);
  });

  test('getting up at once leaves the music at full volume', () async {
    server.answer = () async => [_song('streamed')];
    musics = [(source: AlarmSource.shuffleAll, playlistId: null, playlistName: null, aiPrompt: '', fadeMinutes: 5)];
    final woken = AlarmService.wake();
    await AlarmService.wakeUp();
    await woken;
    await wait(100);
    // Not exactly 1, for the volume evening out.
    expect(native.device!.volume, greaterThan(0.9));
  });

  test('music that comes after the alarm was stopped stays silent', () async {
    final slow = Completer<List<BaseItemDto>?>();
    server.answer = () => slow.future;
    unawaited(AlarmService.wake());
    await wait(100);
    await AlarmService.stop();
    slow.complete([_song('late')]);
    await wait(300);
    expect(queues.started, isEmpty);
    expect(sounds, ['waking', 'finish']);
    expect(player.playbackState.value.playing, isFalse);
  });

  test("a server that doesn't answer doesn't keep the alarm waiting, and is too late after", () async {
    final slow = Completer<List<BaseItemDto>?>();
    server.answer = () => slow.future;
    await AlarmService.wake();
    expect(queues.started.single, unorderedEquals(['one', 'two']));
    slow.complete([_song('late')]);
    await wait(300);
    expect(queues.started, hasLength(1));
  }, timeout: const Timeout(Duration(seconds: 40)));

  /// What Android calls when the alarm of time [at] was stopped or snoozed from its notification.
  Future<void> handled(int at) =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
        'com.unicornsonlsd.finamp/alarm',
        const StandardMethodCodec().encodeMethodCall(MethodCall('handled', at)),
        (_) {},
      );

  test('every alarm has music of its own', () async {
    server.answer = () async => fail('asked');
    FinampSetters.setIsOffline(true);
    downloads
      ..favorites = ['favorite']
      ..playlist = ['first'];
    musics = [
      (source: AlarmSource.favorites, playlistId: null, playlistName: null, aiPrompt: '', fadeMinutes: 0),
      (source: AlarmSource.playlist, playlistId: 'list', playlistName: 'list', aiPrompt: '', fadeMinutes: 0),
    ];
    await AlarmService.wake(id: 2);
    expect(queues.started.last, ['first']);
    expect(await AlarmService.snooze(), DateTime.fromMillisecondsSinceEpoch(1234));
    // In this order: whatever goes wrong with the rest, it has to ring again.
    expect(sounds.sublist(sounds.length - 2), ['snooze 2', 'finish']);
    await AlarmService.wake(id: 1);
    expect(queues.started.last, ['favorite']);
    await AlarmService.wake(id: 7);
    expect(queues.started.last, ['favorite'], reason: 'one that is gone still wakes up');
  });

  test('getting up leaves the volume as it is, stopping puts it back', () async {
    await AlarmService.wake();
    await AlarmService.wakeUp();
    expect(sounds.last, 'finish awake');
    expect(player.playbackState.value.playing, isTrue);
    await AlarmService.wake();
    await AlarmService.stop();
    expect(sounds.last, 'finish');
  });

  test('stopped from the notification, the music stops too', () async {
    await AlarmService.wake(at: 5);
    expect(player.playbackState.value.playing, isTrue);
    final gone = expectLater(AlarmService.dealtWith, emits(null));
    await handled(5);
    await gone;
    await wait(50);
    expect(player.playbackState.value.playing, isFalse);
    expect(sounds.last, 'finish');
  });

  test("an earlier alarm that was stopped doesn't end this one", () async {
    final waking = AlarmService.wake(at: 6);
    await handled(5);
    await waking;
    expect(player.playbackState.value.playing, isTrue);
    expect(sounds.last, 'heard');
    expect(times, [6]);
  });

  test("stopping an alarm while the next one starts doesn't end that one", () async {
    musics = [(source: AlarmSource.shuffleAll, playlistId: null, playlistName: null, aiPrompt: '', fadeMinutes: 5)];
    await AlarmService.wake(at: 5);
    finishing = const Duration(milliseconds: 400);
    addTearDown(() => finishing = Duration.zero);
    final stopping = AlarmService.stop();
    final waking = AlarmService.wake(at: 6);
    await waking;
    await stopping;
    await wait(50);
    expect(native.device!.volume, lessThan(0.1), reason: 'it starts quietly');
    expect(times, [5, 6], reason: 'the first is heard, and then the second');
    expect(player.playbackState.value.playing, isTrue);
    await wait(1100);
    expect(native.device!.volume, lessThan(0.1), reason: 'still fading in');
  });

  test("once the listener is up, an alarm stopped elsewhere doesn't pause the music", () async {
    await AlarmService.wake(at: 5);
    await AlarmService.wakeUp();
    await handled(5);
    await wait(50);
    expect(player.playbackState.value.playing, isTrue);
  });
}
