// Listen Together from the player's own buttons, compilations and refused listens in scrobbling, Play On's volume,
// repeat and shuffle, and pages that lost something or didn't fit.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/screens/car_mode_screen.dart';
import 'package:finamp/screens/concerts_screen.dart';
import 'package:finamp/screens/playlist_import_screen.dart';
import 'package:finamp/screens/quiz_screen.dart';
import 'package:finamp/services/concert_service.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/listening_log_service.dart';
import 'package:finamp/services/playon_service.dart';
import 'package:finamp/services/music_player_background_task.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:finamp/services/scrobble_service.dart';
import 'package:finamp/services/sync_play_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'player_harness.dart';

class _User extends Fake implements FinampUserHelper {
  @override
  final currentUser = FinampUser(
    id: 'me',
    publicAddress: 'https://music.example.com',
    localAddress: DefaultSettings.localNetworkAddress,
    preferLocalNetwork: false,
    isLocal: false,
    accessToken: 'token',
    serverId: 'home',
  );
  @override
  String get authorizationHeader => '';
}

class _Api extends Fake implements JellyfinApiHelper {
  List<BaseItemDto> songs = [];
  @override
  dynamic noSuchMethod(Invocation invocation) => switch (invocation.memberName) {
    #getItems => Future<List<BaseItemDto>?>.value(songs),
    _ => super.noSuchMethod(invocation),
  };
}

/// The harness's queue, which can be the group's.
class _Queue extends Queue {
  _Queue() : super(() => player);
  QueueItemSource source = QueueService.savedQueueSource;
  FinampLoopMode mode = FinampLoopMode.none;
  final orders = <FinampPlaybackOrder>[];
  @override
  FinampQueueInfo getQueue() {
    final songs = [for (final source in player.audioSources) (source as dynamic).tag as FinampQueueItem];
    final index = player.queueIndex ?? 0;
    return FinampQueueInfo(
      id: 'q',
      previousTracks: songs.take(index).toList(),
      currentTrack: songs.elementAtOrNull(index),
      nextUp: [],
      queue: songs.skip(index + 1).toList(),
      source: source,
      saveState: SavedQueueState.saving,
      sourceLibrary: null,
    );
  }

  @override
  FinampLoopMode get loopMode => mode;
  @override
  set loopMode(FinampLoopMode value) => mode = value;
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #setPlaybackOrder) return super.noSuchMethod(invocation);
    orders.add(invocation.positionalArguments.first as FinampPlaybackOrder);
    return Future<bool>.value(true);
  }
}

Widget _app(Widget home, {double text = 1}) => UncontrolledProviderScope(
  container: GetIt.instance<ProviderContainer>(),
  child: MaterialApp(
    navigatorKey: GlobalSnackbar.rawMaterialAppNavigatorKey,
    scaffoldMessengerKey: GlobalSnackbar.rawMaterialAppScaffoldKey,
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(text)),
      child: child!,
    ),
    home: home,
  ),
);

void main() {
  late _Queue ownQueue;
  final api = _Api();

  setUpAll(() async {
    await setUpEverything();
    GetIt.instance
      ..unregister<QueueService>()
      ..registerSingleton<QueueService>(ownQueue = _Queue())
      ..unregister<FinampUserHelper>()
      ..registerSingleton<FinampUserHelper>(_User())
      ..registerSingleton<JellyfinApiHelper>(api);
  });
  tearDownAll(() => folder.delete(recursive: true));

  _listenTogether(() => ownQueue);

  group('Play On', () {
    Future<void> command(String name, [Map<String, String>? arguments]) =>
        PlayOnService.playerCommand({'Name': name, 'Arguments': ?arguments});
    setUp(() => player.setVolume(0.5));
    tearDown(() => player.setVolume(1));

    test('turns the volume up and down from another app', () async {
      await command('VolumeUp');
      expect(player.volume, 0.55);
      await command('VolumeDown');
      await command('VolumeDown');
      expect(player.volume, 0.45);
      player.setVolume(0.98);
      await command('VolumeUp');
      expect(player.volume, 1);
    });

    test('mutes, and goes back to the volume of before', () async {
      await command('Mute');
      await command('Mute');
      expect(player.volume, 0);
      await command('Unmute');
      expect(player.volume, 0.5);
      await command('Unmute');
      expect(player.volume, 0.5);
      await command('ToggleMute');
      expect(player.volume, 0);
      await command('ToggleMute');
      expect(player.volume, 0.5);
    });

    test('repeats and shuffles', () async {
      await command('SetRepeatMode', {'RepeatMode': 'RepeatOne'});
      expect(ownQueue.mode, FinampLoopMode.one);
      await command('SetRepeatMode', {'RepeatMode': 'RepeatAll'});
      expect(ownQueue.mode, FinampLoopMode.all);
      await command('SetRepeatMode', {'RepeatMode': 'RepeatNone'});
      expect(ownQueue.mode, FinampLoopMode.none);
      await command('SetShuffleQueue', {'ShuffleMode': 'Shuffle'});
      await command('SetShuffleQueue', {'ShuffleMode': 'Sorted'});
      await command('SetPlaybackOrder', {'PlaybackOrder': 'Shuffle'});
      expect(ownQueue.orders, [FinampPlaybackOrder.shuffled, FinampPlaybackOrder.linear, FinampPlaybackOrder.shuffled]);
    });

    test("doesn't offer what it can't do", () {
      for (final name in ['TakeScreenshot', 'ChannelUp', 'SetSubtitleStreamIndex', 'GoToSearch']) {
        expect(PlayOnService.supportedCommands, isNot(contains(name)));
      }
    });
  });

  group('a compilation', () {
    FinampHistoryItem listen({String? albumArtist, List<String>? artists, List<Map<String, String>>? ids}) =>
        FinampHistoryItem(
          item: FinampQueueItem(
            item: MediaItem(
              id: 'x',
              title: 'x',
              extras: {
                'itemJson': <String, dynamic>{
                  'Id': 'x',
                  'Name': 'x',
                  'Type': 'Audio',
                  'AlbumArtist': albumArtist,
                  'AlbumArtists': [
                    {'Name': albumArtist, 'Id': 'album-artist'},
                  ],
                  'Artists': artists,
                  'ArtistItems': ids,
                  'RunTimeTicks': 240 * 10000000,
                },
              },
            ),
            source: QueueService.savedQueueSource,
          ),
          startTime: DateTime.now().subtract(const Duration(minutes: 10)),
        );
    File log() => File('${folder.path}/listening_log.jsonl');
    setUp(() {
      final real = ListeningLogService.account;
      ListeningLogService.account = () => 'account-of-mine';
      addTearDown(() => ListeningLogService.account = real);
      if (log().existsSync()) log().deleteSync();
    });

    test("is logged and scrobbled by the songs' own artists", () async {
      await SharedPreferencesAsync().setString('scrobbleListenBrainzToken', 'token');
      addTearDown(() => SharedPreferencesAsync().remove('scrobbleListenBrainzToken'));
      final sent = <Object?>[];
      await http.runWithClient(
        () async {
          ListeningLogService.record(
            listen(
              albumArtist: 'Various Artists',
              artists: ['Someone', 'Guest'],
              ids: [
                {'Name': 'Someone', 'Id': 'someone'},
                {'Name': 'Guest', 'Id': 'guest'},
              ],
            ),
            heard: const Duration(minutes: 3),
          );
          final entry = (await ListeningLogService.load()).single;
          expect((entry.artist, entry.artistId), ('Someone', 'someone'));
          for (var i = 0; i < 300 && sent.isEmpty; i++) {
            await wait(10);
          }
        },
        () => MockClient((request) async {
          sent.add((((jsonDecode(request.body) as Map)['payload'] as List).single as Map)['track_metadata']);
          return http.Response('{}', 200);
        }),
      );
      expect((sent.single as Map)['artist_name'], 'Someone');
    });

    test('leaves ordinary albums with the artist of the album', () async {
      ListeningLogService.record(
        listen(albumArtist: 'Band', artists: ['Guest', 'Band']),
        heard: const Duration(minutes: 3),
      );
      final entry = (await ListeningLogService.load()).single;
      expect((entry.artist, entry.artistId), ('Band', 'album-artist'));
    });

    test('logged before counts for no artist, and stays as it was for other devices', () {
      final json = {'t': 1, 'ms': 60000, 'id': 'x', 'n': 'x', 'arId': 'various', 'ar': 'Various Artists'};
      final entry = ListenEntry.fromJson(json);
      expect((entry.artist, entry.artistId), (null, null));
      expect(entry.toJson(), json);
      expect(ConcertService.topArtists([entry], DateTime.fromMillisecondsSinceEpoch(2)), isEmpty);
    });
  });

  group('waiting listens', () {
    late File file;
    late List<List<String>> batches;
    setUp(() async {
      batches = [];
      file = File('${folder.path}/scrobble_queue.jsonl');
      await SharedPreferencesAsync().setString('scrobbleListenBrainzToken', 'token');
    });
    tearDown(() async {
      await SharedPreferencesAsync().remove('scrobbleListenBrainzToken');
      if (file.existsSync()) file.deleteSync();
    });
    void queue(Iterable<String> names) => file.writeAsStringSync(
      [
        for (final name in names) '${jsonEncode({'t': 1000, 'n': name, 'ar': 'A', 'lb': true, 'lf': false})}\n',
      ].join(),
    );
    Future<void> send(int Function(List<String> names) status, {Map<String, String> headers = const {}}) =>
        http.runWithClient(
          ScrobbleService.sendNow,
          () => MockClient((request) async {
            final names = [
              for (final listen in (jsonDecode(request.body) as Map)['payload'] as List)
                ((listen as Map)['track_metadata'] as Map)['track_name'] as String,
            ];
            batches.add(names);
            return http.Response('{}', status(names), headers: headers);
          }),
        );

    test("one that ListenBrainz never takes doesn't hold up the rest", () async {
      queue(['bad', 'good']);
      await send((names) => names.contains('bad') ? 400 : 200);
      expect(batches, [
        ['bad', 'good'],
        ['bad'],
        ['good'],
      ]);
      expect(await ScrobbleService.pendingCount(), 0);
    });

    void queueAhead(DateTime time) =>
        file.writeAsStringSync(file.readAsStringSync().replaceFirst('"t":1000', '"t":${time.millisecondsSinceEpoch}'));

    test("one refused while the phone's clock is ahead is kept, and the others are sent", () async {
      queue(['ahead', 'good']);
      queueAhead(DateTime.now().subtract(const Duration(minutes: 5)));
      const date = 'Wed, 01 Jan 2025 12:00:00 GMT';
      await expectLater(
        send((names) => names.contains('ahead') ? 400 : 200, headers: {'date': date}),
        throwsA(isA<ScrobbleException>()),
      );
      expect(batches.last, ['good']);
      expect(await ScrobbleService.pendingCount(), 1);
      await send((_) => 200);
      expect(await ScrobbleService.pendingCount(), 0);
    });

    test("those whose time has yet to come wait, without holding up the others", () async {
      queue(['ahead', for (var i = 0; i < 120; i++) 'song $i']);
      queueAhead(DateTime.now().add(const Duration(days: 1)));
      await send((_) => 200);
      expect(batches.map((batch) => batch.length), [100, 20]);
      expect(await ScrobbleService.pendingCount(), 1);
      // Nothing to send now, which doesn't go on forever either.
      await send((_) => 200);
      expect(batches, hasLength(2));
    });

    for (final status in [401, 403, 429, 500]) {
      test('all stay after an answer of $status', () async {
        queue(['one', 'two']);
        await expectLater(send((_) => status), throwsA(isA<ScrobbleException>()));
        expect(batches, hasLength(1));
        expect(await ScrobbleService.pendingCount(), 2);
      });
    }

    test('are all sent, also more than fit in one go', () async {
      queue([for (var i = 0; i < 130; i++) 'song $i']);
      await send((_) => 200);
      expect(batches.map((batch) => batch.length), [100, 30]);
      expect(await ScrobbleService.pendingCount(), 0);
    });
  });

  group('importing a playlist', () {
    test('reads files that are not UTF-8', () {
      expect(PlaylistImportScreen.decode(utf8.encode('Björk - Jóga')), 'Björk - Jóga');
      expect(PlaylistImportScreen.decode(latin1.encode('Björk - Jóga')), 'Björk - Jóga');
    });

    test('knows when a Spotify link may have left out songs', () {
      const link = 'https://open.spotify.com/playlist/abc';
      expect(PlaylistImportScreen.reachedSpotifyLimit(link, 100), isTrue);
      expect(PlaylistImportScreen.reachedSpotifyLimit(link, 99), isFalse);
      expect(PlaylistImportScreen.reachedSpotifyLimit('a list', 100), isFalse);
    });
  });

  testWidgets('concert settings are kept when the page is left without Done', (tester) async {
    const permissions = MethodChannel('flutter.baseflow.com/permissions/methods');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(permissions, (_) async => <int, int>{});
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(permissions, null));
    await tester.pumpWidget(_app(const ConcertsScreen()));
    await tester.runAsync(() => wait(100));
    await tester.pump();
    await tester.enterText(find.byType(TextField).at(0), 'my-key');
    await tester.enterText(find.byType(TextField).at(2), 'Utrecht');
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => wait(100));
    final settings = (await tester.runAsync(ConcertService.loadSettings))!;
    expect((settings.apiKey, settings.city), ('my-key', 'Utrecht'));
  });

  testWidgets('car mode keeps the screen on while it is open', (tester) async {
    final asked = <bool>[];
    const channel = 'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle';
    const codec = StandardMessageCodec();
    tester.binding.defaultBinaryMessenger.setMockMessageHandler(channel, (message) async {
      // A list with the message, in a type of its own around the list with the state.
      asked.add(message!.buffer.asUint8List(message.offsetInBytes, message.lengthInBytes).last == 1);
      return codec.encodeMessage(<Object?>[null]);
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMessageHandler(channel, null));
    await tester.pumpWidget(_app(const CarModeScreen()));
    await tester.pump();
    expect(asked, [true]);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(asked, [true, false]);
  });

  for (final (name, size, text) in [
    ('in landscape', const Size(720, 340), 1.0),
    ('with large text', const Size(360, 640), 2.5),
  ]) {
    testWidgets('a quiz question fits $name', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      api.songs = [
        for (var i = 0; i < 20; i++)
          BaseItemDto(
            id: BaseItemId('song$i'),
            name: 'Title ${String.fromCharCode(65 + i)}',
            type: 'Audio',
            albumArtist: 'Artist ${String.fromCharCode(65 + i)}',
            runTimeTicks: 200 * 10000000,
          ),
      ];
      await tester.pumpWidget(_app(const QuizScreen(), text: text));
      await tester.scrollUntilVisible(find.byType(FilledButton), 200, scrollable: find.byType(Scrollable).first);
      await tester.ensureVisible(find.byType(FilledButton));
      await tester.pump();
      await tester.tap(find.byType(FilledButton));
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(() => wait(20));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.textContaining('Title'), findsWidgets);
      final choice = find.textContaining('Title').last;
      await tester.ensureVisible(choice);
      await tester.pump();
      await tester.tap(choice);
      await tester.pump();
      expect(tester.takeException(), isNull);
      // Messages still waiting from the tests before.
      while (find.byType(SnackBar).evaluate().isNotEmpty) {
        GlobalSnackbar.rawMaterialAppScaffoldKey.currentState!.removeCurrentSnackBar();
        await tester.pump(const Duration(seconds: 1));
      }
      final next = find.byType(FilledButton).last;
      await tester.ensureVisible(next);
      await tester.pump();
      expect(next.hitTestable(), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 10));
    });
  }
}

/// Listen Together: what the listener does goes to the group, what the group or the app does stays here.
void _listenTogether(_Queue Function() queue) => group('in a Listen Together group', () {
  late List<(String, Map<String, dynamic>)> asked;
  Future<http.Response> Function() answer = () async => http.Response('', 204);

  Future<T> online<T>(Future<T> Function() body) => http.runWithClient(
    body,
    () => MockClient((request) {
      asked.add((request.url.path.split('/').last, jsonDecode(request.body) as Map<String, dynamic>));
      return answer();
    }),
  );
  List<String> told() => [for (final (path, _) in asked) path];
  final togetherSource = QueueItemSource.rawId(
    type: QueueItemSourceType.remoteClient,
    name: const QueueItemSourceName(type: QueueItemSourceNameType.preTranslated, pretranslatedName: 'Together'),
    id: 'syncPlay',
  );
  bool playing() => player.playbackState.value.playing;
  Future<void> command(String name, {int seconds = 0}) => SyncPlayService.handleMessage({
    'MessageType': 'SyncPlayCommand',
    'Data': {'Command': name, 'When': DateTime.now().toUtc().toIso8601String(), 'PositionTicks': seconds * 10000000},
  });

  setUp(() async {
    asked = [];
    answer = () async => http.Response('', 204);
    SyncPlayService.groupWait = const Duration(milliseconds: 300);
    await load(['a', 'b', 'c'], index: 1);
    queue().source = togetherSource;
    SyncPlayService.group.add((id: 'g', name: 'Together', participants: [], state: 'Playing'));
  });
  tearDown(() async {
    SyncPlayService.group.add(null);
    queue().source = QueueService.savedQueueSource;
    await player.clearFinampQueueItems();
    await player.stopPlayback();
    await wait(60);
  });

  test('pausing goes quiet at once and pauses the group', () async {
    await online(() async {
      await player.togglePlayback();
      expect(playing(), isFalse);
      await wait(20);
      expect(told(), ['Pause']);
    });
  });

  test('playing waits for the group to say when', () async {
    await online(() async {
      await command('Pause');
      await wait(50);
      expect(playing(), isFalse);
      unawaited(player.togglePlayback());
      await wait(20);
      expect(told(), ['Unpause']);
      expect(playing(), isFalse);
      await command('Unpause');
      await wait(50);
      expect(playing(), isTrue);
      expect(told(), ['Unpause']);
    });
  });

  test('seeking takes the group along', () async {
    await online(() async {
      await player.seek(const Duration(seconds: 90));
      await wait(20);
      expect(asked.single.$1, 'Seek');
      expect(asked.single.$2, {'PositionTicks': 900000000});
      expect(native.device!.position, 90000);
    });
  });

  test('previous goes to the group, or back to the start of the song', () async {
    await online(() async {
      final asking = player.skipToPrevious();
      await wait(20);
      expect(told(), ['PreviousItem']);
      await SyncPlayService.handleMessage({
        'MessageType': 'SyncPlayGroupUpdate',
        'Data': {
          'Type': 'StateUpdate',
          'Data': {'State': 'Waiting'},
        },
      });
      await asking;
      expect(current, 'b', reason: 'the group says what plays');
      await player.seek(const Duration(seconds: 90), userInitiated: false);
      await player.skipToPrevious();
      await wait(20);
      expect(told(), ['PreviousItem', 'Seek']);
      expect(asked.last.$2, {'PositionTicks': 0});
    });
  });

  test("the group's own commands aren't sent back to it", () async {
    await online(() async {
      await command('Pause', seconds: 30);
      await wait(50);
      expect(playing(), isFalse);
      expect(native.device!.position, 30000);
      await command('Seek', seconds: 60);
      await wait(50);
      expect(native.device!.position, 60000);
      await command('Unpause', seconds: 60);
      await wait(50);
      expect(playing(), isTrue);
      expect(told(), ['Ready']);
    });
  });

  test('what the app does by itself stays on this device', () async {
    await online(() async {
      await player.pause(cause: 'the sleep timer');
      expect(playing(), isFalse);
      unawaited(SyncPlayService.locally(() => player.play()));
      await wait(20);
      expect(playing(), isTrue);
      await player.pause(by: PauseBy.queueChange);
      unawaited(player.play(disableFade: true));
      await player.seek(const Duration(seconds: 5), userInitiated: false);
      await SyncPlayService.locally(() => player.pause());
      await wait(20);
      expect(playing(), isFalse);
      expect(asked, isEmpty);
    });
  });

  test('something else played here, or after leaving, is nobody else\'s', () async {
    await online(() async {
      queue().source = QueueService.savedQueueSource;
      await player.pause();
      unawaited(player.play());
      await player.seek(const Duration(seconds: 3));
      await player.skipToPrevious();
      await wait(60);
      expect(current, 'a');
      // Its queue is still here after leaving.
      queue().source = togetherSource;
      SyncPlayService.group.add(null);
      await wait(60);
      await player.pause();
      expect(playing(), isFalse);
      await player.seek(const Duration(seconds: 4));
      expect(asked, isEmpty);
    });
  });

  test("a late answer doesn't touch what was started here meanwhile", () async {
    await online(() async {
      answer = () => Completer<http.Response>().future;
      final asking = player.skipToPrevious();
      await wait(20);
      queue().source = QueueService.savedQueueSource;
      await asking;
      await wait(60);
      expect(current, 'b');
    });
  });

  test('a play pressed just before leaving still plays here, and the group is left out', () async {
    await online(() async {
      await command('Pause');
      await wait(50);
      answer = () => Completer<http.Response>().future;
      unawaited(player.seek(const Duration(seconds: 3)));
      await wait(20);
      unawaited(player.play());
      await wait(20);
      SyncPlayService.group.add(null);
      await wait(500);
      expect(told(), ['Seek']);
      expect(playing(), isTrue);
    });
  });

  for (final (name, failing) in <(String, Future<http.Response> Function())>[
    ('has trouble', () async => http.Response('', 500)),
    ('does not answer', () => Completer<http.Response>().future),
    ('let go of this device', () async => http.Response('', 403)),
    ('has no way to send its commands here', () async => http.Response('', 204)),
  ]) {
    testWidgets('a server that $name leaves it to this device, and it says so', (tester) async {
      await tester.pumpWidget(_app(const Scaffold()));
      await tester.runAsync(
        () => online(() async {
          answer = failing;
          await player.pause();
          expect(playing(), isFalse);
          await wait(400);
          unawaited(player.play());
          await wait(400);
          expect(playing(), isTrue);
          await wait(60);
          await player.skipToPrevious();
          await wait(60);
          expect(current, 'a');
        }),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining("Couldn't reach the group"), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 10));
    });
  }

  test("a play the group didn't hear of doesn't undo a pause after it", () async {
    await online(() async {
      await command('Pause');
      await wait(20);
      answer = () => Completer<http.Response>().future;
      unawaited(player.play());
      await wait(100);
      await player.pause();
      await wait(700);
      expect(playing(), isFalse);
    });
  });
});
