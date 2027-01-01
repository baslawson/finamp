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
import 'package:finamp/services/listening_log_service.dart';
import 'package:finamp/services/played_recently.dart';
import 'package:finamp/services/server_hub_service.dart';
import 'package:finamp/services/settings_backup_service.dart';
import 'package:finamp/services/settings_sync_service.dart';
import 'package:finamp/services/skip_service.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

const syncPassword = "correct horse";
final syncAccount = sha256.convert(utf8.encode("server:me")).toString();

/// As analyzer/hub_vault.py does it.
class PretendHub {
  String? id;
  int revision = 0;
  Uint8List? payload;
  final files = <String, Uint8List>{};

  /// Without the names of files, also those that failed.
  final requests = <String>[];
  bool down = false;

  /// How long it takes to answer.
  Duration? delay;
  int largestFile = 1 << 30;

  /// Requests that start with this fail.
  String? broken;

  /// Runs once, just before the next save: another device being first.
  Future<void> Function()? beforeSave;

  /// How far its clock is ahead.
  Duration clock = Duration.zero;
  late DateTime Function() now;

  int count(String request) => requests.where((made) => made == request).length;

  Future<dynamic> request(String method, String path, {Object? body}) async {
    if (down) throw const SocketException("No route to host");
    if (delay != null) await Future<void>.delayed(delay!);
    final parts = path.split("/");
    requests.add("$method ${parts.take(4).join("/")}");
    if (broken != null && "$method $path".startsWith(broken!)) throw const ServerHubException("Broken", 500);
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
        if ((json["files"]! as List).length > 300) throw const ServerHubException("Too many", 413);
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

class PretendDevice {
  PretendDevice(this.name, this.folder, this.hub);
  final String name;
  final Directory folder;
  final PretendHub hub;
  final preferences = InMemorySharedPreferencesAsync.empty();
  late FinampSettings settings = _settings(name);
  int build = 320;
  String account = syncAccount;
  FinampUser user = pretendUser();

  /// Called whenever a sync has read the smart playlists.
  void Function()? playlistsRead;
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
    connectAtStart: (user) async => hub.request,
    account: () => account,
    storedUser: () {
      playlistsRead?.call();
      return user;
    },
    appBuild: () async => build,
    now: () => syncTime,
  );

  SharedPreferencesAsync get prefs => SharedPreferencesAsync();
  File file(String path) => File("${folder.path}/$path");
  void write(String path, String contents) => file(path)
    ..createSync(recursive: true)
    ..writeAsStringSync(contents);

  /// This is the device in hand. The others keep what they had.
  Future<void> use() async {
    inHand?.settings = FinampSettingsHelper.finampSettings;
    inHand = this;
    _startApp();
    SharedPreferencesAsyncPlatform.instance = preferences;
    await Hive.box<FinampSettings>("FinampSettings").put("FinampSettings", settings);
  }

  void _startApp() {
    SkipService.reset();
    PlayedRecently.reset();
    PlayedRecently.scope = () => account;
    SkipService.account = () => account;
    ListeningLogService.account = () => account;
    PlayedRecently.now = () => syncTime;
  }

  /// The app starts again, asking the hub first [online].
  Future<({SettingsRestoreResult result, bool joining})?> restart({bool online = false}) async {
    sync = _service();
    _startApp();
    final restored = await backup.applyPrepared();
    if (online) await sync.fetchAtStart(wait: const Duration(milliseconds: 500));
    return sync.applyWaiting(restored: restored);
  }

  Future<void> change(void Function(FinampSettings settings) edit) async {
    final settings = FinampSettingsHelper.finampSettings;
    edit(settings);
    await Hive.box<FinampSettings>("FinampSettings").put("FinampSettings", settings);
  }
}

PretendDevice? inHand;
DateTime syncTime = DateTime(2026, 12, 31, 12);
void syncLater([Duration time = const Duration(minutes: 1)]) => syncTime = syncTime.add(time);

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

FinampUser pretendUser() => FinampUser(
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

/// Each device has its own files, and only the one in hand is in use.
class _Paths extends PathProviderPlatform {
  @override
  Future<String?> getApplicationSupportPath() async => inHand!.folder.path;
}

/// Gets the app's storage ready for [PretendDevice]s, in [root].
Future<void> openPretendStorage(Directory root) async {
  Hive.init("${root.path}/hive");
  Hive.registerAdapters();
  Hive.registerAdapter(ThemeModeAdapter());
  Hive.registerAdapter(LocaleAdapter());
  await Hive.openBox<FinampSettings>("FinampSettings");
  PathProviderPlatform.instance = _Paths();
}
