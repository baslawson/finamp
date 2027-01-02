import 'package:audio_service/audio_service.dart';
import 'dart:io';

import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/streaming_quality.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/adapters.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  setUpAll(() {
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
  });
  setUp(() async {
    directory = await Directory.systemTemp.createTemp("finamp-quality-");
    Hive.init(directory.path);
    final box = await Hive.openBox<FinampSettings>("FinampSettings");
    await box.put(
      "FinampSettings",
      FinampSettings(
        downloadLocations: [],
        downloadLocationsMap: {},
        tabSortBy: {},
        tabSortOrder: {},
        homeScreenConfiguration: const FinampHomeScreenConfiguration(actions: [], sections: []),
        gridImageSize: 130,
        homeScreenImageSize: 90,
        deviceId: "test",
      ),
    );
    StreamingQuality.android = true;
  });
  tearDown(() async {
    StreamingQuality.android = Platform.isAndroid;
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test("mobile data is no different until it's chosen, and the choice is kept", () async {
    expect(StreamingQuality.mobile, isNull);
    FinampSetters.setMobileBitrate(128000);
    expect(StreamingQuality.mobile!.bitrate, 128000);
    expect(StreamingQuality.mobile!.format, DefaultSettings.transcodingStreamingFormat);
    await Hive.close();
    final box = await Hive.openBox<FinampSettings>("FinampSettings");
    expect(box.get("FinampSettings")!.mobileBitrate, 128000);
  });

  test("converting everywhere to something as small needs no second stream", () {
    FinampSetters.setMobileBitrate(192000);
    FinampSetters.setShouldTranscode(true);
    FinampSetters.setTranscodeBitrate(128000);
    expect(StreamingQuality.mobile, isNull);
    FinampSetters.setTranscodeBitrate(320000);
    expect(StreamingQuality.mobile!.bitrate, 192000);
  });

  test("a lossless format isn't used on mobile data", () {
    FinampSetters.setMobileBitrate(192000);
    FinampSetters.setShouldTranscode(true);
    FinampSetters.setTranscodingStreamingFormat(FinampTranscodingStreamingFormat.flacFragmentedMp4);
    expect(StreamingQuality.mobile!.format.lossless, isFalse);
  });

  test("the smaller stream comes through the song's address whole", () {
    final smaller = Uri.parse("https://music.example/Audio/1/main.m3u8?ApiKey=k&audioBitRate=128000&x=a+b%20c");
    final address = Uri.parse("https://music.example/Items/1/File?ApiKey=k").replace(
      fragment: StreamingQuality.fragment(smaller, session: "one", kept: "/data/a b/c.audio"),
    );
    final text = address.toString();
    // What the player does with it, see MobileStream.java.
    final parts = {
      for (final part in text.substring(text.indexOf("#") + 1).split("&"))
        part.split("=").first: Uri.decodeQueryComponent(part.substring(part.indexOf("=") + 1)),
    };
    expect(parts, {"mobile": smaller.toString(), "id": "one", "kept": "/data/a b/c.audio"});
    expect(text.substring(0, text.indexOf("#")), "https://music.example/Items/1/File?ApiKey=k");
    // Still played as the kind of file it is.
    expect(address.fragment.endsWith(".m3u8"), isFalse);
  });

  test("what a song streams at follows what the player chose last", () {
    final song = FinampQueueItem(
      item: const MediaItem(id: "1", title: "Song", extras: {"playSessionId": "one", "shouldTranscode": false}),
      source: QueueItemSource.rawId(
        type: QueueItemSourceType.unknown,
        name: const QueueItemSourceName(type: QueueItemSourceNameType.preTranslated, pretranslatedName: "Mix"),
        id: "mix",
      ),
    );
    final chosen = StreamingQuality.chosen.value;
    StreamingQuality.note("one", smaller: true);
    expect(StreamingQuality.transcoded(song), isTrue);
    // Started again on Wi-Fi.
    StreamingQuality.note("one", smaller: false);
    expect(StreamingQuality.transcoded(song), isFalse);
    expect(StreamingQuality.chosen.value, chosen + 2, reason: "the player screen shows it each time");
  });
}
