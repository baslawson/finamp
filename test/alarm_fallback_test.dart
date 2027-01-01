// The alarm always makes a sound: without a connection that's what is downloaded, or else the phone's own alarm sound.
import 'dart:async';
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
        sounds.add(call.method);
        return call.method == 'playSound' ? true : null;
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
    await AlarmService.saveMusic((
      source: AlarmSource.shuffleAll,
      playlistId: null,
      playlistName: null,
      aiPrompt: '',
      fadeMinutes: 0,
    ));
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
    expect(sounds, isEmpty);
  });

  test('without one it plays what is downloaded', () async {
    await AlarmService.wake();
    expect(queues.started.single, unorderedEquals(['one', 'two']));
    expect(sounds, isEmpty);
  });

  test("in offline mode the server isn't asked", () async {
    server.answer = () async => fail('asked');
    FinampSetters.setIsOffline(true);
    await AlarmService.wake();
    expect(queues.started.single, unorderedEquals(['one', 'two']));
  });

  test('favorites and a playlist are preferred when downloaded', () async {
    downloads.favorites = ['favorite'];
    Future<void> set(AlarmSource source) => AlarmService.saveMusic((
      source: source,
      playlistId: 'list',
      playlistName: 'list',
      aiPrompt: '',
      fadeMinutes: 0,
    ));
    await set(AlarmSource.favorites);
    await AlarmService.wake();
    expect(queues.started.last, ['favorite']);
    downloads.playlist = ['first', 'second'];
    FinampSetters.setIsOffline(true);
    await set(AlarmSource.playlist);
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
    expect(sounds, ['playSound']);
    await AlarmService.stop();
    expect(sounds, ['playSound', 'finish']);
  }, timeout: const Timeout(Duration(seconds: 40)));

  test("the phone's alarm sound stops once there is music", () async {
    downloads.all = [];
    await AlarmService.wake();
    expect(sounds, ['playSound']);
    await load(['late']);
    expect(sounds, ['playSound', 'stopSound']);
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
    expect(sounds, isEmpty);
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
    await AlarmService.saveMusic((
      source: AlarmSource.shuffleAll,
      playlistId: null,
      playlistName: null,
      aiPrompt: '',
      fadeMinutes: 5,
    ));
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
    expect(sounds, ['finish']);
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
}
