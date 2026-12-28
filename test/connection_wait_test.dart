import 'dart:async';

import 'package:finamp/services/network_status.dart';
import 'package:finamp/services/playback_history_service.dart';
import 'package:finamp/services/playback_recovery.dart';
import 'package:finamp/services/smart_downloads_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';

PlayerException _error(String code) => PlayerException(0, 'Source error [ERROR_CODE_$code <- v <- x]', 0);
final _lost = _error('IO_NETWORK_CONNECTION_FAILED');

void main() {
  late StreamController<bool> changes;
  var online = false;
  late List<(String, Duration)> loads;
  late List<Object?> answers;
  late ConnectionWait wait;

  final hasNetwork = NetworkStatus.hasNetwork;
  final networkChanges = NetworkStatus.changes;

  setUp(() {
    changes = StreamController<bool>.broadcast(sync: true);
    NetworkStatus.changes = () => changes.stream;
    online = false;
    NetworkStatus.hasNetwork = () async => online;
    loads = [];
    answers = [];
    wait = ConnectionWait(
      patience: const Duration(milliseconds: 400),
      firstPause: const Duration(milliseconds: 10),
      longestPause: const Duration(milliseconds: 20),
    );
  });

  tearDown(() {
    NetworkStatus.hasNetwork = hasNetwork;
    NetworkStatus.changes = networkChanges;
    return changes.close();
  });

  Future<Object?> load(String item, Duration position) async {
    loads.add((item, position));
    return answers.isEmpty ? null : answers.removeAt(0);
  }

  Future<ConnectionWaitResult> run({bool maybeServer = false, bool tryFirst = false}) => wait.run(
    item: 'a',
    position: const Duration(seconds: 90),
    load: load,
    maybeServer: maybeServer,
    tryFirst: tryFirst,
  );

  void comeBack() {
    online = true;
    changes.add(true);
  }

  test("only a failing connection counts, not the server's answer or the file", () {
    expect(isConnectionFailure(_lost), isTrue);
    expect(isConnectionFailure(_error('IO_NETWORK_CONNECTION_TIMEOUT')), isTrue);
    expect(isConnectionTimeout(_error('IO_NETWORK_CONNECTION_TIMEOUT')), isTrue);
    expect(isConnectionTimeout(_lost), isFalse);
    expect(isConnectionFailure(_error('IO_BAD_HTTP_STATUS')), isFalse);
    expect(isConnectionFailure(_error('DECODING_FAILED')), isFalse);
    expect(isConnectionFailure(Exception('ERROR_CODE_IO_NETWORK_CONNECTION_FAILED')), isFalse);
  });

  test('the same song goes on where it was once the connection is back', () async {
    final result = run();
    await pumpEventQueue();
    expect(wait.active, isTrue);
    expect(loads, isEmpty, reason: 'nothing is tried, or skipped, without a network');
    comeBack();
    expect(await result, ConnectionWaitResult.resumed);
    expect(loads, [('a', const Duration(seconds: 90))]);
    expect(wait.active, isFalse);
  });

  test("a network that doesn't get through yet is tried again", () async {
    online = true;
    answers = [_lost, _error('IO_NETWORK_CONNECTION_TIMEOUT')];
    expect(await run(), ConnectionWaitResult.resumed);
    expect(loads, hasLength(3));
  });

  test("a timeout while there's a network is the server or the song, so it's skipped as before", () async {
    online = true;
    expect(await run(maybeServer: true), ConnectionWaitResult.notTheConnection);
    expect(loads, isEmpty);
    expect(wait.active, isFalse);
  });

  test('a timeout without a network waits like any other', () async {
    final result = run(maybeServer: true);
    await pumpEventQueue();
    comeBack();
    expect(await result, ConnectionWaitResult.resumed);
  });

  test("a song failing for its own reasons once there's a connection is skipped", () async {
    answers = [_error('IO_BAD_HTTP_STATUS')];
    final result = run();
    await pumpEventQueue();
    comeBack();
    expect(await result, ConnectionWaitResult.unplayable);
    expect(wait.active, isFalse);
  });

  test('another song chosen meanwhile is tried at once, and kept waiting for if it fails too', () async {
    final result = run();
    await pumpEventQueue();
    answers = [_lost];
    wait.redirect('b', Duration.zero);
    await pumpEventQueue();
    expect(loads, [('b', Duration.zero)], reason: 'it could be on the phone');
    expect((wait.active, wait.item), (true, 'b'));
    comeBack();
    expect(await result, ConnectionWaitResult.resumed);
    expect(loads.last, ('b', Duration.zero));
  });

  test("choosing another song doesn't wait for a try that hangs", () async {
    final hanging = Completer<Object?>();
    final tried = <String>[];
    online = true;
    final result = wait.run(
      item: 'a',
      position: Duration.zero,
      tryFirst: true,
      load: (item, _) {
        tried.add(item);
        return item == 'a' ? hanging.future : Future.value();
      },
    );
    await pumpEventQueue();
    wait.redirect('b', Duration.zero);
    expect(await result, ConnectionWaitResult.resumed);
    expect(tried, ['a', 'b']);
  });

  test('another queue ends the wait at once, and nothing of the old one loads', () async {
    final result = run();
    await pumpEventQueue();
    wait.abandon();
    expect(wait.active, isFalse);
    expect(await result, ConnectionWaitResult.abandoned);
    comeBack();
    await pumpEventQueue();
    expect(loads, isEmpty);
    wait.redirect('b', Duration.zero);
    expect(wait.active, isFalse, reason: 'skips go to the player again');
  });

  test('without a connection in time it gives up but keeps the place, and play goes on from it', () async {
    expect(await run(), ConnectionWaitResult.gaveUp);
    expect((wait.active, wait.parked, wait.item), (true, true, 'a'));
    expect(wait.position, const Duration(seconds: 90));
    expect(loads, isEmpty);

    // Play pressed: tried at once, even if Android doesn't report a network.
    expect(await run(tryFirst: true), ConnectionWaitResult.resumed);
    expect(loads, [('a', const Duration(seconds: 90))]);
    expect((wait.active, wait.parked), (false, false));
  });

  test("a network that never gets through doesn't keep it trying for ever", () async {
    online = true;
    answers = List.filled(1000, _lost, growable: true);
    expect(await run(), ConnectionWaitResult.gaveUp);
    expect(loads.length, lessThan(45));
  });

  test('a song barely heard is no offline listen', () {
    const song = Duration(minutes: 4);
    bool counts(int heard, [Duration? total = song]) =>
        PlaybackHistoryService.countsOffline(Duration(seconds: heard), total);
    expect(counts(0), isFalse);
    expect(counts(9), isFalse);
    expect(counts(30), isTrue);
    expect(counts(200), isTrue);
    expect(counts(29, null), isFalse);
    expect(counts(30, null), isTrue);
    expect(counts(12, const Duration(seconds: 20)), isTrue, reason: 'most of an interlude');
    expect(counts(5, const Duration(seconds: 20)), isFalse);
  });

  test('the Smart Downloads playlist is created with a list of songs, though empty', () {
    // Jellyfin answers 400, "The Ids field is required", when it's null.
    final json = SmartDownloadsService.emptyPlaylist('me').toJson();
    expect(json['Ids'], isEmpty);
    expect(json['Ids'], isNotNull);
    expect(json['Name'], SmartDownloadsService.playlistName);
    expect(json['UserId'], 'me');
    expect(json['IsPublic'], isFalse);
  });
}
