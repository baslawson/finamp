import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:finamp/services/analyzer_service.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/karaoke_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as path;

class _Lyrics extends Fake implements JellyfinApiHelper {
  LyricDto? lyrics;
  @override
  Future<LyricDto> getLyrics({required BaseItemId itemId}) async => lyrics ?? (throw StateError('Not Found'));
}

void main() {
  const song = '0123456789abcdef0123456789abcdef';
  final revision = 'a' * 64;
  late Directory directory;
  late String server;
  var requests = 0;
  late KaraokeService service;
  Map<String, dynamic> ready() => {
    'state': 'ready',
    'revision': revision,
    'mixes': {
      for (final guide in KaraokeService.guideLevels) '$guide': {'bytes': 4, 'version': 1, 'lufs': -17, 'truePeak': -2},
    },
  };

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('finamp-karaoke-test-');
    server = 'http://analyzer.test';
    requests = 0;
    service = KaraokeService(
      directory: () async => directory,
      settings: () async => (url: server, token: 'test-token'),
      client: MockClient((request) async {
        requests++;
        expect(request.headers['X-Api-Key'], 'test-token');
        expect(request.url.toString(), isNot(contains('test-token')));
        if (request.url.path.endsWith('/audio')) return http.Response.bytes([1, 2, 3, 4], 200);
        return http.Response(jsonEncode(ready()), 200);
      }),
    );
  });
  tearDown(() async => directory.delete(recursive: true));

  test('server mixes use auth headers and retain their own loudness measurements', () async {
    final job = await service.status(song);
    expect(job.ready, isTrue);
    expect(job.measurement(25)?.lufs, -17);
    final file = await service.download(song, job, 25);
    expect(await file.readAsBytes(), [1, 2, 3, 4]);
    expect(requests, 2);
  });

  test('copies left by the removed mashups are deleted and karaoke is kept', () async {
    final support = Directory(path.join(directory.path, 'support')), temp = Directory(path.join(directory.path, 'tmp'));
    for (final file in [
      'support/mashups/offline/x/mix.flac',
      'tmp/mashups/cache/y/mix.flac',
      'support/karaoke/z/mix.flac',
    ]) {
      await File(path.join(directory.path, file)).create(recursive: true);
    }
    await KaraokeService.removeRetiredMashups(roots: [support, temp]);
    await KaraokeService.removeRetiredMashups(roots: [support, temp]);
    expect(Directory(path.join(support.path, 'mashups')).existsSync(), isFalse);
    expect(Directory(path.join(temp.path, 'mashups')).existsSync(), isFalse);
    expect(File(path.join(support.path, 'karaoke/z/mix.flac')).existsSync(), isTrue);
  });

  test('cached playback needs no network and explicit offline saving copies the cached mix', () async {
    final job = KaraokeJob.fromJson(ready());
    final cached = await service.download(song, job, 0);
    final saved = await service.download(song, job, 0, keepOffline: true, offline: true);
    expect(saved.path, isNot(cached.path));
    expect(requests, 1);
    final restored = await service.status(song, offline: true);
    expect(restored.revision, revision);
    expect(await service.availableGuides(song, restored, onlyOffline: true), [0]);
    expect(await File('${saved.parent.path}/manifest.json').readAsString(), isNot(contains('test-token')));
  });

  test('a saved mix can be played when the server is out of reach', () async {
    final job = await service.status(song);
    await service.download(song, job, 25, keepOffline: true);
    var answer = http.Response(jsonEncode({'state': 'missing'}), 200);
    final later = KaraokeService(
      directory: () async => directory,
      settings: () async => (url: server, token: 'test-token'),
      client: MockClient((request) async => answer.statusCode == 0 ? throw http.ClientException('gone') : answer),
    );
    // It can still be made there then.
    var status = await later.statusOrSaved(song);
    expect((status.job.ready, status.local), (false, false));
    final other = 'f' * 32;
    status = await later.statusOrSaved(other);
    expect((status.job.ready, status.local), (false, false));
    answer = http.Response('', 503);
    status = await later.statusOrSaved(song);
    expect((status.job.ready, status.local), (true, true));
    await expectLater(later.statusOrSaved(other), throwsA(anything));
    answer = http.Response(jsonEncode(ready()), 200);
    status = await later.statusOrSaved(song);
    expect((status.job.ready, status.local), (true, false));
  });

  test('saved lyrics to sing along to are kept rather than plain ones', () {
    LyricDto lyrics(int? start) => LyricDto(lyrics: [LyricLine(text: 'a', start: start)]);
    final plain = lyrics(null), synced = lyrics(1), other = lyrics(2);
    expect(KaraokeService.toSing(plain, synced), synced);
    expect(KaraokeService.toSing(synced, other), synced);
    expect(KaraokeService.toSing(plain, null), plain);
    expect(KaraokeService.toSing(plain, lyrics(null)), plain);
    expect(KaraokeService.toSing(null, synced), synced);
  });

  test('offline playback rejects a guide mix that has not been downloaded', () async {
    final job = KaraokeJob.fromJson(ready());
    await expectLater(service.download(song, job, 50, offline: true), throwsA(isA<AnalyzerException>()));
    expect(requests, 0);
  });

  test('cache is isolated between analyzer servers and source revisions', () async {
    final job = KaraokeJob.fromJson(ready());
    await service.download(song, job, 0, keepOffline: true);
    server = 'http://other-server.test';
    expect((await service.status(song, offline: true)).ready, isFalse);
    server = 'http://analyzer.test';
    expect(await service.localMix(song, KaraokeJob.fromJson({...ready(), 'revision': 'b' * 64}), 0), isNull);
  });

  test('short downloads are discarded and can be retried', () async {
    var short = true;
    final client = KaraokeService(
      directory: () async => directory,
      settings: () async => (url: server, token: 'test-token'),
      client: MockClient((_) async => http.Response.bytes(short ? [1, 2] : [1, 2, 3, 4], 200)),
    );
    final job = KaraokeJob.fromJson(ready());
    await expectLater(client.download(song, job, 0), throwsA(isA<AnalyzerException>()));
    expect(await client.localMix(song, job, 0), isNull);
    short = false;
    expect(await (await client.download(song, job, 0)).length(), 4);
  });

  test('concurrent requests download a mix once', () async {
    final job = KaraokeJob.fromJson(ready());
    final results = await Future.wait([service.download(song, job, 0), service.download(song, job, 0)]);
    expect(results[0].path, results[1].path);
    expect(requests, 1);
  });

  test('changing servers during a download keeps the file in its original server cache', () async {
    final started = Completer<void>(), response = Completer<http.Response>();
    final client = KaraokeService(
      directory: () async => directory,
      settings: () async => (url: server, token: 'test-token'),
      client: MockClient((request) {
        expect(request.url.host, 'analyzer.test');
        started.complete();
        return response.future;
      }),
    );
    final job = KaraokeJob.fromJson(ready());
    final download = client.download(song, job, 0);
    await started.future;
    server = 'http://other-server.test';
    response.complete(http.Response.bytes([1, 2, 3, 4], 200));
    final original = await download;
    expect(await client.localMix(song, job, 0), isNull);
    server = 'http://analyzer.test';
    expect((await client.localMix(song, job, 0))?.path, original.path);
  });

  test('oversized responses and redirects never become playable cached files', () async {
    for (final status in [200, 302]) {
      final client = KaraokeService(
        directory: () async => directory,
        settings: () async => (url: server, token: 'test-token'),
        client: MockClient((request) async {
          expect(request.followRedirects, isFalse);
          return http.Response.bytes([1, 2, 3, 4, 5], status);
        }),
      );
      final job = KaraokeJob.fromJson(ready());
      await expectLater(client.download(song, job, 0), throwsA(isA<AnalyzerException>()));
      expect(await client.localMix(song, job, 0), isNull);
    }
  });

  test('corrupt local files are not accepted as offline-ready', () async {
    final job = KaraokeJob.fromJson(ready());
    final file = await service.download(song, job, 0, keepOffline: true);
    await file.writeAsBytes([1]);
    expect((await service.status(song, offline: true)).ready, isFalse);
  });

  test('offline catalogue retains song details and lyrics without an original-song download', () async {
    final job = KaraokeJob.fromJson(ready());
    final cached = await service.download(song, job, 25);
    await service.download(song, job, 25, keepOffline: true);
    final item = BaseItemDto(id: BaseItemId(song), name: 'Saved song', type: 'Audio', artists: ['Singer']);
    await service.saveOfflineDetails(item, LyricDto(lyrics: [LyricLine(text: 'Hello', start: 0)]));
    expect(path.isWithin(directory.absolute.path, cached.parent.absolute.path), isTrue);
    await cached.parent.delete(recursive: true);
    final songs = await service.savedSongs();
    expect(songs.single.item.id.raw, song);
    expect(songs.single.item.name, 'Saved song');
    expect(songs.single.guides, [25]);
    expect((await service.savedLyrics(song))?.lyrics?.single.text, 'Hello');
    expect(requests, 1);
    server = 'http://other-server.test';
    expect(await service.savedSongs(), isEmpty);
  });

  group('lyrics to keep with a mix', () {
    final item = BaseItemDto(id: const BaseItemId(song), name: 'Song', type: 'Audio', artists: ['Singer']);
    LyricDto lyrics(String text, {bool synced = true}) =>
        LyricDto(lyrics: [LyricLine(text: text, start: synced ? 0 : null)]);
    late _Lyrics api;
    setUp(() => GetIt.instance.registerSingleton<JellyfinApiHelper>(api = _Lyrics()));
    tearDown(() => GetIt.instance.unregister<JellyfinApiHelper>());
    Future<String?> found({String? lrclib}) async => (await http.runWithClient(
      () => service.findLyrics(item),
      () => MockClient(
        (request) async =>
            lrclib == null ? http.Response('', 404) : http.Response(jsonEncode({'syncedLyrics': '[00:01.00]$lrclib'}), 200),
      ),
    ))?.lyrics?.first.text;

    test("are the server's", () async {
      api.lyrics = lyrics('server');
      expect(await found(lrclib: 'lrclib'), 'server');
    });
    test("are LRCLIB's when the server has none, or none to sing along to", () async {
      expect(await found(lrclib: 'lrclib'), 'lrclib');
      api.lyrics = lyrics('server', synced: false);
      expect(await found(lrclib: 'lrclib'), 'lrclib');
      expect(await found(), 'server');
    });
    test('stay those kept before', () async {
      await service.saveLyrics(song, lyrics('kept'));
      api.lyrics = lyrics('server');
      expect(await found(), 'kept');
    });
    test('are none when there are none', () async {
      expect(await found(), isNull);
    });
  });

  test('rejects paths, unsupported vocal levels and malformed revisions before downloading', () async {
    expect(() => KaraokeService.songId('../music'), throwsA(isA<AnalyzerException>()));
    await expectLater(service.download(song, KaraokeJob.fromJson(ready()), 23), throwsA(isA<AnalyzerException>()));
    await expectLater(
      service.download(song, KaraokeJob.fromJson({...ready(), 'revision': '../x'}), 0),
      throwsA(isA<AnalyzerException>()),
    );
    expect(requests, 0);
  });

  test('phone deletion removes all karaoke levels, revisions and metadata, scoped to song and server', () async {
    final job = KaraokeJob.fromJson(ready());
    final old = KaraokeJob.fromJson({...ready(), 'revision': 'b' * 64});
    final item = BaseItemDto(id: const BaseItemId(song), name: 'Saved', type: 'Audio');
    final cached = await service.download(song, job, 0);
    final saved = await service.download(song, job, 25, keepOffline: true);
    final older = await service.download(song, old, 50, keepOffline: true);
    await service.saveOfflineDetails(item, LyricDto(lyrics: [LyricLine(text: 'hello', start: 0)]));
    await service.saveLyrics(song, LyricDto(lyrics: [LyricLine(text: 'cached', start: 0)]));
    final otherSong = await service.download('f' * 32, job, 0, keepOffline: true);
    server = 'http://other-server.test';
    final otherServer = await service.download(song, job, 0, keepOffline: true);
    server = 'http://analyzer.test';
    final before = requests;
    await service.deleteLocal(song);
    expect(requests, before);
    for (final file in [cached, saved, older]) {
      expect(await file.parent.exists(), isFalse);
    }
    expect(await otherSong.exists(), isTrue);
    expect(await otherServer.exists(), isTrue);
    expect(await service.savedSongs(), isEmpty);
    expect(await service.savedLyrics(song), isNull);
    expect((await service.status(song, offline: true)).ready, isFalse);
    await service.deleteLocal(song); // Already deleted is safe.
    expect(await (await service.download(song, job, 0)).length(), 4);
  });

  test('phone deletion refuses active downloads and succeeds after completion', () async {
    final started = Completer<void>(), response = Completer<http.Response>();
    final client = KaraokeService(
      directory: () async => directory,
      settings: () async => (url: server, token: 'test-token'),
      client: MockClient((_) {
        started.complete();
        return response.future;
      }),
    );
    final download = client.download(song, KaraokeJob.fromJson(ready()), 0);
    await started.future;
    await expectLater(client.deleteLocal(song), throwsA(isA<AnalyzerException>()));
    response.complete(http.Response.bytes([1, 2, 3, 4], 200));
    final file = await download;
    await client.deleteLocal(song);
    expect(await file.exists(), isFalse);
  });

  test('server deletion authenticates, checks revision and preserves local copies', () async {
    final job = KaraokeJob.fromJson(ready());
    final saved = await service.download(song, job, 0, keepOffline: true);
    final client = KaraokeService(
      directory: () async => directory,
      settings: () async => (url: server, token: 'test-token'),
      client: MockClient((request) async {
        expect(request.method, 'DELETE');
        expect(request.url.path, '/karaoke/$song');
        expect(request.url.queryParameters, {'revision': revision});
        expect(request.headers['X-Api-Key'], 'test-token');
        expect(request.followRedirects, isFalse);
        return http.Response('{"state":"missing"}', 200);
      }),
    );
    await client.deleteServer(song, job);
    expect(await saved.exists(), isTrue);
  });

  test('local writes cannot recreate files during phone deletion', () async {
    final entered = Completer<void>(), release = Completer<void>();
    final client = KaraokeService(
      directory: () async {
        if (!entered.isCompleted) entered.complete();
        await release.future;
        return directory;
      },
      settings: () async => (url: server, token: 'test-token'),
    );
    final deletion = client.deleteLocal(song);
    await entered.future;
    await expectLater(client.download(song, KaraokeJob.fromJson(ready()), 0), throwsA(isA<AnalyzerException>()));
    await expectLater(client.saveLyrics(song, LyricDto(lyrics: [])), throwsA(isA<AnalyzerException>()));
    await expectLater(
      client.saveOfflineDetails(BaseItemDto(id: const BaseItemId(song)), null),
      throwsA(isA<AnalyzerException>()),
    );
    release.complete();
    await deletion;
    expect(await directory.list(recursive: true).toList(), isEmpty);
  });

  group('drumless versions', () {
    Map<String, dynamic> drums() => {...ready(), 'revision': 'd' * 64, 'part': 'drums'};

    test('every drum request names the part, and vocal requests stay as older servers know them', () async {
      final seen = <String>[];
      final client = KaraokeService(
        directory: () async => directory,
        settings: () async => (url: server, token: 'test-token'),
        client: MockClient((request) async {
          seen.add('${request.method} ${request.url.path} ${request.url.queryParameters}');
          if (request.url.path.endsWith('/audio')) return http.Response.bytes([1, 2, 3, 4], 200);
          if (request.method == 'DELETE') return http.Response('{"state":"missing","part":"drums"}', 200);
          return http.Response(jsonEncode(request.url.queryParameters['part'] == 'drums' ? drums() : ready()), 200);
        }),
      );
      final job = await client.status(song, part: KaraokePart.drums);
      expect((job.part, job.revision), (KaraokePart.drums, 'd' * 64));
      expect((await client.prepare(song, part: KaraokePart.drums)).part, KaraokePart.drums);
      await client.download(song, job, 25);
      await client.deleteServer(song, job);
      expect((await client.status(song)).part, KaraokePart.vocals);
      expect(seen, [
        'GET /karaoke/$song {part: drums}',
        'GET /karaoke/$song {part: drums}',
        'POST /karaoke/$song {part: drums}',
        'GET /karaoke/$song/audio {guide: 25, revision: ${'d' * 64}, part: drums}',
        'DELETE /karaoke/$song {revision: ${'d' * 64}, part: drums}',
        'GET /karaoke/$song {}',
      ]);
    });

    test('a server from before drum removal is never taken to have made a drumless version', () async {
      // It ignores the part it doesn't know and answers about the vocal karaoke.
      final methods = <String>[];
      final old = KaraokeService(
        directory: () async => directory,
        settings: () async => (url: server, token: 'test-token'),
        client: MockClient((request) async {
          methods.add(request.method);
          return http.Response(jsonEncode(ready()), 200);
        }),
      );
      await expectLater(old.status(song, part: KaraokePart.drums), throwsA(isA<AnalyzerException>()));
      await expectLater(old.prepare(song, part: KaraokePart.drums), throwsA(isA<AnalyzerException>()));
      // Nothing was queued on it: asking to prepare stopped at the question.
      expect(methods, ['GET', 'GET']);
      expect((await old.status(song)).ready, isTrue);
    });

    test('drumless and karaoke copies of one song are saved, listed and deleted side by side', () async {
      final vocals = KaraokeJob.fromJson(ready()), drumless = KaraokeJob.fromJson(drums());
      await service.download(song, vocals, 0, keepOffline: true);
      final drumFile = await service.download(song, drumless, 50, keepOffline: true);
      await service.saveOfflineDetails(BaseItemDto(id: BaseItemId(song), name: 'Song', type: 'Audio'), null);
      final offlineDrums = await service.status(song, offline: true, part: KaraokePart.drums);
      expect(offlineDrums.revision, 'd' * 64);
      expect(await service.availableGuides(song, offlineDrums), [50]);
      final offlineVocals = await service.status(song, offline: true);
      expect(offlineVocals.revision, revision);
      expect(await service.availableGuides(song, offlineVocals), [0]);
      final saved = await service.savedSongs();
      expect([for (final entry in saved) '${entry.job.part.name} ${entry.guides}'], ['vocals [0]', 'drums [50]']);
      await service.deleteLocal(song);
      expect(await drumFile.exists(), isFalse);
      expect(await service.savedSongs(), isEmpty);
    });

    test('versions without vocals or drums keep their own downloads and requests', () async {
      final requests = <String>[];
      final client = KaraokeService(
        directory: () async => directory,
        settings: () async => (url: server, token: 'test-token'),
        client: MockClient((request) async {
          if (request.url.path.endsWith('/audio')) return http.Response('mix!', 200);
          requests.add('${request.method} ${request.url.queryParameters}');
          final part = request.url.queryParameters['part'] ?? 'vocals';
          return http.Response(
            jsonEncode({
              ...ready(),
              'revision': {'vocals': revision, 'drums': 'd' * 64, 'both': 'e' * 64}[part],
              'part': part,
            }),
            200,
          );
        }),
      );
      final both = await client.prepare(song, part: KaraokePart.both);
      expect((both.part, both.revision), (KaraokePart.both, 'e' * 64));
      expect(requests, ['GET {part: both}', 'POST {part: both}']);
      final drumless = await client.status(song, part: KaraokePart.drums);
      await client.download(song, drumless, 50, keepOffline: true);
      await client.download(song, both, 25, keepOffline: true);
      await client.saveOfflineDetails(BaseItemDto(id: BaseItemId(song), name: 'Song', type: 'Audio'), null);
      final offline = await client.status(song, offline: true, part: KaraokePart.both);
      expect(offline.revision, 'e' * 64);
      expect(await client.availableGuides(song, offline), [25]);
      expect(
        [for (final entry in await client.savedSongs()) '${entry.job.part.name} ${entry.guides}'],
        ['drums [50]', 'both [25]'],
      );
    });

    test('a server that only removes vocals or drums is never asked to queue both', () async {
      final methods = <String>[];
      final drumServer = KaraokeService(
        directory: () async => directory,
        settings: () async => (url: server, token: 'test-token'),
        client: MockClient((request) async {
          methods.add(request.method);
          return request.url.queryParameters['part'] == 'both'
              ? http.Response('{"detail":"Choose vocals or drums"}', 400)
              : http.Response(jsonEncode(ready()), 200);
        }),
      );
      await expectLater(drumServer.prepare(song, part: KaraokePart.both), throwsA(isA<AnalyzerException>()));
      expect(methods, ['GET']);
    });

    test('a karaoke copy is not offered as the drumless one', () async {
      final vocals = KaraokeJob.fromJson(ready());
      final file = await service.download(song, vocals, 0, keepOffline: true);
      await File('${file.parent.path}/${KaraokePart.drums.manifest}').writeAsString(jsonEncode(ready()));
      expect((await service.status(song, offline: true, part: KaraokePart.drums)).ready, isFalse);
      expect((await service.status(song, offline: true, part: KaraokePart.drums)).part, KaraokePart.drums);
    });
  });

  test('server deletion reports conflicts, unsupported servers and redirects', () async {
    for (final code in [401, 404, 405, 409, 302, 500]) {
      final client = KaraokeService(
        settings: () async => (url: server, token: 'test-token'),
        client: MockClient((_) async => http.Response('{"detail":"Cannot delete ($code)"}', code)),
      );
      await expectLater(client.deleteServer(song, KaraokeJob.fromJson(ready())), throwsA(isA<AnalyzerException>()));
    }
    await expectLater(service.deleteLocal('../music'), throwsA(isA<AnalyzerException>()));
    await expectLater(
      service.deleteServer(song, KaraokeJob.fromJson({'revision': '../music'})),
      throwsA(isA<AnalyzerException>()),
    );
  });
}
