import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:collection/collection.dart';
import 'package:cryptography/cryptography.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/listening_log_service.dart';
import 'package:finamp/services/scrobble_service.dart';
import 'package:finamp/services/settings_fields.dart';
import 'package:flutter/services.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce/hive.dart';
import 'package:isar/isar.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as path_helper;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum SettingsBackupProblem {
  /// Not a file made by [SettingsBackupService].
  notABackup,

  /// The password is wrong, or the file was damaged or changed: the encryption can't tell them apart.
  wrongPassword,

  /// Made by a newer version of the app, whose settings this one may not understand.
  newerVersion,

  /// It opened, but what's inside can't be read.
  unreadable,

  /// There's more to save than an import would accept.
  tooLarge,
}

class SettingsBackupException implements Exception {
  const SettingsBackupException(this.problem);
  final SettingsBackupProblem problem;

  @override
  String toString() => "SettingsBackupException(${problem.name})";
}

/// How an import (or undoing one) went at this start.
enum SettingsRestoreResult {
  imported,
  undone,

  /// Everything is as it was before.
  failed,

  /// It failed, and so did putting some of it back. The user can try that again with undo.
  incomplete,
}

/// What a backup holds, to show before importing it.
typedef SettingsBackupSummary = ({
  DateTime created,
  String appVersion,
  String? serverAddress,
  String? serverId,
  String? userId,
  int settings,
  int files,
});

/// Some of the settings, to change without touching the others. Null removes a preference or file.
typedef SettingsChanges = ({
  Map<String, Object?> preferences,
  Map<int, Uint8List> fields,
  Map<String, Uint8List?> files,
});

/// Saves every setting, the Jellyfin login and all saved keys in one encrypted file, and takes them over on another
/// phone or a new install.
///
/// Settings are backed up unless they're listed here as belonging to one phone, so new ones are included by themselves.
/// Files must be listed in [savedFiles] or [leftOutFiles]; a test checks that none is forgotten.
///
/// An import is only prepared while the app runs ([prepareImport]). It's done by [applyPrepared] as the app next starts,
/// before anything has read a setting: services keep theirs in memory and would write the old ones back. The settings
/// it replaces are kept, to go back to if it fails partway or the user wants to undo it.
class SettingsBackupService {
  SettingsBackupService({
    Future<Directory> Function()? supportDirectory,
    FinampUser? Function()? readUser,
    void Function(FinampUser? user)? writeUser,
    Future<Map<String, Object?>?> Function()? readAlarm,
    Future<void> Function(Map<String, Object?> alarm)? writeAlarm,
    Future<({String version, int build})> Function()? appVersion,
  }) : supportDirectory = supportDirectory ?? getApplicationSupportDirectory,
       _readUser = readUser ?? _storedUser,
       _writeUser = writeUser ?? _storeUser,
       _readAlarm = readAlarm ?? _storedAlarm,
       _writeAlarm = writeAlarm ?? _storeAlarm,
       _appVersion = appVersion ?? _installedVersion;

  static final instance = SettingsBackupService();
  static final _logger = Logger("SettingsBackup");
  static const _channel = MethodChannel("com.unicornsonlsd.finamp/backup");

  static const fileExtension = "finampbackup";
  static const minimumPasswordLength = 8;

  /// Far more than any real backup, which is a few MB at most.
  static const maxFileSize = 200 * 1024 * 1024;

  final Future<Directory> Function() supportDirectory;
  final FinampUser? Function() _readUser;
  final void Function(FinampUser? user) _writeUser;
  final Future<Map<String, Object?>?> Function() _readAlarm;
  final Future<void> Function(Map<String, Object?> alarm) _writeAlarm;
  final Future<({String version, int build})> Function() _appVersion;

  /// Saved values that aren't settings: this phone's own bookkeeping, its identity, and caches that refill themselves.
  /// They're neither exported nor changed by an import.
  @visibleForTesting
  static const leftOutPreferences = {
    // When this phone last did something.
    "downloadsLastAutomaticResync",
    "downloadsLastFullPlaylistCheck",
    "downloadsPlaylistEtagCheck",
    "exitReasonsLastLogged",
    "reportsLastAutoUpload",
    "updateLastVersion",
    "updateAskedNotifications",
    "version_history",
    // Tells this phone apart from the user's others in the server hub's sync.
    "hub.device",
    // Whose the logins and keys on this phone are.
    "settingsKeysAccount",
    "skipsDevice",
    // Today's count of AI requests, and which AI failed lately.
    "aiUsage",
    "aiTextHealth",
    // Measured loudness by song, asked for again when needed.
    "loudnessMeasurementsV1",
    "downloadLoudnessMeasurementsV1",
  };

  /// The files the user made or that hold what the app learned from them, by path in the support directory.
  static final savedFiles = [
    RegExp(r"^smart_playlists\.json$"),
    RegExp(r"^skips\.json$"),
    RegExp(r"^concerts\.json$"),
    RegExp(r"^listening_log\.jsonl$"),
    RegExp(r"^dj-news-chime\.wav$"),
    RegExp(r"^dj-jingles/[0-9a-f]{64}/[0-9a-f-]{36}\.wav$"),
    RegExp(r"^dj-station-ids/[0-9a-f]{64}\.wav$"),
  ];

  /// What else is in the support directory, and why it stays behind.
  @visibleForTesting
  static const leftOutFiles = {
    "autoeq_index.md": "downloaded again when needed",
    "for_you.json": "made again when needed",
    "karaoke": "songs",
    "liner_notes": "a cache",
    "listening_log_current.json": "the song playing on this phone, which is logged here",
    "lyrics_translations": "a cache",
    "missed_plays.jsonl": "plays still to be sent, which two phones would send twice",
    "new_releases.json": "a cache",
    "offline-dj": "mixes for this phone's downloads",
    "queue-reserve": "songs",
    "settings-sync": "this phone's share in the settings sync: another one joins with the password",
    "scrobble_queue.jsonl": "listens still to be sent, which two phones would send twice",
    "sleep_sounds": "made again when needed",
    "tempo_estimates.json": "a cache",
  };

  static const _listeningLog = "listening_log.jsonl", _scrobbleQueue = "scrobble_queue.jsonl";

  /// What the app learned from listening, which grows all the time.
  static const _history = {_listeningLog, "skips.json"};
  static bool _isHistory(String preference) =>
      preference.startsWith("playedRecentlyPlays_") || preference.startsWith("playedRecentlyCleared_");
  static const _scrobbleUsers = ["scrobbleListenBrainzUser", "scrobbleLastFmUser"];

  Future<File> _localFile(String name) async =>
      File(path_helper.joinAll([(await supportDirectory()).path, ...name.split("/")]));

  // ---- Export ----

  /// Everything there is to save, encrypted with [password].
  Future<Uint8List> export(String password) async {
    final contents = await _collect(snapshot: false);
    return Isolate.run(() => encrypt(contents, password));
  }

  static String fileName(DateTime now) =>
      "finamp-plus-settings-${now.toIso8601String().substring(0, 10)}.$fileExtension";

  /// The settings as they are now, zipped. A [snapshot] is for going back to on this phone: applying it also takes away
  /// a login or alarm that wasn't there.
  ///
  /// Unsent scrobbles are only in a snapshot when [withScrobbles], for an import about to take them away.
  ///
  /// With [changes] already made to them, they're for [applyChanges]. Those don't touch what was learned from listening,
  /// so that's left out, as it is [withHistory] false from what's kept to undo them: undo then doesn't take away what
  /// was listened to since.
  Future<Uint8List> _collect({
    required bool snapshot,
    bool withScrobbles = false,
    SettingsChanges? changes,
    bool undoable = true,
    bool withHistory = true,
  }) async {
    final version = await _appVersion();
    final user = _readUser();
    final prefs = <String, Object?>{
      for (final MapEntry(:key, :value) in (await SharedPreferencesAsync().getAll()).entries)
        if (!leftOut(key) && typeOf(value) != null && (withHistory || !_isHistory(key))) key: preferenceToJson(value!),
    };
    for (final MapEntry(:key, :value) in changes?.preferences.entries ?? const <MapEntry<String, Object?>>[]) {
      value == null ? prefs.remove(key) : prefs[key] = preferenceToJson(value);
    }
    final files = await localFiles();
    if (!withHistory) files.removeWhere((name, _) => _history.contains(name));
    if (withScrobbles) {
      files[_scrobbleQueue] = await _localFile(_scrobbleQueue);
    }
    final archive = Archive();
    void add(String name, Object? json) => archive.add(ArchiveFile.bytes(name, utf8.encode(jsonEncode(json))));
    add("manifest.json", {
      "format": 1,
      "app": "Finamp+",
      "version": version.version,
      "build": version.build,
      "created": DateTime.now().toUtc().toIso8601String(),
      "snapshot": snapshot,
      if (changes != null) "changes": true,
      if (!undoable) "undoable": false,
      if (!withHistory) "history": false,
    });
    add("preferences.json", prefs);
    add("user.json", user == null ? null : _userToJson(user));
    add("alarm.json", await _readAlarm());
    final settings = FinampSettingsHelper.finampSettings;
    archive.add(
      ArchiveFile.bytes(
        "settings.hive",
        await _settingsBytes(changes == null ? settings : SettingsFields.replace(settings, changes.fields)),
      ),
    );
    for (final MapEntry(:key, :value) in changes?.files.entries ?? const <MapEntry<String, Uint8List?>>[]) {
      if (value != null) archive.add(ArchiveFile.bytes("files/$key", value));
    }
    for (final MapEntry(:key, :value) in files.entries) {
      if (changes?.files.containsKey(key) ?? false) continue;
      // There being no unsent scrobbles is saved too, so that going back takes away any that aren't this account's.
      final missing = key == _scrobbleQueue && !await value.exists();
      archive.add(ArchiveFile.bytes("files/$key", missing ? Uint8List(0) : await value.readAsBytes()));
    }
    if (!snapshot && _unpackedSize(archive) > maxFileSize) {
      throw const SettingsBackupException(SettingsBackupProblem.tooLarge);
    }
    return ZipEncoder().encodeBytes(archive);
  }

  static int _unpackedSize(Archive archive) => archive.files.fold(0, (total, file) => total + file.size);

  /// Whether a saved value stays on this phone, being no setting.
  static bool leftOut(String key) =>
      leftOutPreferences.contains(key) ||
      // iOS and macOS keep some of the system's own values among the app's.
      key.startsWith("Apple") ||
      key.startsWith("NS") ||
      key.startsWith("com.apple.");

  /// What a saved value is called in a backup, null for one that can't be in it.
  static String? typeOf(Object? value) => switch (value) {
    bool() => "bool",
    int() => "int",
    double() => "double",
    String() => "string",
    List() => "strings",
    _ => null,
  };

  /// The main settings in the app's own storage format, which reads settings from older versions too.
  Future<Uint8List> _settingsBytes(FinampSettings settings) async {
    final folder = await Directory.systemTemp.createTemp("settings-backup-");
    try {
      final box = await Hive.openBox<FinampSettings>("settingsbackupexport", path: folder.path);
      final file = File(box.path!);
      try {
        await box.put("FinampSettings", settings);
        await box.flush();
      } finally {
        await box.close();
      }
      return await file.readAsBytes();
    } finally {
      await folder.delete(recursive: true);
    }
  }

  static Future<FinampSettings> _settingsFromBytes(Uint8List bytes) async {
    final box = await Hive.openBox<FinampSettings>("settingsbackupimport", bytes: bytes);
    try {
      return box.get("FinampSettings")!;
    } finally {
      await box.close();
    }
  }

  /// The [savedFiles] on this phone, by path in the support directory.
  Future<Map<String, File>> localFiles() async {
    final root = await supportDirectory();
    final files = <String, File>{};
    Future<void> list(Directory folder) async {
      if (!await folder.exists()) return;
      await for (final entry in folder.list(recursive: folder.path != root.path, followLinks: false)) {
        if (entry is! File) continue;
        final name = path_helper.split(path_helper.relative(entry.path, from: root.path)).join("/");
        if (savedFiles.any((saved) => saved.hasMatch(name))) files[name] = entry;
      }
    }

    // Only these: the support directory can also hold thousands of downloaded songs.
    await list(root);
    await list(Directory(path_helper.join(root.path, "dj-jingles")));
    await list(Directory(path_helper.join(root.path, "dj-station-ids")));
    return files;
  }

  // ---- Import ----

  /// Opens [file] with [password] and checks all of it, without changing anything. Returns what to pass on to
  /// [prepareImport], or throws a [SettingsBackupException].
  Future<({Uint8List contents, SettingsBackupSummary summary})> open(Uint8List file, String password) async {
    final contents = await Isolate.run(() => decrypt(file, password));
    final backup = await _read(contents, limit: maxFileSize);
    return (
      contents: contents,
      summary: (
        created: backup.created.toLocal(),
        appVersion: backup.version,
        serverAddress: backup.user?.publicAddress,
        serverId: backup.user?.serverId,
        userId: backup.user?.id,
        settings: backup.preferences.length,
        files: backup.files.length,
      ),
    );
  }

  /// Reads [contents], refusing more than [limit] unpacked. This phone's own safety copies have no limit.
  Future<_Backup> _read(Uint8List contents, {int? limit}) async {
    try {
      final archive = ZipDecoder().decodeBytes(contents);
      // Unpacked as it's read, so a small file made to unpack into gigabytes is refused first.
      if (limit != null && _unpackedSize(archive) > limit) {
        throw const SettingsBackupException(SettingsBackupProblem.unreadable);
      }
      Uint8List bytes(String name) => archive.findFile(name)!.readBytes()!;
      Object? json(String name) => jsonDecode(utf8.decode(bytes(name)));
      final manifest = json("manifest.json") as Map<String, dynamic>;
      if (manifest["format"] as int > 1 || manifest["build"] as int > (await _appVersion()).build) {
        throw const SettingsBackupException(SettingsBackupProblem.newerVersion);
      }
      final user = json("user.json") as Map<String, dynamic>?;
      final snapshot = manifest["snapshot"] as bool;
      return _Backup(
        version: manifest["version"] as String,
        created: DateTime.parse(manifest["created"] as String),
        snapshot: snapshot,
        changes: manifest["changes"] == true,
        undoable: manifest["undoable"] != false,
        withHistory: manifest["history"] != false,
        preferences: {
          for (final MapEntry(:key, :value) in (json("preferences.json") as Map<String, dynamic>).entries)
            if (!leftOut(key)) key: preference(value as Map<String, dynamic>),
        },
        user: user == null ? null : _userFromJson(user),
        alarm: json("alarm.json") as Map<String, dynamic>?,
        settings: await _settingsFromBytes(bytes("settings.hive")),
        files: {
          for (final file in archive.files)
            if (file.isFile && file.name.startsWith("files/"))
              // Only names the app itself writes, so nothing can land outside the support directory.
              if (savedFiles.any((saved) => saved.hasMatch(file.name.substring(6))) ||
                  (snapshot && file.name == "files/$_scrobbleQueue"))
                file.name.substring(6): file.readBytes()!,
        },
      );
    } on SettingsBackupException {
      rethrow;
    } catch (e) {
      // Its type only: the message could quote a key.
      _logger.warning("Couldn't read the backup (${e.runtimeType})");
      throw const SettingsBackupException(SettingsBackupProblem.unreadable);
    }
  }

  static Map<String, Object?> preferenceToJson(Object value) => {"type": typeOf(value), "value": value};

  static Object preference(Map<String, dynamic> json) => switch (json["type"]) {
    "bool" => json["value"] as bool,
    "int" => json["value"] as int,
    "double" => (json["value"] as num).toDouble(),
    "string" => json["value"] as String,
    "strings" => (json["value"] as List<dynamic>).cast<String>().toList(),
    final type => throw FormatException("Unknown type $type"),
  };

  static Map<String, Object?> _userToJson(FinampUser user) => {
    "id": user.id,
    "serverId": user.serverId,
    "accessToken": user.accessToken,
    "publicAddress": user.publicAddress,
    "localAddress": user.localAddress,
    "preferLocalNetwork": user.preferLocalNetwork,
    "isLocal": user.isLocal,
    "currentViewId": user.isarCurrentViewId,
    "views": user.isarViews,
  };

  static FinampUser _userFromJson(Map<String, dynamic> json) =>
      FinampUser(
          id: json["id"] as String,
          serverId: json["serverId"] as String,
          accessToken: json["accessToken"] as String,
          publicAddress: json["publicAddress"] as String,
          localAddress: json["localAddress"] as String,
          preferLocalNetwork: json["preferLocalNetwork"] as bool,
          isLocal: json["isLocal"] as bool,
        )
        ..isarCurrentViewId = json["currentViewId"] as String?
        ..isarViews = json["views"] as String;

  // These are in the app's private storage, like the settings themselves, so they aren't encrypted.
  //
  // An import goes through these steps, each done by one rename, so it can be cut short anywhere:
  //  1. prepared.zip is there: nothing has happened yet.
  //  2. before.zip is written, and prepared.zip becomes applying.zip: if the next start finds both, the import was cut
  //     short, and everything goes back to before.zip.
  //  3. before.zip becomes previous.zip, for undo: the import is done. Only now does it replace an older one.
  Future<File> _file(String name) => _localFile("settings-restore/$name");
  Future<File> get _prepared => _file("prepared.zip");
  Future<File> get _changes => _file("changes.zip");
  Future<File> get _applying => _file("applying.zip");
  Future<File> get _before => _file("before.zip");
  Future<File> get _previous => _file("previous.zip");

  /// Written beside the file first, so a crash can't leave half of it.
  static Future<void> _write(File file, List<int> bytes) async {
    await file.parent.create(recursive: true);
    final part = File("${file.path}.part");
    try {
      await part.writeAsBytes(bytes, flush: true);
      await part.rename(file.path);
    } catch (_) {
      // On a full disk, half a file would only be in the way.
      await _delete(part);
      rethrow;
    }
  }

  static Future<void> _delete(FileSystemEntity entry) async {
    if (await entry.exists()) await entry.delete(recursive: true);
  }

  /// Has [contents] (from [open]) taken over when the app next starts.
  Future<void> prepareImport(Uint8List contents) async => _write(await _prepared, contents);

  /// Whether there's an import to undo.
  Future<bool> canUndo() async => (await _previous).exists();

  /// Has the settings from before the last import come back when the app next starts.
  Future<void> prepareUndo() async => _write(await _prepared, await (await _previous).readAsBytes());

  /// Makes [changes] to this phone's settings, all of them or, if one fails, none. Only as the app starts, like
  /// [applyPrepared], and after it. When [undoable] the settings from before can be gone back to, in place of those from
  /// before the last import.
  Future<SettingsRestoreResult> applyChanges(SettingsChanges changes, {required bool undoable}) async {
    try {
      await _write(
        await _changes,
        await _collect(snapshot: true, changes: changes, undoable: undoable, withHistory: false),
      );
    } catch (e) {
      _logger.severe("Couldn't prepare changes to the settings (${e.runtimeType})");
      return SettingsRestoreResult.failed;
    }
    return await _apply(await _changes) ?? SettingsRestoreResult.failed;
  }

  /// Applies what was prepared, if anything. Called as the app starts, once its storage is open and before anything
  /// reads a setting. Never throws: the app must start whatever happens here.
  Future<SettingsRestoreResult?> applyPrepared() async {
    try {
      // Cut short before they began. Whoever wanted them asks again: another try right now could end the same way.
      await _delete(await _changes);
    } catch (e) {
      _logger.warning("Couldn't delete changes that weren't made (${e.runtimeType})");
    }
    return _apply(await _prepared);
  }

  Future<SettingsRestoreResult?> _apply(File prepared) async {
    try {
      final applying = await _applying, before = await _before;
      if (await applying.exists()) {
        if (await before.exists()) {
          _logger.warning("The last import was cut short: going back to the settings from before it");
          return await _goBack();
        }
        // It was done, all but this.
        await _delete(await _staging);
        await _delete(applying);
      }
      // From an import cut short before it began.
      await _delete(before);
      if (!await prepared.exists()) return null;
      final _Backup backup;
      final _StagedFiles staged;
      try {
        backup = await _read(await prepared.readAsBytes());
        final withScrobbles = backup.snapshot || await _scrobblesElsewhere(backup, orNowhere: true);
        await _write(
          before,
          await _collect(snapshot: true, withScrobbles: withScrobbles, withHistory: backup.withHistory),
        );
        staged = await _stageFiles(backup);
        await prepared.rename(applying.path);
      } catch (e) {
        // Nothing has changed yet. Taken away, so it can't happen after all at some later start.
        _logger.severe("Couldn't start the import (${e.runtimeType})");
        await _delete(prepared);
        await _delete(before);
        await _delete(await _staging);
        return SettingsRestoreResult.failed;
      }
      try {
        for (final part in _parts(backup, staged)) {
          await part();
        }
        // Going back is for this phone only: still synced, the old settings would come to the others too.
        if (backup.undoing) await _delete(await _localFile("settings-sync/state.json"));
        backup.undoable ? await before.rename((await _previous).path) : await _delete(before);
      } catch (e) {
        _logger.severe("The import failed (${e.runtimeType}): going back to the settings from before it");
        return await _goBack();
      }
      _logger.info("Imported ${backup.preferences.length} settings and ${backup.files.length} files");
      try {
        await _delete(await _staging);
        await _delete(applying);
      } catch (_) {
        // The next start does it.
      }
      return backup.undoing ? SettingsRestoreResult.undone : SettingsRestoreResult.imported;
    } catch (e) {
      _logger.severe("Couldn't apply the prepared settings (${e.runtimeType})");
      return SettingsRestoreResult.incomplete;
    }
  }

  /// Puts back everything from before the import being applied. One part failing doesn't stop the others: then it isn't
  /// tried at every start, which would take back what the user changes in the meantime, but left for undo.
  Future<SettingsRestoreResult> _goBack() async {
    final before = await _before;
    var complete = true, readable = false;
    Future<void> attempt(Future<void> Function() part) async {
      try {
        await part();
      } catch (e) {
        _logger.severe("Couldn't put back part of the settings (${e.runtimeType})");
        complete = false;
      }
    }

    // First: on a full disk this makes room.
    await attempt(() async => _delete(await _staging));
    await attempt(() async {
      final backup = await _read(await before.readAsBytes());
      readable = true;
      for (final part in _parts(backup, null)) {
        await attempt(part);
      }
    });
    await attempt(() async => _delete(await _staging));
    if (complete) {
      // In this order: cut short in between, there's nothing left to go back from.
      await _delete(await _applying);
      await _delete(before);
      return SettingsRestoreResult.failed;
    }
    // What was being undone is what the user wants back, and undo still has that.
    if (readable && !await _wasUndoing()) await before.rename((await _previous).path);
    await _delete(await _applying);
    await _delete(before);
    return SettingsRestoreResult.incomplete;
  }

  Future<bool> _wasUndoing() async {
    try {
      return (await _read(await (await _applying).readAsBytes())).undoing;
    } catch (_) {
      return false;
    }
  }

  /// What applying [backup] consists of. The files are last, since with them [staged] beforehand they're only renamed:
  /// what's likely to fail does so before any of them has changed.
  List<Future<void> Function()> _parts(_Backup backup, _StagedFiles? staged) => [
    () => _applyPreferences(backup),
    () async {
      if (backup.alarm != null) await _writeAlarm(backup.alarm!);
    },
    () async {
      // A backup made while logged out keeps the login there is.
      if (backup.user == null && !backup.snapshot) return;
      final old = _readUser();
      if (old?.id != backup.user?.id || old?.serverId != backup.user?.serverId) await _setQueueAside();
      _writeUser(backup.user);
    },
    () async {
      final box = Hive.box<FinampSettings>("FinampSettings");
      final settings = keepOwn(backup.settings, own: FinampSettingsHelper.finampSettings, samePhone: backup.snapshot);
      await box.put("FinampSettings", settings);
      await box.flush();
    },
    () => _applyFiles(backup, staged),
  ];

  Future<void> _applyPreferences(_Backup backup) async {
    final prefs = SharedPreferencesAsync();
    final own = await prefs.getAll();
    for (final key in own.keys) {
      if (leftOut(key) || backup.preferences.containsKey(key) || (_isHistory(key) && !backup.withHistory)) continue;
      await prefs.remove(key);
    }
    for (final MapEntry(:key, :value) in backup.preferences.entries) {
      // Each one written rewrites them all on Android.
      if (const DeepCollectionEquality().equals(own[key], value) && typeOf(own[key]) == typeOf(value)) continue;
      await switch (value) {
        bool() => prefs.setBool(key, value),
        int() => prefs.setInt(key, value),
        double() => prefs.setDouble(key, value),
        String() => prefs.setString(key, value),
        _ => prefs.setStringList(key, value as List<String>),
      };
    }
  }

  /// Whether [backup] has another account for a service this phone scrobbles to. What's still to be sent then doesn't go
  /// there: it's kept with the settings from before. With [orNowhere], also whether it has none, which makes
  /// [ScrobbleService] drop what's waiting for that service.
  Future<bool> _scrobblesElsewhere(_Backup backup, {bool orNowhere = false}) async {
    final own = await SharedPreferencesAsync().getAll(allowList: _scrobbleUsers.toSet());
    return _scrobbleUsers.any((key) {
      final theirs = backup.preferences[key];
      return own[key] != null && own[key] != theirs && (theirs != null || orNowhere);
    });
  }

  Future<Directory> get _staging async => Directory((await _file("files")).path);

  /// Writes the files in [backup] that differ from this phone's own, ready to be moved into place. When [goingBack]
  /// they're to be exactly as they were; otherwise what was added here since is kept.
  Future<_StagedFiles> _stageFiles(_Backup backup, {bool goingBack = false}) async {
    // Asked now, while the preferences are still this phone's own.
    final otherScrobblers = goingBack || await _scrobblesElsewhere(backup);
    final staging = await _staging;
    await _delete(staging);
    final staged = <String, File>{};
    for (final MapEntry(:key, :value) in backup.files.entries) {
      final own = await _localFile(key);
      final old = await own.exists() ? await own.readAsBytes() : null;
      final List<int> contents;
      if (old != null && key == _listeningLog && !backup.snapshot) {
        // Listens are only ever added to, except when going back.
        contents = utf8.encode(
          mergeListens(utf8.decode(old, allowMalformed: true), utf8.decode(value, allowMalformed: true)),
        );
      } else if (old != null && key == _scrobbleQueue && !otherScrobblers) {
        final lines = {
          for (final bytes in [value, old]) ...const LineSplitter().convert(utf8.decode(bytes, allowMalformed: true)),
        };
        contents = utf8.encode([for (final line in lines) "$line\n"].join());
      } else {
        contents = value;
      }
      // None to send: there's no file then.
      if (key == _scrobbleQueue && contents.isEmpty) continue;
      if (const ListEquality<int>().equals(old, contents)) continue;
      final file = File(path_helper.join(staging.path, "${staged.length}"));
      await _write(file, contents);
      staged[key] = file;
    }
    final scrobbles = backup.files[_scrobbleQueue];
    return (
      files: staged,
      // When going back, their not being in the backup means that they were never touched.
      dropScrobbles:
          otherScrobblers && (goingBack ? scrobbles != null && scrobbles.isEmpty : scrobbles?.isEmpty ?? true),
    );
  }

  Future<void> _applyFiles(_Backup backup, _StagedFiles? staged) async {
    final ready = staged ?? await _stageFiles(backup, goingBack: true);
    for (final MapEntry(:key, :value) in ready.files.entries) {
      final file = await _localFile(key);
      await file.parent.create(recursive: true);
      await value.rename(file.path);
    }
    for (final MapEntry(:key, :value) in (await localFiles()).entries) {
      if (key == _listeningLog && !backup.snapshot) continue;
      if (_history.contains(key) && !backup.withHistory) continue;
      if (!backup.files.containsKey(key)) await value.delete();
    }
    if (ready.dropScrobbles) await _delete(await _localFile(_scrobbleQueue));
  }

  /// The listens in both logs, oldest first, each once. Lines that can't be read are dropped, as they are when loading.
  @visibleForTesting
  static String mergeListens(String own, String imported) {
    final listens = <String, ({int time, String line})>{};
    for (final line in const LineSplitter().convert(own).followedBy(const LineSplitter().convert(imported))) {
      try {
        final listen = jsonDecode(line) as Map<String, dynamic>;
        listens.putIfAbsent(ListeningLogService.keyOf(listen), () => (time: listen["t"] as int, line: line));
      } catch (_) {
        continue;
      }
    }
    final sorted = listens.values.toList()..sort((a, b) => a.time.compareTo(b.time));
    return [for (final listen in sorted) "${listen.line}\n"].join();
  }

  /// The last queue belongs to the account that's leaving, so it isn't restored; it stays in the queue history.
  static Future<void> _setQueueAside() async {
    if (!Hive.isBoxOpen("Queues")) return;
    final queues = Hive.box<FinampStorableQueueInfo>("Queues");
    final latest = queues.get("latest");
    if (latest == null) return;
    await queues.put(latest.creation.toString(), latest);
    await queues.delete("latest");
  }

  /// [imported], with what belongs to this phone taken from its [own] settings. When they're from the [samePhone], its
  /// folders are known here.
  @visibleForTesting
  static FinampSettings keepOwn(FinampSettings imported, {required FinampSettings own, bool samePhone = false}) {
    // Folders on another phone don't exist here. The app's own storage does, so having that as the default carries over.
    final defaultLocation = imported.downloadLocationsMap[imported.defaultDownloadLocation];
    final sameLocation = samePhone
        ? own.downloadLocationsMap[imported.defaultDownloadLocation]
        : defaultLocation == null || defaultLocation.baseDirectory.needsPath
        ? null
        : own.downloadLocationsMap.values
              .where((location) => location.baseDirectory == defaultLocation.baseDirectory)
              .firstOrNull;
    return imported
      // ignore: deprecated_member_use_from_same_package
      ..downloadLocations = own.downloadLocations
      ..downloadLocationsMap = own.downloadLocationsMap
      ..defaultDownloadLocation = imported.defaultDownloadLocation == null
          ? null
          : sameLocation?.id ?? own.defaultDownloadLocation
      ..lastUsedDownloadLocationId = own.lastUsedDownloadLocationId
      // Two phones with one ID would show up as one in Jellyfin.
      ..deviceId = own.deviceId
      ..screenSize = own.screenSize
      // Whether it's offline right now, not a preference.
      ..isOffline = own.isOffline
      ..autoOfflineListenerActive = own.autoOfflineListenerActive
      // What has been done on this phone.
      ..hasDownloadedPlaylistInfo = own.hasDownloadedPlaylistInfo
      ..hasCompletedDownloadsServiceMigration = own.hasCompletedDownloadsServiceMigration
      ..hasCompletedDownloadsFileOwnerMigration = own.hasCompletedDownloadsFileOwnerMigration
      ..hasCompletedIsarUserMigration = own.hasCompletedIsarUserMigration
      ..hasCompletedThemeModeLocaleMigration = own.hasCompletedThemeModeLocaleMigration;
  }

  /// Starts the app again, to apply what was prepared. Returns false where the user has to do that.
  Future<bool> restart() async {
    if (!Platform.isAndroid) return false;
    await _channel.invokeMethod<void>("restart");
    return true;
  }

  // ---- Encryption ----

  static final _magic = ascii.encode("FINAMP+S");
  static const _saltLength = 16, _nonceLength = 12, _macLength = 16;
  static final _headerLength = _magic.length + 1 + 4 + 1 + _saltLength + _nonceLength;

  // Argon2id as OWASP advises: 19 MB, 2 passes. Kept in the file, so they can be raised later.
  static const _memory = 19456, _passes = 2;

  /// The file: "FINAMP+S", format (1 byte), Argon2id memory in KB (4) and passes (1), salt (16), nonce (12), then
  /// [contents] encrypted with AES-256-GCM and its tag (16). The tag covers everything before it too.
  @visibleForTesting
  static Future<Uint8List> encrypt(Uint8List contents, String password) async {
    final random = Random.secure();
    final header = Uint8List(_headerLength)..setAll(0, _magic);
    final numbers = ByteData.sublistView(header, _magic.length);
    numbers
      ..setUint8(0, 1)
      ..setUint32(1, _memory)
      ..setUint8(5, _passes);
    for (var i = _headerLength - _saltLength - _nonceLength; i < _headerLength; i++) {
      header[i] = random.nextInt(256);
    }
    final box = await AesGcm.with256bits().encrypt(
      contents,
      secretKey: await _key(header, password),
      nonce: header.sublist(_headerLength - _nonceLength),
      aad: header,
    );
    return (BytesBuilder(copy: false)
          ..add(header)
          ..add(box.cipherText)
          ..add(box.mac.bytes))
        .takeBytes();
  }

  @visibleForTesting
  static Future<Uint8List> decrypt(Uint8List file, String password) async {
    if (file.length < _headerLength + _macLength) {
      throw const SettingsBackupException(SettingsBackupProblem.notABackup);
    }
    for (var i = 0; i < _magic.length; i++) {
      if (file[i] != _magic[i]) throw const SettingsBackupException(SettingsBackupProblem.notABackup);
    }
    if (file[_magic.length] != 1) throw const SettingsBackupException(SettingsBackupProblem.newerVersion);
    final header = Uint8List.sublistView(file, 0, _headerLength);
    final end = file.length - _macLength;
    try {
      return Uint8List.fromList(
        await AesGcm.with256bits().decrypt(
          SecretBox(
            Uint8List.sublistView(file, _headerLength, end),
            nonce: Uint8List.sublistView(header, _headerLength - _nonceLength),
            mac: Mac(Uint8List.sublistView(file, end)),
          ),
          secretKey: await _key(header, password),
          aad: header,
        ),
      );
    } on SecretBoxAuthenticationError {
      throw const SettingsBackupException(SettingsBackupProblem.wrongPassword);
    }
  }

  static Future<SecretKey> _key(Uint8List header, String password) {
    final numbers = ByteData.sublistView(header, _magic.length);
    final memory = numbers.getUint32(1), passes = numbers.getUint8(5);
    // A file asking for more than this was tampered with, and could use up the phone's memory.
    if (memory < 8 || memory > 256 * 1024 || passes < 1 || passes > 10) {
      throw const SettingsBackupException(SettingsBackupProblem.notABackup);
    }
    return Argon2id(memory: memory, parallelism: 1, iterations: passes, hashLength: 32).deriveKeyFromPassword(
      password: password,
      nonce: header.sublist(_headerLength - _nonceLength - _saltLength, _headerLength - _nonceLength),
    );
  }

  // ---- This phone's storage ----

  static FinampUser? _storedUser() => GetIt.instance<Isar>().finampUsers.getSync(0);

  static void _storeUser(FinampUser? user) {
    final isar = GetIt.instance<Isar>();
    isar.writeTxnSync(() {
      user == null ? isar.finampUsers.deleteSync(0) : isar.finampUsers.putSync(user, saveLinks: false);
    });
  }

  // The alarm's time is kept by Android (see MusicAlarm.kt). What it plays is among the preferences.
  static Future<Map<String, Object?>?> _storedAlarm() async =>
      Platform.isAndroid ? await _channel.invokeMapMethod<String, Object?>("getAlarm") : null;

  static Future<void> _storeAlarm(Map<String, Object?> alarm) async {
    if (Platform.isAndroid) await _channel.invokeMethod<void>("saveAlarm", alarm);
  }

  static Future<({String version, int build})> _installedVersion() async {
    final info = await PackageInfo.fromPlatform();
    return (version: info.version, build: int.tryParse(info.buildNumber) ?? 0);
  }
}

/// Files written and ready to be moved into place, by where they go, and whether the unsent scrobbles have to go.
typedef _StagedFiles = ({Map<String, File> files, bool dropScrobbles});

class _Backup {
  _Backup({
    required this.version,
    required this.created,
    required this.snapshot,
    required this.changes,
    required this.undoable,
    required this.withHistory,
    required this.preferences,
    required this.user,
    required this.alarm,
    required this.settings,
    required this.files,
  });

  final String version;
  final DateTime created;
  final bool snapshot;

  /// This phone's own settings with changes made to them, rather than ones to go back to.
  final bool changes;
  final bool undoable;

  /// Whether it says anything about what was learned from listening.
  final bool withHistory;
  bool get undoing => snapshot && !changes;
  final Map<String, Object> preferences;
  final FinampUser? user;
  final Map<String, dynamic>? alarm;
  final FinampSettings settings;
  final Map<String, Uint8List> files;
}
