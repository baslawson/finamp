// What the app learned or still has to send, when Android ends the app while it's being saved.
import 'dart:convert';
import 'dart:io';

import 'package:finamp/services/safe_file.dart';
import 'package:finamp/services/scrobble_service.dart';
import 'package:finamp/services/skip_service.dart';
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

File _file(String name) => File('${_folder.path}/$name');
List<String> _names() => [for (final file in _folder.listSync()) file.uri.pathSegments.last]..sort();

/// [text] as it is when the app is ended just before all of [letter] is written.
List<int> _cutWithin(String text, String letter) =>
    [...utf8.encode(text.substring(0, text.indexOf(letter) + 1))]..removeLast();

void main() {
  setUp(() {
    _folder = Directory.systemTemp.createTempSync('finamp-safe-file-');
    PathProviderPlatform.instance = _Paths();
    SharedPreferencesAsyncPlatform.instance = InMemorySharedPreferencesAsync.empty();
  });
  tearDown(() => _folder.deleteSync(recursive: true));

  test('the old file stays until the new one is complete', () async {
    final file = _file('kept.json')..writeAsStringSync('old');
    final seen = <String>[];
    final writes = [for (var i = 0; i < 20; i++) i];
    final watching = () async {
      while (writes.isNotEmpty) {
        seen.add(await file.readAsString());
      }
    }();
    while (writes.isNotEmpty) {
      await SafeFile.write(file, 'new' * 100000);
      writes.removeLast();
    }
    await watching;
    expect({for (final text in seen) text.length}.difference({3, 300000}), isEmpty);
    expect(_names(), ['kept.json']);
  });

  test('a file that was left half-written does no harm', () async {
    final file = _file('kept.json')..writeAsStringSync('[1]');
    _file('kept.json.part').writeAsStringSync('[1, 2');
    expect(await SafeFile.readJson(file, (json) => json as List<dynamic>), [1]);
    await SafeFile.write(file, '[3]');
    expect(await SafeFile.readJson(file, (json) => json as List<dynamic>), [3]);
    expect(_names(), ['kept.json']);
  });

  test('a file cut short, even within a letter, is moved aside', () async {
    final file = _file('kept.json'), bytes = _cutWithin('["Sigur Rós"]', 'ó');
    file.writeAsBytesSync(bytes);
    expect(await SafeFile.readJson(file, (json) => json as List<dynamic>), isNull);
    expect(_names(), ['kept.json.unreadable']);
    expect(_file('kept.json.unreadable').readAsBytesSync(), bytes);
    // Another time, the first one isn't lost.
    file.writeAsStringSync('[');
    expect(await SafeFile.readJson(file, (json) => json as List<dynamic>), isNull);
    expect(_names(), ['kept.json.unreadable', 'kept.json.unreadable2']);
    expect(_file('kept.json.unreadable').readAsBytesSync(), bytes);
  });

  test('there being no file is not a problem', () async {
    expect(await SafeFile.readJson(_file('none.json'), (json) => json as Object), isNull);
    expect(_names(), isEmpty);
  });

  test("skips that can't be reached aren't overwritten, and count again once they can", () async {
    final file = _file('skips.json')
      ..writeAsStringSync(
        jsonEncode([
          {'id': 'old', 'n': 'Song', 'c': 5, 't': DateTime.now().millisecondsSinceEpoch},
        ]),
      );
    final before = file.readAsStringSync();
    Process.runSync('chmod', ['000', file.path]);
    await SkipService.recordSkip(trackId: 'lost', name: 'Another');
    Process.runSync('chmod', ['600', file.path]);
    expect(file.readAsStringSync(), before);

    await SkipService.recordSkip(trackId: 'new', name: 'Third');
    final ids = [for (final skip in jsonDecode(file.readAsStringSync()) as List<dynamic>) (skip as Map)['id']];
    expect(ids, ['old', 'new']);
    expect(_names(), ['skips.json']);
  }, skip: Platform.isWindows);

  test('a waiting listen cut short within a letter leaves the others, and later ones still go in', () async {
    for (final key in ['scrobbleLastFmSession', 'scrobbleLastFmApiKey', 'scrobbleLastFmSecret']) {
      await SharedPreferencesAsync().setString(key, 'x');
    }
    String line(String track) => '${jsonEncode({'t': 1, 'n': track, 'ar': 'Artist', 'lb': false, 'lf': true})}\n';
    final file = _file('scrobble_queue.jsonl')
      ..writeAsBytesSync([...utf8.encode(line('Whole')), ..._cutWithin(line('Ágætis'), 'Á')]);
    expect(await ScrobbleService.pendingCount(), 2);
    var asked = 0;
    await http.runWithClient(
      ScrobbleService.flush,
      () => MockClient((_) async {
        asked++;
        throw const SocketException('No connection');
      }),
    );
    expect(asked, 1);
    // Asked for by the user, it does say so.
    await http.runWithClient(
      () => expectLater(ScrobbleService.sendNow(), throwsA(isA<SocketException>())),
      () => MockClient((_) async => throw const SocketException('No connection')),
    );
    expect(file.readAsStringSync(), line('Whole'));
    expect(_names(), ['scrobble_queue.jsonl']);
  });

  test("a queue that can't be sent now doesn't hold up later tries", () async {
    final file = _file('scrobble_queue.jsonl')..writeAsStringSync('');
    Process.runSync('chmod', ['000', file.path]);
    await ScrobbleService.flush();
    Process.runSync('chmod', ['600', file.path]);
    file.writeAsStringSync('not a listen\n');
    await ScrobbleService.flush();
    expect(file.readAsStringSync(), isEmpty);
  }, skip: Platform.isWindows);
}
