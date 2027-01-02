// On this day: a list that's missing what a service couldn't give yet isn't kept for the whole day.
import 'dart:convert';
import 'dart:io';

import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/listening_log_service.dart';
import 'package:finamp/services/on_this_day_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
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

class _User extends Fake implements FinampUserHelper {
  @override
  String? currentUserId = 'me';
  @override
  FinampUser? get currentUser => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final user = _User();
  var asked = 0;
  Future<http.Response> Function() answer = () async => http.Response('', 500);

  setUpAll(() async {
    _folder = await Directory.systemTemp.createTemp('finamp-this-day-');
    addTearDown(() => _folder.delete(recursive: true));
    PathProviderPlatform.instance = _Paths();
    SharedPreferencesAsyncPlatform.instance = InMemorySharedPreferencesAsync.empty();
    GetIt.instance.registerSingleton<FinampUserHelper>(user);
    await SharedPreferencesAsync().setString('scrobbleLastFmApiKey', 'key');
    await SharedPreferencesAsync().setString('scrobbleLastFmUser', 'user');
  });
  setUp(() => user.currentUserId = 'me');

  Future<int> plays(DateTime now) => http.runWithClient(() async {
    asked = 0;
    final years = (await OnThisDayService.load(now: now)).years;
    return years.fold<int>(0, (sum, year) => sum + year.songs.fold(0, (sum, song) => sum + song.plays));
  }, () => MockClient((request) {
    asked++;
    return answer();
  }));

  http.Response song(DateTime time) => http.Response(
    jsonEncode({
      'recenttracks': {
        'track': {
          'name': 'Song',
          'artist': {'#text': 'Artist'},
          'date': {'uts': '${time.millisecondsSinceEpoch ~/ 1000}'},
        },
      },
    }),
    200,
  );

  // Each a day of its own: a list is kept for its day.
  for (final (index, (name, failure)) in <(String, Future<http.Response> Function())>[
    ('no connection', () async => throw const SocketException('Failed host lookup')),
    ('a server that is down', () async => http.Response('', 503)),
    ('too many requests', () async => http.Response('', 429)),
  ].indexed) {
    test('after $name it asks again', () async {
      final now = DateTime(2026, 3, 10 + index, 12);
      answer = failure;
      expect(await plays(now), 0);
      answer = () async => song(DateTime(2025, 3, 10 + index, 12));
      expect(await plays(now), greaterThan(0));
      expect(asked, greaterThan(0));
      await plays(now);
      expect(asked, 0);
    });
  }

  test("it says when it couldn't look, rather than that there is nothing", () async {
    final now = DateTime(2026, 7, 10, 12);
    Future<bool> complete() async => (await OnThisDayService.load(now: now)).complete;
    Future<T> online<T>(Future<T> Function() body) => http.runWithClient(body, () => MockClient((_) => answer()));
    answer = () async => throw const SocketException('Failed host lookup');
    expect(await online(complete), isFalse);
    await expectLater(online(() => OnThisDayService.play(name: 'x')), throwsA(isA<http.ClientException>()));
    answer = () async => http.Response('{}', 200);
    expect(await online(complete), isTrue);
  });

  test('a service that refuses is not asked again and again', () async {
    final now = DateTime(2026, 4, 10, 12);
    answer = () async => http.Response('', 403);
    await plays(now);
    expect(asked, greaterThan(0));
    await plays(now);
    expect(asked, 0);
  });

  test("nor what someone else listened to on this phone", () async {
    final now = DateTime(2026, 6, 10, 12);
    answer = () async => http.Response('{}', 200);
    final real = ListeningLogService.account;
    addTearDown(() => ListeningLogService.account = real);
    ListeningLogService.account = () => 'mine-and-only-mine';
    Map<String, Object> listen(String id, String? account) => {
      't': DateTime(2025, 6, 10, 12).millisecondsSinceEpoch,
      'ms': 60000,
      'id': id,
      'n': id,
      'u': ?account,
    };
    File('${_folder.path}/listening_log.jsonl').writeAsStringSync(
      [listen('a', 'mine-and'), listen('b', 'someone-'), listen('c', null)].map((it) => '${jsonEncode(it)}\n').join(),
    );
    expect(await plays(now), 2);
  });

  test("another account doesn't get the list of the first", () async {
    final now = DateTime(2026, 5, 10, 12);
    answer = () async => song(DateTime(2025, 5, 10, 12));
    expect(await plays(now), greaterThan(0));
    user.currentUserId = 'someone else';
    answer = () async => http.Response('{}', 200);
    expect(await plays(now), 0);
  });
}
