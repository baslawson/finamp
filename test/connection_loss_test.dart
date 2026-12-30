import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/offline_listen_helper.dart';
import 'package:finamp/services/playback_history_service.dart';
import 'package:finamp/services/playon_service.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import 'player_harness.dart';

const start = Duration(seconds: 90);

class _Api extends Fake implements JellyfinApiHelper {
  Duration delay = Duration.zero;
  @override
  Future<void> reportPlaybackStart(PlaybackProgressInfo info) async => throw const SocketException('offline');
  @override
  Future<void> updatePlaybackProgress(PlaybackProgressInfo info) async => throw const SocketException('offline');
  @override
  Future<void> stopPlaybackProgress(PlaybackProgressInfo info) async {
    await Future<void>.delayed(delay);
    throw const SocketException('offline');
  }
}

class _Listens extends Fake implements OfflineListenLogHelper {
  final logged = <String>[];
  @override
  Future<void> logOfflineListen(MediaItem item, [DateTime? at]) async => logged.add(item.title);
}

class _PlayOn extends Fake implements PlayOnService {
  @override
  bool get isControlled => false;
}

void main() {
  setUpAll(setUpEverything);
  tearDownAll(() => folder.delete(recursive: true));

  setUp(() {
    player.forgetUnplayable();
    online = true;
    native
      ..offline = false
      ..init = Duration.zero
      ..call = Duration.zero
      ..latency = const Duration(milliseconds: 20)
      ..broken.clear();
  });

  tearDown(() async {
    back();
    await player.clearFinampQueueItems();
    await player.stopPlayback();
    await player.setSpeed(1);
    await player.setShuffleMode(AudioServiceShuffleMode.none);
    await wait(50);
  });

  void lose({int at = 90100}) {
    states.clear();
    online = false;
    native.offline = true;
    native.loads.clear();
    native.device!.fail(at);
  }

  List<AudioProcessingState> reported() => [for (final state in states) state.processingState];

  void expectNeverOver() => expect(
    reported(),
    isNot(contains(AudioProcessingState.idle)),
    reason: 'Android would take away the notification, and with it the network',
  );

  void expectPlaying(String song, Duration at) {
    expect(current, song);
    expect(player.playbackState.value.processingState, AudioProcessingState.ready);
    expect(player.playbackPosition, greaterThanOrEqualTo(at));
    expect(player.playbackPosition, lessThan(at + const Duration(seconds: 5)));
  }

  test('the place is kept while tries fail, and the song goes on from it', () async {
    await load(['a', 'b', 'c'], at: start);
    lose();
    await wait(100);
    online = true; // reported, but nothing gets through yet
    network.add(true);
    await wait(600);
    expect(native.loads.length, greaterThan(1));
    expect(current, 'a');
    expect([for (final state in states) state.updatePosition], everyElement(greaterThanOrEqualTo(start)));
    back();
    await wait(400);
    expectPlaying('a', start);
    expect(native.loads.toSet(), {(0, native.loads.first.$2)});
    expectNeverOver();
  });

  test('a shuffled queue keeps its order', () async {
    await player.setShuffleMode(AudioServiceShuffleMode.all);
    await load(
      [for (var i = 0; i < 8; i++) 's$i'],
      index: 3,
      order: NextUpShuffleOrder(queueService: queue, random: Random(4), randomness: 100),
    );
    await player.skipToNext();
    await wait(50);
    final order = List.of(player.shuffleIndices), playing = current;
    expect(order, isNot(List.generate(8, (i) => i)));
    lose(at: 5000);
    await wait(100);
    expect(player.shuffleIndices, order);
    online = true;
    network.add(true);
    await wait(400);
    back();
    await wait(400);
    expect(current, playing);
    expect(player.shuffleIndices, order);
  });

  for (final gap in [0, 20, 60, 150]) {
    test('two skips $gap ms apart while waiting end up two songs on, and nothing gets stuck', () async {
      native
        ..init = const Duration(milliseconds: 40)
        ..call = const Duration(milliseconds: 5);
      await load(['a', 'b', 'c', 'd'], at: start);
      await wait(200);
      lose();
      await wait(100);
      await player.skipToNext();
      await wait(gap);
      await player.skipToNext();
      await wait(300);
      back();
      await wait(700);
      expectPlaying('c', Duration.zero);
      expectNeverOver();
      await player.skipToPrevious(forceSkip: true);
      await wait(50);
      expect(current, 'b');
      await load(['x', 'y']);
      await wait(200);
      expectPlaying('x', Duration.zero);
    });
  }

  for (final gap in [0, 30, 60, 90]) {
    test('two skips $gap ms apart go by the shuffled order, and keep it', () async {
      native
        ..init = const Duration(milliseconds: 40)
        ..call = const Duration(milliseconds: 5);
      await player.setShuffleMode(AudioServiceShuffleMode.all);
      await load(
        [for (var i = 0; i < 8; i++) 's$i'],
        index: 3,
        order: NextUpShuffleOrder(queueService: queue, random: Random(4), randomness: 100),
      );
      await wait(200);
      final order = List.of(player.shuffleIndices);
      lose();
      await wait(100);
      await player.skipToNext();
      await wait(gap);
      await player.skipToNext();
      await wait(300);
      back();
      await wait(700);
      expect(player.shuffleIndices, order);
      expectPlaying('s${order[2]}', Duration.zero);
    });
  }

  test("a try that hangs doesn't hold up another song, nor another queue", () async {
    await load(['a', 'b', 'c'], at: start);
    for (final choose in [
      () => player.skipToNext(),
      () => player.clearFinampQueueItems().then((_) => load(['x'])),
    ]) {
      lose();
      native.latency = const Duration(milliseconds: 1400);
      back();
      await wait(300); // a try is under way, and will be for another second
      expect(native.loads, hasLength(1));
      native.latency = const Duration(milliseconds: 20);
      await choose();
      await wait(250);
      expectPlaying(native.loads.length == 2 && current == 'x' ? 'x' : 'b', Duration.zero);
    }
    expect(current, 'x');
  });

  test('previous goes by the place kept, also during a try', () async {
    await load(['a', 'b'], index: 1, at: start);
    lose();
    native.latency = const Duration(milliseconds: 400);
    online = true;
    network.add(true);
    await wait(250); // during a try
    await player.skipToPrevious();
    expect(current, 'b');
    expect(player.playbackPosition, Duration.zero);
    await player.skipToPrevious();
    native.latency = const Duration(milliseconds: 20);
    back();
    await wait(600);
    expectPlaying('a', Duration.zero);
  });

  test('on repeat-one, previous from the first song goes round to the last', () async {
    await load(['a', 'b', 'c'], at: start);
    await player.setRepeatMode(AudioServiceRepeatMode.one);
    addTearDown(() => player.setRepeatMode(AudioServiceRepeatMode.none));
    lose();
    await wait(100);
    await player.skipToPrevious(forceSkip: true);
    back();
    await wait(400);
    expectPlaying('c', Duration.zero);
  });

  test('pause and play while waiting tries at once, and only once', () async {
    await load(['a', 'b'], at: start);
    lose();
    await wait(100);
    await player.pause();
    expect(player.playbackState.value.playing, isFalse);
    native.loads.clear();
    native.offline = false; // Android hasn't said so yet
    unawaited(player.play());
    await wait(500);
    expectPlaying('a', start);
    expect(native.loads, hasLength(1), reason: "loaded again, it'd jump back");
  });

  test("a queue that can't load yet starts where it should once it can", () async {
    online = false;
    native.offline = true;
    await load(['a', 'b'], at: start, play: false);
    expect(player.playbackPosition, start);
    back();
    await wait(300);
    expectPlaying('a', start);
    expect(player.playbackState.value.playing, isFalse);
  });

  test('a broken song without a connection moves on one song and waits there', () async {
    await load(['a', 'b', 'c', 'd'], at: start);
    states.clear();
    online = false;
    native.offline = true;
    native.device!.fail(90100, error('DECODING_FORMAT_UNSUPPORTED'));
    await wait(400);
    expect(current, 'b');
    expect(player.playbackState.value.playing, isTrue);
    back();
    await wait(300);
    expectPlaying('b', Duration.zero);
  });

  test('a song whose file is gone is streamed from a queue made afresh, and skipped if that fails too', () async {
    var reloads = 0;
    for (final streams in [true, false]) {
      reloads = 0;
      final names = streams ? ['a', 'b', 'c'] : ['d', 'e', 'f'];
      queue.reload = () async {
        reloads++;
        if (streams) native.broken.clear();
        await load(names, index: 1, play: false);
      };
      await load(names);
      native.broken[1] = error('IO_FILE_NOT_FOUND');
      native.device!
        ..index = 1
        ..fail(0, native.broken[1]);
      await wait(500);
      expect(reloads, 1);
      expect(current, streams ? 'b' : 'f');
      expect(player.playbackState.value.processingState, AudioProcessingState.ready);
      native.broken.clear();
      player.forgetUnplayable();
    }
  });

  test("a song whose file is gone is waited for if there's no connection to stream it either", () async {
    queue.reload = () => load(['g', 'h', 'i'], index: 1, play: false);
    addTearDown(() => queue.reload = () async {});
    await load(['g', 'h', 'i']);
    online = false;
    native.offline = true;
    native.device!
      ..index = 1
      ..fail(0, error('IO_FILE_NOT_FOUND'));
    await wait(700);
    expect(current, 'h');
    back();
    await wait(400);
    expectPlaying('h', Duration.zero);
  });

  test("songs the server doesn't get to are skipped, three at most, and then it's over", () async {
    await load(['a', 'b', 'c', 'd', 'e', 'f'], at: start);
    final timeout = error('IO_NETWORK_CONNECTION_TIMEOUT');
    native.loads.clear();
    native.broken.addAll({for (var i = 0; i < 6; i++) i: timeout});
    native.device!.fail(90100, timeout);
    await wait(900);
    expect([for (final (index, _) in native.loads) index], [1, 2, 3]);
    expect(player.playbackState.value.playing, isFalse);
    expect(player.playbackState.value.processingState, AudioProcessingState.idle);

    native.broken.remove(3);
    unawaited(player.play());
    await wait(200);
    expectPlaying('d', Duration.zero);
  });

  test('a song that times out on a good connection is skipped', () async {
    await load(['a', 'b', 'c'], at: start);
    native.device!.fail(90100, error('IO_NETWORK_CONNECTION_TIMEOUT'));
    await wait(200);
    expectPlaying('b', Duration.zero);
  });

  test('another queue chosen while waiting plays, without playback being reported over', () async {
    await load(['a', 'b'], at: start);
    native.latency = const Duration(milliseconds: 200);
    lose();
    await wait(50);
    online = true;
    network.add(true);
    await wait(250); // during a try
    await player.clearFinampQueueItems();
    native.offline = false;
    await load(['x', 'y'], at: const Duration(seconds: 30));
    await wait(400);
    expectPlaying('x', const Duration(seconds: 30));
    expectNeverOver();
  });

  test('stopping while waiting is the end of it', () async {
    await load(['a', 'b'], at: start);
    lose();
    await wait(100);
    await player.clearFinampQueueItems();
    await player.stopPlayback();
    back();
    await wait(300);
    expect(native.loads, isEmpty);
    expect(player.playbackState.value.processingState, AudioProcessingState.idle);
  });

  test('a song added to the queue meanwhile stays in it', () async {
    await load(['a', 'b'], at: start);
    lose();
    await wait(50);
    await player.insertFinampQueueItemAt(0, song('first'));
    await player.appendFinampQueueItem(song('last'));
    back();
    await wait(400);
    expectPlaying('a', start);
    expect(
      [for (final source in player.sequenceState.sequence) (source.tag as dynamic).item.title],
      ['first', 'a', 'b', 'last'],
    );
  });

  test('after waiting long enough it pauses in place, and play goes on from there', () async {
    await load(['a', 'b'], at: start);
    lose();
    await wait(1800);
    expect(player.playbackState.value.playing, isFalse);
    expect(player.playbackPosition, greaterThanOrEqualTo(start));
    back();
    await wait(300);
    expect(native.loads, isEmpty, reason: 'music starting by itself later would only surprise');
    unawaited(player.play());
    await wait(300);
    expectPlaying('a', start);
    expect(player.playbackState.value.playing, isTrue);
    expectNeverOver();
  });

  test("a try that hangs doesn't go on for ever, nor start the music later", () async {
    await load(['a', 'b'], at: start);
    lose();
    native.latency = const Duration(milliseconds: 2500);
    back();
    await wait(2000);
    expect(player.playbackState.value.playing, isFalse);
    await wait(900); // it gets through after all
    expect(player.playbackState.value.playing, isFalse);
    native.latency = Duration.zero;
    unawaited(player.play());
    await wait(100);
    expectPlaying('a', start);
  });

  group('the listening history', () {
    final listens = _Listens();
    final api = _Api();
    late PlaybackHistoryService history;
    setUpAll(() {
      GetIt.instance.registerSingleton<JellyfinApiHelper>(api);
      GetIt.instance.registerSingleton<OfflineListenLogHelper>(listens);
      GetIt.instance.registerSingleton<PlayOnService>(_PlayOn());
      // Discord, which isn't there, is all that fails in it.
      runZonedGuarded(() => history = PlaybackHistoryService(), (_, _) {});
    });
    setUp(() => listens.logged.clear());
    List<String> played() => [for (final item in history.history) item.item.item.title];

    test('sees one song through a lost connection, and keeps the listen', () async {
      await player.setSpeed(40);
      await load(['a1', 'b1']);
      await wait(1000); // 40 seconds of it
      final before = played().where((title) => title == 'a1').length;
      lose(at: 40000);
      await wait(100);
      online = true;
      network.add(true);
      await wait(400);
      back();
      await wait(400);
      expect(played().where((title) => title == 'a1').length, before);
      await player.skipToNext();
      await wait(100);
      expect(listens.logged, ['a1']);
    });

    test('keeps no listen of a song never heard, whatever plays after it', () async {
      await player.setSpeed(40);
      online = false;
      native.offline = true;
      await load(['a2', 'b2']);
      await wait(1000);
      await player.pause();
      await player.skipToNext();
      back();
      await wait(300);
      unawaited(player.play());
      await wait(300);
      expect(current, 'b2');
      expect(listens.logged, isEmpty);
    });

    test("doesn't take one song for another when the server answers late", () async {
      api.delay = const Duration(milliseconds: 300);
      addTearDown(() => api.delay = Duration.zero);
      await player.setSpeed(40);
      await load(['a3', 'b3']);
      await wait(1000);
      unawaited(runZonedGuarded(() => history.reportPlaybackStopped(), (_, _) {}));
      await wait(50);
      await player.skipToNext();
      await wait(700);
      expect(listens.logged, isNot(contains('b3')));
      expect(listens.logged, contains('a3'));
    });

    test('keeps a listen that went back to the start before the skip', () async {
      await player.setSpeed(40);
      await load(['a4', 'b4']);
      await wait(1000);
      await player.seek(Duration.zero);
      await wait(100);
      await player.skipToNext();
      await wait(100);
      expect(listens.logged, ['a4']);
    });
  });
}
