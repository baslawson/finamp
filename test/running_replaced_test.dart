// Running mode ends when something else is played, instead of adding its songs to that.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/music_slices.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:finamp/services/radio_service_helper.dart';
import 'package:finamp/services/running_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import 'player_harness.dart';

/// A server that can take its time.
Future<void> _answers = Future.value();

class _Server extends Fake implements JellyfinApiHelper {
  @override
  dynamic noSuchMethod(Invocation invocation) => invocation.memberName == #getItems
      ? _answers.then<List<BaseItemDto>?>((_) => [
          for (var i = 0; i < 40; i++)
            BaseItemDto(id: BaseItemId('s$i'), name: 's$i', type: 'Audio', artists: ['Artist $i']),
        ])
      : super.noSuchMethod(invocation);
}

class _Queue extends Queue {
  _Queue() : super(() => player);
  QueueItemSource source = QueueService.savedQueueSource;
  FinampQueueItem? current;
  int added = 0, started = 0;
  Future<void> loading = Future.value(), replacing = Future.value();
  bool Function()? wanted;
  List<FinampQueueItem> nextUp = [], upcoming = [];
  List<FinampQueueItem>? left;
  @override
  int playbackRequests = 0;

  @override
  FinampQueueItem? getCurrentTrack() => current;
  @override
  FinampQueueInfo getQueue() => super.getQueue()
    ..source = source
    ..nextUp = nextUp
    ..queue = upcoming;
  @override
  Future<void> replaceUpcoming(PlayableSlice slice, {bool pinFirst = false, List<FinampQueueItem>? leaving}) async {
    added++;
    left = leaving;
    await replacing;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #startPlayback) return super.noSuchMethod(invocation);
    started++;
    source = invocation.namedArguments[#source] as QueueItemSource;
    current = song('s0');
    wanted = invocation.namedArguments[#stillWanted] as bool Function()?;
    return loading;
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
  setUp(() {
    player.mediaItem.add(null);
    running
      ..nextUp = []
      ..upcoming = [];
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

  FinampQueueItem own(String name) => FinampQueueItem(item: song(name).item, source: running.source);

  test('another pace replaces its own songs, not those the listener queued', () async {
    await start();
    final mine = [song('mine'), song('mine2')], its = [own('s5'), own('s6')];
    running
      ..nextUp = [mine.first]
      ..upcoming = [its.first, mine.last, its.last];
    await RunningService.setManualPace(120);
    expect(running.left, its);
  });

  test('songs added when few are left replace none', () async {
    await start();
    running.upcoming = [own('s5')];
    player.mediaItem.add(song('s3').item);
    await wait(50);
    expect(running.added, 2);
    expect(running.left, isEmpty);
  });

  test('the radio adds nothing during a run, and does afterwards', () async {
    FinampSetters.setRadioEnabled(true);
    addTearDown(() => FinampSetters.setRadioEnabled(false));
    await start();
    expect(calculateRadioTracksNeeded(), 0);
    await RunningService.stop();
    expect(calculateRadioTracksNeeded(), greaterThan(0));
  });

  test('it follows the steps again after the pace was set by hand', () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('com.unicornsonlsd.finamp/steps'), (_) async => true);
    var counting = 0;
    messenger.setMockStreamHandler(
      const EventChannel('com.unicornsonlsd.finamp/steps/events'),
      MockStreamHandler.inline(onListen: (_, _) => counting++, onCancel: (_) => counting--),
    );
    RunningService.allowed = () async => true;
    await start();
    expect((RunningService.manualPace, counting), (160, 0));
    await RunningService.followSteps();
    await wait(50);
    expect((RunningService.manualPace, counting), (null, 1));
    await RunningService.stop();
    await wait(50);
    expect(counting, 0);
  });

  group('while the first songs load,', () {
    late Completer<void> loaded;
    late Future<void> starting;
    setUp(() async {
      loaded = Completer();
      running.loading = loaded.future;
      addTearDown(() => running.loading = Future.value());
      starting = RunningService.start(manualPace: 160);
      await wait(50);
      running.added = 0;
      expect((running.wanted != null, RunningService.starting.value), (true, true));
    });

    test('another pace counts', () async {
      running.upcoming = [own('s5'), own('s6')];
      await RunningService.setManualPace(120);
      expect(running.added, 0);
      loaded.complete();
      await starting;
      expect((running.added, RunningService.active.value), (1, true));
      expect(running.left, running.upcoming);
    });
    test('following the steps again does too', () async {
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(const MethodChannel('com.unicornsonlsd.finamp/steps'), (_) async => true);
      var counting = 0;
      messenger.setMockStreamHandler(
        const EventChannel('com.unicornsonlsd.finamp/steps/events'),
        MockStreamHandler.inline(onListen: (_, _) => counting++, onCancel: (_) => counting--),
      );
      RunningService.allowed = () async => true;
      await RunningService.followSteps();
      loaded.complete();
      await starting;
      await wait(50);
      expect(counting, 1);
    });
    test('leaving the page gives it up, but not a run', () async {
      await RunningService.cancelStart();
      expect(running.wanted!(), isFalse);
      loaded.complete();
      await starting;
      expect(RunningService.active.value, isFalse);
      // Nor once its songs are replacing the queue, which can take a while: they'd play on without it.
      final slow = Completer<void>();
      running.loading = slow.future;
      starting = RunningService.start(manualPace: 160);
      await wait(20);
      expect(running.wanted!(), isTrue);
      await RunningService.cancelStart();
      slow.complete();
      await starting;
      expect(RunningService.active.value, isTrue);
      // Also just after it began, while it catches up with the page.
      final replaced = Completer<void>();
      running
        ..loading = wait(50)
        ..replacing = replaced.future
        ..upcoming = [own('s5'), own('s6')];
      addTearDown(() => running.replacing = Future.value());
      starting = RunningService.start(manualPace: 160);
      await wait(20);
      await RunningService.setManualPace(120);
      await wait(100);
      expect((RunningService.starting.value, RunningService.active.value), (true, true));
      await RunningService.cancelStart();
      replaced.complete();
      await starting;
      expect(RunningService.active.value, isTrue);
    });
  });

  group('a start that is no longer wanted once the songs are found plays nothing:', () {
    for (final (what, act, goesOn) in [
      ('something else was started', () => running.playbackRequests++, false),
      ('it was stopped', () => RunningService.stop(), false),
      ('nothing happened', () {}, true),
    ]) {
      test(what, () async {
        final answer = Completer<void>();
        _answers = answer.future;
        running.started = 0;
        final starting = RunningService.start(manualPace: 160);
        await wait(20);
        expect(RunningService.starting.value, isTrue);
        act();
        answer.complete();
        await starting;
        expect((running.started, RunningService.active.value), (goesOn ? 1 : 0, goesOn));
        expect(RunningService.starting.value, isFalse);
      });
    }

    test('started again, only the second one runs', () async {
      final answer = Completer<void>();
      _answers = answer.future;
      running.started = 0;
      final first = RunningService.start(manualPace: 150);
      await wait(20);
      final second = RunningService.start(manualPace: 170);
      await wait(20);
      answer.complete();
      await Future.wait([first, second]);
      expect((running.started, RunningService.active.value, RunningService.pace.value), (1, true, 170));
    });
  });

  test('when playing was stopped it ends after a few seconds', () async {
    RunningService.mostSilentTicks = 2;
    await start();
    running.current = null;
    await wait(7000);
    expect((RunningService.active.value, running.added), (false, 1));
  });
}
