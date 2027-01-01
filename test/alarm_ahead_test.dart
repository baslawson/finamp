// The AI chooses an alarm's songs before it rings, so they start without waiting for it.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/ai_dj_service.dart';
import 'package:finamp/services/ai_service.dart';
import 'package:finamp/services/alarm_mixes.dart';
import 'package:finamp/services/alarm_service.dart';
import 'package:finamp/services/dj_transition_service.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'player_harness.dart';

BaseItemDto _song(String name) => BaseItemDto(id: BaseItemId(name), name: name, type: 'Audio');

class _Server extends Fake implements JellyfinApiHelper {
  Object? failure;
  Set<String> gone = {};
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #getItems) return super.noSuchMethod(invocation);
    if (failure case final failure?) return Future<List<BaseItemDto>?>.error(failure);
    final ids = invocation.namedArguments[#itemIds] as List<BaseItemId>;
    // In an order of its own.
    return Future<List<BaseItemDto>?>.value([
      for (final id in ids.reversed)
        if (!gone.contains(id.raw)) _song(id.raw),
    ]);
  }
}

class _Downloads extends Fake implements DownloadsService {
  @override
  dynamic noSuchMethod(Invocation invocation) => invocation.memberName == #getAllTracks
      ? Future.value([DownloadStub.fromItem(type: DownloadItemType.track, item: _song('downloaded'))])
      : super.noSuchMethod(invocation);
}

class _Queue extends Queue {
  _Queue() : super(() => player);
  final started = <List<String>>[];
  bool Function()? wanted;
  QueueItemSource source = QueueService.savedQueueSource;
  @override
  FinampQueueInfo getQueue() => super.getQueue()..source = source;
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #startPlayback) return super.noSuchMethod(invocation);
    final names = [for (final item in invocation.namedArguments[#items] as List<BaseItemDto>) item.name!];
    started.add(names);
    source = invocation.namedArguments[#source] as QueueItemSource;
    wanted = invocation.namedArguments[#stillWanted] as bool Function()?;
    return load(names);
  }
}

AiDjMix _mix(String request, List<String> tracks) => AiDjMix(
  request: request,
  name: 'Morning',
  artistsRequested: true,
  shape: EnergyShape.free,
  trackIds: [for (final track in tracks) BaseItemId(track)],
);

AlarmMusic _ai(String prompt) =>
    (source: AlarmSource.aiDj, playlistId: null, playlistName: null, aiPrompt: prompt, fadeMinutes: 0);

final user = FinampUser(
  id: 'me',
  publicAddress: '',
  localAddress: '',
  preferLocalNetwork: false,
  isLocal: false,
  accessToken: '',
  serverId: '',
);

class _Users extends Fake implements FinampUserHelper {
  @override
  FinampUser? get currentUser => user;
}

void main() {
  final server = _Server();
  late _Queue queues;
  final waking = <Object?>[];
  var alarms = <Alarm>[];
  var snoozes = <int, int>{};
  final asked = <String>[];
  late Future<AiDjMix> Function(String request) answer;

  setUpAll(() async {
    await setUpEverything();
    await GetIt.instance.unregister<QueueService>();
    await GetIt.instance.unregister<FinampUserHelper>();
    GetIt.instance.registerSingleton<FinampUserHelper>(_Users());
    GetIt.instance
      ..registerSingleton<QueueService>(queues = _Queue())
      ..registerSingleton<JellyfinApiHelper>(server)
      ..registerSingleton<DownloadsService>(_Downloads());
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('com.unicornsonlsd.finamp/alarm'),
      (call) async {
        if (call.method == 'waking') waking.add((call.arguments as Map)['slow']);
        if (call.method == 'snooze') {
          snoozes = {call.arguments as int: 1234};
          return 1234;
        }
        return call.method == 'load' ? {'alarms': jsonEncode(alarms), 'snoozes': snoozes} : null;
      },
    );
    AlarmMixes.chooser = (request) {
      asked.add(request);
      return answer(request);
    };
    await AiService.setApiKey(AiProvider.gemini, 'key');
  });
  tearDownAll(() => folder.delete(recursive: true));
  setUp(() async {
    await SharedPreferencesAsync().remove('alarmMixes');
    server
      ..failure = null
      ..gone = {};
    queues.started.clear();
    waking.clear();
    asked.clear();
    snoozes = {};
    alarms = [Alarm(id: 1, enabled: true, days: 127, music: _ai(' Jazz '))];
    answer = (request) async => _mix(request, ['a', 'b', 'c']);
    AlarmMixes.now = DateTime.now;
  });
  tearDown(() async {
    await AlarmService.stop();
    FinampSetters.setIsOffline(false);
    await player.clearFinampQueueItems();
    await player.stopPlayback();
    await wait(50);
  });

  test('songs chosen ahead start without asking the AI again, in its order', () async {
    await AlarmService.prepare();
    expect(asked, ['Jazz']);
    answer = (_) => fail('asked');
    await AlarmService.wake(id: 1, at: 1);
    expect(queues.started, [
      ['a', 'b', 'c'],
    ]);
    // Until they're in the queue.
    expect(queues.wanted!(), isTrue);
    await AlarmService.stop();
    expect(queues.wanted!(), isFalse);
    // So Android doesn't wait as long for it as for an AI.
    expect(waking, [false]);
  });

  test('without any, the AI is asked when it rings, as before', () async {
    await AlarmService.wake(id: 1, at: 1);
    expect(asked, ['Jazz']);
    expect(queues.started.single, ['a', 'b', 'c']);
    expect(waking, [true]);
  });

  test('once it rang, others are chosen; not after a try or a snooze', () async {
    await AlarmService.prepare();
    await AlarmService.wake(id: 1);
    await AlarmService.stop();
    await wait(50);
    expect(await AlarmMixes.ready(1, 'Jazz'), isNotNull, reason: 'tried out');

    await AlarmService.wake(id: 1, at: 1);
    await AlarmService.snooze();
    await wait(50);
    expect(await AlarmMixes.ready(1, 'Jazz'), isNotNull, reason: 'snoozed');

    snoozes = {};
    await AlarmService.wake(id: 1, at: 2);
    await AlarmService.stop();
    await wait(50);
    expect(await AlarmMixes.ready(1, 'Jazz'), isNull);
    await AlarmService.prepare();
    expect(asked, ['Jazz', 'Jazz']);
  });

  test("one that is never answered in the app doesn't play the same songs the next day", () async {
    await AlarmService.prepare();
    await AlarmService.wake(id: 1, at: 1);
    await wait(50);
    await player.pause(); // from a headset
    expect(await AlarmMixes.ready(1, 'Jazz'), isNull);
    answer = (request) async => _mix(request, ['d', 'e']);
    await AlarmService.prepare();
    expect(asked, ['Jazz', 'Jazz']);
    await AlarmService.wake(id: 1, at: 2);
    expect(queues.started.last, ['d', 'e']);
    expect(asked, ['Jazz', 'Jazz']);
  });

  test('another library has songs of its own, also when it is changed while the AI chooses', () async {
    await AlarmService.prepare();
    user.currentViewId = const BaseItemId('other');
    addTearDown(() => user.currentViewId = null);
    expect(await AlarmMixes.ready(1, 'Jazz'), isNull);
    answer = (request) async {
      user.currentViewId = const BaseItemId('third');
      return _mix(request, ['a']);
    };
    unawaited(AlarmService.wake(id: 1, at: 1));
    await wait(100);
    expect(queues.started, isEmpty);
  });

  test('only alarms that are on, and only when their songs are missing', () async {
    alarms = [
      Alarm(id: 1, enabled: true, music: _ai('Jazz')),
      Alarm(id: 2, music: _ai('Off')),
      Alarm(id: 3, music: _ai('Snoozed')),
      Alarm(id: 4, enabled: true, music: _ai('  ')),
    ];
    snoozes = {3: 1234};
    await AlarmService.prepare();
    await AlarmService.prepare();
    expect(asked, ['Jazz', 'Snoozed']);
    // Something else asked for.
    alarms[0] = Alarm(id: 1, enabled: true, music: _ai('Blues'));
    await AlarmService.prepare();
    expect(asked, ['Jazz', 'Snoozed', 'Blues']);
    expect(await AlarmMixes.ready(1, 'Jazz'), isNull);
    alarms = [];
    await AlarmService.prepare();
    expect(await AlarmMixes.ready(1, 'Blues'), isNull, reason: 'the alarm is gone');
  });

  test('offline nothing is asked, and downloads play', () async {
    await AlarmService.prepare();
    FinampSetters.setIsOffline(true);
    alarms.add(Alarm(id: 2, enabled: true, music: _ai('Blues')));
    await AlarmService.prepare();
    expect(asked, ['Jazz']);
    await AlarmService.wake(id: 1, at: 1);
    expect(queues.started.single, ['downloaded']);
    await AlarmService.stop();
    await wait(50);
    expect(await AlarmMixes.ready(1, 'Jazz'), isNotNull, reason: "they weren't played");
  });

  test('songs that are gone are left out, and if all are, the AI is asked', () async {
    await AlarmService.prepare();
    server.gone = {'b'};
    await AlarmService.wake(id: 1, at: 1);
    expect(queues.started.single, ['a', 'c']);
    await AlarmService.stop();

    await wait(50);
    await AlarmService.prepare();
    server.gone = {'a', 'b', 'c'};
    answer = (request) async => _mix(request, ['d', 'e']);
    await AlarmService.wake(id: 1, at: 2);
    expect(queues.started.last, ['d', 'e']);
  });

  test("without a connection the AI isn't waited for", () async {
    await AlarmService.prepare();
    server.failure = const SocketException('Failed host lookup');
    await AlarmService.wake(id: 1, at: 1);
    expect(asked, ['Jazz']);
    expect(queues.started.single, ['downloaded']);
  });

  test('a request the AI turned down is not repeated each time; a lost connection is', () async {
    alarms = [Alarm(id: 1, enabled: true, music: _ai('Refused'))];
    answer = (_) async => throw AiException('no');
    await AlarmService.prepare();
    await AlarmService.prepare();
    expect(asked, ['Refused']);
    alarms = [Alarm(id: 1, enabled: true, music: _ai('Lost'))];
    answer = (_) async => throw const SocketException('Failed host lookup');
    await AlarmService.prepare();
    await AlarmService.prepare();
    expect(asked, ['Refused', 'Lost', 'Lost']);
  });

  test("an alarm joins a request that's going on, unless it's an old one", () async {
    final slow = Completer<AiDjMix>();
    answer = (_) => slow.future;
    unawaited(AlarmMixes.choose(1, 'Jazz'));
    expect(AlarmMixes.isChoosing(1), isTrue);
    final joined = AlarmMixes.choose(1, 'Jazz');
    expect(asked, ['Jazz']);
    AlarmMixes.now = () => DateTime.now().add(const Duration(minutes: 5));
    answer = (request) async => _mix(request, ['new']);
    expect((await AlarmMixes.choose(1, 'Jazz')).trackIds.single.raw, 'new');
    expect(asked, ['Jazz', 'Jazz']);
    slow.complete(_mix('Jazz', ['old']));
    expect((await joined).trackIds.single.raw, 'old');
    // The late answer doesn't replace the newer one.
    expect((await AlarmMixes.ready(1, 'Jazz'))!.trackIds.single.raw, 'new');
    expect(AlarmMixes.isChoosing(1), isFalse);
  });

  test('at most 20 of them play', () async {
    answer = (request) async => _mix(request, [for (var i = 0; i < 30; i++) 's$i']);
    await AlarmService.prepare();
    await AlarmService.wake(id: 1, at: 1);
    expect(queues.started.single, hasLength(20));
    // Also when they're chosen as it rings.
    final songs = [for (var i = 0; i < 30; i++) _song('n$i')];
    answer = (request) async => AiDjMix(
      request: request,
      name: 'Morning',
      artistsRequested: true,
      shape: EnergyShape.free,
      trackIds: [for (final song in songs) song.id],
      tracks: songs,
    );
    await SharedPreferencesAsync().remove('alarmMixes');
    await AlarmService.wake(id: 1, at: 2);
    expect(queues.started, hasLength(2));
    expect(queues.started.last, hasLength(20));
  });
}
