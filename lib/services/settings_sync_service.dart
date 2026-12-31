import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/radio_preferences.dart';
import 'package:finamp/services/safe_file.dart';
import 'package:finamp/services/server_hub_service.dart';
import 'package:finamp/services/settings_backup_service.dart';
import 'package:finamp/services/settings_fields.dart';
import 'package:finamp/services/settings_sync_merge.dart';
import 'package:finamp/services/settings_vault.dart';
import 'package:finamp/services/sync_upload_cache.dart';
import 'package:flutter/foundation.dart';
import 'package:get_it/get_it.dart';
import 'package:isar/isar.dart';
import 'package:logging/logging.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as path_helper;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

/// Why the settings aren't being synced, when that needs the user.
enum SettingsSyncProblem {
  /// They were encrypted anew on another device, with another password.
  passwordChanged,

  /// They're no longer on the hub.
  removed,

  /// Another device has a newer version of the app, whose settings this one may not understand.
  newerVersion,

  /// The hub has no room for them.
  tooLarge,
}

class SettingsSyncException implements Exception {
  const SettingsSyncException(this.problem);
  final SettingsSyncProblem problem;

  @override
  String toString() => "SettingsSyncException(${problem.name})";
}

/// A request to the server hub, answering with its JSON. Bytes in [body] are sent as they are.
typedef SettingsSyncHub = Future<dynamic> Function(String method, String path, {Object? body});

/// Keeps the settings the same on the user's devices, through the server hub, which only has them encrypted.
///
/// Changes here are sent while the app runs. Those from other devices are only fetched then: [applyWaiting] makes them
/// as the app next starts, before anything has read a setting, as services keep theirs in memory and would write the old
/// ones back.
class SettingsSyncService extends ChangeNotifier {
  SettingsSyncService({
    SettingsBackupService? backup,
    Future<Directory> Function()? supportDirectory,
    Future<SettingsSyncHub?> Function()? connect,
    String Function()? account,
    FinampUser? Function()? storedUser,
    Future<int> Function()? appBuild,
    DateTime Function()? now,
  }) : _backup = backup ?? SettingsBackupService.instance,
       _supportDirectory = supportDirectory ?? getApplicationSupportDirectory,
       _connect = connect ?? _connectToHub,
       _account = account ?? (() => RadioPreferencesStore.scope),
       _storedUser = storedUser ?? (() => GetIt.instance<Isar>().finampUsers.getSync(0)),
       _appBuild = appBuild ?? _installedBuild,
       _now = now ?? DateTime.now;

  static final instance = SettingsSyncService();
  static final _logger = Logger("SettingsSync");

  final SettingsBackupService _backup;
  final Future<Directory> Function() _supportDirectory;
  final Future<SettingsSyncHub?> Function() _connect;
  final String Function() _account;
  final FinampUser? Function() _storedUser;
  final Future<int> Function() _appBuild;
  final DateTime Function() _now;

  // ---- What's synced ----

  /// Preferences that stay on each device, besides those that aren't settings at all
  /// ([SettingsBackupService.leftOutPreferences]).
  @visibleForTesting
  static const ownPreferences = {
    // How to reach the hub: from here another address may be needed, and a wrong one would end the sync.
    "analyzerUrl",
    "analyzerToken",
    // Headphones, speakers and the car.
    "headphoneEqCorrection",
    "headphoneTone",
    "deviceSoundBaseline",
    "deviceSoundEnabled",
    "deviceSoundProfiles",
    "carModeAutoOpen",
    "carModeDevice",
    // Volume.
    "djVoiceVolume",
    "sleepSoundVolume",
    // The alarm, which is set in this phone's own clock.
    "alarmAiPrompt",
    "alarmFadeMinutes",
    "alarmPlaylistId",
    "alarmPlaylistName",
    "alarmSource",
    // Downloads, and what takes up room.
    "smartDownloadsSources",
    "smartDownloadsLimitGigabytes",
    "queueReserveCount",
    "queueReserveDj",
    "queueReserveEnabled",
    "queueReserveWifi",
    "saveCoversOnPhone",
    // Changed by a sound profile when its headphones or speaker connect.
    "genreEqEnabled",
    // What happened here, rather than what was chosen.
    "djNewsLast",
    "djNewsLocalNext",
    "djNewsSpoken",
    "djVoiceQuietUntil",
    "djVoiceRecentCoHostLines",
    "djVoiceRecentLines",
    "djVoiceLastIntro",
    "genreMixes",
    "librarySearchHistory",
    "plusQuickActionsOffered",
    "updateCheckDismissedTag",
  };

  /// The same, for those with a server or account in their name.
  @visibleForTesting
  static const ownPreferencePrefixes = [
    // The hub syncs radio stations and preferences by itself.
    "hub.",
    "radio.preferences.",
    "radio.stations.",
    "playedRecentlyPlays_",
    // Which lines the DJ said lately.
    "djVoiceChoices_",
    // Ratings this device replaced on the server, to put back.
    "genreEditorKeptRatings ",
  ];

  /// Logins and keys, which the user can leave out.
  static final _keys = RegExp(r"^(aiApiKey_.*|concertsApiKey|scrobble(LastFm|ListenBrainz).*)$");

  /// Fields of the main settings that stay on each device, by the numbers they're stored with.
  @visibleForTesting
  static const ownFields = {
    0, // isOffline
    3, // downloadLocations
    15, // downloadLocationsMap
    27, // loopMode
    29, // volumeNormalizationActive, changed by a sound profile like the next one and the last
    33, // volumeNormalizationMode
    34, // hasCompletedDownloadsServiceMigration
    35, // requireWifiForDownloads
    36, // onlyShowFullyDownloaded
    37, // showDownloadsWithUnknownLibrary
    38, // maxConcurrentDownloads
    39, // downloadWorkers
    40, // resyncOnStartup
    41, // preferQuickSyncs
    42, // hasCompletedIsarUserMigration
    43, // downloadTranscodingCodec
    44, // shouldTranscodeDownloads
    45, // downloadTranscodeBitrate
    46, // shouldRedownloadTranscodes
    56, // playbackSpeed
    58, // defaultDownloadLocation
    62, // splitScreenPlayerWidth
    63, // trackOfflineFavorites
    74, // hasDownloadedPlaylistInfo
    80, // downloadSizeWarningCutoff
    85, // lastUsedDownloadLocationId
    88, // autoOffline
    89, // autoOfflineListenerActive
    93, // currentVolume
    100, // screenSize
    116, // sleepTimer
    118, // playbackPitch
    121, // hasCompletedDownloadsFileOwnerMigration
    131, // lastUsedPlaybackActionRowPage
    135, // hasCompletedThemeModeLocaleMigration
    136, // systemAccentColor
    139, // lastUsedPlaybackActionRowPageForQueueMenu
    140, // radioEnabled
    143, // forceAudioOffloadingOnAndroid
    144, // multichannelHandlingSetting
    149, // useAndroidGainEffect
    151, // clientCertificate
    152, // deviceId
    158, // verboseLogging
    162, // normalizationLevel
  };

  static final _files = RegExp(r"^(dj-news-chime\.wav|dj-jingles/.*|dj-station-ids/.*)$");
  static const _smartPlaylists = "smart_playlists.json";

  /// Which account something belongs to, in the names of preferences that are kept for each.
  static final _accounts = RegExp(r"(?<![0-9a-f])[0-9a-f]{64}(?![0-9a-f])");

  /// Whether [account] syncs the setting called [key]. Another account's on the same device never are.
  @visibleForTesting
  static bool isSynced(String key, {required bool withKeys, required String account}) {
    final name = key.substring(2);
    return switch (key.substring(0, 2)) {
      "p/" =>
        !SettingsBackupService.leftOut(name) &&
            !ownPreferences.contains(name) &&
            !ownPreferencePrefixes.any(name.startsWith) &&
            _accounts.allMatches(name).every((match) => match.group(0) == account) &&
            (withKeys || !_keys.hasMatch(name)),
      "s/" => !ownFields.contains(int.tryParse(name) ?? 0),
      // Only names the app itself writes, so nothing can land outside the support directory.
      "f/" =>
        _files.hasMatch(name) &&
            SettingsBackupService.savedFiles.any((saved) => saved.hasMatch(name)) &&
            // As DjJingleStore names them.
            (!name.startsWith("dj-jingles/") || name.startsWith("dj-jingles/${sha256.convert(utf8.encode(account))}/")),
      "l/" => true,
      _ => false,
    };
  }

  bool _isSynced(_State state, String key) =>
      isSynced(key, withKeys: state.withKeys, account: state.account) && !_tooLarge.contains(key);

  /// What was made or entered by the user, so joining never takes it away.
  static bool _made(String key) =>
      key.startsWith("f/") || key.startsWith("l/") || (key.startsWith("p/") && _keys.hasMatch(key.substring(2)));

  // ---- This device's share ----

  _State? _state;
  bool _loaded = false;

  /// Files the hub has no room for. Tried again after a restart.
  final _tooLarge = <String>{};
  static const _largestFile = 20 * 1024 * 1024;
  static const _mostFiles = 300;

  /// The revision on the hub that needs a newer version of the app, so it isn't fetched time and again.
  int? _tooNew;

  final _retries = SyncRetrySchedule();
  Future<void> _turn = Future.value();
  bool _syncing = false;
  int _waiting = 0;
  SettingsSyncProblem? _problem;

  /// Whether the settings of the account in use are synced here.
  bool get enabled => _state != null && _state!.account == _account();
  SettingsSyncProblem? get problem => enabled ? _problem : null;
  bool get withKeys => _state?.withKeys ?? true;

  /// How many changes from other devices are made when the app next starts.
  int get waiting => enabled ? _waiting : 0;

  /// Whether the settings here are to be replaced with the synced ones when the app next starts.
  bool get joining => enabled && _state!.joining;
  DateTime? get lastSync => enabled ? _state!.lastSync : null;

  /// Recordings that aren't synced as they're too large.
  int get leftOut => enabled ? _tooLarge.length : 0;

  Future<Directory> get _folder async => Directory(path_helper.join((await _supportDirectory()).path, "settings-sync"));
  Future<File> get _stateFile async => File(path_helper.join((await _folder).path, "state.json"));
  Future<File> _fetched(String name) async => File(path_helper.join((await _folder).path, "files", name));

  Future<void> load() async {
    if (_loaded) return;
    _state = await SafeFile.readJson(await _stateFile, (json) => _State.fromJson(json as Map<String, dynamic>));
    _loaded = true;
    notifyListeners();
  }

  Future<void> _save(_State state) async {
    // Only having synced again isn't worth writing it all every half minute.
    final text = jsonEncode(state.toJson());
    final contents = jsonEncode(state.toJson()..remove("lastSync"));
    if (contents == state.saved) return;
    await (await _folder).create(recursive: true);
    await SafeFile.write(await _stateFile, text);
    state.saved = contents;
  }

  /// Everything on this device that can be synced, by key.
  Future<Map<String, Object>> _gather(_State state) async {
    final List<Map<String, dynamic>> playlists;
    try {
      playlists = await _smartPlaylistRules();
    } on FormatException {
      // Damaged. The app will put it aside and start a new one, which isn't the user removing them.
      _forgetPlaylists(state);
      if (identical(state, _state)) await _save(state);
      rethrow;
    }
    final settings = <String, Object>{
      for (final MapEntry(:key, :value) in (await SharedPreferencesAsync().getAll()).entries)
        if (SettingsBackupService.typeOf(value) != null)
          "p/$key": SettingsBackupService.preferenceToJson(_hasVolumes(key) ? withoutVolumes(value!) : value!),
      for (final MapEntry(:key, :value) in SettingsFields.of(FinampSettingsHelper.finampSettings).entries)
        "s/$key": base64Encode(value),
      for (final rules in playlists) "l/${rules["id"]}": rules..remove("lastSync"),
    }..removeWhere((key, _) => !_isSynced(state, key));
    if (!await (await _localFile(_smartPlaylists)).exists()) {
      // The app never deletes it, so it was put aside as it couldn't be read.
      _forgetPlaylists(state);
    }
    SettingsSyncMerge.takeNew(local: settings, agreed: state.agreed, synced: (key) => _isSynced(state, key));
    final sizes = <String, _FileName>{};
    for (final MapEntry(:key, value: file) in (await _backup.localFiles()).entries) {
      if (!_isSynced(state, "f/$key")) continue;
      final stat = await file.stat();
      if (stat.size > _largestFile) {
        _tooLarge.add("f/$key");
        continue;
      }
      final modified = stat.modified.millisecondsSinceEpoch;
      var known = state.files[key];
      if (known == null || known.size != stat.size || known.modified != modified) {
        final name = state.vault.fileName(await file.readAsBytes());
        known = (name: name, size: stat.size, modified: modified);
      }
      sizes[key] = known;
      settings["f/$key"] = {"name": known.name, "size": known.size};
    }
    state.files = sizes;
    return settings;
  }

  /// Has the smart playlists come back from the hub, instead of going everywhere else too.
  static void _forgetPlaylists(_State state) => state.agreed.removeWhere((key, _) => key.startsWith("l/"));

  /// DJ voices are kept with how loud the DJ is, which is for each device by itself.
  static bool _hasVolumes(String preference) =>
      preference == "djVoiceProfile" || preference == "djListeningPresets" || preference.startsWith("djVoiceStations.");

  @visibleForTesting
  static Object withoutVolumes(Object value) => _editJson(value, (json) => _withVolumesOf(json, null));

  /// [value] with the volumes in [own].
  @visibleForTesting
  static Object withVolumesOf(Object value, Object? own) =>
      _editJson(value, (json) => _withVolumesOf(json, own is String ? jsonDecode(own) : null));

  static Object _editJson(Object value, Object? Function(Object? json) edit) {
    try {
      return jsonEncode(edit(jsonDecode(value as String)));
    } catch (_) {
      return value;
    }
  }

  static Object? _withVolumesOf(Object? json, Object? own) => json is! Map
      ? json
      : {
          for (final MapEntry(:key, :value) in json.entries)
            if (key != "volume") key: _withVolumesOf(value, own is Map ? own[key] : null),
          if (own is Map && own["volume"] != null) "volume": own["volume"],
        };

  /// As they are in the file, as it may not be saved over when it can't be read.
  Future<List<Map<String, dynamic>>> _smartPlaylistRules() async {
    final file = File(path_helper.join((await _supportDirectory()).path, _smartPlaylists));
    if (!await file.exists()) return [];
    return [
      for (final rules in jsonDecode(await file.readAsString()) as List<dynamic>)
        Map<String, dynamic>.from(rules as Map),
    ];
  }

  // ---- Syncing ----

  /// Sends what changed here and fetches what changed elsewhere. Without [force], failures only make it wait longer.
  Future<void> sync({bool force = false}) async {
    if (_syncing && !force) return;
    return _oneByOne(() async {
      _syncing = true;
      try {
        await load();
        final state = _state;
        if (state == null || !enabled || state.joining) return;
        await _syncState(state, force: force);
      } catch (e) {
        _retries.failed();
        _logger.info("The settings sync didn't go through (${e.runtimeType})");
        if (force) rethrow;
      } finally {
        _syncing = false;
        notifyListeners();
      }
    });
  }

  Future<T> _oneByOne<T>(Future<T> Function() action) {
    final result = _turn.then((_) => action());
    _turn = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> _syncState(_State state, {required bool force}) async {
    if (state.build > await _appBuild()) {
      // Went back to an older version of the app here.
      _problem = SettingsSyncProblem.newerVersion;
      return;
    }
    // Also while offline, so that a change counts from when it was made.
    state.edits = SettingsSyncMerge.edits(
      local: await _gather(state),
      agreed: state.agreed,
      earlier: state.edits,
      synced: (key) => _isSynced(state, key),
      now: _now().millisecondsSinceEpoch,
    );
    await _save(state);
    if (FinampSettingsHelper.finampSettings.isOffline) {
      if (force) throw const ServerHubException("Turn off offline mode to sync.");
      return;
    }
    if (!_retries.ready(state.account, force: force)) return;
    final hub = force ? await _hub() : await _connect();
    if (hub == null) return;
    for (var attempt = 0; attempt < 10; attempt++) {
      final status = Map<String, dynamic>.from(await hub("GET", "/api/vault") as Map);
      if (status["id"] != state.id) {
        _problem = status["id"] == null ? SettingsSyncProblem.removed : SettingsSyncProblem.passwordChanged;
        return;
      }
      if (status["revision"] != state.revision && !await _fetch(state, hub, status["revision"] as int)) return;
      if (await _merge(state, hub, _clock(status))) break;
      // Another device was first, or files didn't fit: again with what's there now.
      if (attempt == 9) throw StateError("The hub's settings kept changing.");
    }
    await _fetchFiles(state, hub);
    state.lastSync = _now();
    await _save(state);
    _retries.succeeded();
  }

  int _clock(Map<String, dynamic> status) => ((status["time"] as num) * 1000).round() - _now().millisecondsSinceEpoch;

  /// Takes in the hub's settings. False when they need a newer version of the app.
  Future<bool> _fetch(_State state, SettingsSyncHub hub, int revision) async {
    if (revision == _tooNew) return false;
    final answer = Map<String, dynamic>.from(await hub("GET", "/api/vault/settings") as Map);
    if (answer["id"] != state.id) throw StateError("The hub's settings were replaced.");
    final contents = await state.vault.open(base64Decode(answer["payload"] as String)) as Map<String, dynamic>;
    if (contents["build"] as int > await _appBuild()) {
      _tooNew = answer["revision"] as int;
      _problem = SettingsSyncProblem.newerVersion;
      return false;
    }
    final settings = _settingsFrom(contents);
    for (final MapEntry(:key, :value) in state.settings.entries) {
      // The hub never goes back in time, so it was restored from a backup: what was synced since goes there again.
      if (value.changed <= (settings[key]?.changed ?? -1)) continue;
      settings[key] = value;
      state.resend = true;
    }
    state
      ..revision = answer["revision"] as int
      ..build = contents["build"] as int
      ..settings = settings;
    return true;
  }

  static Map<String, SyncedSetting> _settingsFrom(Map<String, dynamic> contents) => {
    for (final MapEntry(:key, :value) in (contents["settings"] as Map<String, dynamic>).entries)
      key: SyncedSetting.fromJson(value as Map<String, dynamic>),
  };

  /// Merges with the hub's settings as last fetched and sends the result. False if that has to be done again.
  Future<bool> _merge(_State state, SettingsSyncHub hub, int clock) async {
    final local = await _gather(state);
    bool synced(String key) => _isSynced(state, key);
    if (state.keysAgain) {
      SettingsSyncMerge.takeHubs(
        local: local,
        hub: state.settings,
        agreed: state.agreed,
        these: (key) => key.startsWith("p/") && _keys.hasMatch(key.substring(2)) && synced(key),
      );
    }
    state.edits = SettingsSyncMerge.edits(
      local: local,
      agreed: state.agreed,
      earlier: state.edits,
      synced: synced,
      now: _now().millisecondsSinceEpoch,
    );
    final plan = SettingsSyncMerge.plan(
      local: local,
      hub: state.settings,
      agreed: state.agreed,
      edits: state.edits,
      synced: synced,
      device: state.device,
      clock: clock,
    );
    if ((plan.send || state.resend) && !await _send(state, hub, plan.settings)) return false;
    state
      ..resend = false
      ..keysAgain = false
      ..settings = plan.settings
      ..agreed = plan.agreed
      ..edits = {
        for (final MapEntry(:key, :value) in state.edits.entries)
          if (plan.agreed[key]?.here != value.value && value.value.isNotEmpty) key: value,
      };
    _problem = null;
    await _save(state);
    _countWaiting(state, local);
    return true;
  }

  /// Called when changes from other devices first wait for a restart.
  void Function()? onWaiting;

  void _countWaiting(_State state, Map<String, Object> local) {
    final before = _waiting;
    _waiting = SettingsSyncMerge.waiting(
      local: local,
      hub: state.settings,
      agreed: state.agreed,
      synced: (key) => _isSynced(state, key),
    ).length;
    if (before == 0 && _waiting > 0) onWaiting?.call();
  }

  static Set<String> _fileNames(Map<String, SyncedSetting> settings) => {
    for (final MapEntry(:key, value: setting) in settings.entries)
      if (key.startsWith("f/") && setting.value != null) (setting.value! as Map)["name"] as String,
  };

  /// Saves [settings] on the hub, their files first. False if another device was first or files didn't fit.
  Future<bool> _send(_State state, SettingsSyncHub hub, Map<String, SyncedSetting> settings) async {
    final names = _fileNames(settings);
    final present = names.isEmpty
        ? const <String>{}
        : {...((await hub("GET", "/api/vault/files/${state.id}") as Map)["files"] as List).cast<String>()};
    var used = names.length, fits = true;
    for (final MapEntry(key: path, value: file) in state.files.entries) {
      if (!names.contains(file.name)) continue;
      // One that's new: those that are synced already stay.
      final synced = state.settings["f/$path"]?.value;
      if (used > _mostFiles && (synced == null || (synced as Map)["name"] != file.name)) {
        _tooLarge.add("f/$path");
        used--;
        fits = false;
        continue;
      }
      if (present.contains(file.name)) continue;
      final contents = await (await _localFile(path)).readAsBytes();
      if (state.vault.fileName(contents) != file.name) throw StateError("A file changed while it was sent.");
      try {
        await hub(
          "PUT",
          "/api/vault/files/${state.id}/${file.name}",
          body: await state.vault.sealFile(file.name, contents),
        );
        present.add(file.name);
      } on ServerHubException catch (e) {
        if (e.status != 413) rethrow;
        _tooLarge.add("f/$path");
        used--;
        fits = false;
      }
    }
    if (!fits) return false;
    for (final name in names.difference(present)) {
      // Not taken over yet here, and lost by a hub that was restored from a backup.
      final file = await _fetched(name);
      if (!await file.exists()) continue;
      try {
        await hub(
          "PUT",
          "/api/vault/files/${state.id}/$name",
          body: await state.vault.sealFile(name, await file.readAsBytes()),
        );
        present.add(name);
      } on ServerHubException catch (e) {
        // No room: the settings go all the same, and this device still has it.
        if (e.status != 413) rethrow;
      }
    }
    final payload = await state.vault.seal({"build": await _appBuild(), "settings": settings});
    try {
      final answer = await hub(
        "PUT",
        "/api/vault",
        body: {
          "id": state.id,
          "base": state.revision,
          "files": names.intersection(present).toList(),
          "payload": base64Encode(payload),
        },
      );
      state
        ..revision = (answer as Map)["revision"] as int
        ..build = await _appBuild();
      return true;
    } on ServerHubException catch (e) {
      if (e.status == 409) return false;
      if (e.status == 413) _problem = SettingsSyncProblem.tooLarge;
      rethrow;
    }
  }

  Future<File> _localFile(String path) async =>
      File(path_helper.joinAll([(await _supportDirectory()).path, ...path.split("/")]));

  /// Fetches the files that are to be taken over at the next start, and drops those that no longer are.
  Future<void> _fetchFiles(_State state, SettingsSyncHub hub) async {
    final here = {for (final file in state.files.values) file.name};
    final wanted = {
      for (final MapEntry(:key, value: setting) in state.settings.entries)
        if (key.startsWith("f/") && setting.value != null && _isSynced(state, key))
          (setting.value! as Map)["name"] as String,
    }.difference(here);
    final folder = Directory(path_helper.join((await _folder).path, "files"));
    if (await folder.exists()) {
      await for (final file in folder.list()) {
        if (!wanted.contains(path_helper.basename(file.path))) await file.delete();
      }
    }
    for (final name in wanted) {
      final file = await _fetched(name);
      if (await file.exists()) continue;
      final Uint8List contents;
      try {
        final answer = await hub("GET", "/api/vault/files/${state.id}/$name") as Map;
        contents = await state.vault.openFile(name, base64Decode(answer["payload"] as String));
      } on ServerHubException catch (e) {
        // Replaced since: its successor comes with the next sync.
        if (e.status == 404) continue;
        rethrow;
      }
      await folder.create(recursive: true);
      final part = File("${file.path}.part");
      await part.writeAsBytes(contents, flush: true);
      await part.rename(file.path);
    }
  }

  // ---- Turning it on and off ----

  Future<SettingsSyncHub> _hub() async =>
      await _connect() ?? (throw const ServerHubException("Set up your Finamp+ analyzer in Settings first."));

  /// Whether settings of this account are on the hub already.
  Future<bool> exists() async => (await (await _hub())("GET", "/api/vault") as Map)["id"] != null;

  _State _newState(String id, SettingsVault vault, bool withKeys) =>
      _State(account: _account(), device: const Uuid().v4(), id: id, vault: vault, withKeys: withKeys);

  /// Puts this device's settings on the hub, encrypted with [password], in place of any that are there. Other devices
  /// then need that password.
  Future<void> start(String password, {required bool withKeys}) => _oneByOne(() async {
    final hub = await _hub();
    final random = Random.secure();
    final id = [for (var i = 0; i < 16; i++) random.nextInt(256).toRadixString(16).padLeft(2, "0")].join();
    final state = _newState(id, await SettingsVault.create(password), withKeys);
    _tooLarge.clear();
    for (var attempt = 0; ; attempt++) {
      final status = Map<String, dynamic>.from(await hub("GET", "/api/vault") as Map);
      state.revision = status["revision"] as int;
      final local = await _gather(state);
      final now = _now().millisecondsSinceEpoch + _clock(status);
      final settings = {
        for (final MapEntry(:key, :value) in local.entries)
          key: SyncedSetting(value, changed: now, device: state.device),
      };
      if (await _send(state, hub, settings)) {
        state
          ..settings = settings
          ..agreed = {
            for (final MapEntry(:key, :value) in local.entries)
              key: (hub: SettingsSyncMerge.digest(value), here: SettingsSyncMerge.digest(value)),
          }
          ..lastSync = _now();
        break;
      }
      if (attempt == 9) throw StateError("The hub's settings kept changing.");
    }
    await _adopt(state);
  });

  /// Has the settings on the hub replace this device's when the app next starts. Throws a [SettingsVaultException] if
  /// [password] is wrong.
  Future<void> join(String password, {required bool withKeys}) => _oneByOne(() async {
    final hub = await _hub();
    final answer = Map<String, dynamic>.from(await hub("GET", "/api/vault/settings") as Map);
    final payload = base64Decode(answer["payload"] as String);
    final vault = await SettingsVault.unlock(payload, password);
    final contents = await vault.open(payload) as Map<String, dynamic>;
    if (contents["build"] as int > await _appBuild()) {
      throw const SettingsSyncException(SettingsSyncProblem.newerVersion);
    }
    _tooLarge.clear();
    final state = _newState(answer["id"] as String, vault, withKeys)
      ..revision = answer["revision"] as int
      ..build = contents["build"] as int
      ..settings = _settingsFrom(contents)
      ..joining = true;
    await _gather(state);
    await _fetchFiles(state, hub);
    await _adopt(state);
  });

  Future<void> _adopt(_State state) async {
    if (state.account != _account()) throw const ServerHubException("The active account changed.");
    await _save(state);
    _state = state;
    _loaded = true;
    _problem = null;
    _tooNew = null;
    _waiting = 0;
    _retries.succeeded();
    notifyListeners();
  }

  Future<void> setWithKeys(bool withKeys) => _oneByOne(() async {
    final state = _state;
    if (state == null || state.withKeys == withKeys) return;
    state
      ..withKeys = withKeys
      ..keysAgain = withKeys;
    await _save(state);
    notifyListeners();
  });

  /// Stops syncing here. The settings stay as they are, on this device, the hub and other devices.
  Future<void> turnOff() => _oneByOne(_forget);

  Future<void> _forget() async {
    final folder = await _folder;
    // First, so that stopping halfway leaves it off.
    final state = await _stateFile;
    if (await state.exists()) await state.delete();
    if (await folder.exists()) await folder.delete(recursive: true);
    _state = null;
    _loaded = true;
    _problem = null;
    _waiting = 0;
    _tooLarge.clear();
    notifyListeners();
  }

  /// Takes the settings off the hub, which stops the sync on every device.
  Future<void> removeFromHub() => _oneByOne(() async {
    await (await _hub())("DELETE", "/api/vault");
    await _forget();
  });

  // ---- Taking over changes ----

  /// Makes the changes that came from other devices. Called as the app starts, after any import, whose outcome is
  /// [restored], and before anything reads a setting. Never throws: the app must start whatever happens here.
  ///
  /// Returns how that went if the user should know: when joining, or when it failed.
  Future<({SettingsRestoreResult result, bool joining})?> applyWaiting({SettingsRestoreResult? restored}) async {
    try {
      if (restored == SettingsRestoreResult.undone) {
        // Already off, by [SettingsBackupService]: this is what's left of it.
        await _forget();
        return null;
      }
      await load();
      final state = _state;
      if (state == null) return null;
      final user = _storedUser();
      if (state.account != sha256.convert(utf8.encode("${user?.serverId ?? ""}:${user?.id ?? ""}")).toString()) {
        return null;
      }
      if (state.build > await _appBuild()) return null;
      if (state.applying.isNotEmpty) {
        // The last start ended while making changes, maybe because of them, so this one goes without. They were either
        // all made or all taken back.
        final local = await _gather(state);
        for (final MapEntry(:key, value: change) in state.applying.entries) {
          final here = SettingsSyncMerge.digest(local[key]);
          if (here == change.here) continue;
          state.agreed[key] = (hub: change.hub, here: here);
          if (state.joining) _joined(state, local);
        }
        state.applying = {};
        await _save(state);
        return null;
      }
      bool synced(String key) => _isSynced(state, key);
      // Quick, as it's done at every start: only the hub's side.
      final any = state.settings.entries.any(
        (entry) =>
            synced(entry.key) && SettingsSyncMerge.digest(entry.value.value) != (state.agreed[entry.key]?.hub ?? ""),
      );
      if (!any && !state.joining) return null;
      final local = await _gather(state);
      final wanted = state.joining
          ? SettingsSyncMerge.takeOver(local: local, hub: state.settings, synced: synced, kept: _made)
          : SettingsSyncMerge.waiting(local: local, hub: state.settings, agreed: state.agreed, synced: synced);
      final (:changes, :keys) = await _changes(state, wanted);
      if (keys.isNotEmpty) {
        state.applying = {
          for (final key in keys)
            key: (
              hub: SettingsSyncMerge.digest(state.settings[key]?.value),
              here: SettingsSyncMerge.digest(local[key]),
            ),
        };
        await _save(state);
        final result = await _backup.applyChanges(changes, undoable: state.joining);
        state.applying = {};
        if (result != SettingsRestoreResult.imported) {
          await _save(state);
          return (result: result, joining: state.joining);
        }
      }
      final after = keys.isEmpty ? local : await _gather(state);
      for (final key in state.joining ? state.settings.keys.where(synced) : keys) {
        final there = SettingsSyncMerge.digest(state.settings[key]?.value);
        final here = SettingsSyncMerge.digest(after[key]);
        if (!keys.contains(key) && here != there) continue;
        here.isEmpty && there.isEmpty ? state.agreed.remove(key) : state.agreed[key] = (hub: there, here: here);
        state.edits.remove(key);
      }
      final joined = state.joining;
      if (joined) _joined(state, after);
      await _save(state);
      _countWaiting(state, after);
      _logger.info("Took over ${keys.length} changes from other devices");
      return joined ? (result: SettingsRestoreResult.imported, joining: true) : null;
    } catch (e) {
      _logger.severe("Couldn't take over changes from other devices (${e.runtimeType})");
      return null;
    }
  }

  void _joined(_State state, Map<String, Object> local) {
    state.joining = false;
    // The hub doesn't have these since they're new in an update of the app: this device's go there, so that every
    // device ends up with the same.
    for (final key in local.keys) {
      if (key.startsWith("s/") && !state.settings.containsKey(key)) state.agreed[key] = (hub: "", here: "");
    }
  }

  /// [wanted] as changes to make, and which of them they are: a file may not have been fetched yet.
  Future<({SettingsChanges changes, Set<String> keys})> _changes(_State state, Map<String, Object?> wanted) async {
    final SettingsChanges changes = (preferences: {}, fields: {}, files: {});
    final keys = <String>{};
    final playlists = <String, Map<String, dynamic>?>{};
    for (final MapEntry(:key, :value) in wanted.entries) {
      final name = key.substring(2);
      switch (key.substring(0, 2)) {
        case "p/":
          final preference = value == null ? null : SettingsBackupService.preference(value as Map<String, dynamic>);
          changes.preferences[name] = preference != null && _hasVolumes(name)
              ? withVolumesOf(preference, (await SharedPreferencesAsync().getAll(allowList: {name}))[name])
              : preference;
        case "s/":
          // Every device has these, so none is ever removed.
          if (value == null) continue;
          changes.fields[int.parse(name)] = base64Decode(value as String);
        case "f/":
          if (value == null) {
            changes.files[name] = null;
          } else {
            final wanted = (value as Map)["name"] as String;
            var file = await _fetched(wanted);
            if (!await file.exists()) {
              // Not fetched when it's here under another name.
              final here = state.files.entries.where((entry) => entry.value.name == wanted).firstOrNull;
              if (here == null) continue;
              file = await _localFile(here.key);
            }
            changes.files[name] = await file.readAsBytes();
          }
        case "l/":
          playlists[name] = value as Map<String, dynamic>?;
      }
      keys.add(key);
    }
    if (playlists.isNotEmpty) {
      final all = await _smartPlaylistRules();
      for (final MapEntry(key: id, value: rules) in playlists.entries) {
        final index = all.indexWhere((existing) => existing["id"] == id);
        if (rules == null) {
          if (index >= 0) all.removeAt(index);
        } else if (index < 0) {
          all.add(rules);
        } else {
          // When it was last refreshed here isn't among what's synced.
          all[index] = {...rules, if (all[index]["lastSync"] != null) "lastSync": all[index]["lastSync"]};
        }
      }
      changes.files[_smartPlaylists] = utf8.encode(jsonEncode(all));
    }
    return (changes: changes, keys: keys);
  }

  static Future<SettingsSyncHub?> _connectToHub() async {
    final hub = await ServerHubService.connect();
    if (hub == null) return null;
    return (String method, String path, {Object? body}) => hub.request(
      method,
      path,
      body: body,
      contentType: "application/octet-stream",
      // Recordings can be several MB, over a slow connection.
      timeout: body != null || path.length > "/api/vault".length
          ? const Duration(minutes: 2)
          : const Duration(seconds: 15),
    );
  }

  static Future<int> _installedBuild() async => int.tryParse((await PackageInfo.fromPlatform()).buildNumber) ?? 0;
}

typedef _FileName = ({String name, int size, int modified});

/// What this device remembers about the sync, in its private storage like the settings themselves.
class _State {
  _State({required this.account, required this.device, required this.id, required this.vault, required this.withKeys});

  factory _State.fromJson(Map<String, dynamic> json) =>
      _State(
          account: json["account"] as String,
          device: json["device"] as String,
          id: json["id"] as String,
          vault: SettingsVault.fromJson(json["vault"] as Map<String, dynamic>),
          withKeys: json["withKeys"] as bool,
        )
        ..revision = json["revision"] as int
        ..build = json["build"] as int
        ..joining = json["joining"] as bool
        ..resend = json["resend"] as bool
        ..keysAgain = json["keysAgain"] as bool
        ..applying = {
          for (final MapEntry(:key, :value) in (json["applying"] as Map<String, dynamic>).entries)
            key: (hub: (value as List)[0] as String, here: value[1] as String),
        }
        ..lastSync = json["lastSync"] == null ? null : DateTime.fromMillisecondsSinceEpoch(json["lastSync"] as int)
        ..settings = {
          for (final MapEntry(:key, :value) in (json["settings"] as Map<String, dynamic>).entries)
            key: SyncedSetting.fromJson(value as Map<String, dynamic>),
        }
        ..agreed = {
          for (final MapEntry(:key, :value) in (json["agreed"] as Map<String, dynamic>).entries)
            key: (hub: (value as List)[0] as String, here: value[1] as String),
        }
        ..edits = {
          for (final MapEntry(:key, :value) in (json["edits"] as Map<String, dynamic>).entries)
            key: (value: (value as List)[0] as String, noticed: value[1] as int),
        }
        ..files = {
          for (final MapEntry(:key, :value) in (json["files"] as Map<String, dynamic>).entries)
            key: (name: (value as List)[0] as String, size: value[1] as int, modified: value[2] as int),
        };

  /// Whose settings: another account on this device doesn't sync into them.
  final String account;
  final String device;

  /// Which settings on the hub: they get another ID with another password.
  final String id;
  final SettingsVault vault;
  bool withKeys;
  int revision = 0;

  /// The version of the app [settings] are from.
  int build = 0;
  bool joining = false;

  /// Whether [settings] has some that the hub lost.
  bool resend = false;

  /// Whether logins and keys are synced again since the last sync.
  bool keysAgain = false;

  /// The changes being made as the app starts: what the hub has, and what was here before. Only still there when that
  /// was cut short.
  Map<String, AgreedSetting> applying = {};
  DateTime? lastSync;

  /// The hub's settings at [revision].
  Map<String, SyncedSetting> settings = {};
  Map<String, AgreedSetting> agreed = {};
  Map<String, SettingEdit> edits = {};

  /// What the files here are called on the hub, so they're only read again when they've changed.
  Map<String, _FileName> files = {};

  /// As last written.
  String? saved;

  Map<String, Object?> toJson() => {
    "account": account,
    "device": device,
    "id": id,
    "vault": vault.toJson(),
    "withKeys": withKeys,
    "revision": revision,
    "build": build,
    "joining": joining,
    "resend": resend,
    "keysAgain": keysAgain,
    "applying": {
      for (final MapEntry(:key, :value) in applying.entries) key: [value.hub, value.here],
    },
    "lastSync": lastSync?.millisecondsSinceEpoch,
    "settings": settings,
    "agreed": {
      for (final MapEntry(:key, :value) in agreed.entries) key: [value.hub, value.here],
    },
    "edits": {
      for (final MapEntry(:key, :value) in edits.entries) key: [value.value, value.noticed],
    },
    "files": {
      for (final MapEntry(:key, :value) in files.entries) key: [value.name, value.size, value.modified],
    },
  };
}
