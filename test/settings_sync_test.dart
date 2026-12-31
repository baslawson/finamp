import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/server_hub_service.dart';
import 'package:finamp/services/settings_backup_service.dart';
import 'package:finamp/services/settings_fields.dart';
import 'package:finamp/services/settings_sync_merge.dart';
import 'package:finamp/services/settings_sync_service.dart';
import 'package:finamp/services/settings_vault.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:shared_preferences_platform_interface/types.dart';

const _password = "correct horse";
final _account = sha256.convert(utf8.encode("server:me")).toString();
final _jingles = "dj-jingles/${sha256.convert(utf8.encode(_account))}";
final _jingle = "$_jingles/12345678-1234-1234-1234-123456789abc.wav";

/// As analyzer/hub_vault.py does it.
class _Hub {
  String? id;
  int revision = 0;
  Uint8List? payload;
  final files = <String, Uint8List>{};
  final requests = <String>[];
  bool down = false;
  int largestFile = 1 << 30;

  /// Runs once, just before the next save: another device being first.
  Future<void> Function()? beforeSave;

  /// How far its clock is ahead.
  Duration clock = Duration.zero;
  late DateTime Function() now;

  int count(String request) => requests.where((made) => made == request).length;

  Future<dynamic> request(String method, String path, {Object? body}) async {
    if (down) throw const SocketException("No route to host");
    final parts = path.split("/");
    requests.add("$method ${parts.take(4).join("/")}");
    switch ((method, parts.length)) {
      case ("GET", 3):
        return {"id": id, "revision": revision, "time": now().add(clock).millisecondsSinceEpoch / 1000};
      case ("GET", 4):
        if (payload == null) throw const ServerHubException("None", 404);
        return {"id": id, "revision": revision, "payload": base64Encode(payload!)};
      case ("GET", 5):
        return {"files": files.keys.toList()};
      case ("GET", 6):
        if (!files.containsKey(parts[5])) throw const ServerHubException("Gone", 404);
        return {"payload": base64Encode(files[parts[5]]!)};
      case ("PUT", 6):
        if ((body! as Uint8List).length > largestFile) throw const ServerHubException("Large", 413);
        files[parts[5]] = body as Uint8List;
        return {"saved": true};
      case ("PUT", 3):
        final before = beforeSave;
        beforeSave = null;
        await before?.call();
        final json = body! as Map<String, Object?>;
        if (json["base"] != revision) throw const ServerHubException("Changed", 409);
        if ((json["files"]! as List).any((name) => !files.containsKey(name))) {
          throw const ServerHubException("Missing", 409);
        }
        id = json["id"]! as String;
        payload = base64Decode(json["payload"]! as String);
        revision = max(revision + 1, now().add(clock).millisecondsSinceEpoch);
        return {"id": id, "revision": revision};
      case ("DELETE", 3):
        id = payload = null;
        revision = 0;
        files.clear();
        return {"deleted": true};
    }
    throw StateError("$method $path");
  }
}

class _Device {
  _Device(this.name, this.folder, this.hub);
  final String name;
  final Directory folder;
  final _Hub hub;
  final preferences = InMemorySharedPreferencesAsync.empty();
  late FinampSettings settings = _settings(name);
  int build = 320;
  String account = _account;
  FinampUser user = _user();
  Map<String, Object?> alarm = {"enabled": false, "hour": 7, "minute": 0, "days": 0};
  bool alarmFails = false;

  late SettingsBackupService backup = SettingsBackupService(
    supportDirectory: () async => folder,
    readUser: () => user,
    writeUser: (value) => user = value!,
    readAlarm: () async => alarm,
    writeAlarm: (value) async {
      if (alarmFails) throw StateError("no alarm");
      alarm = value;
    },
    appVersion: () async => (version: "1.6.$build", build: build),
  );
  late SettingsSyncService sync = _service();

  SettingsSyncService _service() => SettingsSyncService(
    backup: backup,
    supportDirectory: () async => folder,
    connect: () async => hub.request,
    account: () => account,
    storedUser: () => user,
    appBuild: () async => build,
    now: () => _time,
  );

  SharedPreferencesAsync get prefs => SharedPreferencesAsync();
  File file(String path) => File("${folder.path}/$path");
  void write(String path, String contents) => file(path)
    ..createSync(recursive: true)
    ..writeAsStringSync(contents);

  /// This is the device in hand. The others keep what they had.
  Future<void> use() async {
    _inHand?.settings = FinampSettingsHelper.finampSettings;
    _inHand = this;
    SharedPreferencesAsyncPlatform.instance = preferences;
    await Hive.box<FinampSettings>("FinampSettings").put("FinampSettings", settings);
  }

  /// The app starts again.
  Future<({SettingsRestoreResult result, bool joining})?> restart() async {
    sync = _service();
    final restored = await backup.applyPrepared();
    return sync.applyWaiting(restored: restored);
  }

  Future<void> change(void Function(FinampSettings settings) edit) async {
    final settings = FinampSettingsHelper.finampSettings;
    edit(settings);
    await Hive.box<FinampSettings>("FinampSettings").put("FinampSettings", settings);
  }
}

_Device? _inHand;
DateTime _time = DateTime(2026, 12, 31, 12);
void _later([Duration time = const Duration(minutes: 1)]) => _time = _time.add(time);

FinampSettings _settings(String device) => FinampSettings(
  downloadLocations: [],
  downloadLocationsMap: {
    "$device-internal": DownloadLocation(
      name: "Internal Storage",
      relativePath: null,
      id: "$device-internal",
      baseDirectory: DownloadLocationType.internalSupport,
    ),
  },
  tabSortBy: {},
  tabSortOrder: {},
  homeScreenConfiguration: const FinampHomeScreenConfiguration(actions: [], sections: []),
  gridImageSize: 130,
  homeScreenImageSize: 90,
  deviceId: "$device-device",
);

FinampUser _user() => FinampUser(
  id: "me",
  publicAddress: "https://music.example",
  localAddress: "http://192.168.0.2:8096",
  preferLocalNetwork: true,
  isLocal: false,
  accessToken: "token",
  serverId: "server",
  currentViewId: const BaseItemId("library"),
  views: {const BaseItemId("library"): BaseItemDto(id: const BaseItemId("library"), name: "Music")},
);

void main() {
  late Directory root;
  late _Hub hub;
  late _Device phone, tablet;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    root = await Directory.systemTemp.createTemp("settings-sync-test-");
    Hive.init("${root.path}/hive");
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(LocaleAdapter());
    await Hive.openBox<FinampSettings>("FinampSettings");
  });
  tearDownAll(() async {
    await Hive.close();
    await root.delete(recursive: true);
  });

  setUp(() async {
    _inHand = null;
    _time = DateTime(2026, 12, 31, 12);
    hub = _Hub()..now = () => _time;
    phone = _Device("phone", await root.createTemp("phone-"), hub);
    tablet = _Device("tablet", await root.createTemp("tablet-"), hub);
    await phone.use();
  });

  /// Both devices share the phone's settings.
  Future<void> together({bool withKeys = true}) async {
    await phone.sync.start(_password, withKeys: withKeys);
    await tablet.use();
    await tablet.sync.join(_password, withKeys: withKeys);
    expect(await tablet.restart(), (result: SettingsRestoreResult.imported, joining: true));
    await tablet.sync.sync(force: true);
    await phone.use();
    await phone.sync.sync(force: true);
    _later();
  }

  /// What changed on [from] is on [to] once that has started again.
  Future<void> bring(_Device from, _Device to) async {
    await from.use();
    await from.sync.sync(force: true);
    await to.use();
    await to.sync.sync(force: true);
    expect(await to.restart(), null);
  }

  group("joining", () {
    test("takes over the settings, and leaves what belongs to the device", () async {
      await phone.prefs.setInt("crossfadeSeconds", 7);
      await phone.prefs.setString("aiApiKey_gemini", "secret-key");
      await phone.prefs.setString("headphoneEqCorrection", "phone's");
      await phone.prefs.setString("analyzerUrl", "https://phone.example");
      await phone.change(
        (settings) => settings
          ..themeMode = ThemeMode.dark
          ..currentVolume = 0.3
          ..gridImageSize = 200,
      );
      phone.write(_jingle, "jingle");
      phone.write("smart_playlists.json", '[{"id":"1","name":"Rock","lastSync":5}]');
      phone.write("skips.json", "phone's");
      await phone.sync.start(_password, withKeys: true);
      expect(phone.sync.enabled, isTrue);

      await tablet.use();
      await tablet.prefs.setInt("crossfadeSeconds", 3);
      await tablet.prefs.setBool("nightModeEnabled", true);
      await tablet.prefs.setString("headphoneEqCorrection", "tablet's");
      await tablet.prefs.setString("aiApiKey_openai", "tablet-key");
      await tablet.change((settings) => settings.currentVolume = 0.9);
      tablet.write("skips.json", "tablet's");
      tablet.write("smart_playlists.json", '[{"id":"2","name":"Jazz"}]');
      expect(await tablet.sync.exists(), isTrue);
      await tablet.sync.join(_password, withKeys: true);
      // Not before the app has started again.
      expect(await tablet.prefs.getInt("crossfadeSeconds"), 3);
      expect(tablet.sync.joining, isTrue);

      expect(await tablet.restart(), (result: SettingsRestoreResult.imported, joining: true));
      expect(await tablet.prefs.getInt("crossfadeSeconds"), 7);
      expect(await tablet.prefs.getBool("nightModeEnabled"), null, reason: "the phone has the default");
      expect(await tablet.prefs.getString("aiApiKey_gemini"), "secret-key");
      expect(await tablet.prefs.getString("aiApiKey_openai"), "tablet-key", reason: "only here, so kept");
      expect(await tablet.prefs.getString("headphoneEqCorrection"), "tablet's");
      expect(await tablet.prefs.getString("analyzerUrl"), null);
      final settings = FinampSettingsHelper.finampSettings;
      expect((settings.themeMode, settings.gridImageSize), (ThemeMode.dark, 200));
      expect((settings.currentVolume, settings.deviceId), (0.9, "tablet-device"));
      expect(settings.downloadLocationsMap.keys, ["tablet-internal"]);
      expect(tablet.file(_jingle).readAsStringSync(), "jingle");
      expect(tablet.file("skips.json").readAsStringSync(), "tablet's");
      expect(jsonDecode(tablet.file("smart_playlists.json").readAsStringSync()), [
        {"id": "2", "name": "Jazz"},
        {"id": "1", "name": "Rock"},
      ]);

      // What only the tablet had comes to the phone, whose own notes stay.
      await bring(tablet, phone);
      expect(await phone.prefs.getString("aiApiKey_openai"), "tablet-key");
      expect(jsonDecode(phone.file("smart_playlists.json").readAsStringSync()), [
        {"id": "1", "name": "Rock", "lastSync": 5},
        {"id": "2", "name": "Jazz"},
      ]);
      expect(await phone.prefs.getInt("crossfadeSeconds"), 7);
    });

    test("can be undone, which turns the sync off here and changes nothing elsewhere", () async {
      await phone.prefs.setInt("crossfadeSeconds", 7);
      await phone.sync.start(_password, withKeys: true);
      await tablet.use();
      await tablet.prefs.setInt("crossfadeSeconds", 3);
      await tablet.sync.join(_password, withKeys: true);
      await tablet.restart();
      expect(await tablet.backup.canUndo(), isTrue);
      await tablet.backup.prepareUndo();
      // Also when the app ends right after.
      await tablet.backup.applyPrepared();
      expect(tablet.file("settings-sync/state.json").existsSync(), isFalse);
      expect(await tablet.restart(), null);
      expect(await tablet.prefs.getInt("crossfadeSeconds"), 3);
      expect(tablet.sync.enabled, isFalse);
      final revision = hub.revision;
      await tablet.sync.sync(force: true);
      expect(hub.revision, revision);
    });

    test("with a wrong password changes nothing", () async {
      await phone.sync.start(_password, withKeys: true);
      await tablet.use();
      await expectLater(
        tablet.sync.join("wrong", withKeys: true),
        throwsA(isA<SettingsVaultException>().having((e) => e.problem, "problem", SettingsVaultProblem.wrongPassword)),
      );
      expect(tablet.sync.enabled, isFalse);
    });

    test("that fails halfway puts everything back and can go through later", () async {
      await phone.prefs.setInt("crossfadeSeconds", 7);
      await phone.sync.start(_password, withKeys: true);
      await tablet.use();
      await tablet.prefs.setInt("crossfadeSeconds", 3);
      await tablet.sync.join(_password, withKeys: true);
      tablet.alarmFails = true;
      expect((await tablet.restart())!.result, isNot(SettingsRestoreResult.imported));
      expect(await tablet.prefs.getInt("crossfadeSeconds"), 3);
      // Its own settings mustn't go to the phone now.
      final revision = hub.revision;
      await tablet.sync.sync(force: true);
      expect(hub.revision, revision);
      tablet.alarmFails = false;
      expect((await tablet.restart())!.result, SettingsRestoreResult.imported);
      expect(await tablet.prefs.getInt("crossfadeSeconds"), 7);
    });
  });

  group("changes", () {
    test("go both ways, removals too, and then it's quiet", () async {
      phone.write(_jingle, "jingle");
      phone.write("smart_playlists.json", '[{"id":"1","name":"Rock"}]');
      await phone.prefs.setBool("nightModeEnabled", true);
      await together();
      await phone.prefs.setInt("crossfadeSeconds", 9);
      await phone.prefs.remove("nightModeEnabled");
      phone.file(_jingle).deleteSync();
      phone.write("smart_playlists.json", "[]");
      await phone.change((settings) => settings.showTabs = {ContentType.albums: true});
      await bring(phone, tablet);
      expect(await tablet.prefs.getInt("crossfadeSeconds"), 9);
      expect(await tablet.prefs.getBool("nightModeEnabled"), null);
      expect(tablet.file(_jingle).existsSync(), isFalse);
      expect(jsonDecode(tablet.file("smart_playlists.json").readAsStringSync()), isEmpty);
      expect(FinampSettingsHelper.finampSettings.showTabs, {ContentType.albums: true});

      _later();
      await tablet.prefs.setInt("crossfadeSeconds", 4);
      await bring(tablet, phone);
      expect(await phone.prefs.getInt("crossfadeSeconds"), 4);

      final revision = hub.revision;
      for (final device in [phone, tablet, phone]) {
        await device.use();
        hub.requests.clear();
        await device.sync.sync(force: true);
        expect((device.sync.waiting, device.sync.problem), (0, null));
        expect(hub.requests, ["GET /api/vault"], reason: "nothing new: only that is asked");
      }
      expect(hub.revision, revision);
    });

    test("wait for the next start, and are counted", () async {
      await together();
      await phone.prefs.setInt("crossfadeSeconds", 9);
      await phone.sync.sync(force: true);
      await tablet.use();
      await tablet.sync.sync(force: true);
      expect(tablet.sync.waiting, 1);
      expect(await tablet.prefs.getInt("crossfadeSeconds"), null);
      await tablet.sync.sync(force: true);
      expect(tablet.sync.waiting, 1);
      await tablet.restart();
      expect(await tablet.prefs.getInt("crossfadeSeconds"), 9);
      await tablet.sync.sync(force: true);
      expect(tablet.sync.waiting, 0);
    });

    test("to different settings are all kept, also when both save at once", () async {
      await together();
      await phone.prefs.setInt("crossfadeSeconds", 9);
      await tablet.use();
      await tablet.prefs.setBool("genreFitEnabled", true);
      hub.beforeSave = () async {
        await phone.use();
        await phone.sync.sync(force: true);
        await tablet.use();
      };
      await tablet.sync.sync(force: true);
      await tablet.restart();
      expect(await tablet.prefs.getInt("crossfadeSeconds"), 9);
      await bring(tablet, phone);
      expect(await phone.prefs.getBool("genreFitEnabled"), true);
      expect(await phone.prefs.getInt("crossfadeSeconds"), 9);
    });

    test("to the same setting: the newest wins, whichever is sent first", () async {
      for (final newestSentFirst in [true, false]) {
        await together();
        final older = newestSentFirst ? 5 : 7, newest = older + 1;
        await phone.prefs.setInt("crossfadeSeconds", older);
        FinampSettingsHelper.finampSettings.isOffline = true;
        await phone.sync.sync();
        _later();
        await tablet.use();
        await tablet.prefs.setInt("crossfadeSeconds", newest);
        if (!newestSentFirst) {
          FinampSettingsHelper.finampSettings.isOffline = true;
          await tablet.sync.sync();
        }
        final order = newestSentFirst ? [tablet, phone, tablet, phone] : [phone, tablet, phone, tablet];
        for (final device in order) {
          _later();
          await device.use();
          FinampSettingsHelper.finampSettings.isOffline = false;
          await device.sync.sync(force: true);
          await device.restart();
        }
        for (final device in [phone, tablet]) {
          await device.use();
          expect(await device.prefs.getInt("crossfadeSeconds"), newest, reason: "${device.name} $newestSentFirst");
        }
        await hub.request("DELETE", "/api/vault");
        await phone.use();
      }
    });

    test("here since win from those waiting", () async {
      await together();
      await phone.prefs.setInt("crossfadeSeconds", 9);
      await phone.sync.sync(force: true);
      await tablet.use();
      await tablet.sync.sync(force: true);
      _later();
      await tablet.prefs.setInt("crossfadeSeconds", 2);
      await tablet.restart();
      expect(await tablet.prefs.getInt("crossfadeSeconds"), 2);
      await bring(tablet, phone);
      expect(await phone.prefs.getInt("crossfadeSeconds"), 2);
    });

    test("count by the hub's clock", () async {
      await together();
      // The tablet's clock, which the test shares, is an hour behind the hub's.
      await phone.prefs.setInt("crossfadeSeconds", 9);
      hub.clock = const Duration(hours: 1);
      await phone.sync.sync(force: true);
      _later();
      await tablet.use();
      await tablet.prefs.setInt("crossfadeSeconds", 2);
      await bring(tablet, phone);
      expect(await phone.prefs.getInt("crossfadeSeconds"), 2);
    });

    test("that fail leave the settings as they were, for undo of an import too", () async {
      await phone.prefs.setBool("nightModeEnabled", true);
      await together();
      await phone.prefs.setInt("crossfadeSeconds", 9);
      await phone.sync.sync(force: true);
      await tablet.use();
      await tablet.sync.sync(force: true);
      final before = tablet.file("settings-restore/previous.zip").readAsBytesSync();
      tablet.alarmFails = true;
      expect(await tablet.restart(), isNotNull);
      expect(await tablet.prefs.getInt("crossfadeSeconds"), null);
      tablet.alarmFails = false;
      tablet.file("settings-restore/previous.zip").writeAsBytesSync(before);
      expect(await tablet.restart(), null);
      expect(await tablet.prefs.getInt("crossfadeSeconds"), 9);
      expect(tablet.file("settings-restore/previous.zip").readAsBytesSync(), before);
    });
  });

  test("keys left out are neither sent nor taken", () async {
    await phone.prefs.setString("aiApiKey_gemini", "phone-key");
    await phone.prefs.setString("scrobbleListenBrainzToken", "phone-token");
    await phone.sync.start(_password, withKeys: true);
    await tablet.use();
    await tablet.prefs.setString("aiApiKey_gemini", "tablet-key");
    await tablet.sync.join(_password, withKeys: false);
    await tablet.restart();
    await tablet.sync.sync(force: true);
    expect(await tablet.prefs.getString("aiApiKey_gemini"), "tablet-key");
    expect(await tablet.prefs.getString("scrobbleListenBrainzToken"), null);
    await bring(tablet, phone);
    expect(await phone.prefs.getString("aiApiKey_gemini"), "phone-key");
    expect(await phone.prefs.getString("scrobbleListenBrainzToken"), "phone-token");
  });

  test("the hub can't read any of it", () async {
    await phone.prefs.setString("aiApiKey_gemini", "secret-key");
    phone.write(_jingle, "secret-jingle");
    await phone.sync.start(_password, withKeys: true);
    for (final stored in [hub.payload!, ...hub.files.values]) {
      final text = latin1.decode(stored);
      for (final secret in ["secret", "aiApiKey", "dj-jingles", _password]) {
        expect(text, isNot(contains(secret)));
      }
    }
    // Nor see from its name that it's a file it knows.
    final other = await SettingsVault.create(_password);
    expect(hub.files.keys.single, isNot(other.fileName(utf8.encode("secret-jingle"))));
  });

  test("an older version of the app leaves a newer one's settings alone", () async {
    await together();
    phone.build = 321;
    await phone.prefs.setInt("crossfadeSeconds", 9);
    await phone.sync.sync(force: true);
    final revision = hub.revision;
    await tablet.use();
    await tablet.prefs.setBool("genreFitEnabled", true);
    await tablet.sync.sync(force: true);
    await tablet.sync.sync(force: true);
    expect(tablet.sync.problem, SettingsSyncProblem.newerVersion);
    expect(hub.revision, revision);
    tablet.build = 321;
    await tablet.restart();
    await tablet.sync.sync(force: true);
    expect(tablet.sync.problem, null);
    await tablet.restart();
    expect(await tablet.prefs.getInt("crossfadeSeconds"), 9);
    expect(await tablet.prefs.getBool("genreFitEnabled"), true);
  });

  test("a new password stops other devices until they have it", () async {
    await together();
    await phone.prefs.setInt("crossfadeSeconds", 9);
    await phone.sync.start("another password", withKeys: true);
    await tablet.use();
    final revision = hub.revision;
    await tablet.sync.sync(force: true);
    expect(tablet.sync.problem, SettingsSyncProblem.passwordChanged);
    expect(hub.revision, revision);
    await tablet.sync.join("another password", withKeys: true);
    await tablet.restart();
    expect(await tablet.prefs.getInt("crossfadeSeconds"), 9);
  });

  test("removed from the hub, it stops everywhere and settings stay", () async {
    await phone.prefs.setInt("crossfadeSeconds", 9);
    await together();
    await phone.sync.removeFromHub();
    expect(phone.sync.enabled, isFalse);
    expect(Directory("${phone.folder.path}/settings-sync").existsSync(), isFalse);
    await tablet.use();
    await tablet.sync.sync(force: true);
    expect(tablet.sync.problem, SettingsSyncProblem.removed);
    await tablet.restart();
    expect(await tablet.prefs.getInt("crossfadeSeconds"), 9);
  });

  test("another account on the device isn't synced", () async {
    await together();
    phone.account = "other";
    phone.user = _user()..id = "other";
    await phone.prefs.setInt("crossfadeSeconds", 9);
    hub.requests.clear();
    await phone.sync.sync(force: true);
    expect(hub.requests, isEmpty);
    expect(phone.sync.enabled, isFalse);
    expect(await phone.restart(), null);
  });

  test("a recording that's too large doesn't hold up the rest", () async {
    await together();
    hub.largestFile = 100;
    phone.write(_jingle, "x" * 200);
    phone.write("dj-news-chime.wav", "chime");
    await phone.prefs.setInt("crossfadeSeconds", 9);
    await phone.sync.sync(force: true);
    expect(phone.sync.leftOut, 1);
    await bring(phone, tablet);
    expect(await tablet.prefs.getInt("crossfadeSeconds"), 9);
    expect(tablet.file("dj-news-chime.wav").readAsStringSync(), "chime");
    expect(tablet.file(_jingle).existsSync(), isFalse);
  });

  test("a recording that couldn't be fetched yet comes later, the rest doesn't wait", () async {
    await together();
    phone.write(_jingle, "jingle");
    await phone.prefs.setInt("crossfadeSeconds", 9);
    await phone.sync.sync(force: true);
    await tablet.use();
    await tablet.sync.sync(force: true);
    Directory("${tablet.folder.path}/settings-sync/files").deleteSync(recursive: true);
    await tablet.restart();
    expect(await tablet.prefs.getInt("crossfadeSeconds"), 9);
    expect(tablet.file(_jingle).existsSync(), isFalse);
    await tablet.sync.sync(force: true);
    await tablet.restart();
    expect(tablet.file(_jingle).readAsStringSync(), "jingle");
  });

  test("a lost connection loses nothing", () async {
    await together();
    await phone.prefs.setInt("crossfadeSeconds", 9);
    hub.down = true;
    await phone.sync.sync();
    await expectLater(phone.sync.sync(force: true), throwsA(isA<SocketException>()));
    hub.down = false;
    await bring(phone, tablet);
    expect(await tablet.prefs.getInt("crossfadeSeconds"), 9);
  });

  test("a setting that's new in an update doesn't undo another device's choice", () async {
    await together();
    await phone.change((settings) => settings.amoledTheme = !settings.amoledTheme);
    final chosen = FinampSettingsHelper.finampSettings.amoledTheme;
    await phone.sync.sync(force: true);
    // As if the tablet's older version hadn't known it.
    await tablet.use();
    final state = tablet.file("settings-sync/state.json");
    final json = jsonDecode(state.readAsStringSync()) as Map<String, dynamic>;
    (json["agreed"] as Map).remove("s/148");
    (json["settings"] as Map).remove("s/148");
    state.writeAsStringSync(jsonEncode(json));
    await tablet.restart();
    _later();
    await tablet.sync.sync(force: true);
    await tablet.restart();
    expect(FinampSettingsHelper.finampSettings.amoledTheme, chosen);
  });

  test("a change never counts as older than the one it replaces", () {
    final plan = SettingsSyncMerge.plan(
      local: {"p/a": 2},
      hub: {"p/a": const SyncedSetting(1, changed: 5000, device: "tablet")},
      agreed: {"p/a": (hub: SettingsSyncMerge.digest(1), here: SettingsSyncMerge.digest(1))},
      edits: {"p/a": (value: SettingsSyncMerge.digest(2), noticed: 1000)},
      synced: (_) => true,
      device: "phone",
      clock: 0,
    );
    expect((plan.settings["p/a"]!.value, plan.settings["p/a"]!.changed), (2, 5001));
  });

  test("every field of the main settings survives being taken apart", () async {
    final fields = SettingsFields.of(phone.settings);
    expect(fields.length, greaterThan(140));
    final again = SettingsFields.of(SettingsFields.replace(tablet.settings, fields));
    expect(again, fields);
    for (final field in SettingsSyncService.ownFields) {
      expect(fields, contains(field));
    }
  });

  test("what the app writes by itself, and headphones, don't count as changes", () async {
    await together();
    await phone.prefs.setString("djVoiceChoices_opening", "[1]");
    await phone.prefs.setString("djVoiceLastIntro", "x");
    await phone.prefs.setString("genreMixes", "[]");
    await phone.prefs.setBool("genreEqEnabled", true);
    await phone.change(
      (settings) => settings
        ..volumeNormalizationActive = !settings.volumeNormalizationActive
        ..normalizationLevel = settings.normalizationLevel + 1,
    );
    final revision = hub.revision;
    await phone.sync.sync(force: true);
    expect(hub.revision, revision);
  });

  test("another account's settings on the same device stay out of it", () async {
    final other = "b" * 64;
    await phone.prefs.setString("listeningChoices.$_account", "mine");
    await phone.prefs.setString("listeningChoices.$other", "theirs");
    phone.write("dj-jingles/$other/12345678-1234-1234-1234-123456789abc.wav", "theirs");
    await phone.sync.start(_password, withKeys: true);
    expect(hub.files, isEmpty);
    await tablet.use();
    await tablet.prefs.setString("listeningChoices.${"c" * 64}", "someone's");
    await tablet.sync.join(_password, withKeys: true);
    await tablet.restart();
    expect(await tablet.prefs.getString("listeningChoices.$_account"), "mine");
    expect(await tablet.prefs.getString("listeningChoices.$other"), null);
    expect(await tablet.prefs.getString("listeningChoices.${"c" * 64}"), "someone's");
  });

  test("DJ voices sync, how loud the DJ is doesn't", () async {
    final stations = "djVoiceStations.$_account";
    await tablet.use();
    await tablet.prefs.setString(stations, '{"rock":{"every":1,"volume":0.2}}');
    await phone.use();
    await phone.prefs.setString(stations, '{"rock":{"every":3,"volume":0.9},"jazz":{"every":2,"volume":0.8}}');
    await together();
    await tablet.use();
    expect(jsonDecode((await tablet.prefs.getString(stations))!), {
      "rock": {"every": 3, "volume": 0.2},
      "jazz": {"every": 2},
    });
    await phone.use();
    await phone.prefs.setString(stations, '{"rock":{"every":3,"volume":0.1},"jazz":{"every":2,"volume":0.8}}');
    final revision = hub.revision;
    await phone.sync.sync(force: true);
    expect(hub.revision, revision);
  });

  test("keys left out for a while don't come back over newer ones", () async {
    await phone.prefs.setString("aiApiKey_gemini", "old");
    await phone.prefs.setString("scrobbleLastFmSession", "session");
    await together();
    await tablet.use();
    await tablet.sync.setWithKeys(false);
    await tablet.sync.sync(force: true);
    await phone.use();
    await phone.prefs.setString("aiApiKey_gemini", "new");
    await phone.prefs.remove("scrobbleLastFmSession");
    await bring(phone, tablet);
    expect(await tablet.prefs.getString("aiApiKey_gemini"), "old");
    _later();
    await tablet.sync.setWithKeys(true);
    await tablet.sync.sync(force: true);
    await tablet.restart();
    expect(await tablet.prefs.getString("aiApiKey_gemini"), "new");
    expect(await tablet.prefs.getString("scrobbleLastFmSession"), null);
    await bring(tablet, phone);
    expect(await phone.prefs.getString("aiApiKey_gemini"), "new");
    expect(await phone.prefs.getString("scrobbleLastFmSession"), null);
  });

  test("keys changed here while left out don't win from newer ones, also when switched on before a sync", () async {
    await phone.prefs.setString("aiApiKey_gemini", "old");
    await together();
    await tablet.use();
    await tablet.sync.setWithKeys(false);
    await tablet.sync.sync(force: true);
    await tablet.prefs.setString("aiApiKey_gemini", "tablet's");
    await phone.use();
    await phone.prefs.setString("aiApiKey_gemini", "new");
    await phone.sync.sync(force: true);
    _later();
    await tablet.use();
    await tablet.sync.setWithKeys(true);
    await tablet.sync.sync(force: true);
    await tablet.restart();
    expect(await tablet.prefs.getString("aiApiKey_gemini"), "new");
  });

  test("a smart playlist made right after the file was damaged doesn't replace the others", () async {
    phone.write("smart_playlists.json", '[{"id":"1","name":"Rock"}]');
    await together();
    await tablet.use();
    tablet.write("smart_playlists.json", '[{"id":"1","na');
    await tablet.sync.sync();
    tablet.write("smart_playlists.json", '[{"id":"2","name":"Jazz"}]');
    await bring(tablet, phone);
    expect((jsonDecode(phone.file("smart_playlists.json").readAsStringSync()) as List).length, 2);
  });

  test("a setting the hub doesn't know yet ends up the same after joining", () async {
    await phone.sync.start(_password, withKeys: true);
    // As if from before an update of the app added it.
    final vault = await SettingsVault.unlock(hub.payload!, _password);
    final contents = (await vault.open(hub.payload!))! as Map<String, dynamic>;
    (contents["settings"] as Map).remove("s/148");
    hub.payload = await vault.seal(contents);
    final state = phone.file("settings-sync/state.json");
    final json = jsonDecode(state.readAsStringSync()) as Map<String, dynamic>;
    (json["agreed"] as Map).remove("s/148");
    (json["settings"] as Map).remove("s/148");
    state.writeAsStringSync(jsonEncode(json));
    await phone.restart();
    await tablet.use();
    await tablet.change((settings) => settings.amoledTheme = true);
    await tablet.sync.join(_password, withKeys: true);
    await tablet.restart();
    await bring(tablet, phone);
    expect(FinampSettingsHelper.finampSettings.amoledTheme, isTrue);
  });

  test("a damaged smart playlists file doesn't remove them everywhere, but gets them back", () async {
    phone.write("smart_playlists.json", '[{"id":"1","name":"Rock"}]');
    await together();
    await tablet.use();
    tablet.file("smart_playlists.json").renameSync("${tablet.folder.path}/smart_playlists.json.unreadable");
    await tablet.sync.sync(force: true);
    await tablet.restart();
    for (final device in [phone, tablet]) {
      await device.use();
      await device.sync.sync(force: true);
      await device.restart();
      expect(jsonDecode(device.file("smart_playlists.json").readAsStringSync()), [
        {"id": "1", "name": "Rock"},
      ]);
    }
  });

  test("the same recording under two names comes through", () async {
    phone.write(_jingle, "jingle");
    await together();
    final second = "$_jingles/22345678-1234-1234-1234-123456789abc.wav";
    phone.write(second, "jingle");
    await bring(phone, tablet);
    expect(tablet.file(second).readAsStringSync(), "jingle");
    // Renamed.
    await phone.use();
    phone.file(second).deleteSync();
    phone.file(_jingle).deleteSync();
    phone.write("$_jingles/32345678-1234-1234-1234-123456789abc.wav", "jingle");
    await bring(phone, tablet);
    expect(tablet.file(_jingle).existsSync(), isFalse);
    expect(tablet.file("$_jingles/32345678-1234-1234-1234-123456789abc.wav").readAsStringSync(), "jingle");
  });

  test("a hub restored from an old backup gets back what it lost", () async {
    await together();
    await phone.prefs.setInt("crossfadeSeconds", 5);
    await phone.sync.sync(force: true);
    final (id, revision, payload) = (hub.id, hub.revision, hub.payload);
    _later();
    await phone.prefs.setInt("crossfadeSeconds", 9);
    await bring(phone, tablet);
    hub
      ..id = id
      ..revision = revision
      ..payload = payload;
    _later();
    await phone.use();
    await phone.prefs.setBool("genreFitEnabled", true);
    for (final device in [phone, tablet, phone]) {
      await device.use();
      await device.sync.sync(force: true);
      await device.restart();
      expect(await device.prefs.getInt("crossfadeSeconds"), 9);
      expect(await device.prefs.getBool("genreFitEnabled"), true);
    }
  });

  test("a hub restored from an old backup also gets recordings that weren't taken over yet", () async {
    await together();
    final (id, revision, payload) = (hub.id, hub.revision, hub.payload);
    _later();
    phone.write(_jingle, "jingle");
    await phone.sync.sync(force: true);
    await tablet.use();
    await tablet.sync.sync(force: true);
    hub
      ..id = id
      ..revision = revision
      ..payload = payload
      ..files.clear();
    // Without room for it, the settings still go.
    hub.largestFile = 1;
    await tablet.prefs.setInt("crossfadeSeconds", 9);
    final before = hub.revision;
    await tablet.sync.sync(force: true);
    expect((hub.revision > before, hub.files.length), (true, 0));
    hub.largestFile = 1000;
    await tablet.prefs.setInt("crossfadeSeconds", 8);
    await tablet.sync.sync(force: true);
    expect(hub.files, hasLength(1));
  });

  test("many recordings that don't fit don't keep the sync from starting", () async {
    hub.largestFile = 100;
    for (var i = 10; i < 25; i++) {
      phone.write("$_jingles/$i${"345678-1234-1234-1234-123456789abc"}.wav", "$i" * 100);
    }
    await phone.sync.start(_password, withKeys: true);
    expect((phone.sync.enabled, phone.sync.leftOut), (true, 15));
  });

  test("at the most recordings, one can still be replaced", () async {
    for (var i = 100; i < 400; i++) {
      phone.write("$_jingles/${i}45678-1234-1234-1234-123456789abc.wav", "$i");
    }
    await phone.sync.start(_password, withKeys: true);
    expect((phone.sync.leftOut, hub.files.length), (0, 300));
    phone.file("$_jingles/10045678-1234-1234-1234-123456789abc.wav").deleteSync();
    phone.write("$_jingles/40045678-1234-1234-1234-123456789abc.wav", "new");
    await phone.sync.sync(force: true);
    expect((phone.sync.leftOut, hub.files.length), (0, 301));
    // Back again, which is one too many though the hub still has it.
    phone.write("$_jingles/10045678-1234-1234-1234-123456789abc.wav", "100");
    await phone.prefs.setInt("crossfadeSeconds", 9);
    await phone.sync.sync(force: true);
    expect((phone.sync.leftOut, phone.sync.problem), (1, null));
  });

  group("a start that ended while making changes", () {
    /// Restarts the tablet, and has it as if that ended before the sync could note how it went.
    Future<void> endedWhileApplying({required bool made}) async {
      final file = tablet.file("settings-sync/state.json");
      final before = await tablet.prefs.getAll();
      final digest = SettingsSyncMerge.digest;
      Object? encoded(Object? value) => value == null ? null : SettingsBackupService.preferenceToJson(value);
      final state = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      await tablet.restart();
      final after = await tablet.prefs.getAll();
      state["applying"] = {
        for (final key in {...before.keys, ...after.keys})
          if (before[key] != after[key]) "p/$key": [digest(encoded(after[key])), digest(encoded(before[key]))],
      };
      expect(state["applying"], isNotEmpty);
      file.writeAsStringSync(jsonEncode(state));
      if (!made) {
        await tablet.preferences.clear(
          const ClearPreferencesParameters(filter: PreferencesFilters()),
          const SharedPreferencesOptions(),
        );
        for (final MapEntry(:key, :value) in before.entries) {
          value is bool ? await tablet.prefs.setBool(key, value) : await tablet.prefs.setInt(key, value! as int);
        }
      }
      expect(await tablet.restart(), null);
    }

    Future<void> changeArrives() async {
      await together();
      await phone.prefs.setInt("crossfadeSeconds", 9);
      await phone.sync.sync(force: true);
      await tablet.use();
      await tablet.sync.sync(force: true);
    }

    test("after they were made: they aren't this device's own", () async {
      await changeArrives();
      await endedWhileApplying(made: true);
      await phone.use();
      _later();
      await phone.prefs.setInt("crossfadeSeconds", 4);
      await phone.sync.sync(force: true);
      _later();
      await tablet.use();
      await tablet.sync.sync(force: true);
      await tablet.restart();
      expect(await tablet.prefs.getInt("crossfadeSeconds"), 4);
    });

    test("before: this one goes without, the next one makes them", () async {
      await changeArrives();
      await endedWhileApplying(made: false);
      expect(await tablet.prefs.getInt("crossfadeSeconds"), null);
      await tablet.restart();
      expect(await tablet.prefs.getInt("crossfadeSeconds"), 9);
    });

    for (final onlyRemoved in [false, true]) {
      group("of joining${onlyRemoved ? ", which only removed something" : ""}", () {
        setUp(() async {
          if (!onlyRemoved) await phone.prefs.setInt("crossfadeSeconds", 7);
          await phone.sync.start(_password, withKeys: true);
          await tablet.use();
          await tablet.prefs.setInt("crossfadeSeconds", 3);
          await tablet.sync.join(_password, withKeys: true);
        });

        test("after they were made: it has joined, and can still be undone", () async {
          await endedWhileApplying(made: true);
          expect(tablet.sync.joining, isFalse);
          _later();
          await tablet.prefs.setInt("crossfadeSeconds", 5);
          await tablet.restart();
          expect(await tablet.prefs.getInt("crossfadeSeconds"), 5);
          await tablet.backup.prepareUndo();
          await tablet.restart();
          expect(await tablet.prefs.getInt("crossfadeSeconds"), 3);
        });

        test("before: it joins at the next start", () async {
          await endedWhileApplying(made: false);
          expect((tablet.sync.joining, await tablet.prefs.getInt("crossfadeSeconds")), (true, 3));
          expect((await tablet.restart())!.result, SettingsRestoreResult.imported);
          expect(await tablet.prefs.getInt("crossfadeSeconds"), onlyRemoved ? null : 7);
        });
      });
    }

    test("before they began: they're not an import", () async {
      await together();
      await phone.prefs.setInt("crossfadeSeconds", 9);
      await phone.sync.sync(force: true);
      await tablet.use();
      tablet.write("settings-restore/changes.zip", "half");
      expect(await tablet.backup.applyPrepared(), null);
      expect(tablet.file("settings-restore/changes.zip").existsSync(), isFalse);
    });
  });

  test("going back to an older version of the app stops the sync", () async {
    await together();
    phone.build = 319;
    await phone.prefs.setInt("crossfadeSeconds", 9);
    hub.requests.clear();
    await phone.sync.sync(force: true);
    expect(phone.sync.problem, SettingsSyncProblem.newerVersion);
    expect(hub.requests, isEmpty);
  });

  test("offline, asking to sync says why it can't", () async {
    await together();
    FinampSettingsHelper.finampSettings.isOffline = true;
    await expectLater(phone.sync.sync(force: true), throwsA(isA<ServerHubException>()));
    await phone.sync.sync();
  });

  test("changes that arrive are told once", () async {
    await together();
    var told = 0;
    tablet.sync.onWaiting = () => told++;
    for (final seconds in [9, 8]) {
      await phone.use();
      await phone.prefs.setInt("crossfadeSeconds", seconds);
      await phone.sync.sync(force: true);
      _later();
      await tablet.use();
      await tablet.sync.sync(force: true);
    }
    expect(told, 1);
  });

  test("only names the app writes itself are taken as files", () {
    bool synced(String key) => SettingsSyncService.isSynced(key, withKeys: true, account: _account);
    expect(synced("f/$_jingle"), isTrue);
    for (final key in ["f/dj-jingles/../../x.wav", "f/../x", "f/skips.json", "f/listening_log.jsonl", "x/y", "s/no"]) {
      expect(synced(key), isFalse, reason: key);
    }
  });
}
