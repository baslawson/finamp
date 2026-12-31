import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/settings_backup_service.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

const _password = "correct horse";
final _jingle = "dj-jingles/${"a" * 64}/12345678-1234-1234-1234-123456789abc.wav";
final _stationId = "dj-station-ids/${"b" * 64}.wav";

/// One phone: its folder, login and alarm. Its preferences and settings are swapped in by [use].
class _Phone {
  _Phone(this.name, this.folder);
  final String name;
  final Directory folder;
  final preferences = InMemorySharedPreferencesAsync.empty();
  late FinampSettings settings;
  FinampUser? user;
  Map<String, Object?> alarm = {"enabled": false, "hour": 7, "minute": 0, "days": 0};
  int build = 312;
  int failingAlarms = 0, failingUsers = 0;

  late final service = SettingsBackupService(
    supportDirectory: () async => folder,
    readUser: () => user,
    writeUser: (value) {
      if (failingUsers-- > 0) throw StateError("no login");
      user = value;
    },
    readAlarm: () async => alarm,
    writeAlarm: (value) async {
      if (failingAlarms-- > 0) throw StateError("no alarm");
      alarm = value;
    },
    appVersion: () async => (version: "1.6.$build", build: build),
  );

  SharedPreferencesAsync get prefs => SharedPreferencesAsync();
  File file(String path) => File("${folder.path}/$path");
  void write(String path, String contents) => file(path)
    ..createSync(recursive: true)
    ..writeAsStringSync(contents);

  Future<void> use() async {
    SharedPreferencesAsyncPlatform.instance = preferences;
    await Hive.box<FinampSettings>("FinampSettings").put("FinampSettings", settings);
  }

  /// Everything that can be told apart, to compare before and after.
  Future<Map<String, Object?>> state() async => {
    "prefs": await prefs.getAll(),
    "settings": await _bytes(FinampSettingsHelper.finampSettings),
    "user": user?.accessToken,
    "alarm": alarm,
    "files": {
      for (final entry in folder.listSync(recursive: true).whereType<File>())
        if (!entry.path.contains("settings-restore")) entry.path: entry.readAsStringSync(),
    },
  };
}

/// The same phone, but its alarm can be set only once.
class _FailSecond {
  _FailSecond(this.phone);
  final _Phone phone;
  int alarms = 0;
  late final service = SettingsBackupService(
    supportDirectory: () async => phone.folder,
    readUser: () => phone.user,
    writeUser: (value) {
      if (phone.failingUsers-- > 0) throw StateError("no login");
      phone.user = value;
    },
    readAlarm: () async => phone.alarm,
    writeAlarm: (value) async {
      if (alarms++ > 0) throw StateError("no alarm");
      phone.alarm = value;
    },
    appVersion: () async => (version: "1.6.312", build: 312),
  );
}

Future<List<int>> _bytes(FinampSettings settings) async {
  final folder = await Directory.systemTemp.createTemp("settings-bytes-");
  final box = await Hive.openBox<FinampSettings>("bytes", path: folder.path);
  await box.put("FinampSettings", settings);
  final file = File(box.path!);
  await box.close();
  final bytes = await file.readAsBytes();
  await folder.delete(recursive: true);
  return bytes;
}

FinampSettings _settings(String phone) => FinampSettings(
  downloadLocations: [],
  downloadLocationsMap: {
    "$phone-internal": DownloadLocation(
      name: "Internal Storage",
      relativePath: null,
      id: "$phone-internal",
      baseDirectory: DownloadLocationType.internalSupport,
    ),
    "$phone-card": DownloadLocation(
      name: "Card",
      relativePath: "/storage/$phone",
      id: "$phone-card",
      baseDirectory: DownloadLocationType.custom,
    ),
  },
  tabSortBy: {},
  tabSortOrder: {},
  homeScreenConfiguration: const FinampHomeScreenConfiguration(actions: [], sections: []),
  gridImageSize: 130,
  homeScreenImageSize: 90,
  deviceId: "$phone-device",
);

FinampUser _user(String id) => FinampUser(
  id: id,
  publicAddress: "https://music.example",
  localAddress: "http://192.168.0.2:8096",
  preferLocalNetwork: true,
  isLocal: false,
  accessToken: "token-$id",
  serverId: "server",
  currentViewId: const BaseItemId("library"),
  views: {const BaseItemId("library"): BaseItemDto(id: const BaseItemId("library"), name: "Music")},
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory folder;
  late _Phone old, fresh;

  setUpAll(() {
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
  });

  setUp(() async {
    folder = await Directory.systemTemp.createTemp("settings-backup-test-");
    Hive.init(folder.path);
    await Hive.openBox<FinampSettings>("FinampSettings");
    old = _Phone("old", Directory("${folder.path}/old")..createSync());
    fresh = _Phone("fresh", Directory("${folder.path}/fresh")..createSync());

    old.settings = _settings("old")
      ..themeMode = ThemeMode.dark
      ..amoledTheme = true
      ..transcodeBitrate = 123456
      ..playbackSpeed = 1.25
      ..isOffline = true
      ..defaultDownloadLocation = "old-internal"
      ..clientCertificate = ClientCertificate(data: Uint8List.fromList([1, 2, 3]), password: "cert");
    old.user = _user("me");
    old.alarm = {"enabled": true, "hour": 6, "minute": 30, "days": 31};
    await old.use();
    await old.prefs.setString("aiApiKey_openai", "sk-secret");
    await old.prefs.setString("analyzerToken", "hub-secret");
    await old.prefs.setBool("carModeAutoOpen", true);
    await old.prefs.setInt("alarmFadeMinutes", 9);
    // A whole number, which must not come back as an int.
    await old.prefs.setDouble("djVoiceVolume", 1.0);
    await old.prefs.setStringList("smartDownloadsSources", ["a", "b"]);
    await old.prefs.setString("a setting nobody thought of", "kept");
    await old.prefs.setString("hub.device", "old-hub");
    await old.prefs.setString("downloadsPlaylistEtagCheck", "ok|12.4.0");
    old.write("smart_playlists.json", "[1]");
    old.write("skips.json", "[2]");
    old.write("listening_log.jsonl", '{"t":1,"id":"a"}\n{"t":3,"id":"c"}\n');
    old.write(_jingle, "jingle");
    old.write(_stationId, "station");
    old.write("scrobble_queue.jsonl", "unsent");
    old.write("songs/song.flac", "music");

    fresh.settings = _settings("fresh");
    await fresh.use();
    await fresh.prefs.setString("hub.device", "fresh-hub");
    await fresh.prefs.setBool("nightModeEnabled", true);
    fresh.write("listening_log.jsonl", '{"t":2,"id":"b"}\n{"t":3,"id":"c"}\n');
    fresh.write("dj-news-chime.wav", "chime");
    fresh.write("songs/song.flac", "other music");
  });

  tearDown(() async {
    await Hive.close();
    await folder.delete(recursive: true);
  });

  Future<Uint8List> export(_Phone phone) async {
    await phone.use();
    return phone.service.export(_password);
  }

  Future<SettingsRestoreResult?> import(_Phone phone, Uint8List file) async {
    await phone.use();
    final backup = await phone.service.open(file, _password);
    await phone.service.prepareImport(backup.contents);
    return phone.service.applyPrepared();
  }

  test("another phone takes over every setting, login, key and file, and keeps what's its own", () async {
    final file = await export(old);
    expect(await import(fresh, file), SettingsRestoreResult.imported);

    expect(await fresh.prefs.getAll(), {
      "aiApiKey_openai": "sk-secret",
      "analyzerToken": "hub-secret",
      "carModeAutoOpen": true,
      "alarmFadeMinutes": 9,
      "djVoiceVolume": 1.0,
      "smartDownloadsSources": ["a", "b"],
      "a setting nobody thought of": "kept",
      "hub.device": "fresh-hub",
    });
    expect((await fresh.prefs.getAll())["djVoiceVolume"], isA<double>());
    expect(fresh.alarm, old.alarm);

    final user = fresh.user!;
    expect(
      [user.id, user.accessToken, user.serverId, user.publicAddress, user.localAddress, user.preferLocalNetwork],
      ["me", "token-me", "server", "https://music.example", "http://192.168.0.2:8096", true],
    );
    expect(user.currentView?.name, "Music");

    final settings = FinampSettingsHelper.finampSettings;
    expect(settings.themeMode, ThemeMode.dark);
    expect(settings.clientCertificate!.password, "cert");
    expect(settings.deviceId, "fresh-device");
    expect(settings.isOffline, isFalse);
    expect(settings.downloadLocationsMap.keys, ["fresh-internal", "fresh-card"]);
    expect(settings.defaultDownloadLocation, "fresh-internal");

    expect(fresh.file("smart_playlists.json").readAsStringSync(), "[1]");
    expect(fresh.file("skips.json").readAsStringSync(), "[2]");
    expect(fresh.file(_jingle).readAsStringSync(), "jingle");
    expect(fresh.file(_stationId).readAsStringSync(), "station");
    expect(
      fresh.file("listening_log.jsonl").readAsStringSync(),
      '{"t":1,"id":"a"}\n{"t":2,"id":"b"}\n{"t":3,"id":"c"}\n',
    );
    expect(fresh.file("dj-news-chime.wav").existsSync(), isFalse);
    expect(fresh.file("scrobble_queue.jsonl").existsSync(), isFalse);
    expect(fresh.file("songs/song.flac").readAsStringSync(), "other music");
    expect(await fresh.service.applyPrepared(), isNull, reason: "it's only applied once");
  });

  test("every main setting survives: on the same phone nothing at all is different", () async {
    final file = await export(old);
    final before = await _bytes(old.settings);
    FinampSettingsHelper.finampSettings
      ..themeMode = ThemeMode.light
      ..transcodeBitrate = 1
      ..clientCertificate = null;
    expect(await import(old, file), SettingsRestoreResult.imported);
    expect(await _bytes(FinampSettingsHelper.finampSettings), before);
  });

  test("a default folder on the old phone's card isn't carried over", () async {
    final own = _settings("fresh")..defaultDownloadLocation = "fresh-card";
    final imported = _settings("old")..defaultDownloadLocation = "old-card";
    expect(SettingsBackupService.keepOwn(imported, own: own).defaultDownloadLocation, "fresh-card");
    final asking = _settings("old")..defaultDownloadLocation = null;
    expect(SettingsBackupService.keepOwn(asking, own: own).defaultDownloadLocation, isNull);
  });

  test("undoing an import brings everything back, even having been logged out", () async {
    await fresh.use();
    final before = await fresh.state();
    expect(await fresh.service.canUndo(), isFalse);
    await import(fresh, await export(old));
    expect(await fresh.service.canUndo(), isTrue);
    await fresh.service.prepareUndo();
    expect(await fresh.service.applyPrepared(), SettingsRestoreResult.undone);
    expect(await fresh.state(), before);
    expect(fresh.user, isNull);
  });

  test("an import that fails partway leaves everything as it was", () async {
    final file = await export(old);
    await fresh.use();
    final before = await fresh.state();
    fresh.failingAlarms = 1;
    expect(await import(fresh, file), SettingsRestoreResult.failed);
    expect(await fresh.state(), before);
    expect(await fresh.service.applyPrepared(), isNull, reason: "it isn't tried again");
  });

  /// Leaves things as the app being killed right at the end of an import does.
  void cutShort(_Phone phone) {
    phone.file("settings-restore/previous.zip").renameSync(phone.file("settings-restore/before.zip").path);
    phone.write("settings-restore/applying.zip", "");
  }

  List<String> left(_Phone phone) => [
    for (final entry in Directory("${phone.folder.path}/settings-restore").listSync(recursive: true))
      entry.path.split("/").last,
  ];

  test("an import cut short is taken back at the next start, however often that's cut short", () async {
    final file = await export(old);
    await fresh.use();
    final before = await fresh.state();
    expect(await import(fresh, file), SettingsRestoreResult.imported);
    expect(await fresh.state(), isNot(before));
    cutShort(fresh);
    final copy = fresh.file("settings-restore/before.zip").readAsBytesSync();
    expect(await fresh.service.applyPrepared(), SettingsRestoreResult.failed);
    expect(await fresh.state(), before);
    expect(left(fresh), isEmpty);
    // Killed again before it was cleaned up.
    fresh.file("settings-restore/before.zip").writeAsBytesSync(copy);
    fresh.write("settings-restore/applying.zip", "");
    expect(await fresh.service.applyPrepared(), SettingsRestoreResult.failed);
    expect(await fresh.state(), before);
    expect(await fresh.service.applyPrepared(), isNull);
  });

  test("an import cut short once it was done stays, and can still be undone", () async {
    final file = await export(old);
    await fresh.use();
    final before = await fresh.state();
    await import(fresh, file);
    final after = await fresh.state();
    fresh.write("settings-restore/applying.zip", "");
    expect(await fresh.service.applyPrepared(), isNull);
    expect(await fresh.state(), after);
    await fresh.service.prepareUndo();
    expect(await fresh.service.applyPrepared(), SettingsRestoreResult.undone);
    expect(await fresh.state(), before);
  });

  test("an undo that fails or is cut short can be done again", () async {
    final file = await export(old);
    await fresh.use();
    final before = await fresh.state();
    await import(fresh, file);
    final after = await fresh.state();

    await fresh.service.prepareUndo();
    fresh.failingAlarms = 1;
    expect(await fresh.service.applyPrepared(), SettingsRestoreResult.failed);
    expect(await fresh.state(), after);
    // And when going back from that fails too.
    await fresh.service.prepareUndo();
    fresh.failingAlarms = 2;
    expect(await fresh.service.applyPrepared(), SettingsRestoreResult.incomplete);

    await fresh.service.prepareUndo();
    expect(await fresh.service.applyPrepared(), SettingsRestoreResult.undone);
    expect(await fresh.state(), before);
  });

  test("when part of it can't be put back, the rest is, and later changes aren't taken back at every start", () async {
    final file = await export(old);
    await fresh.use();
    final before = await fresh.state();
    fresh.user = _user("someone");
    fresh.failingUsers = 1;
    final backup = await fresh.service.open(file, _password);
    await fresh.service.prepareImport(backup.contents);
    // The login fails; then going back, the alarm does.
    expect(await _FailSecond(fresh).service.applyPrepared(), SettingsRestoreResult.incomplete);
    expect(fresh.user?.id, "someone");
    expect(await fresh.prefs.getAll(), before["prefs"]);
    expect(await _bytes(FinampSettingsHelper.finampSettings), before["settings"]);
    expect(left(fresh), ["previous.zip"]);

    await fresh.prefs.setBool("changed since", true);
    expect(await fresh.service.applyPrepared(), isNull);
    expect(await fresh.prefs.getBool("changed since"), isTrue);
    await fresh.service.prepareUndo();
    expect(await fresh.service.applyPrepared(), SettingsRestoreResult.undone);
    expect(fresh.alarm, before["alarm"]);
  });

  test("a safety copy that can't be read isn't tried forever, nor put in place of a good one", () async {
    await import(fresh, await export(old));
    final good = fresh.file("settings-restore/previous.zip").readAsBytesSync();
    fresh.write("settings-restore/applying.zip", "nonsense");
    fresh.write("settings-restore/before.zip", "nonsense");
    expect(await fresh.service.applyPrepared(), SettingsRestoreResult.incomplete);
    expect(await fresh.service.applyPrepared(), isNull);
    expect(fresh.file("settings-restore/previous.zip").readAsBytesSync(), good);
  });

  test("an import that can't even start isn't done at some later start", () async {
    final file = await export(old);
    await fresh.use();
    final before = await fresh.state();
    // The safety copy can't be written.
    Directory("${fresh.folder.path}/settings-restore/before.zip.part").createSync(recursive: true);
    expect(await import(fresh, file), SettingsRestoreResult.failed);
    expect(await fresh.state(), before);
    expect(await fresh.service.applyPrepared(), isNull);
    expect(await fresh.state(), before);
  });

  test("undoing brings back a default folder on this phone's own card", () async {
    fresh.settings.defaultDownloadLocation = "fresh-card";
    await import(fresh, await export(old));
    expect(FinampSettingsHelper.finampSettings.defaultDownloadLocation, "fresh-internal");
    await fresh.service.prepareUndo();
    await fresh.service.applyPrepared();
    expect(FinampSettingsHelper.finampSettings.defaultDownloadLocation, "fresh-card");
  });

  test("unsent scrobbles don't go to another account, and come back with their own", () async {
    await fresh.use();
    await fresh.prefs.setString("scrobbleLastFmUser", "mine");
    fresh.write("scrobble_queue.jsonl", "mine, unsent");
    final same = await export(fresh);
    await import(fresh, same);
    expect(fresh.file("scrobble_queue.jsonl").readAsStringSync(), "mine, unsent");

    await old.use();
    await old.prefs.setString("scrobbleLastFmUser", "theirs");
    final file = await export(old);
    await import(fresh, file);
    expect(fresh.file("scrobble_queue.jsonl").existsSync(), isFalse);
    expect(await fresh.prefs.getString("scrobbleLastFmUser"), "theirs");
    await fresh.service.prepareUndo();
    await fresh.service.applyPrepared();
    expect(fresh.file("scrobble_queue.jsonl").readAsStringSync(), "mine, unsent");
  });

  test("an undo cut short doesn't leave unsent scrobbles with the other account", () async {
    await old.use();
    await old.prefs.setString("scrobbleLastFmUser", "theirs");
    final file = await export(old);
    await fresh.use();
    await fresh.prefs.setString("scrobbleLastFmUser", "mine");
    fresh.write("scrobble_queue.jsonl", "mine, unsent\n");
    await import(fresh, file);
    final after = await fresh.state();
    final original = fresh.file("settings-restore/previous.zip").readAsBytesSync();
    await fresh.service.prepareUndo();
    await fresh.service.applyPrepared();
    expect(fresh.file("scrobble_queue.jsonl").existsSync(), isTrue);
    cutShort(fresh);
    fresh.file("settings-restore/previous.zip").writeAsBytesSync(original);
    expect(await fresh.service.applyPrepared(), SettingsRestoreResult.failed);
    expect(await fresh.prefs.getString("scrobbleLastFmUser"), "theirs");
    expect(fresh.file("scrobble_queue.jsonl").existsSync(), isFalse);
    expect(await fresh.state(), after);

    // Back to the first account by hand, with new listens waiting: undoing keeps both.
    await fresh.prefs.setString("scrobbleLastFmUser", "mine");
    fresh.write("scrobble_queue.jsonl", "mine, newer\n");
    await fresh.service.prepareUndo();
    expect(await fresh.service.applyPrepared(), SettingsRestoreResult.undone);
    expect(fresh.file("scrobble_queue.jsonl").readAsStringSync(), "mine, unsent\nmine, newer\n");
  });

  test("unsent scrobbles stay when a backup only adds another service", () async {
    await old.use();
    await old.prefs.setString("scrobbleListenBrainzUser", "me");
    await old.prefs.setString("scrobbleLastFmUser", "me too");
    final file = await export(old);
    await fresh.use();
    await fresh.prefs.setString("scrobbleListenBrainzUser", "me");
    fresh.write("scrobble_queue.jsonl", "unsent\n");
    await import(fresh, file);
    expect(fresh.file("scrobble_queue.jsonl").readAsStringSync(), "unsent\n");
    await fresh.service.prepareUndo();
    expect(await fresh.service.applyPrepared(), SettingsRestoreResult.undone);
    expect(fresh.file("scrobble_queue.jsonl").readAsStringSync(), "unsent\n");
  });

  test("unsent scrobbles come back when a backup has no scrobbling", () async {
    final file = await export(old);
    await fresh.use();
    await fresh.prefs.setString("scrobbleListenBrainzUser", "me");
    fresh.write("scrobble_queue.jsonl", "unsent\n");
    await import(fresh, file);
    // As the app drops what's waiting for a service that isn't connected.
    fresh.write("scrobble_queue.jsonl", "");
    await fresh.service.prepareUndo();
    await fresh.service.applyPrepared();
    expect(fresh.file("scrobble_queue.jsonl").readAsStringSync(), "unsent\n");
  });

  test("a damaged line in the listening log doesn't stop an import", () async {
    final file = await export(old);
    fresh.file("listening_log.jsonl").writeAsBytesSync([0xff, 0xfe, 10, ...utf8.encode('{"t":2,"id":"b"}\n')]);
    expect(await import(fresh, file), SettingsRestoreResult.imported);
    expect(
      fresh.file("listening_log.jsonl").readAsStringSync(),
      '{"t":1,"id":"a"}\n{"t":2,"id":"b"}\n{"t":3,"id":"c"}\n',
    );
  });

  test("a backup made while logged out keeps the login there is", () async {
    old.user = null;
    final file = await export(old);
    fresh.user = _user("someone");
    await import(fresh, file);
    expect(fresh.user?.id, "someone");
    expect(await fresh.prefs.getString("aiApiKey_openai"), "sk-secret");
  });

  Matcher problem(SettingsBackupProblem problem) =>
      throwsA(isA<SettingsBackupException>().having((e) => e.problem, "problem", problem));

  test("opening says what's in it, and refuses a wrong password, a changed file or a newer version", () async {
    final file = await export(old);
    await fresh.use();
    final summary = (await fresh.service.open(file, _password)).summary;
    expect(summary.serverAddress, "https://music.example");
    expect(summary.appVersion, "1.6.312");
    expect(summary.settings, 7);
    expect(summary.files, 5);

    await expectLater(fresh.service.open(file, "wrong horse"), problem(SettingsBackupProblem.wrongPassword));
    for (final at in [20, 40, file.length ~/ 2, file.length - 1]) {
      final changed = Uint8List.fromList(file)..[at] ^= 1;
      await expectLater(fresh.service.open(changed, _password), problem(SettingsBackupProblem.wrongPassword));
    }
    final notOurs = Uint8List.fromList(utf8.encode("PK something else entirely, but long enough to be looked at more"));
    await expectLater(fresh.service.open(notOurs, _password), problem(SettingsBackupProblem.notABackup));
    await expectLater(fresh.service.open(Uint8List(3), _password), problem(SettingsBackupProblem.notABackup));
    // Asking for 4 GB of memory.
    final greedy = Uint8List.fromList(file)..setRange(9, 13, [0, 255, 255, 255]);
    await expectLater(fresh.service.open(greedy, _password), problem(SettingsBackupProblem.notABackup));
    fresh.build = 311;
    await expectLater(fresh.service.open(file, _password), problem(SettingsBackupProblem.newerVersion));
  });

  test("the file gives nothing away", () async {
    final text = latin1.decode(await export(old));
    for (final secret in ["sk-secret", "hub-secret", "token-me", "music.example", "preferences.json"]) {
      expect(text, isNot(contains(secret)));
    }
  });

  test("a file in the backup can't be written anywhere else", () async {
    final contents = await SettingsBackupService.decrypt(await export(old), _password);
    final archive = Archive();
    for (final file in ZipDecoder().decodeBytes(contents).files) {
      archive.add(ArchiveFile.bytes(file.name, file.readBytes()!));
    }
    archive.add(ArchiveFile.bytes("files/../escaped.json", [1]));
    archive.add(ArchiveFile.bytes("files/dj-jingles/../../escaped.wav", [1]));
    archive.add(ArchiveFile.bytes("files/songs/song.flac", [1]));
    await fresh.use();
    await fresh.service.prepareImport(ZipEncoder().encodeBytes(archive));
    expect(await fresh.service.applyPrepared(), SettingsRestoreResult.imported);
    final written = folder.listSync(recursive: true).map((entry) => entry.path);
    expect(written.where((path) => path.contains("escaped")), isEmpty);
    expect(fresh.file("songs/song.flac").readAsStringSync(), "other music");
  });

  // These fail when something new is stored, so that it's decided whether it goes in the backup.
  group("nothing that's stored is forgotten:", () {
    final sources = {
      for (final file in Directory("lib").listSync(recursive: true).whereType<File>())
        if (file.path.endsWith(".dart") && !file.path.contains("/l10n/")) file.path: file.readAsStringSync(),
    };

    test("files", () {
      // These build the path differently, or keep things other than settings there.
      const checked = {
        "lib/main.dart", // The databases on a desktop, and a cover for Android Auto.
        "lib/models/finamp_models.dart", // Downloads.
        "lib/services/finamp_logs_helper.dart", // Logs.
        "lib/services/jellyfin_api_helper.dart", // The databases on a desktop.
        "lib/services/karaoke_service.dart", // karaoke
        "lib/services/offline_dj_library.dart", // offline-dj
        "lib/services/offline_listen_helper.dart", // Listens still to be sent.
        "lib/services/queue_service.dart", // The cover for Android Auto.
        "lib/services/rolling_reserve_service.dart", // queue-reserve
        "lib/services/settings_backup_service.dart",
        "lib/services/settings_sync_service.dart", // settings-sync
      };
      final name = RegExp(r"getApplicationSupportDirectory\(\)\)\.path\}/([A-Za-z0-9_.-]+)");
      final found = <String>{};
      for (final MapEntry(key: path, value: source) in sources.entries) {
        if (!source.contains("getApplicationSupportDirectory")) continue;
        final names = name.allMatches(source).map((match) => match.group(1)!).toSet();
        expect(names.isNotEmpty || checked.contains(path), isTrue, reason: "$path stores something unknown");
        found.addAll(names);
      }
      expect(found, containsAll(["smart_playlists.json", "listening_log.jsonl", "dj-jingles"]));
      bool saved(String name) => [
        name,
        "$name/${"a" * 64}.wav",
        "$name/${"a" * 64}/12345678-1234-1234-1234-123456789abc.wav",
      ].any((path) => SettingsBackupService.savedFiles.any((saved) => saved.hasMatch(path)));
      for (final name in found) {
        expect(
          saved(name) != SettingsBackupService.leftOutFiles.containsKey(name),
          isTrue,
          reason: "$name must be in either savedFiles or leftOutFiles",
        );
      }
    });

    test("databases", () {
      final boxes = {
        for (final source in sources.values)
          for (final match in RegExp(r"""openBox<[^(]+>\(\s*["'](\w+)["']""").allMatches(source)) match.group(1)!,
      };
      expect(boxes, {
        "FinampSettings",
        "settingsbackupexport",
        "settingsbackupimport",
        // Not settings: queues, listens still to be sent, and colours worked out from covers.
        "Queues",
        "OfflineListens",
        "CachedThemes",
        // From old versions, moved elsewhere at the first start.
        "FinampUsers",
        "CurrentUserId",
        "ThemeMode",
        "Locale",
        "DownloadedItems",
        "DownloadedParents",
        "DownloadedImages",
      });
    });

    test("Android's own preferences", () {
      final names = {
        for (final file in Directory("android/app/src/main/kotlin").listSync(recursive: true).whereType<File>())
          for (final match in RegExp(r'PREFS = "(\w+)"').allMatches(file.readAsStringSync())) match.group(1)!,
      };
      expect(names, {
        "finamp_plus_alarm", // In the backup.
        "finamp_updates", // The update being installed.
        "now_playing_widget", // What the widgets show now.
        "stats_widget",
      });
    });
  });
}
