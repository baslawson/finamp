import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:audio_service/audio_service.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/listening_hour.dart';
import 'package:finamp/services/listening_log_service.dart';
import 'package:finamp/services/played_recently.dart';
import 'package:finamp/services/settings_backup_service.dart';
import 'package:finamp/services/settings_sync_merge.dart';
import 'package:finamp/services/settings_sync_service.dart';
import 'package:finamp/services/settings_vault.dart';
import 'package:finamp/services/skip_service.dart';
import 'package:finamp/services/synced_history.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/adapters.dart';

import 'settings_sync_devices.dart';

Map<String, dynamic> _listen(DateTime time, String song) => {
  "t": time.millisecondsSinceEpoch,
  "ms": 180000,
  "id": song,
  "n": "Song $song",
  "ar": "Artist",
};

/// Already in the log of the device in hand.
Future<void> _log(List<Map<String, dynamic>> listens) => ListeningLogService.combine(listens, account: inHand!.account);

/// Listened to a song on the device in hand.
Future<void> _play(String song, [DateTime? time]) => _log([_listen(time ?? syncTime, song)]);

Future<List<String>> _played() async => [for (final listen in await ListeningLogService.load()) listen.trackId];

BaseItemDto _song(String id) => BaseItemDto(id: BaseItemId(id), name: "Song $id", artists: ["Artist"], type: "Audio");

Future<void> _hear(String id) =>
    PlayedRecently.record(_song(id), played: const Duration(minutes: 3), total: const Duration(minutes: 3));

Future<Map<String, double>> _skips() async => {
  for (final record in await SkipService.often())
    record.trackId: double.parse(record.weightAt(DateTime.now()).toStringAsFixed(1)),
};

Future<void> _skip(String song, {int times = 1}) async {
  for (var i = 0; i < times; i++) {
    await SkipService.recordSkip(trackId: song, name: "Song $song", artist: "Artist");
  }
}

void main() {
  late Directory root;
  late PretendHub hub;
  late PretendDevice phone, tablet;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    root = await Directory.systemTemp.createTemp("synced-history-test-");
    await openPretendStorage(root);
  });
  tearDownAll(() async {
    await Hive.close();
    await root.delete(recursive: true);
  });

  setUp(() async {
    inHand = null;
    syncTime = DateTime(2026, 12, 31, 12);
    hub = PretendHub()..now = () => syncTime;
    phone = PretendDevice("phone", await root.createTemp("phone-"), hub);
    tablet = PretendDevice("tablet", await root.createTemp("tablet-"), hub);
    await phone.use();
  });

  Future<void> sync(PretendDevice device) async {
    await device.use();
    await device.sync.sync(force: true);
  }

  Future<void> together({bool withHistory = true}) async {
    await phone.use();
    await phone.sync.start(syncPassword, withKeys: true, withHistory: withHistory);
    await sync(phone);
    await tablet.use();
    await tablet.sync.join(syncPassword, withKeys: true, withHistory: withHistory);
    await tablet.restart();
    await sync(tablet);
    await sync(phone);
    syncLater();
  }

  /// The history on the hub, as any device with the password can read it.
  Future<SyncedHistory> onHub() async {
    final vault = await SettingsVault.unlock(hub.payload!, syncPassword);
    final contents = await vault.open(hub.payload!) as Map<String, dynamic>;
    return SyncedHistory.fromJson(contents["history"] as Map<String, dynamic>?);
  }

  group("listens", () {
    test("of both devices end up on both, in order, without a restart", () async {
      await _play("a", DateTime(2026, 11, 3));
      await _play("c", DateTime(2026, 12, 3));
      await tablet.use();
      await _play("b", DateTime(2026, 11, 20));
      await together();
      expect(await _played(), ["a", "b", "c"]);
      await tablet.use();
      expect(await _played(), ["a", "b", "c"]);

      await _play("d");
      await sync(tablet);
      await sync(phone);
      expect(await _played(), ["a", "b", "c", "d"]);
      expect((await ListeningLogService.load()).last.toJson(), {
        ..._listen(syncTime, "d"),
        "u": syncAccount.substring(0, 8),
      });
    });

    test("from before the sync go into a file for each month, and only what's new is sent after", () async {
      await _log([
        for (var day = 0; day < 300; day++) _listen(DateTime.utc(2026, 1, 1, 12).add(Duration(days: day)), "$day"),
      ]);
      await together();
      var history = await onHub();
      expect(history.months.keys, [for (var month = 1; month <= 10; month++) "2026-${"$month".padLeft(2, "0")}"]);
      expect(history.months["2026-01"]!.count, 31);
      expect(history.listens, isEmpty);
      await tablet.use();
      expect((await _played()).length, 300);

      final files = hub.count("PUT /api/vault/files");
      hub.requests.clear();
      await _play("new");
      await sync(tablet);
      history = await onHub();
      expect(files, 10);
      expect(hub.count("PUT /api/vault/files"), 0);
      expect(history.listens.single["id"], "new");
      hub.requests.clear();
      await sync(phone);
      expect((await _played()).last, "new");
      expect(hub.count("GET /api/vault/files"), 0, reason: "the months are here already");
      expect(hub.count("PUT /api/vault"), 0);
    });

    test("go into their month's file once there are many, with those of the other device", () async {
      await together();
      for (var i = 0; i < 60; i++) {
        await _play("phone$i", syncTime.add(Duration(minutes: i)));
      }
      await sync(phone);
      expect((await onHub()).listens.length, 60);
      await tablet.use();
      for (var i = 0; i < 60; i++) {
        await _play("tablet$i", syncTime.add(Duration(minutes: i)));
      }
      await sync(tablet);
      final history = await onHub();
      expect(history.listens, isEmpty);
      expect(history.months.values.single.count, 120);
      await sync(phone);
      expect((await _played()).toSet().length, 120);
      // And again, into the file there is.
      for (var i = 0; i < 101; i++) {
        await _play("more$i", syncTime.add(Duration(minutes: i)));
      }
      await sync(phone);
      expect((await onHub()).months.values.fold<int>(0, (sum, month) => sum + month.count), 221);
      await sync(tablet);
      expect((await _played()).toSet().length, 221);
    });

    test("wait for a while when that's all there is to send, but not when leaving", () async {
      await together();
      await phone.sync.sync(force: true);
      final revision = hub.revision;
      await _play("a");
      // Something was just sent.
      await phone.change((settings) => settings.gridImageSize = 150);
      await phone.sync.sync();
      expect((await onHub()).listens.length, 1, reason: "along with a setting");
      expect(hub.revision, greaterThan(revision));
      syncLater();
      await _play("b");
      await phone.sync.sync();
      expect((await onHub()).listens.length, 1);
      await phone.sync.sync(leaving: true);
      expect((await onHub()).listens.length, 2);
      syncLater();
      await _play("c");
      await phone.sync.sync();
      expect((await onHub()).listens.length, 2);
      syncLater(const Duration(minutes: 10));
      await phone.sync.sync();
      expect((await onHub()).listens.length, 3);
    });

    test("cost nothing when there are no new ones", () async {
      await _play("a");
      await together();
      await sync(phone);
      hub.requests.clear();
      final revision = hub.revision;
      for (var i = 0; i < 5; i++) {
        syncLater(const Duration(minutes: 11));
        await phone.sync.sync();
      }
      expect(hub.revision, revision);
      expect(hub.requests.toSet(), {"GET /api/vault"});
    });

    test("sent by both at once are all kept", () async {
      await together();
      await tablet.use();
      await _play("tablet");
      await phone.use();
      await _play("phone");
      hub.beforeSave = () async {
        await sync(tablet);
        await phone.use();
      };
      await sync(phone);
      expect((await _played()).toSet(), {"phone", "tablet"});
      await sync(tablet);
      expect((await _played()).toSet(), {"phone", "tablet"});
    });

    test("since joining stay when joining is undone", () async {
      await _play("phone");
      await _skip("phone");
      await phone.prefs.setInt("crossfadeSeconds", 7);
      await tablet.use();
      await _play("before", syncTime.add(const Duration(seconds: 1)));
      await together();
      await tablet.use();
      await _play("since");
      await _skip("since");
      await tablet.backup.prepareUndo();
      expect(await tablet.restart(), null);
      expect(tablet.sync.enabled, isFalse);
      expect(await _played(), ["phone", "before", "since"]);
      expect((await _skips()).keys, unorderedEquals(["phone", "since"]));
      // Undoing that too.
      await _play("later", syncTime.add(const Duration(minutes: 1)));
      await tablet.backup.prepareUndo();
      await tablet.restart();
      expect((await _played()).last, "later");
    });

    test("come in while this device's own wait, which don't go along with that", () async {
      await together();
      await _play("sent");
      await sync(phone);
      await _play("waits", syncTime.add(const Duration(seconds: 1)));
      await tablet.use();
      await _play("tablet", syncTime.add(const Duration(seconds: 2)));
      await sync(tablet);
      final revision = hub.revision;
      await phone.use();
      await phone.sync.sync();
      expect(hub.revision, revision);
      expect(await _played(), ["sent", "waits", "tablet"]);
      syncLater(const Duration(minutes: 10));
      await phone.sync.sync();
      expect((await onHub()).listens.length, 3);
    });

    test("go when leaving, also when a sync is under way", () async {
      await together();
      await sync(phone);
      await phone.prefs.setInt("crossfadeSeconds", 9);
      late Future<void> leaving;
      hub.beforeSave = () async {
        await _play("a");
        leaving = phone.sync.sync(leaving: true);
      };
      await phone.sync.sync();
      await leaving;
      expect((await onHub()).listens.length, 1);
    });

    test("aren't taken for known when they came in while the history was off", () async {
      List<Map<String, dynamic>> listens(String from, int count) => [
        for (var i = 0; i < count; i++) _listen(DateTime.utc(2026, 5, 1).add(Duration(minutes: i)), "$from$i"),
      ];
      await together();
      await tablet.use();
      await tablet.sync.setWithHistory(false);
      await _log(listens("tablet", 150));
      await phone.use();
      await _log(listens("phone", 150));
      await sync(phone);
      await tablet.use();
      await tablet.prefs.setInt("crossfadeSeconds", 5);
      await tablet.sync.sync(force: true);
      await phone.use();
      await _play("recent");
      await sync(phone);
      await tablet.use();
      await tablet.prefs.setInt("crossfadeSeconds", 6);
      await tablet.sync.sync(force: true);
      await tablet.sync.setWithHistory(true);
      await tablet.sync.sync(force: true);
      expect((await _played()).length, 301);
      await sync(phone);
      expect((await _played()).length, 301);
    });

    test("with another account stay out of it, both ways", () async {
      final others = "b" * 64;
      phone.account = others;
      await phone.use();
      await _play("theirs");
      await _skip("theirs", times: 2);
      phone.account = syncAccount;
      await phone.use();
      await _play("mine", syncTime.add(const Duration(minutes: 1)));
      await _skip("mine");
      await together();
      await sync(tablet);
      expect(await _played(), ["mine"]);
      expect(await _skips(), {"mine": 1.0});
      expect(jsonEncode((await onHub()).toJson()), isNot(contains("theirs")));
      // On the phone itself they all count, as they did.
      await phone.use();
      expect(await _played(), ["theirs", "mine"]);
      expect(await _skips(), {"theirs": 2.0, "mine": 1.0});
      // Forgotten with one account, it's forgotten there, and tells the others nothing.
      await SkipService.forget("theirs");
      await sync(phone);
      expect(jsonEncode((await onHub()).toJson()), isNot(contains("Song theirs")));
      // What came from the tablet isn't the other account's either.
      phone
        ..account = others
        ..user = (pretendUser()..id = "other");
      expect((await ListeningLogService.ofAccount(others)).listens.single["id"], "theirs");
    });

    test("from before accounts were told apart go to the first one that syncs, once", () async {
      final old = _listen(syncTime, "old");
      phone.write("listening_log.jsonl", "${jsonEncode(old)}\n");
      await together();
      await sync(tablet);
      expect(await _played(), ["old"]);
      await phone.use();
      final log = phone.file("listening_log.jsonl").readAsStringSync();
      expect(jsonDecode(log), {...old, "u": syncAccount.substring(0, 8)});
      // An older backup has it without that: still the same listen.
      expect(SettingsBackupService.mergeListens(log, "${jsonEncode(old)}\n"), log);
      expect((await ListeningLogService.ofAccount("b" * 64)).listens, isEmpty);
    });

    test("cut short within a letter don't keep the others from syncing", () async {
      final line = utf8.encode(jsonEncode({..._listen(syncTime, "b"), "n": "é"}));
      phone.file("listening_log.jsonl").writeAsBytesSync([
        ...utf8.encode("${jsonEncode(_listen(syncTime, "a"))}\n"),
        ...line.sublist(0, line.indexOf(0xc3) + 1),
      ]);
      await together();
      expect((await onHub()).listens.single["id"], "a");
    });

    test("that can't be fetched don't hold up the settings, and come later", () async {
      await _log([for (var i = 0; i < 150; i++) _listen(DateTime.utc(2026, 5, 1).add(Duration(hours: i)), "$i")]);
      await phone.sync.start(syncPassword, withKeys: true);
      await sync(phone);
      await tablet.use();
      await tablet.sync.join(syncPassword, withKeys: true);
      await tablet.restart();
      await tablet.prefs.setInt("crossfadeSeconds", 9);
      hub.broken =
          "GET /api/vault/files/${(jsonDecode(tablet.file("settings-sync/state.json").readAsStringSync()) as Map)["id"]}/";
      await tablet.sync.sync();
      await sync(phone);
      expect(phone.sync.waiting, 1);
      await tablet.use();
      hub.requests.clear();
      await tablet.sync.sync();
      expect(hub.count("GET /api/vault/files"), 0, reason: "not time and again");
      hub.broken = null;
      syncLater(const Duration(minutes: 11));
      await tablet.sync.sync();
      expect((await _played()).length, 150);
    });

    test("that couldn't be fetched are no trouble any more once they're turned off", () async {
      await _log([for (var i = 0; i < 150; i++) _listen(DateTime.utc(2026, 5, 1).add(Duration(hours: i)), "$i")]);
      await phone.sync.start(syncPassword, withKeys: true);
      await sync(phone);
      await tablet.use();
      await tablet.sync.join(syncPassword, withKeys: true);
      await tablet.restart();
      hub.broken = "GET /api/vault/files/";
      await expectLater(tablet.sync.sync(force: true), throwsA(anything));
      await tablet.sync.setWithHistory(false);
      await tablet.sync.sync(force: true);
    });

    test("that couldn't be fetched come later, also when settings were sent meanwhile", () async {
      await together();
      await tablet.use();
      await _play("mine");
      await sync(tablet);
      await sync(phone);
      for (var i = 0; i < 150; i++) {
        await _play("$i", DateTime.utc(2026, 5, 1).add(Duration(hours: i)));
      }
      // The tablet has all there is by now, and nothing new of its own after that.
      await sync(tablet);
      await sync(phone);
      hub.broken = "GET /api/vault/files/${hub.id}/";
      await tablet.use();
      await tablet.prefs.setInt("crossfadeSeconds", 9);
      final before = hub.revision;
      await tablet.sync.sync();
      expect(hub.revision, greaterThan(before));
      expect((await _played()).length, 1);
      hub.broken = null;
      hub.requests.clear();
      syncLater(const Duration(minutes: 1));
      await tablet.sync.sync();
      expect(hub.count("GET /api/vault/files"), 0, reason: "not again right away");
      syncLater(const Duration(minutes: 11));
      await tablet.sync.sync();
      expect((await _played()).length, 151);
    });

    test("that are here with another account don't hide new ones", () async {
      final listens = [for (var i = 0; i < 20; i++) _listen(syncTime.subtract(Duration(hours: i + 1)), "$i")];
      await _log(listens);
      await phone.sync.start(syncPassword, withKeys: true);
      await sync(phone);
      await tablet.use();
      await ListeningLogService.combine(listens, account: "b" * 64);
      await tablet.sync.join(syncPassword, withKeys: true);
      await tablet.restart();
      await _play("new");
      await sync(tablet);
      await sync(phone);
      expect((await _played()).length, 21);
    });

    test("that are here with another account don't hide new ones in a month's file either", () async {
      final listens = [for (var i = 0; i < 150; i++) _listen(DateTime.utc(2026, 5, 1).add(Duration(hours: i)), "$i")];
      await _log(listens);
      await phone.sync.start(syncPassword, withKeys: true);
      await sync(phone);
      await tablet.use();
      await ListeningLogService.combine(listens.sublist(0, 1), account: "b" * 64);
      await tablet.sync.join(syncPassword, withKeys: true);
      await tablet.restart();
      await sync(tablet);
      await tablet.restart();
      hub.requests.clear();
      await sync(tablet);
      expect(hub.count("GET /api/vault/files"), 0, reason: "it's known that one is another account's here");
      for (var i = 0; i < 2; i++) {
        await _play("new$i", DateTime.utc(2026, 5, 20 + i));
        await sync(tablet);
        expect((await onHub()).listens.length, i + 1);
        await tablet.restart();
      }
      // Through a file sent by this device as well.
      for (var i = 0; i < 110; i++) {
        await _play("many$i", DateTime.utc(2026, 5, 22).add(Duration(minutes: i)));
      }
      await sync(tablet);
      expect((await onHub()).months["2026-05"]!.count, 262);
      await tablet.restart();
      await _play("last", DateTime.utc(2026, 5, 25));
      hub.requests.clear();
      await sync(tablet);
      expect((await onHub()).listens.single["id"], "last");
      await tablet.restart();
      hub.requests.clear();
      await sync(tablet);
      expect(hub.count("GET /api/vault/files"), 0, reason: "nothing new, so the month isn't needed");
      await sync(phone);
      expect((await _played()).length, 263);
    });

    test("are noted with the account they were with", () async {
      final play = FinampHistoryItem(
        item: FinampQueueItem(
          item: MediaItem(id: "a", title: "A", extras: {"itemJson": _song("a").toJson(setOffline: false)}),
          source: QueueItemSource.rawId(
            type: QueueItemSourceType.unknown,
            name: const QueueItemSourceName(type: QueueItemSourceNameType.preTranslated),
            id: "x",
          ),
        ),
        startTime: syncTime,
        endTime: syncTime.add(const Duration(minutes: 3)),
      );
      ListeningLogService.record(play);
      expect((await ListeningLogService.load()).single.account, syncAccount.substring(0, 8));
    });

    test("leave room for a new recording", () async {
      for (var i = 0; i < 295; i++) {
        phone.write("dj-station-ids/${i.toRadixString(16).padLeft(64, "0")}.wav", "sound $i");
      }
      await phone.sync.start(syncPassword, withKeys: true);
      final recording = "dj-station-ids/${"f" * 64}.wav";
      phone.write(recording, "new");
      await _log([for (var i = 0; i < 300; i++) _listen(DateTime.utc(2026, 1, 1, 12).add(Duration(days: i)), "$i")]);
      await sync(phone);
      expect((phone.sync.leftOut, phone.sync.problem), (0, null));
      final contents = await (await SettingsVault.unlock(hub.payload!, syncPassword)).open(hub.payload!) as Map;
      expect(contents["settings"] as Map, contains("f/$recording"));
      expect((await onHub()).months, isEmpty);
      // Once there's room, they follow.
      for (var i = 0; i < 20; i++) {
        phone.file("dj-station-ids/${i.toRadixString(16).padLeft(64, "0")}.wav").deleteSync();
      }
      await sync(phone);
      expect((await onHub()).months.length, 10);
    });

    test("that are too many files for the hub don't hold up the settings", () async {
      for (var i = 0; i < 295; i++) {
        phone.write("dj-station-ids/${i.toRadixString(16).padLeft(64, "0")}.wav", "sound $i");
      }
      await phone.sync.start(syncPassword, withKeys: true);
      await _log([for (var i = 0; i < 300; i++) _listen(DateTime.utc(2026, 1, 1, 12).add(Duration(days: i)), "$i")]);
      await phone.prefs.setInt("crossfadeSeconds", 9);
      await sync(phone);
      expect(phone.sync.problem, null);
      final contents = await (await SettingsVault.unlock(hub.payload!, syncPassword)).open(hub.payload!) as Map;
      expect((contents["settings"] as Map)["p/crossfadeSeconds"], isNotNull);
      expect((await onHub()).months, isEmpty);
    });

    test("made while sending are sent the next time", () async {
      await together();
      await _play("a");
      hub.beforeSave = () => _play("b", syncTime.add(const Duration(minutes: 1)));
      await sync(phone);
      expect((await onHub()).listens.length, 1);
      await phone.sync.sync(leaving: true);
      expect((await onHub()).listens.length, 2);
    });

    test("in a month that the hub lost, or that was damaged, are sent again", () async {
      await _log([for (var i = 0; i < 150; i++) _listen(DateTime.utc(2026, 5, 1).add(Duration(hours: i)), "$i")]);
      await together();
      final month = (await onHub()).months.values.single.name;
      hub.files.remove(month);
      await _play("new");
      await sync(phone);
      // Told apart by the hub's list or when asked for, in one go or two.
      await phone.sync.sync(force: true);
      expect((await onHub()).months["2026-05"]!.count, 150);
      expect(hub.files, contains((await onHub()).months["2026-05"]!.name));

      hub.files[(await onHub()).months["2026-05"]!.name] = Uint8List(100);
      final third = PretendDevice("third", await root.createTemp("third-"), hub);
      await third.use();
      await third.sync.join(syncPassword, withKeys: true);
      await third.restart();
      await sync(third);
      expect(third.sync.problem, null);
      expect(await _played(), ["new"]);
      await sync(phone);
      expect((await _played()).length, 151);
    });

    test("lost here come back", () async {
      await _log([for (var i = 0; i < 150; i++) _listen(DateTime.utc(2026, 5, 1).add(Duration(hours: i)), "$i")]);
      await _play("recent");
      await together();
      phone.file("listening_log.jsonl").deleteSync();
      await phone.restart();
      await sync(phone);
      expect((await _played()).length, 151);
    });

    test("that can't be read don't hold up the settings, nor does a damaged line", () async {
      await together();
      phone.write("listening_log.jsonl", '${jsonEncode(_listen(syncTime, "a"))}\n{"t":17');
      await phone.restart();
      await sync(phone);
      expect((await onHub()).listens.single["id"], "a");
      phone.file("listening_log.jsonl").deleteSync();
      Directory("${phone.folder.path}/listening_log.jsonl").createSync();
      await _hear("x");
      await phone.prefs.setInt("crossfadeSeconds", 9);
      // Asked for by hand, it says so, but only after the settings went.
      await expectLater(sync(phone), throwsA(anything));
      await sync(tablet);
      await tablet.restart();
      expect(await tablet.prefs.getInt("crossfadeSeconds"), 9);
    });

    test("stay on the device when they're not to be combined, and those of others stay on the hub", () async {
      await _play("phone");
      await together();
      await tablet.use();
      await tablet.sync.setWithHistory(false);
      await _play("tablet");
      await _skip("tablet");
      await tablet.prefs.setInt("crossfadeSeconds", 5);
      await sync(tablet);
      expect((await onHub()).listens.single["id"], "phone");
      expect((await onHub()).skips, isEmpty);
      await phone.use();
      await _play("later", syncTime.add(const Duration(minutes: 1)));
      await sync(phone);
      await sync(tablet);
      expect(await _played(), ["phone", "tablet"]);
      // Kept over a restart, and back on it catches up.
      await tablet.restart();
      expect(tablet.sync.withHistory, isFalse);
      await tablet.sync.setWithHistory(true);
      await sync(tablet);
      expect(await _played(), ["phone", "tablet", "later"]);
      await sync(phone);
      expect(await _played(), ["phone", "tablet", "later"]);
    });

    test("go along to a new password", () async {
      await _log([for (var i = 0; i < 150; i++) _listen(DateTime.utc(2026, 5, 1).add(Duration(hours: i)), "$i")]);
      await together();
      await phone.sync.start("another password", withKeys: true);
      await sync(phone);
      final vault = await SettingsVault.unlock(hub.payload!, "another password");
      final contents = await vault.open(hub.payload!) as Map<String, dynamic>;
      final month = SyncedHistory.fromJson(contents["history"] as Map<String, dynamic>).months["2026-05"]!;
      expect((await SyncedHistory.unpack(await vault.openFile(month.name, hub.files[month.name]!))).length, 150);
    });

    test("the hub has no room for don't hold up the settings", () async {
      await together();
      await _log([for (var i = 0; i < 150; i++) _listen(DateTime.utc(2026, 5, 1).add(Duration(hours: i)), "$i")]);
      hub.largestFile = 10;
      await phone.prefs.setInt("crossfadeSeconds", 9);
      await sync(phone);
      await sync(tablet);
      expect(tablet.sync.waiting, 1);
    });

    test("can't be read by the hub", () async {
      await _log([for (var i = 0; i < 150; i++) _listen(DateTime.utc(2026, 5), "secret$i")]);
      await together();
      for (final contents in [hub.payload!, ...hub.files.values]) {
        expect(latin1.decode(contents), isNot(contains("secret")));
        expect(() => gzip.decode(contents), throwsA(anything));
      }
    });
  });

  group("skips", () {
    test("add up, however often they're exchanged", () async {
      await _skip("a", times: 3);
      await tablet.use();
      await _skip("a", times: 2);
      await _skip("b");
      await together();
      for (var i = 0; i < 3; i++) {
        await sync(tablet);
        await sync(phone);
      }
      expect(await _skips(), {"a": 5.0, "b": 1.0});
      await _skip("a");
      await sync(phone);
      await sync(tablet);
      expect(await _skips(), {"a": 6.0, "b": 1.0});
      await tablet.restart();
      expect(await _skips(), {"a": 6.0, "b": 1.0});
      // At this time of day too.
      final record = (await SkipService.atHour(DateTime.now())).firstWhere((record) => record.trackId == "a");
      expect(record.hourWeight(listeningHour(DateTime.now().hour), DateTime.now()), closeTo(6, 0.1));
    });

    test("don't go back and forth forever", () async {
      await _skip("a", times: 3);
      await tablet.use();
      // Its tags changed in between.
      await SkipService.recordSkip(trackId: "a", name: "Another name", artist: null, artistKey: "key");
      await together();
      await sync(tablet);
      await sync(phone);
      final revision = hub.revision;
      for (final device in [tablet, phone, tablet, phone]) {
        await device.use();
        await device.restart();
        await sync(device);
      }
      expect(hub.revision, revision);
    });

    test("forgotten on one device are forgotten on all, also those that arrive later", () async {
      await _skip("a", times: 3);
      await _skip("b");
      await together();
      await tablet.use();
      await _skip("a");
      await phone.use();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await SkipService.forget("a");
      await sync(phone);
      await sync(tablet);
      expect(await _skips(), {"b": 1.0});
      await sync(phone);
      expect(await _skips(), {"b": 1.0});

      // Skipped again, it counts from there, on both.
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await _skip("a", times: 2);
      for (var i = 0; i < 2; i++) {
        await sync(phone);
        await sync(tablet);
        expect(await _skips(), {"a": 2.0, "b": 1.0});
      }
    });

    test("made after they were forgotten elsewhere, unknowingly, count once", () async {
      await tablet.use();
      await _skip("a", times: 4);
      await together();
      await SkipService.forget("a");
      await tablet.use();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await _skip("a");
      await sync(phone);
      await sync(tablet);
      expect(await _skips(), {"a": 1.0});
      await sync(phone);
      expect(await _skips(), {"a": 1.0});
    });

    test("can all be forgotten at once", () async {
      await _skip("a");
      await together();
      await tablet.use();
      await _skip("only here");
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await phone.use();
      await SkipService.forgetAll();
      await sync(phone);
      await sync(tablet);
      expect(await _skips(), isEmpty);
      await tablet.restart();
      await _skip("a", times: 2);
      await sync(tablet);
      await sync(phone);
      expect(await _skips(), {"a": 2.0});
    });

    test("read by two at once are still one device's", () async {
      final now = DateTime.now().millisecondsSinceEpoch;
      phone.write("skips.json", '[{"id":"a","n":"A","c":3,"t":$now}]');
      await phone.restart();
      await Future.wait([SkipService.chanceToPlay(), _skip("a"), SkipService.often(), _skip("a")]);
      final owners = {
        for (final song in jsonDecode(phone.file("skips.json").readAsStringSync()) as List) (song as Map)["o"],
      };
      expect(owners.single, "${await phone.prefs.getString("skipsDevice")}:${syncAccount.substring(0, 8)}");
      await together();
      await sync(tablet);
      await sync(phone);
      expect(await _skips(), {"a": 5.0});
    });

    test("from before devices were told apart are the first account's, also after a restart", () async {
      phone.write("skips.json", '[{"id":"a","n":"A","c":3,"t":${DateTime.now().millisecondsSinceEpoch}}]');
      await together();
      expect(await _skips(), {"a": 3.0});
      final others = "b" * 64;
      phone.account = others;
      await phone.restart();
      expect(phone.file("skips.json").readAsStringSync(), contains(":${syncAccount.substring(0, 8)}"));
      final shared = await SkipService.combine(const [], ofAccount: others, now: DateTime.now());
      expect(shared!.all, isEmpty);
    });

    test("from before are only shared once it's saved whose they are", () async {
      phone.write("skips.json", '[{"id":"a","n":"A","c":3,"t":${DateTime.now().millisecondsSinceEpoch}}]');
      await phone.restart();
      final saved = <bool>[];
      await Future.wait([
        for (var i = 0; i < 3; i++)
          SkipService.combine(
            const [],
            ofAccount: syncAccount,
            now: DateTime.now(),
          ).then((_) => saved.add(phone.file("skips.json").readAsStringSync().contains(syncAccount.substring(0, 8)))),
      ]);
      expect(saved, [true, true, true]);
    });

    test("count for the account in use, also when that changes while the app runs", () async {
      await _skip("a");
      final others = "b" * 64;
      phone.account = others;
      await _skip("a");
      await _skip("b");
      expect(await _skips(), {"a": 2.0, "b": 1.0});
      final theirs = await SkipService.combine(const [], ofAccount: others, now: DateTime.now());
      expect([for (final song in theirs!.all) (song as Map)["id"]], ["a", "b"]);
      // A sync that began before the switch has nothing to do with these.
      expect(await SkipService.combine(const [], ofAccount: syncAccount, now: DateTime.now()), null);
      expect(await PlayedRecently.combine(const {}, ofAccount: syncAccount), null);
      phone.account = syncAccount;
      final mine = await SkipService.combine(const [], ofAccount: syncAccount, now: DateTime.now());
      expect([for (final song in mine!.all) (song as Map)["id"]], ["a"]);
    });

    test("of a song that was only forgotten elsewhere have its name", () async {
      await _skip("a");
      await SkipService.forget("a");
      await together();
      await tablet.use();
      await _skip("a");
      final record = (await SkipService.often()).single;
      expect((record.name, record.artist), ("Song a", "Artist"));
    });

    test("never go back to what a device had before", () async {
      Map<String, Object> from(String device, int count, Duration ago) => {
        "id": "a",
        "n": "A",
        "d": {
          "$device:${syncAccount.substring(0, 8)}": {
            "c": count,
            "t": DateTime.now().subtract(ago).millisecondsSinceEpoch,
          },
        },
      };
      Future<void> combine(Map<String, Object> skips) =>
          SkipService.combine([skips], ofAccount: syncAccount, now: DateTime.now());
      await combine(from("x", 3, Duration.zero));
      await combine(from("x", 1, const Duration(hours: 1)));
      expect(await _skips(), {"a": 3.0});
      await combine(from("y", 2, const Duration(minutes: 1)));
      expect(await _skips(), {"a": 5.0});
    });

    test("from before devices were told apart count, once when both have the same backup", () async {
      final old = jsonEncode([
        {"id": "a", "n": "Song", "ar": "Artist", "c": 4, "t": DateTime.now().millisecondsSinceEpoch},
      ]);
      phone.write("skips.json", old);
      tablet.write("skips.json", old);
      expect(await _skips(), {"a": 4.0});
      await _skip("a");
      expect(await _skips(), {"a": 5.0});
      await together();
      expect(await _skips(), {"a": 5.0});
      await tablet.use();
      expect(await _skips(), {"a": 5.0});
    });

    test("in a backup from another device stay that device's", () async {
      await _skip("a", times: 2);
      await together();
      await tablet.use();
      tablet.write("skips.json", phone.file("skips.json").readAsStringSync());
      await tablet.restart();
      expect(await _skips(), {"a": 2.0});
      await _skip("a");
      await sync(tablet);
      await sync(phone);
      expect(await _skips(), {"a": 3.0});
    });

    test("that can't be read stay out of it, and nothing is saved over them", () async {
      await _skip("a");
      await together();
      await sync(tablet);
      final file = tablet.file("skips.json");
      Process.runSync("chmod", ["000", file.path]);
      await tablet.restart();
      await _hear("x");
      await sync(tablet);
      Process.runSync("chmod", ["600", file.path]);
      expect(await _skips(), {"a": 1.0});
      expect((await onHub()).skips.length, 1);
    }, skip: Platform.isWindows);
  });

  group("songs heard lately", () {
    Future<List<String>> blocked() async {
      await PlayedRecently.ensureLoaded();
      return [for (final song in PlayedRecently.blocking) song.id.raw];
    }

    test("on one device aren't repeated on another", () async {
      await together();
      await _hear("a");
      syncLater();
      await tablet.use();
      await PlayedRecently.setOn(true);
      await _hear("b");
      await sync(phone);
      await sync(tablet);
      expect(await blocked(), ["a", "b"]);
      final tracks = [_song("a"), _song("b"), _song("c")];
      expect(PlayedRecently.filter(tracks).tracks.single.id.raw, "c");
      // Old ones go on both, without another round for that.
      await sync(phone);
      final revision = hub.revision;
      syncLater(const Duration(hours: 73));
      await phone.restart();
      await sync(phone);
      expect(hub.revision, revision);
      await tablet.use();
      expect(await blocked(), isEmpty);
    });

    test("after they were forgotten by a clock that's ahead still count", () async {
      await together();
      syncLater(const Duration(minutes: 30));
      await _hear("ahead");
      await sync(phone);
      syncTime = syncTime.subtract(const Duration(minutes: 30));
      await tablet.use();
      await PlayedRecently.setOn(true);
      await sync(tablet);
      expect(await blocked(), ["ahead"]);
      await PlayedRecently.clear();
      await PlayedRecently.clear();
      await _hear("next");
      await sync(tablet);
      expect(await blocked(), ["next"]);
      await sync(phone);
      await PlayedRecently.setOn(true);
      expect(await blocked(), ["next"]);
      // And can be forgotten again before the other clock's time has come.
      syncLater();
      await tablet.use();
      await PlayedRecently.clear();
      await sync(tablet);
      expect(await blocked(), isEmpty);
      await sync(phone);
      expect(await blocked(), isEmpty);
    });

    test("don't stay away for good after a clock that's far ahead", () async {
      await phone.use();
      syncLater(const Duration(days: 365));
      await PlayedRecently.clear();
      syncTime = syncTime.subtract(const Duration(days: 365));
      await PlayedRecently.setOn(true);
      await _hear("a");
      expect(await blocked(), ["a"]);
      await phone.restart();
      expect(await blocked(), ["a"]);
      syncLater(const Duration(days: 4));
      expect(await blocked(), isEmpty);
    });

    test("don't come back when the app ended while they were forgotten", () async {
      await PlayedRecently.setOn(true);
      await _hear("a");
      final key = "playedRecentlyPlays_$syncAccount";
      final plays = (await phone.prefs.getString(key))!;
      syncLater();
      await PlayedRecently.clear();
      await phone.prefs.setString(key, plays);
      await phone.restart();
      expect(await blocked(), isEmpty);
    });

    test("while they're being combined still go", () async {
      await together();
      await tablet.use();
      await _hear("tablet");
      await sync(tablet);
      await phone.use();
      final saving = PlayedRecently.combine((await onHub()).heard, ofAccount: syncAccount);
      await _hear("meanwhile");
      final combined = (await saving)!;
      expect(combined.changes == PlayedRecently.changes, jsonEncode(combined.all).contains("meanwhile"));
    });

    test("since joining stay when joining is undone", () async {
      await phone.prefs.setInt("crossfadeSeconds", 7);
      await tablet.use();
      await _hear("before");
      await together();
      await tablet.use();
      syncLater();
      await _hear("since");
      await tablet.backup.prepareUndo();
      await tablet.restart();
      expect(await tablet.prefs.getInt("crossfadeSeconds"), null);
      await PlayedRecently.setOn(true);
      expect(await blocked(), ["before", "since"]);
    });

    test("and forgotten on one play again on all", () async {
      await _hear("a");
      await together();
      await tablet.use();
      await PlayedRecently.setOn(true);
      await sync(tablet);
      expect(await blocked(), ["a"]);
      await phone.use();
      syncLater();
      await PlayedRecently.clear();
      await sync(phone);
      await sync(tablet);
      expect(await blocked(), isEmpty);
      await tablet.restart();
      expect(await blocked(), isEmpty);
      syncLater();
      await _hear("a");
      expect(await blocked(), ["a"]);
    });
  });

  group("starting the app", () {
    test("makes changes from other devices right away", () async {
      await together();
      await phone.prefs.setInt("crossfadeSeconds", 9);
      await sync(phone);
      await tablet.use();
      expect(await tablet.restart(online: true), null);
      expect(await tablet.prefs.getInt("crossfadeSeconds"), 9);
      expect(tablet.sync.waiting, 0);
      hub.requests.clear();
      await sync(tablet);
      expect(hub.requests, ["GET /api/vault"], reason: "it was fetched already, and there's nothing to send");
    });

    test("doesn't take over what was changed here while offline, which is sent instead", () async {
      await together();
      await phone.prefs.setInt("crossfadeSeconds", 9);
      await sync(phone);
      syncLater();
      await tablet.use();
      hub.down = true;
      await tablet.prefs.setInt("crossfadeSeconds", 3);
      await tablet.sync.sync();
      hub.down = false;
      syncLater();
      await tablet.restart(online: true);
      expect(await tablet.prefs.getInt("crossfadeSeconds"), 3);
      await sync(tablet);
      await sync(phone);
      expect(phone.sync.waiting, 1);
    });

    test("doesn't wait for a hub that's slow or gone, and changes nothing once it does answer", () async {
      await together();
      await phone.prefs.setInt("crossfadeSeconds", 9);
      await sync(phone);
      await tablet.use();
      hub.down = true;
      expect(await tablet.restart(online: true), null);
      hub
        ..down = false
        ..delay = const Duration(milliseconds: 900);
      final waited = Stopwatch()..start();
      final state = tablet.file("settings-sync/state.json").readAsStringSync();
      expect(await tablet.restart(online: true), null);
      expect(waited.elapsedMilliseconds, lessThan(850));
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(tablet.file("settings-sync/state.json").readAsStringSync(), state);
      expect(await tablet.prefs.getInt("crossfadeSeconds"), isNot(9));
      hub.delay = null;
      await sync(tablet);
      expect(tablet.sync.waiting, 1);
    });

    test("asks nothing with the sync off, offline, with another account, or while joining", () async {
      await phone.restart(online: true);
      expect(hub.requests, isEmpty);
      await together();
      hub.requests.clear();
      await phone.change((settings) => settings.isOffline = true);
      await phone.restart(online: true);
      expect(hub.requests, isEmpty);
      await phone.change((settings) => settings.isOffline = false);
      phone.user = pretendUser()..id = "other";
      await phone.restart(online: true);
      expect(hub.requests, isEmpty);
      phone.user = pretendUser();
      await phone.sync.load();
      await phone.sync.join(syncPassword, withKeys: true);
      hub.requests.clear();
      await phone.restart(online: true);
      expect(hub.requests, isEmpty);
    });

    test("leaves settings from a newer version, or under another password, alone", () async {
      await together();
      phone.build = 999;
      await phone.prefs.setInt("crossfadeSeconds", 9);
      await sync(phone);
      await tablet.use();
      await tablet.restart(online: true);
      expect(await tablet.prefs.getInt("crossfadeSeconds"), isNot(9));
      tablet.build = 999;
      await phone.use();
      await phone.sync.start("another password", withKeys: true);
      await tablet.use();
      await tablet.restart(online: true);
      expect(await tablet.prefs.getInt("crossfadeSeconds"), isNot(9));
      await sync(tablet);
      expect(tablet.sync.problem, SettingsSyncProblem.passwordChanged);
    });
  });

  group("lists", () {
    final choices = "listeningChoices.$syncAccount";
    Map<String, Object> rest(String artist) => {
      "key": "artist:$artist",
      "name": artist,
      "until": "9999-01-01T00:00:00.000Z",
      "artist": true,
    };
    Future<void> block(PretendDevice device, List<String> artists, {bool? everywhere}) => device.prefs.setString(
      choices,
      jsonEncode({
        "everywhere": everywhere ?? false,
        "rests": [for (final artist in artists) rest(artist)],
        "transitions": <String, String>{},
      }),
    );
    Future<Set<String>> blocked(PretendDevice device) async => {
      for (final rest in (jsonDecode((await device.prefs.getString(choices))!) as Map)["rests"] as List<dynamic>)
        (rest as Map)["name"] as String,
    };
    Future<void> exchange() async {
      for (final device in [phone, tablet, phone]) {
        await sync(device);
        await device.restart();
        await sync(device);
      }
    }

    test("artists blocked on two devices are blocked on both, and one unblocked goes everywhere", () async {
      await block(phone, ["Old"]);
      await together();
      await block(phone, ["Old", "Phone"]);
      await tablet.use();
      await block(tablet, ["Old", "Tablet"], everywhere: true);
      await exchange();
      expect(await blocked(phone), {"Old", "Phone", "Tablet"});
      await tablet.use();
      expect(await blocked(tablet), {"Old", "Phone", "Tablet"});
      await phone.use();
      expect((jsonDecode((await phone.prefs.getString(choices))!) as Map)["everywhere"], isTrue);

      syncLater();
      await block(phone, ["Phone", "Tablet"], everywhere: true);
      await exchange();
      await tablet.use();
      expect(await blocked(tablet), {"Phone", "Tablet"});
    });

    test("artists blocked before joining stay blocked", () async {
      await block(phone, ["Phone"]);
      await tablet.use();
      await block(tablet, ["Tablet"]);
      await together();
      await exchange();
      expect(await blocked(phone), {"Phone", "Tablet"});
    });

    test("mood notes, song transitions and DJ voices too", () async {
      final notes = "aiDjMoodNotes_$syncAccount", voices = "djVoiceStations.$syncAccount";
      Map<String, Object> note(String id, int at) => {"id": id, "title": id, "artist": "", "request": "calm", "at": at};
      await together();
      await phone.prefs.setString(notes, jsonEncode([note("a", 2)]));
      await phone.prefs.setString(choices, '{"everywhere":false,"rests":[],"transitions":{"x":"gapless"}}');
      await phone.prefs.setString(voices, '{"rock":{"mode":"every","volume":0.3}}');
      await tablet.use();
      await tablet.prefs.setString(notes, jsonEncode([note("b", 1)]));
      await tablet.prefs.setString(choices, '{"everywhere":false,"rests":[],"transitions":{"y":"shortFade"}}');
      await tablet.prefs.setString(voices, '{"jazz":{"mode":"hour","volume":0.9}}');
      await exchange();
      expect(
        [for (final note in jsonDecode((await phone.prefs.getString(notes))!) as List) (note as Map)["id"]],
        ["b", "a"],
      );
      expect((jsonDecode((await phone.prefs.getString(choices))!) as Map)["transitions"], {
        "x": "gapless",
        "y": "shortFade",
      });
      expect(jsonDecode((await phone.prefs.getString(voices))!), {
        "rock": {"mode": "every", "volume": 0.3},
        "jazz": {"mode": "hour"},
      });
      // Another mode for a station leaves how loud the DJ is there.
      syncLater();
      await tablet.use();
      await tablet.prefs.setString(voices, '{"rock":{"mode":"hour","volume":0.6},"jazz":{"mode":"hour","volume":0.9}}');
      await exchange();
      expect((jsonDecode((await phone.prefs.getString(voices))!) as Map)["rock"], {"mode": "hour", "volume": 0.3});
    });

    test("that were damaged or lost come back, instead of being emptied everywhere", () async {
      await block(phone, ["Artist"]);
      await together();
      await phone.prefs.setString(choices, "{damaged");
      await exchange();
      expect(await blocked(phone), {"Artist"});
      await phone.prefs.remove(choices);
      await exchange();
      expect(await blocked(phone), {"Artist"});
      await tablet.use();
      expect(await blocked(tablet), {"Artist"});
    });

    group("synced as a whole by version 1.6.111", () {
      Object? json(String? value) => value == null ? null : SettingsBackupService.preferenceToJson(value);

      /// Has [device] as that version left it, when it and the hub last agreed on a list with [agreed].
      Future<void> asBefore(PretendDevice device, List<String> agreed) async {
        final file = device.file("settings-sync/state.json");
        final state = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
        for (final part in ["settings", "agreed", "edits"]) {
          (state[part] as Map<String, dynamic>).removeWhere((key, _) => key.startsWith("i/"));
        }
        final now = await device.prefs.getString(choices);
        await block(device, agreed);
        final whole = json(await device.prefs.getString(choices));
        if (now != null) await device.prefs.setString(choices, now);
        final digest = SettingsSyncMerge.digest(whole);
        (state["agreed"] as Map)["p/$choices"] = [digest, digest];
        (state["settings"] as Map)["p/$choices"] = {
          "v": whole,
          "t": syncTime.subtract(const Duration(hours: 1)).millisecondsSinceEpoch,
          "d": "someone",
        };
        file.writeAsStringSync(jsonEncode(state));
      }

      /// Has the hub as that version leaves it, with a list with [artists].
      Future<void> hubBefore(List<String> artists) async {
        final vault = await SettingsVault.unlock(hub.payload!, syncPassword);
        final contents = await vault.open(hub.payload!) as Map<String, dynamic>;
        final own = await inHand!.prefs.getString(choices);
        await block(inHand!, artists);
        final settings = (contents["settings"] as Map<String, dynamic>)
          ..removeWhere((key, _) => key.startsWith("i/"))
          ..["p/$choices"] = {
            "v": json(await inHand!.prefs.getString(choices)),
            "t": syncTime.millisecondsSinceEpoch,
            "d": "someone",
          };
        if (own != null) await inHand!.prefs.setString(choices, own);
        hub
          ..payload = await vault.seal({"build": 320, "settings": settings})
          ..revision += 1;
      }

      setUp(() async {
        await block(phone, ["Old", "Kept"]);
        await together();
        await tablet.use();
      });

      test("what was changed there arrives, what was removed goes", () async {
        await asBefore(tablet, ["Old", "Kept"]);
        await hubBefore(["Kept", "New"]);
        await tablet.restart();
        await sync(tablet);
        expect(tablet.sync.waiting, 2);
        await tablet.restart();
        expect(await blocked(tablet), {"Kept", "New"});
        final revision = hub.revision;
        await sync(tablet);
        expect(hub.revision, revision);
      });

      test("the same when it had arrived before the update, and at the start", () async {
        // The hub's list was fetched, but not taken over yet.
        await asBefore(tablet, ["Kept", "New"]);
        final file = tablet.file("settings-sync/state.json");
        final state = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
        final own = SettingsSyncMerge.digest(json(await tablet.prefs.getString(choices)));
        (state["agreed"] as Map)["p/$choices"] = [own, own];
        file.writeAsStringSync(jsonEncode(state));
        await hubBefore(["Kept", "New"]);
        await tablet.restart(online: true);
        expect(await blocked(tablet), {"Kept", "New"});
      });

      test("what was removed or added here just before the update goes everywhere", () async {
        await block(tablet, ["Kept", "Here"]);
        await asBefore(tablet, ["Old", "Kept"]);
        await hubBefore(["Old", "Kept"]);
        await tablet.restart();
        await sync(tablet);
        await tablet.restart();
        await sync(tablet);
        expect(await blocked(tablet), {"Kept", "Here"});
        await sync(phone);
        await phone.restart();
        expect(await blocked(phone), {"Kept", "Here"});
      });

      test("changes by a device that updated first win from what's still here", () async {
        await phone.use();
        await block(phone, ["Kept"]);
        await sync(phone);
        await tablet.use();
        await asBefore(tablet, ["Old", "Kept"]);
        syncLater(const Duration(days: 1));
        await tablet.restart();
        await sync(tablet);
        await tablet.restart();
        expect(await blocked(tablet), {"Kept"});
      });

      test("joining takes them too", () async {
        await hubBefore(["Kept", "New"]);
        final third = PretendDevice("third", await root.createTemp("third-"), hub);
        await third.use();
        await third.sync.join(syncPassword, withKeys: true);
        await third.restart();
        expect(await blocked(third), {"Kept", "New"});
      });
    });
  });

  test("what's already here is what the hub gets for its settings too", () async {
    // Turned on before there was a history to sync: it joins in by itself.
    await _play("a");
    await phone.sync.start(syncPassword, withKeys: true);
    final file = phone.file("settings-sync/state.json");
    final state = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>
      ..remove("withHistory")
      ..remove("months");
    file.writeAsStringSync(jsonEncode(state));
    await phone.restart();
    expect(phone.sync.withHistory, isTrue);
    await sync(phone);
    expect((await onHub()).listens.single["id"], "a");
    expect(FinampSettingsHelper.finampSettings.isOffline, isFalse);
  });
}
