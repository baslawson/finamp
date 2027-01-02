// The song that plays while the app is closed still gets into the listening history.
import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/services/listening_log_service.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

late Directory _folder;

class _Paths extends PathProviderPlatform {
  @override
  Future<String?> getApplicationSupportPath() async => _folder.path;
}

FinampHistoryItem _listen(String name, {Duration ago = const Duration(minutes: 10)}) => FinampHistoryItem(
  item: FinampQueueItem(
    item: MediaItem(
      id: name,
      title: name,
      extras: {
        'itemJson': <String, dynamic>{
          'Id': name,
          'Name': name,
          'Type': 'Audio',
          'AlbumArtist': 'Artist',
          'RunTimeTicks': 240 * 10000000,
        },
      },
    ),
    source: QueueService.savedQueueSource,
  ),
  startTime: DateTime.now().subtract(ago),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final realAccount = ListeningLogService.account;

  setUp(() async {
    _folder = await Directory.systemTemp.createTemp('finamp-kept-');
    PathProviderPlatform.instance = _Paths();
    SharedPreferencesAsyncPlatform.instance = InMemorySharedPreferencesAsync.empty();
    ListeningLogService.account = () => 'account-of-mine';
  });
  tearDown(() async {
    await ListeningLogService.load();
    ListeningLogService.account = realAccount;
    await _folder.delete(recursive: true);
  });

  File kept() => File('${_folder.path}/listening_log_current.json');
  Future<List<String>> logged() async => [
    for (final entry in await ListeningLogService.load()) '${entry.track} ${entry.listened.inSeconds}',
  ];

  test('at the next start, once', () async {
    ListeningLogService.keep(_listen('a'), const Duration(seconds: 60));
    ListeningLogService.keep(_listen('a'), const Duration(seconds: 90));
    expect(await logged(), isEmpty);
    await ListeningLogService.logKept();
    expect(await logged(), ['a 90']);
    expect((await ListeningLogService.load()).single.account, 'account-');
    expect(kept().existsSync(), isFalse);
    await ListeningLogService.logKept();
    expect(await logged(), ['a 90']);
  });

  test("not when it was logged because another song started", () async {
    final listen = _listen('a');
    ListeningLogService.keep(listen, const Duration(seconds: 60));
    ListeningLogService.record(listen, heard: const Duration(seconds: 100));
    expect(await logged(), ['a 100']);
    expect(kept().existsSync(), isFalse);
    await ListeningLogService.logKept();
    expect(await logged(), ['a 100']);
  });

  test('not when the app was closed right between logging and forgetting it', () async {
    final listen = _listen('a');
    ListeningLogService.keep(listen, const Duration(seconds: 60));
    await ListeningLogService.load();
    final before = kept().readAsStringSync();
    ListeningLogService.record(listen, heard: const Duration(seconds: 100));
    await ListeningLogService.load();
    kept().writeAsStringSync(before);
    await ListeningLogService.logKept();
    expect(await logged(), ['a 100']);
    expect(kept().existsSync(), isFalse);
  });

  test("a skip at a higher speed isn't logged later, nor more than the time it took", () async {
    final skipped = _listen('a', ago: const Duration(seconds: 25));
    ListeningLogService.keep(_listen('a'), const Duration(seconds: 31));
    ListeningLogService.record(skipped, heard: const Duration(seconds: 37));
    await ListeningLogService.logKept();
    expect(await logged(), isEmpty);
    expect(kept().existsSync(), isFalse);
  });

  test('not one of less than half a minute', () async {
    ListeningLogService.keep(_listen('a'), const Duration(seconds: 29));
    await ListeningLogService.load();
    expect(kept().existsSync(), isFalse);
  });

  test('it is counted by Last.fm and ListenBrainz too, when long enough', () async {
    await SharedPreferencesAsync().setString('scrobbleListenBrainzToken', 'token');
    final queue = File('${_folder.path}/scrobble_queue.jsonl');
    await http.runWithClient(() async {
      for (final (name, seconds) in [('short', 60), ('long', 130)]) {
        ListeningLogService.keep(_listen(name), Duration(seconds: seconds));
        await ListeningLogService.logKept();
      }
      for (var i = 0; i < 100 && !queue.existsSync(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }, () => MockClient((_) async => throw const SocketException('No connection')));
    final waiting = queue.readAsStringSync();
    expect(waiting, contains('long'));
    expect(waiting, isNot(contains('short')));
  });

  test("one that can't be read is put aside, and what follows still works", () async {
    kept().writeAsStringSync('{"listen":');
    await ListeningLogService.logKept();
    expect(await logged(), isEmpty);
    ListeningLogService.keep(_listen('b'), const Duration(seconds: 45));
    await ListeningLogService.logKept();
    expect(await logged(), ['b 45']);
    expect(jsonDecode(File('${_folder.path}/listening_log.jsonl').readAsLinesSync().single), containsPair('n', 'b'));
  });
}
