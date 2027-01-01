// Listen Together: the group moves on when a song ends, and a group that's gone can be left.
import 'dart:convert';

import 'package:audio_service/audio_service.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/music_player_background_task.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:finamp/services/sync_play_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rxdart/rxdart.dart';

class _Me extends Fake implements FinampUser {
  @override
  String get baseURL => 'http://server';
}

class _User extends Fake implements FinampUserHelper {
  @override
  FinampUser? get currentUser => _Me();
  @override
  String get authorizationHeader => '';
}

class _Api extends Fake implements JellyfinApiHelper {
  @override
  dynamic noSuchMethod(Invocation invocation) => invocation.memberName == #getItems
      ? Future<List<BaseItemDto>?>.value([
          for (final id in invocation.namedArguments[#itemIds] as List<BaseItemId>)
            BaseItemDto(id: id, name: id.raw, type: 'Audio'),
        ])
      : super.noSuchMethod(invocation);
}

class _Queue extends Fake implements QueueService {
  List<FinampQueueItem> items = [];
  int index = 0;
  QueueItemSource source = QueueService.savedQueueSource;
  final current = BehaviorSubject<FinampQueueItem?>.seeded(null);

  void moveTo(int to) {
    index = to;
    current.add(items[to]);
  }

  @override
  BehaviorSubject<FinampQueueItem?> getCurrentTrackStream() => current;
  @override
  FinampQueueInfo getQueue() => FinampQueueInfo(
    id: 'q',
    previousTracks: items.take(index).toList(),
    currentTrack: items.elementAtOrNull(index),
    nextUp: [],
    queue: items.skip(index + 1).toList(),
    source: source,
    saveState: SavedQueueState.saving,
    sourceLibrary: null,
  );
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #startPlayback) return super.noSuchMethod(invocation);
    source = invocation.namedArguments[#source] as QueueItemSource;
    items = [
      for (final item in invocation.namedArguments[#items] as List<BaseItemDto>)
        FinampQueueItem(
          item: MediaItem(id: item.id.raw, title: item.name!, extras: {'itemJson': item.toJson(setOffline: false)}),
          source: source,
        ),
    ];
    moveTo(invocation.namedArguments[#startingIndex] as int);
    return Future<void>.value();
  }
}

class _Player extends Fake implements MusicPlayerBackgroundTask {
  _Player(this.songs);
  final _Queue songs;
  @override
  Future<void> skipToNext() async => songs.moveTo(songs.index + 1);
  @override
  Future<void> skipToPrevious({bool forceSkip = false}) async => songs.moveTo(songs.index - 1);
  @override
  Future<void> pause({bool disableFade = false, PauseBy by = PauseBy.listener, String? cause}) async {}
  @override
  Future<void> seek(Duration position, {bool userInitiated = true}) async {}
}

void main() {
  late _Queue queue;
  late List<(String, Object?)> asked;
  late int status;

  setUp(() {
    asked = [];
    status = 204;
    SyncPlayService.settle = const Duration(milliseconds: 5);
    SyncPlayService.tellAgain = const Duration(milliseconds: 60);
    queue = _Queue();
    GetIt.instance.registerSingleton<FinampUserHelper>(_User());
    GetIt.instance.registerSingleton<JellyfinApiHelper>(_Api());
    GetIt.instance.registerSingleton<QueueService>(queue);
    GetIt.instance.registerSingleton<MusicPlayerBackgroundTask>(_Player(queue));
  });
  tearDown(() async {
    await update('GroupLeft');
    await GetIt.instance.reset();
  });

  Future<void> online(Future<void> Function() body) => http.runWithClient(
    body,
    () => MockClient((request) async {
      asked.add((request.url.path.split('/').last, (jsonDecode(request.body) as Map)['PlaylistItemId']));
      return http.Response('', status);
    }),
  );
  Future<void> settled() => Future<void>.delayed(const Duration(milliseconds: 40));
  Map<String, Object?> playing(int index, {bool repeat = false}) => {
    if (repeat) 'RepeatMode': 'RepeatAll',
    'Playlist': [
      for (final id in ['a', 'b', 'c']) {'ItemId': id, 'PlaylistItemId': 'entry-$id'},
    ],
    'PlayingItemIndex': index,
    'IsPlaying': true,
    'StartPositionTicks': 0,
  };
  Future<void> join() async {
    await update('GroupJoined', {'GroupId': 'g', 'GroupName': 'Together', 'State': 'Playing'});
    await update('PlayQueue', playing(0));
    await settled();
    asked.clear();
  }

  List<Object?> told() => [
    for (final (path, entry) in asked)
      if (path == 'NextItem') entry,
  ];

  test(
    'a song ending here moves the group on, once',
    () => online(() async {
      await join();
      queue.moveTo(1);
      await settled();
      expect(told(), ['entry-a']);
      // Back and on again before the group has moved on.
      queue
        ..moveTo(0)
        ..moveTo(1);
      await settled();
      expect(told(), ['entry-a']);
      // The server's answer, to everyone in the group.
      await update('PlayQueue', playing(1));
      await settled();
      expect(queue.index, 1);
      expect(told(), ['entry-a']);
      queue.moveTo(2);
      await settled();
      expect(told(), ['entry-a', 'entry-b']);
    }),
  );

  test(
    'a skip by the group is no news for the group',
    () => online(() async {
      await join();
      await update('PlayQueue', playing(1));
      await update('PlayQueue', playing(2));
      await settled();
      expect(queue.index, 2);
      await update('PlayQueue', playing(1));
      await settled();
      expect(queue.index, 1);
      expect(told(), isEmpty);
    }),
  );

  test(
    'something else played here, or a paused group, is left alone',
    () => online(() async {
      await join();
      await update('StateUpdate', {'State': 'Paused'});
      queue.moveTo(1);
      await settled();
      await update('StateUpdate', {'State': 'Playing'});
      queue
        ..source = QueueService.savedQueueSource
        ..moveTo(0)
        ..moveTo(1);
      await settled();
      expect(told(), isEmpty);
    }),
  );

  test(
    'a song end the server did not hear of is told again',
    () => online(() async {
      await join();
      status = 500;
      queue.moveTo(1);
      await settled();
      expect(told(), ['entry-a']);
      status = 204;
      await settled();
      await settled();
      expect(told(), ['entry-a', 'entry-a']);
    }),
  );

  test(
    'a group that missed more than one song end comes to the song playing here',
    () => online(() async {
      await join();
      status = 500;
      queue.moveTo(1);
      await settled();
      status = 204;
      queue.moveTo(2);
      await settled();
      await settled();
      await settled();
      expect(asked, [('NextItem', 'entry-a'), ('SetPlaylistItem', 'entry-c')]);
    }),
  );

  test(
    'the end of the queue is told too, for a group that repeats',
    () => online(() async {
      await join();
      SyncPlayService.queueEnded();
      await settled();
      expect(told(), ['entry-a']);
      await update('StateUpdate', {'State': 'Paused'});
      SyncPlayService.queueEnded();
      await settled();
      expect(told(), ['entry-a']);
      // The last one, on a bad connection: the player is back at the first song when it's told again.
      await update('PlayQueue', playing(2));
      await settled();
      status = 500;
      SyncPlayService.queueEnded();
      queue.moveTo(0);
      await settled();
      status = 204;
      await settled();
      await settled();
      expect(told(), ['entry-a', 'entry-c', 'entry-c']);
    }),
  );

  for (final repeat in [true, false]) {
    test('without a connection until the queue ended, a group ${repeat ? 'that repeats' : 'that does not'}', () {
      return online(() async {
        await join();
        await update('PlayQueue', playing(1, repeat: repeat));
        await settled();
        asked.clear();
        status = 500;
        queue.moveTo(2);
        await settled();
        SyncPlayService.queueEnded();
        queue.moveTo(0);
        await settled();
        status = 204;
        asked.clear();
        await settled();
        await settled();
        await settled();
        expect(asked, repeat ? [('SetPlaylistItem', 'entry-a')] : isEmpty);
      });
    });
  }

  for (final (name, action) in <(String, Future<void> Function())>[
    ('leaving', SyncPlayService.leaveGroup),
    ('a lost connection coming back', SyncPlayService.checkMembership),
  ]) {
    test(
      '$name clears a group this device is no longer in',
      () => online(() async {
        await join();
        status = 403;
        await action();
        expect(SyncPlayService.group.value, isNull);
      }),
    );
    test(
      '$name leaves the group alone when the server is in trouble',
      () => online(() async {
        await join();
        status = 500;
        await action().catchError((Object _) {});
        expect(SyncPlayService.group.value, isNotNull);
      }),
    );
  }

  test(
    'a lost connection coming back keeps a group this device is still in',
    () => online(() async {
      await join();
      await SyncPlayService.checkMembership();
      expect(asked.single.$1, 'Ping');
      expect(SyncPlayService.group.value, isNotNull);
    }),
  );
}

Future<void> update(String type, [Map<String, Object?>? data]) => SyncPlayService.handleMessage({
  'MessageType': 'SyncPlayGroupUpdate',
  'Data': {'Type': type, 'Data': data},
});
