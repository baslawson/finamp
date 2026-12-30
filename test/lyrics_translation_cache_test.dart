import 'dart:convert';
import 'dart:io';

import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/lyrics_translation_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.folder);
  final Directory folder;
  @override
  Future<String?> getApplicationSupportPath() async => folder.path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory folder;

  setUp(() async {
    folder = await Directory.systemTemp.createTemp("finamp-translations-");
    PathProviderPlatform.instance = _Paths(folder);
    await Directory("${folder.path}/lyrics_translations").create();
  });
  tearDown(() => folder.delete(recursive: true));

  Future<void> saved(Object? json) =>
      File("${folder.path}/lyrics_translations/song_English.json").writeAsString(jsonEncode(json));
  Future<List<String>> translated(List<String> lines) =>
      LyricsTranslationService.translateCached("song", lines, "English");
  String of(List<String> lines) => LyricsTranslationService.fingerprint([for (final it in lines) LyricLine(text: it)]);

  test("a saved translation is used for the lyrics it was made from", () async {
    await saved({
      "lyrics": of(["Bonjour", "Au revoir"]),
      "lines": ["Hello", "Goodbye"],
    });
    expect(await translated(["Bonjour", "Au revoir"]), ["Hello", "Goodbye"]);
  });

  test("but not for others with as many lines", () async {
    await saved({
      "lyrics": of(["Bonjour", "Au revoir"]),
      "lines": ["Hello", "Goodbye"],
    });
    // Asks for a new one, which fails as no AI is set up here.
    await expectLater(translated(["Salut", "À bientôt"]), throwsA(anything));
  });

  test("nor when they were found to need none", () async {
    await saved({
      "lyrics": of(["Hello"]),
      "lines": <String>[],
    });
    expect(await translated(["Hello"]), isEmpty);
    await expectLater(translated(["Bonjour"]), throwsA(anything));
  });

  test("those saved by older versions are still used", () async {
    await saved(["Hello", "Goodbye"]);
    expect(await translated(["Bonjour", "Au revoir"]), ["Hello", "Goodbye"]);
    await expectLater(translated(["Bonjour"]), throwsA(anything));
  });
}
