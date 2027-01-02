// New releases and concerts: announced once, none skipped, and a failed check loses nothing.
import 'dart:convert';
import 'dart:io';

import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/concert_service.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/new_releases_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
  @override
  Future<String?> getTemporaryPath() async => path;
}

class _User extends Fake implements FinampUserHelper {
  @override
  FinampUser? get currentUser => null;
}

/// A library with these favorite artists.
class _Server extends Fake implements JellyfinApiHelper {
  List<String> artists = ['One', 'Two'];
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #getItems) return super.noSuchMethod(invocation);
    return Future<List<BaseItemDto>?>.value([
      if (invocation.namedArguments[#filters] == 'IsFavorite')
        for (final name in artists)
          BaseItemDto(id: BaseItemId(name), name: name, type: 'MusicArtist', providerIds: {'MusicBrainzArtist': name}),
    ]);
  }
}

String _day(int fromNow) => DateTime.now().add(Duration(days: fromNow)).toIso8601String().substring(0, 10);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory folder;
  late _Server server;
  late PathProviderPlatform oldPaths;

  setUp(() async {
    folder = await Directory.systemTemp.createTemp('finamp-alerts-');
    oldPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(folder.path);
    SharedPreferencesAsyncPlatform.instance = InMemorySharedPreferencesAsync.empty();
    GetIt.instance.registerSingleton<JellyfinApiHelper>(server = _Server());
    GetIt.instance.registerSingleton<FinampUserHelper>(_User());
    NewReleasesService.betweenArtists = NewReleasesService.busyRetry = Duration.zero;
    ConcertService.betweenArtists = ConcertService.busyRetry = Duration.zero;
  });
  tearDown(() async {
    await GetIt.instance.reset();
    PathProviderPlatform.instance = oldPaths;
    await folder.delete(recursive: true);
  });

  group('new releases', () {
    /// Release dates by title, by artist.
    late Map<String, Map<String, String>> out;
    late Set<String> failing;
    var asked = 0;
    setUp(() {
      asked = 0;
      failing = {};
      out = {
        'One': {'First': _day(-20), 'Soon': _day(3)},
        'Two': {'Second': _day(-10)},
      };
    });
    Future<T> online<T>(Future<T> Function() body) => http.runWithClient(
      body,
      () => MockClient((request) async {
        asked++;
        final artist = RegExp(r'arid:(\S+)').firstMatch(request.url.queryParameters['query']!)!.group(1)!;
        if (failing.contains(artist)) return http.Response('', 500);
        return http.Response(
          jsonEncode({
            'release-groups': [
              for (final MapEntry(key: title, value: date) in (out[artist] ?? {}).entries)
                {'id': title, 'title': title, 'first-release-date': date, 'primary-type': 'Album'},
            ],
          }),
          200,
        );
      }),
    );

    /// As if the last check was [days] ago.
    Future<void> age(int days) async {
      final file = File('${folder.path}/new_releases.json');
      final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      json['checked'] = DateTime.now().subtract(Duration(days: days)).millisecondsSinceEpoch;
      await file.writeAsString(jsonEncode(json));
    }

    Future<List<String>> news() async => [
      for (final release in await online(NewReleasesService.checkIfDue)) release.title,
    ];

    test('are announced once, and one that was still to come once it is out', () async {
      expect(await news(), unorderedEquals(['First', 'Second']));
      expect(await news(), isEmpty);
      await age(8);
      expect(await news(), isEmpty, reason: 'the same ones as last week');
      await age(8);
      out['One']!['Soon'] = _day(0);
      out['Two']!['Third'] = _day(-1);
      expect(await news(), unorderedEquals(['Soon', 'Third']));
    });

    test('of an artist who could not be looked up stay, and the next check comes sooner', () async {
      await news();
      await age(8);
      failing = {'One'};
      expect(await news(), isEmpty);
      final cached = (await NewReleasesService.loadCached())!;
      expect(cached.releases.map((release) => release.title), unorderedEquals(['First', 'Soon', 'Second']));
      failing = {};
      asked = 0;
      await news();
      expect(asked, 0, reason: 'not again at every start');
      await age(2);
      await news();
      expect(asked, 2);
      expect((await NewReleasesService.loadCached())!.complete, true);
      await age(2);
      asked = 0;
      await news();
      expect(asked, 0);
    });

    test('are no news when an artist is looked up again after a while', () async {
      await news();
      server.artists = ['Two'];
      await age(8);
      expect(await news(), isEmpty);
      server.artists = ['One', 'Two'];
      await age(8);
      expect(await news(), isEmpty);
    });

    test('found by an earlier version of the app are not announced', () async {
      await news();
      final file = File('${folder.path}/new_releases.json');
      await file.writeAsString(
        jsonEncode((jsonDecode(await file.readAsString()) as Map<String, dynamic>)..remove('known')),
      );
      await age(8);
      out['Two']!['Third'] = _day(-1);
      expect(await news(), ['Third']);
    });

    test('all stay when MusicBrainz cannot be reached, and it is soon left alone', () async {
      await news();
      await age(8);
      final before = (await NewReleasesService.loadCached())!;
      server.artists = [for (var i = 0; i < 12; i++) 'Artist $i'];
      failing = {'One', 'Two', 'Artist'};
      asked = 0;
      await expectLater(online(NewReleasesService.check), throwsException);
      expect(asked, 5);
      final after = (await NewReleasesService.loadCached())!;
      expect(after.checked, before.checked);
      expect(after.releases, hasLength(3));
    });
  });

  group('concerts', () {
    const channel = MethodChannel('com.unicornsonlsd.finamp/notify');
    late List<String> announced;
    late Map<String, List<String>> shows;
    late Map<String, List<int>> failing;
    late Map<String, String> dates;
    var broken = false, allowed = true;
    final unreachable = <String>{};
    setUp(() async {
      allowed = true;
      unreachable.clear();
      announced = [];
      dates = {};
      broken = false;
      failing = {};
      shows = {
        'One': ['a'],
        'Two': ['b'],
      };
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        if (broken) throw PlatformException(code: 'broken');
        if (!allowed) return false;
        announced.add(((call.arguments as Map)['text'] as String).split(' · ').first);
        return true;
      });
      await SharedPreferencesAsync().setString('concertsApiKey', 'key');
      final now = DateTime.now().millisecondsSinceEpoch;
      await File('${folder.path}/listening_log.jsonl').writeAsString(
        [
          for (final (index, artist) in ['One', 'Two'].indexed)
            jsonEncode({'t': now, 'ms': 60000 - index * 1000, 'id': artist, 'n': artist, 'ar': artist}),
        ].join('\n'),
      );
    });
    Future<List<String>> check({bool notify = true}) async => [
      for (final concert in await http.runWithClient(
        () => ConcertService.check(notify: notify),
        () => MockClient((request) async {
          final artist = request.url.queryParameters['keyword']!;
          if (unreachable.contains(artist)) throw const SocketException('Connection reset');
          final status = failing[artist]?.firstOrNull ?? 200;
          if (status != 200) failing[artist]!.removeAt(0);
          if (status != 200) return http.Response('', status);
          return http.Response(
            jsonEncode({
              '_embedded': {
                'events': [
                  for (final id in shows[artist]!)
                    {
                      'id': id,
                      'name': id,
                      'dates': {
                        'start': {'localDate': dates[id] ?? _day(30)},
                      },
                      '_embedded': {
                        'attractions': [
                          {'name': artist},
                        ],
                      },
                    },
                ],
              },
            }),
            200,
          );
        }),
      ))
        concert.id,
    ];

    test('are all announced, five at a time, each once', () async {
      await check();
      expect(announced, isEmpty, reason: 'the first check has no news');
      final later = [for (var i = 0; i < 7; i++) 'new$i'];
      shows['One'] = ['a', ...later];
      expect(await check(), hasLength(9));
      expect(announced, hasLength(5));
      await check();
      await check();
      expect(announced, unorderedEquals(later));
    });

    test('are not announced again after Ticketmaster failed to answer', () async {
      await check();
      failing['Two'] = [500];
      expect(await check(), unorderedEquals(['a', 'b']));
      await check();
      failing['Two'] = [429];
      shows['Two'] = ['b', 'c'];
      expect(await check(), unorderedEquals(['a', 'b', 'c']), reason: 'asked again when busy');
      expect(announced, ['c']);
    });

    test('that could not be announced are with the next check', () async {
      await check();
      shows['One'] = ['a', 'c'];
      broken = true;
      await check();
      broken = false;
      await check();
      await check();
      expect(announced, ['c']);
    });

    test('are announced once notifications are allowed', () async {
      await check();
      shows['One'] = ['a', 'c'];
      allowed = false;
      await check();
      expect(announced, isEmpty);
      allowed = true;
      await check();
      await check();
      expect(announced, ['c']);
    });

    test('of the others are still found when one artist could not be looked up', () async {
      await check();
      unreachable.add('One');
      shows['Two'] = ['b', 'c'];
      expect(await check(), unorderedEquals(['a', 'b', 'c']));
      expect(announced, ['c']);
      // Nobody could: then there was no check, and it's tried again sooner.
      unreachable.add('Two');
      final before = await ConcertService.lastCheck();
      await expectLater(check(), throwsA(isA<SocketException>()));
      expect(await ConcertService.lastCheck(), before);
    });

    test('postponed are not announced again after the first date', () async {
      await check();
      dates['a'] = _day(90);
      await check();
      final file = File('${folder.path}/concerts.json');
      final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect((json['seen'] as Map)['a'], startsWith(_day(90)));
      expect(announced, isEmpty);
    });

    test('seen on the page are not announced later', () async {
      await check();
      shows['One'] = ['a', 'seen'];
      await check(notify: false);
      await check();
      expect(announced, isEmpty);
    });

    test('found by an earlier version of the app are not announced', () async {
      await check();
      final file = File('${folder.path}/concerts.json');
      final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>..remove('seen');
      await file.writeAsString(jsonEncode(json));
      shows['One'] = ['a', 'not found by that version'];
      await check();
      expect(announced, isEmpty);
      shows['One'] = ['a', 'not found by that version', 'new'];
      await check();
      expect(announced, ['new']);
    });
  });
}
