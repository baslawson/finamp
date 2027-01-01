// Plays Jellyfin never heard about, sent once it can be reached. Jellyfin counts a play when it's told the song started.
import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:chopper/chopper.dart' show ChopperHttpException, Response;
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/missed_plays_service.dart';
import 'package:finamp/services/offline_listen_helper.dart';
import 'package:finamp/services/playback_history_service.dart';
import 'package:finamp/services/playon_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:http/http.dart' as http;

import 'player_harness.dart';

const _refused = SocketException('Connection refused', osError: OSError('Connection refused', 111));
const _reset = SocketException('Connection reset by peer', osError: OSError('Connection reset by peer', 104));

enum _Link {
  up,

  /// No connection: nothing arrives.
  down,

  /// Requests arrive, their answers don't.
  answersLost,
}

/// Jellyfin, as far as plays go.
class _Jellyfin extends Fake implements JellyfinApiHelper {
  _Link link = _Link.up;
  final counts = <String, int>{};
  final last = <String, DateTime>{};
  final gone = <String>{}, failing = <String>{};
  int requests = 0, progress = 0;
  Completer<void>? holdStop, holdStart, holdPlay;

  /// Jellyfin itself doesn't run: a proxy in front of it answers, that nothing is found.
  bool stopped = false;

  /// Songs whose user data never comes.
  final hanging = <String>{};
  void Function()? onRead, onInfo;

  /// Answers 500 to a play sent afterwards.
  bool refusePlay = false;

  void reset() {
    link = _Link.up;
    for (final songs in [counts, last]) {
      songs.clear();
    }
    gone.clear();
    failing.clear();
    hanging.clear();
    requests = progress = 0;
    holdStop = holdStart = holdPlay = null;
    stopped = false;
    onRead = onInfo = null;
    refusePlay = false;
  }

  Future<T> _request<T>(FutureOr<T> Function() handle) async {
    requests++;
    await Future<void>.delayed(const Duration(milliseconds: 1));
    if (link == _Link.down) throw _refused;
    final answer = await handle();
    if (link == _Link.answersLost) throw _reset;
    return answer;
  }

  void _find(String id) {
    if (stopped || gone.contains(id)) throw ChopperHttpException(Response<Object>(http.Response('', 404), null));
    if (failing.contains(id)) throw ChopperHttpException(Response<Object>(http.Response('', 500), null));
  }

  void _count(String id, DateTime at) {
    counts[id] = (counts[id] ?? 0) + 1;
    last[id] = at;
  }

  @override
  Future<void> reportPlaybackStart(PlaybackProgressInfo info) async {
    await holdStart?.future;
    await _request(() => _count(info.itemId.raw, DateTime.now().toUtc()));
  }

  @override
  Future<void> updatePlaybackProgress(PlaybackProgressInfo info) => _request(() => progress++);
  @override
  Future<void> stopPlaybackProgress(PlaybackProgressInfo info) async {
    await holdStop?.future;
    await _request(() {});
  }

  @override
  Future<PublicSystemInfoResult?> loadServerPublicInfo({Duration? timeout}) => _request(() {
    onInfo?.call();
    if (stopped) _find('');
    return PublicSystemInfoResult(version: '12.4.0');
  });

  @override
  Future<BaseItemDto> getItemById(BaseItemId itemId) => _request(() {
    if (hanging.contains(itemId.raw)) return Completer<BaseItemDto>().future;
    _find(itemId.raw);
    onRead?.call();
    return BaseItemDto(
      id: itemId,
      type: 'Audio',
      userData: UserItemDataDto(
        playbackPositionTicks: 0,
        playCount: counts[itemId.raw] ?? 0,
        isFavorite: false,
        played: false,
        lastPlayedDate: last[itemId.raw]?.toIso8601String(),
      ),
    );
  });

  /// Sets the date it's given, also if that's earlier than the one it had.
  @override
  Future<void> markPlayed(BaseItemId itemId, DateTime date) async {
    await holdPlay?.future;
    await _request(() {
      _find(itemId.raw);
      if (refusePlay) throw ChopperHttpException(Response<Object>(http.Response('', 500), null));
      _count(itemId.raw, date.toUtc());
    });
  }
}

class _Users extends Fake implements FinampUserHelper {
  String id = 'me';
  @override
  FinampUser? get currentUser => FinampUser(
    id: id,
    publicAddress: 'http://jellyfin.invalid',
    localAddress: '',
    preferLocalNetwork: false,
    isLocal: false,
    accessToken: '',
    serverId: '',
  );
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
  final jellyfin = _Jellyfin();
  final users = _Users(), listens = _Listens();

  setUpAll(() async {
    await setUpEverything();
    GetIt.instance.unregister<FinampUserHelper>();
    GetIt.instance.registerSingleton<FinampUserHelper>(users);
    GetIt.instance.registerSingleton<JellyfinApiHelper>(jellyfin);
    GetIt.instance.registerSingleton<OfflineListenLogHelper>(listens);
    GetIt.instance.registerSingleton<PlayOnService>(_PlayOn());
  });
  tearDownAll(() => folder.delete(recursive: true));

  Future<void> forgetAll() async {
    await MissedPlaysService.restart();
    MissedPlaysService.pause = const Duration(minutes: 1);
    MissedPlaysService.patience = const Duration(seconds: 30);
    final file = File('${folder.path}/missed_plays.jsonl');
    if (await file.exists()) await file.delete();
  }

  setUp(() async {
    jellyfin.reset();
    users.id = 'me';
    FinampSetters.setIsOffline(false);
    await forgetAll();
  });

  Future<List<String>> waiting() async => [for (final play in await MissedPlaysService.waiting()) play.name];

  /// What Jellyfin counted, and which plays are still to be sent.
  Future<void> expectPlays(Map<String, int> counts, Object? kept) async {
    expect(jellyfin.counts, counts);
    expect(await waiting(), kept);
  }

  group('sending plays afterwards', () {
    final ten = DateTime(2026, 1, 30, 10);
    MissedPlay play(String name, {DateTime? at, bool unsure = false, String user = 'me'}) =>
        MissedPlay(user: user, item: name, name: name, started: at ?? ten, unsure: unsure);

    /// Kept while there's no connection, with the app started again since.
    Future<void> keep(List<MissedPlay> plays) async {
      final before = jellyfin.link;
      jellyfin.link = _Link.down;
      for (final play in plays) {
        await MissedPlaysService.add(play);
      }
      await wait(20);
      jellyfin.link = before;
      await MissedPlaysService.restart();
      expect(await waiting(), [for (final play in plays) play.name], reason: 'nothing gets lost with the app closed');
    }

    /// The song's play count is still read; then the connection changes, just before the play itself is sent.
    Future<void> sendWhile(_Link link) async {
      final before = jellyfin.requests;
      final sending = MissedPlaysService.send();
      while (jellyfin.requests < before + 2) {
        await wait(0);
      }
      jellyfin.link = link;
      await sending;
    }

    test('a missed play counts once, at the time it was played', () async {
      await keep([play('a')]);
      await MissedPlaysService.send();
      expect(jellyfin.counts, {'a': 1});
      expect(jellyfin.last['a'], ten.toUtc());
      expect(await waiting(), isEmpty);
      await MissedPlaysService.restart();
      expect(await waiting(), isEmpty);
      final requests = jellyfin.requests;
      await MissedPlaysService.send();
      expect((jellyfin.counts['a'], jellyfin.requests), (1, requests));
    });

    test("the date doesn't go back when the song has been played since", () async {
      await keep([play('a')]);
      final later = ten.add(const Duration(hours: 2)).toUtc();
      jellyfin._count('a', later);
      await MissedPlaysService.send();
      expect((jellyfin.counts['a'], jellyfin.last['a']), (2, later));
    });

    test('the same song missed several times counts as often', () async {
      final again = ten.add(const Duration(minutes: 4)), unsure = ten.add(const Duration(minutes: 8));
      await keep([play('a'), play('a', at: again), play('a', at: unsure, unsure: true)]);
      await MissedPlaysService.send();
      expect((jellyfin.counts['a'], jellyfin.last['a']), (3, unsure.toUtc()));
    });

    test("one that Jellyfin did count, only its answer got lost, isn't sent", () async {
      await keep([play('a', unsure: true), play('b', unsure: true)]);
      jellyfin._count('a', ten.add(const Duration(seconds: 1)).toUtc());
      jellyfin._count('b', ten.subtract(const Duration(days: 1)).toUtc()); // yesterday's play
      await MissedPlaysService.send();
      expect(jellyfin.counts, {'a': 1, 'b': 2});
      expect(await waiting(), isEmpty);
    });

    test('an answer that gets lost here never counts it twice, also if the app starts again', () async {
      await keep([play('a')]);
      await sendWhile(_Link.answersLost);
      await expectPlays({'a': 1}, ['a']);
      await MissedPlaysService.restart();
      jellyfin.link = _Link.up;
      await MissedPlaysService.send();
      await expectPlays({'a': 1}, isEmpty);
    });

    test('one that never arrived is sent, whatever was played since', () async {
      await keep([play('a')]);
      await sendWhile(_Link.down);
      jellyfin.link = _Link.up;
      jellyfin._count('a', DateTime.now().toUtc());
      await MissedPlaysService.send(now: true);
      await expectPlays({'a': 2}, isEmpty);
    });

    test("a song that's gone holds up nothing, nor does one that gives trouble", () async {
      jellyfin
        ..gone.add('gone')
        ..failing.add('trouble');
      await keep([play('gone'), play('trouble'), play('a')]);
      await MissedPlaysService.send();
      expect(await waiting(), ['a', 'trouble']);
      final requests = jellyfin.requests;
      await MissedPlaysService.send();
      expect(jellyfin.requests, requests, reason: 'not again straight after a failure');
      await MissedPlaysService.send(now: true);
      await expectPlays({'a': 1}, ['trouble']);
      jellyfin.failing.clear();
      await MissedPlaysService.send(now: true);
      await expectPlays({'a': 1, 'trouble': 1}, isEmpty);
    });

    test('one that gets no answer holds up nothing either', () async {
      MissedPlaysService.patience = const Duration(milliseconds: 50);
      jellyfin.hanging.add('stuck');
      await keep([play('stuck'), play('a'), play('b')]);
      await MissedPlaysService.send();
      await MissedPlaysService.send(now: true);
      await expectPlays({'a': 1, 'b': 1}, ['stuck']);
    });

    test("a play that's still on its way isn't sent again, however long it takes", () async {
      MissedPlaysService.patience = const Duration(milliseconds: 50);
      jellyfin.holdPlay = Completer();
      await keep([play('a'), play('b')]);
      await MissedPlaysService.send();
      jellyfin.holdPlay = Completer()..complete(); // only that one hangs
      final held = (await MissedPlaysService.waiting()).singleWhere((play) => play.name == 'a');
      expect(held.pending, isTrue);
      await MissedPlaysService.send(now: true);
      await expectPlays({'b': 1}, ['a']);
    });

    test('a play that was slow to arrive is done with', () async {
      MissedPlaysService.patience = const Duration(milliseconds: 50);
      final answer = jellyfin.holdPlay = Completer();
      await keep([play('a')]);
      await MissedPlaysService.send();
      await expectPlays({}, ['a']);
      answer.complete();
      await wait(50);
      await expectPlays({'a': 1}, isEmpty);
    });

    test('one left unclear counts as well when the same song is sent after it', () async {
      await keep([play('a'), play('a', at: ten.add(const Duration(minutes: 4)))]);
      jellyfin.refusePlay = true; // an error that leaves open whether it was counted
      await MissedPlaysService.send();
      jellyfin.refusePlay = false;
      await MissedPlaysService.send(now: true);
      await expectPlays({'a': 2}, isEmpty);
    });

    test('one that comes in while others are sent goes along', () async {
      await keep([play('a')]);
      jellyfin.onRead = () {
        jellyfin.onRead = null;
        unawaited(MissedPlaysService.add(play('b')));
      };
      await MissedPlaysService.send();
      await wait(50);
      await expectPlays({'a': 1, 'b': 1}, isEmpty);
    });

    test('nothing is lost when Jellyfin comes back between two questions', () async {
      await keep([play('a')]);
      jellyfin
        ..stopped = true
        ..onInfo = () => jellyfin.stopped = false;
      await MissedPlaysService.send();
      await expectPlays({'a': 1}, isEmpty);
    });

    test('an account that changes meanwhile never makes a play go missing', () async {
      await keep([play('a')]);
      jellyfin
        ..gone.add('a')
        ..onInfo = () => users.id = 'you';
      await MissedPlaysService.send();
      await expectPlays({}, ['a']);
    });

    test("nothing is lost while Jellyfin doesn't run, whatever a proxy says", () async {
      await keep([play('a'), play('b')]);
      jellyfin.stopped = true;
      await MissedPlaysService.send();
      await MissedPlaysService.send(now: true);
      expect(await waiting(), unorderedEquals(['a', 'b']));
      jellyfin.stopped = false;
      await MissedPlaysService.send(now: true);
      await expectPlays({'a': 1, 'b': 1}, isEmpty);
    });

    test('they go by themselves once Jellyfin is back, with nothing playing', () async {
      MissedPlaysService.pause = const Duration(milliseconds: 100);
      jellyfin.link = _Link.down;
      await MissedPlaysService.add(play('a'));
      await wait(250);
      jellyfin.link = _Link.up;
      await expectPlays({}, ['a']);
      await wait(500);
      await expectPlays({'a': 1}, isEmpty);
    });

    test('an account that changes halfway gets none of the plays of the one before', () async {
      await keep([play('a')]);
      jellyfin.onRead = () => users.id = 'you';
      await MissedPlaysService.send();
      await expectPlays({}, ['a']);
      jellyfin.onRead = null;
      users.id = 'me';
      await MissedPlaysService.send(now: true);
      await expectPlays({'a': 1}, isEmpty);
    });

    test('nothing is sent as long as that cannot be stored', () async {
      await keep([play('a')]);
      final full = Directory('${folder.path}/missed_plays.jsonl.part');
      await full.create();
      await MissedPlaysService.send();
      await expectPlays({}, ['a']);
      await full.delete();
      await MissedPlaysService.send(now: true);
      await expectPlays({'a': 1}, isEmpty);
    });

    test('the date stays that of the same song started while it was sent', () async {
      await keep([play('a')]);
      late DateTime started;
      jellyfin.onRead = () {
        MissedPlaysService.starting(const BaseItemId('a'));
        MissedPlaysService.starting(const BaseItemId('b'));
        started = DateTime.now().toUtc();
        scheduleMicrotask(() => jellyfin._count('a', started));
      };
      await MissedPlaysService.send();
      expect(jellyfin.counts['a'], 2);
      expect(jellyfin.last['a']!.difference(started).abs(), lessThan(const Duration(seconds: 1)));
    });

    test('offline mode and other accounts leave them for later', () async {
      await keep([play('theirs', user: 'you'), play('mine')]);
      FinampSetters.setIsOffline(true);
      final requests = jellyfin.requests;
      await MissedPlaysService.send();
      expect(jellyfin.requests, requests);
      FinampSetters.setIsOffline(false);
      await MissedPlaysService.send();
      await expectPlays({'mine': 1}, ['theirs']);
      users.id = 'you';
      await MissedPlaysService.send();
      await expectPlays({'mine': 1, 'theirs': 1}, isEmpty);
    });

    test('what can and what cannot have arrived', () {
      expect(MissedPlaysService.neverArrived(_refused), isTrue);
      expect(MissedPlaysService.neverArrived(const SocketException("Failed host lookup: 'jellyfin'")), isTrue);
      expect(
        MissedPlaysService.neverArrived(const SocketException('HTTP connection timed out after 0:00:10.000000')),
        isTrue,
      );
      expect(
        MissedPlaysService.neverArrived(
          const SocketException('Connection failed', osError: OSError('Network is unreachable', 101)),
        ),
        isTrue,
      );
      expect(MissedPlaysService.neverArrived(_reset), isFalse);
      expect(
        MissedPlaysService.neverArrived(
          const SocketException('No route to host', osError: OSError('No route to host', 113)),
        ),
        isFalse,
        reason: 'a connection that was there can end like this too',
      );
      expect(MissedPlaysService.neverArrived(TimeoutException('')), isFalse);
      expect(MissedPlaysService.neverArrived(http.ClientException('Connection closed while receiving data')), isFalse);
    });
  });

  group('while playing', () {
    late PlaybackHistoryService history;
    setUpAll(() {
      // Discord, which isn't there, is all that fails in it.
      runZonedGuarded(() => history = PlaybackHistoryService(), (_, _) {});
    });
    setUp(() async {
      player.forgetUnplayable();
      online = true;
      native
        ..offline = false
        ..broken.clear();
      await player.setSpeed(40); // 30 seconds of a song are heard in 750 ms
    });
    tearDown(() async {
      jellyfin.holdStop = jellyfin.holdStart = null;
      PlaybackHistoryService.stopWithin = const Duration(minutes: 1);
      queue.reloading = false;
      await player.clearFinampQueueItems();
      await player.stopPlayback();
      await player.setSpeed(1);
      await wait(100);
    });

    /// What a report every few minutes, or any change, comes down to.
    Future<void> report() async {
      // Discord again.
      unawaited(
        runZonedGuarded(
          () => history.onPlaybackStateChanged(queue.getCurrentTrack()!, player.playbackState.value, null),
          (_, _) {},
        ),
      );
      await wait(100);
    }

    test('with a connection every song counts once, and nothing is kept', () async {
      await load(['a', 'b']);
      await wait(900);
      await report();
      await player.skipToNext();
      await wait(1000);
      await expectPlays({'a': 1, 'b': 1}, isEmpty);
    });

    test('without one a song is kept as soon as enough was heard, and counts once later', () async {
      jellyfin.link = _Link.down;
      final started = DateTime.now();
      await load(['c', 'd']);
      await wait(300);
      expect(await waiting(), isEmpty, reason: '16 seconds of it');
      await wait(700);
      expect(await waiting(), ['c'], reason: 'also if the app is closed now');
      jellyfin.link = _Link.up;
      await MissedPlaysService.restart(); // no pause after the failure
      await report();
      await wait(100);
      await expectPlays({'c': 1}, isEmpty);
      expect(jellyfin.progress, 1, reason: "it isn't started a second time");
      expect(jellyfin.last['c']!.difference(started.toUtc()).abs(), lessThan(const Duration(milliseconds: 400)));
      await player.skipToNext();
      await wait(1000);
      await expectPlays({'c': 1, 'd': 1}, isEmpty);
    });

    test("a song that's skipped at once isn't kept", () async {
      jellyfin.link = _Link.down;
      await load(['e', 'f']);
      await wait(200);
      await player.skipToNext();
      await wait(100);
      await player.pause();
      await wait(800);
      expect(await waiting(), isEmpty);
    });

    test('back from offline mode halfway, it still counts once', () async {
      FinampSetters.setIsOffline(true);
      await load(['g', 'h']);
      await wait(1000);
      await expectPlays({}, ['g']);
      expect(jellyfin.requests, 0);
      FinampSetters.setIsOffline(false);
      await wait(200);
      await expectPlays({'g': 1}, isEmpty);
      await report();
      expect(jellyfin.counts, {'g': 1});
    });

    test('back from offline mode before enough was heard, Jellyfin is told as usual', () async {
      FinampSetters.setIsOffline(true);
      await load(['i', 'j']);
      await wait(100);
      FinampSetters.setIsOffline(false);
      await wait(1200);
      await expectPlays({'i': 1}, isEmpty);
    });

    test("an answer that gets lost doesn't count it twice", () async {
      jellyfin.link = _Link.answersLost;
      await load(['k', 'l']);
      await wait(200);
      expect(jellyfin.counts, {'k': 1});
      jellyfin.link = _Link.up;
      await wait(900);
      await expectPlays({'k': 1}, isEmpty);
    });

    test('going back to the start is still the same listen', () async {
      jellyfin.link = _Link.down;
      await load(['m', 'n']);
      await player.seek(const Duration(seconds: 5)); // straight after a song starts, this isn't taken for a seek
      await wait(400);
      final entry = history.history.last;
      await player.seek(Duration.zero);
      await wait(400);
      expect(history.history.last, isNot(same(entry)), reason: 'in the history it starts again');
      expect(await waiting(), ['m'], reason: '20 seconds before and 16 after');
      await player.seek(Duration.zero);
      await wait(1000);
      expect(await waiting(), ['m']);
    });

    test('a queue reloaded halfway, as on going offline, is still the same listen', () async {
      listens.logged.clear();
      await load(['q', 'r']);
      await wait(900);
      await expectPlays({'q': 1}, isEmpty);
      FinampSetters.setIsOffline(true);
      queue.reloading = true;
      await player.clearFinampQueueItems(); // which the player reports as the end
      await wait(50);
      await load(['q', 'r'], at: const Duration(seconds: 40));
      queue.reloading = false;
      await wait(900);
      await expectPlays({'q': 1}, isEmpty);
      await player.skipToNext();
      await wait(900);
      expect(listens.logged.where((title) => title == 'q'), hasLength(1));
      FinampSetters.setIsOffline(false);
      await wait(200);
      await expectPlays({'q': 1, 'r': 1}, isEmpty);
      queue.reloading = true;
      await load(['r', 's'], at: const Duration(seconds: 40));
      queue.reloading = false;
      await wait(200);
      await expectPlays({'q': 1, 'r': 1}, isEmpty);
    });

    test('a single song played again after its end counts again', () async {
      await load(['aa'], at: const Duration(minutes: 3, seconds: 20));
      await wait(900);
      native.device!.end();
      await wait(200);
      expect(player.playbackState.value.playing, isFalse, reason: 'its end');
      final entries = history.history.length;
      unawaited(player.play());
      await wait(300);
      await expectPlays({'aa': 2}, isEmpty);
      expect(history.history, hasLength(entries + 1));
      await player.pause();
      unawaited(player.play());
      await wait(300);
      await expectPlays({'aa': 2}, isEmpty);
    });

    test('and also when the queue was reloaded in between', () async {
      await load(['ee'], at: const Duration(minutes: 3, seconds: 20));
      await wait(900);
      native.device!.end();
      await wait(200);
      queue.reloading = true;
      await load(['ee'], play: false);
      unawaited(player.play());
      await wait(300);
      queue.reloading = false;
      await expectPlays({'ee': 2}, isEmpty);
    });

    test('offline, a song that ended the queue is logged once for every time it was heard', () async {
      FinampSetters.setIsOffline(true);
      addTearDown(() => FinampSetters.setIsOffline(false));
      int logged(String title) => listens.logged.where((other) => other == title).length;
      Future<void> toItsEnd() async {
        await wait(900);
        native.device!.end();
        await wait(200);
      }

      listens.logged.clear();
      await load(['dd'], at: const Duration(minutes: 3, seconds: 20));
      await toItsEnd();
      expect(logged('dd'), 1);
      unawaited(player.play());
      await toItsEnd();
      expect(logged('dd'), 2);

      // With Radio on, the player stays near the end. Once there are more songs, it plays on into them.
      FinampSetters.setRadioEnabled(true);
      addTearDown(() => FinampSetters.setRadioEnabled(false));
      await load(['cc', 'bb'], at: const Duration(minutes: 3, seconds: 20));
      await toItsEnd();
      expect(logged('cc'), 1);
      expect(player.playbackPosition, greaterThan(const Duration(minutes: 3, seconds: 50)));
      unawaited(player.play());
      await wait(50);
      native.device!.next();
      await wait(200);
      expect((current, logged('cc')), ('bb', 1));
    });

    test('a start still on its way is kept at once, but not sent as well', () async {
      final answer = jellyfin.holdStart = Completer();
      await load(['s', 't']);
      await wait(900);
      await MissedPlaysService.send(now: true);
      await expectPlays({}, ['s']);
      answer.complete();
      await wait(100);
      await expectPlays({'s': 1}, isEmpty);
    });

    test('a start still on its way when the app is closed is sent the next time', () async {
      jellyfin.holdStart = Completer();
      await load(['u', 'v']);
      await wait(900);
      await MissedPlaysService.restart();
      await MissedPlaysService.send();
      await expectPlays({'u': 1}, isEmpty);
    });

    test('a listen stays with the account it was made with', () async {
      jellyfin.link = _Link.down;
      await load(['w', 'x']);
      await wait(100);
      users.id = 'you';
      await wait(800);
      jellyfin.link = _Link.up;
      await MissedPlaysService.send(now: true);
      await expectPlays({}, ['w']);
      expect((await MissedPlaysService.waiting()).single.user, 'me');
    });

    test("a report that never gets an answer doesn't keep the next song from being told", () async {
      PlaybackHistoryService.stopWithin = const Duration(milliseconds: 200);
      await load(['y', 'z']);
      await wait(200);
      jellyfin.holdStop = Completer();
      await player.skipToNext();
      await wait(1000);
      await expectPlays({'y': 1, 'z': 1}, isEmpty);
    });

    test('without a connection the date is that of the listen, not of the failed report', () async {
      PlaybackHistoryService.stopWithin = const Duration(milliseconds: 500);
      await load(['a', 'b']);
      await wait(200);
      jellyfin.holdStop = Completer();
      final started = DateTime.now().toUtc();
      await player.skipToNext();
      jellyfin.link = _Link.down;
      await wait(1000);
      jellyfin.link = _Link.up;
      await MissedPlaysService.send(now: true);
      await expectPlays({'a': 1, 'b': 1}, isEmpty);
      expect(jellyfin.last['b']!.difference(started), lessThan(const Duration(milliseconds: 300)));
    });

    test('a report that hangs holds nothing up, and counts once when it gets through after all', () async {
      await load(['o', 'p']);
      await wait(200);
      jellyfin.holdStop = Completer();
      await player.skipToNext(); // the report that p started waits for the one that o stopped
      await wait(1200);
      await expectPlays({'o': 1}, ['p']);
      jellyfin.holdStop!.complete();
      await wait(200);
      await expectPlays({'o': 1, 'p': 1}, isEmpty);
    });
  });
}
