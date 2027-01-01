import 'dart:convert';

import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/lrclib_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test("parses plain LRC lines in time order", () {
    final lines = LrclibService.parseLrc("[00:12.50]Second\n[00:01.00]First\n[ar:Someone]\n");
    expect(lines.map((line) => line.text), ["First", "Second"]);
    expect(lines.first.start, 10000000);
    expect(lines.last.start, 125000000);
    expect(lines.first.cues, isNull);
  });

  group("a search takes the lyrics timed for this recording", () {
    Map<String, dynamic> found(String title, num? seconds, {bool synced = true, String? plain = "words"}) => {
      "trackName": title,
      "duration": ?seconds,
      if (synced) "syncedLyrics": "[00:01.00]$title $seconds",
      "plainLyrics": ?plain,
    };
    (Object?, bool) best(List<Map<String, dynamic>> matches, {int? seconds = 300}) {
      final (:match, :sameTiming) = LrclibService.bestMatch(matches, "Hello", seconds);
      return (matches.indexOf(match), sameTiming);
    }

    test("which is as long", () {
      expect(best([found("Hello", 250), found("Hello", 303), found("hello", 301)]), (2, true));
      // Some leave out the version, or write it differently.
      expect(best([found("Hello (Live)", 300)]), (0, true));
    });
    test("and otherwise only the words", () {
      expect(best([found("Hello", 250), found("Hello", 304)]), (1, false));
      expect(best([found("Hello", 300, synced: false), found("Hello", 250)]), (0, false));
      expect(best([found("Hello", 250, plain: null), found("Hello", 200)]), (1, false));
    });
    test("not another song that is as long", () {
      expect(best([found("Hello Goodbye", 300), found("Hello", 200)]), (1, false));
    });
    test("or LRCLIB's first when a length isn't known", () {
      expect(best([found("Hello", 250), found("Hello", 300)], seconds: null), (0, true));
      expect(best([found("Hello", null)], seconds: null), (0, true));
      // This song's is, so that can be checked.
      expect(best([found("Hello", null)]), (0, false));
    });
  });

  test("a song on a compilation is looked up by its own artist", () async {
    BaseItemDto item({List<String>? artists, String? albumArtist}) => BaseItemDto(
      id: const BaseItemId("song"),
      name: "Hello",
      artists: artists,
      albumArtist: albumArtist,
      runTimeTicks: 3000000000,
    );
    expect(LrclibService.artistsOf(item(artists: ["Adele"], albumArtist: "Various Artists")), ["Adele"]);
    expect(LrclibService.artistsOf(item(artists: ["Santana feat. Rob"], albumArtist: "Santana")), [
      "Santana feat. Rob",
      "Santana",
    ]);
    expect(LrclibService.artistsOf(item(artists: ["Adele"], albumArtist: "Adele")), ["Adele"]);
    expect(LrclibService.artistsOf(item(albumArtist: "Adele")), ["Adele"]);

    final asked = <String>[];
    Future<LyricDto?> lookUp(Object? Function(Uri url) answer) => http.runWithClient(
      () => LrclibService.lookUp(item(artists: ["Santana feat. Rob"], albumArtist: "Santana")),
      () => MockClient((request) async {
        asked.add("${request.url.pathSegments.last} ${request.url.queryParameters["artist_name"]}");
        final body = answer(request.url);
        return body == null ? http.Response("", 404) : http.Response(jsonEncode(body), 200);
      }),
    );
    final exact = await lookUp(
      (url) => url.queryParameters["artist_name"] == "Santana" ? {"syncedLyrics": "[00:01.00]exact"} : null,
    );
    expect(exact!.lyrics!.single.text, "exact");
    expect(asked, ["get Santana feat. Rob", "get Santana"]);

    asked.clear();
    final searched = await lookUp(
      (url) => url.pathSegments.last == "get"
          ? null
          : url.queryParameters["artist_name"] != "Santana"
          ? <Object>[]
          : [
              {"trackName": "Hello", "duration": 200, "syncedLyrics": "[00:01.00]studio", "plainLyrics": "studio"},
            ],
    );
    expect(asked, ["get Santana feat. Rob", "get Santana", "search Santana feat. Rob", "search Santana"]);
    // Another version: its words, but not when it sings them.
    expect((searched!.lyrics!.single.text, searched.lyrics!.single.start), ("studio", null));
    expect(searched.metadata!.isSynced, isFalse);
  });

  test("repeats lines with several timestamps", () {
    final lines = LrclibService.parseLrc("[00:01.00][00:05.00]Chorus");
    expect(lines.map((line) => line.start), [10000000, 50000000]);
  });

  test("parses enhanced LRC word timings into cues", () {
    final lines = LrclibService.parseLrc("[00:01.00] <00:01.00>Hello <00:01.50>world");
    final line = lines.single;
    expect(line.text, "Hello world");
    expect(line.cues!.map((cue) => cue.position), [0, 6]);
    expect(line.cues!.first.endPosition, 6);
    expect(line.cues!.last.start, 15000000);
  });
}
