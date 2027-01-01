import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

/// One synced setting as the server hub has it: [value] is null once it was removed, so that other devices remove it too.
class SyncedSetting {
  const SyncedSetting(this.value, {required this.changed, required this.device});

  factory SyncedSetting.fromJson(Map<String, dynamic> json) =>
      SyncedSetting(json["v"] as Object?, changed: json["t"] as int, device: json["d"] as String);

  final Object? value;

  /// When, in milliseconds by the hub's clock: the devices' own clocks can differ.
  final int changed;
  final String device;

  Map<String, Object?> toJson() => {"v": value, "t": changed, "d": device};
}

/// How a setting was when this device and the hub last agreed on it. The two sides are kept apart, as the app can store
/// a value taken over from the hub in a slightly different way: that isn't a change by the user.
typedef AgreedSetting = ({String hub, String here});

/// A change on this device that isn't on the hub yet, and when it was noticed by this device's clock.
typedef SettingEdit = ({String value, int noticed});

/// What to do after comparing this device with the hub.
class SettingsSyncPlan {
  const SettingsSyncPlan({required this.settings, required this.agreed, required this.send});

  /// The hub's settings with this device's newer ones.
  final Map<String, SyncedSetting> settings;

  /// What's agreed on once [settings] is saved on the hub.
  final Map<String, AgreedSetting> agreed;

  /// Whether [settings] has something the hub doesn't.
  final bool send;
}

/// The rules of the settings sync, apart from where anything is stored.
///
/// Settings are told apart by a key: "p/" a preference, "s/" a field of the main settings, "f/" a file, "l/" a smart
/// playlist.
abstract final class SettingsSyncMerge {
  /// Not a digest of anything: the hub's value hasn't been taken over yet.
  static const notTaken = "?";

  /// Short for a value, to see whether it's still the same. Empty when there's none.
  static String digest(Object? value) =>
      value == null ? "" : base64Url.encode(sha256.convert(utf8.encode(jsonEncode(value))).bytes.sublist(0, 12));

  /// Every device has each of these, at least with its default.
  static bool _always(String key) => key.startsWith("s/");

  /// Takes settings that are new in an update of the app as they are, as they didn't come from the user: they aren't
  /// sent, and another device's choice replaces them.
  static void takeNew({
    required Map<String, Object> local,
    required Map<String, AgreedSetting> agreed,
    required bool Function(String key) synced,
  }) {
    for (final key in local.keys) {
      if (_always(key) && synced(key)) agreed.putIfAbsent(key, () => (hub: "", here: digest(local[key])));
    }
  }

  /// For settings that weren't synced here for a while: where the hub's changed meanwhile, those are to be taken over,
  /// instead of the ones here coming back as if they were new.
  static void takeHubs({
    required Map<String, Object> local,
    required Map<String, SyncedSetting> hub,
    required Map<String, AgreedSetting> agreed,
    required bool Function(String key) these,
  }) {
    for (final MapEntry(:key, value: setting) in hub.entries) {
      // Removed elsewhere, but never the same as here: this device's own.
      if (setting.value == null && !agreed.containsKey(key)) continue;
      if (!these(key) || digest(setting.value) == (agreed[key]?.hub ?? notTaken)) continue;
      agreed[key] = (hub: notTaken, here: digest(local[key]));
    }
  }

  /// For settings that another account may have changed here: the [hub]'s are to be taken over. Those that only this
  /// device has stay here, unless they're to be [shared].
  static void restoreHubs({
    required Map<String, Object> local,
    required Map<String, SyncedSetting> hub,
    required Map<String, AgreedSetting> agreed,
    required bool Function(String key) these,
    required bool shared,
  }) {
    for (final key in {...local.keys, ...hub.keys, ...agreed.keys}.where(these)) {
      if (hub[key]?.value != null) {
        agreed[key] = (hub: notTaken, here: digest(local[key]));
      } else if (shared) {
        agreed.remove(key);
      } else {
        agreed[key] = (hub: "", here: digest(local[key]));
      }
    }
  }

  /// What the user has changed here since [agreed], with when each was first noticed.
  static Map<String, SettingEdit> edits({
    required Map<String, Object> local,
    required Map<String, AgreedSetting> agreed,
    required Map<String, SettingEdit> earlier,
    required bool Function(String key) synced,
    required int now,
  }) {
    final edits = <String, SettingEdit>{};
    for (final key in {...local.keys, ...agreed.keys}.where(synced)) {
      final value = digest(local[key]);
      if (value == (agreed[key]?.here ?? "")) continue;
      final before = earlier[key];
      edits[key] = before != null && before.value == value ? before : (value: value, noticed: now);
    }
    return edits;
  }

  /// Merges this device's settings with the [hub]'s. What was changed on one side goes to the other; changed on both,
  /// the newest wins. [clock] is how far the hub's clock is ahead of this device's.
  static SettingsSyncPlan plan({
    required Map<String, Object> local,
    required Map<String, SyncedSetting> hub,
    required Map<String, AgreedSetting> agreed,
    required Map<String, SettingEdit> edits,
    required bool Function(String key) synced,
    required String device,
    required int clock,
  }) {
    final settings = {...hub};
    final next = {
      // Not synced here for now: remembered, or they'd look new later.
      for (final MapEntry(:key, :value) in agreed.entries)
        if (!synced(key)) key: value,
    };
    var send = false;
    for (final key in {...local.keys, ...hub.keys, ...agreed.keys}.where(synced)) {
      final here = digest(local[key]), there = digest(hub[key]?.value);
      if (here == there) {
        if (here.isNotEmpty) next[key] = (hub: there, here: here);
        continue;
      }
      final before = agreed[key];
      final edit = edits[key];
      final edited = here != (before?.here ?? "");
      final changedThere = there != (before?.hub ?? "");
      final time = edit == null ? 0 : edit.noticed + clock, last = hub[key]?.changed ?? 0;
      if (edited && edit != null && (!changedThere || time >= last)) {
        // Never back in time, so that settings from an old backup of the hub can be told by it.
        settings[key] = SyncedSetting(local[key], changed: max(time, last + 1), device: device);
        // Gone on both sides, there's nothing left to keep track of.
        if (here.isNotEmpty) next[key] = (hub: here, here: here);
        send = true;
      } else {
        // An edit that lost isn't one any more, or it would come back as a new one. The hub's value is still to be
        // taken over, which [waiting] sees from the hub's side.
        next[key] = (hub: edited ? notTaken : before?.hub ?? "", here: here);
      }
    }
    return SettingsSyncPlan(settings: settings, agreed: next, send: send);
  }

  /// What this device still has to take over from the [hub], null for what's to be removed here. Left out is what was
  /// changed here since: the next [plan] decides about that.
  static Map<String, Object?> waiting({
    required Map<String, Object> local,
    required Map<String, SyncedSetting> hub,
    required Map<String, AgreedSetting> agreed,
    required bool Function(String key) synced,
  }) => {
    for (final MapEntry(:key, value: setting) in hub.entries)
      if (synced(key))
        if ((digest(local[key]), digest(setting.value), agreed[key]) case (
          final here,
          final there,
          final before,
        ) when here != there && there != (before?.hub ?? "") && here == (before?.here ?? ""))
          key: setting.value,
  };

  /// What changes on this device to have the [hub]'s settings instead of its own. What only this device has is removed,
  /// unless it's to be [kept].
  static Map<String, Object?> takeOver({
    required Map<String, Object> local,
    required Map<String, SyncedSetting> hub,
    required bool Function(String key) synced,
    required bool Function(String key) kept,
  }) => {
    for (final MapEntry(:key, value: setting) in hub.entries)
      if (synced(key) && digest(local[key]) != digest(setting.value) && !(setting.value == null && kept(key)))
        key: setting.value,
    for (final key in local.keys)
      if (synced(key) && !hub.containsKey(key) && !_always(key) && !kept(key)) key: null,
  };
}
