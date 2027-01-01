import 'dart:convert';

import 'package:finamp/services/ai_dj_service.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/radio_preferences.dart';
import 'package:flutter/foundation.dart';
import 'package:get_it/get_it.dart';
import 'package:logging/logging.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// AI DJ mixes chosen before their alarm rings, as the AI can take a minute. Each is kept until its alarm has rung.
class AlarmMixes {
  AlarmMixes._();

  static final _logger = Logger("AlarmMixes");
  static const _key = "alarmMixes";

  /// How many songs an alarm plays.
  static const length = 20;

  /// Some to spare, for songs heard, blocked or gone by the time it rings.
  static const _chosen = 30;

  /// A request from longer ago can have lost its connection, as Android takes the network from an app in the background.
  static const _joinable = Duration(minutes: 1);

  @visibleForTesting
  static Future<AiDjMix> Function(String request) chooser = (request) =>
      AiDjService.chooseMix(request, trackCount: _chosen);

  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  /// Goes up when a mix is ready, being chosen or used.
  static final changed = ValueNotifier<int>(0);

  static final _choosing = <int, ({String request, String scope, DateTime since, Future<AiDjMix> mix})>{};

  static bool isChoosing(int id) => _choosing.containsKey(id);

  /// The account and library the songs are from.
  static String get scope {
    final user = GetIt.instance.isRegistered<FinampUserHelper>()
        ? GetIt.instance<FinampUserHelper>().currentUser
        : null;
    return "${RadioPreferencesStore.scope}:${user?.currentViewId?.raw ?? ""}";
  }

  /// The mix for alarm [id] to play [request], if one was chosen for this account and library and hasn't been
  /// played.
  static Future<AiDjMix?> ready(int id, String request) async {
    final kept = (await _stored())["$id"];
    return kept is Map<String, dynamic> && kept["played"] == true ? null : _of(kept, request);
  }

  static AiDjMix? _of(Object? kept, String request) {
    if (kept is! Map<String, dynamic> || kept["scope"] != scope) return null;
    try {
      final mix = AiDjMix.fromJson(kept["mix"] as Map<String, dynamic>);
      return mix.request == request && mix.trackIds.isNotEmpty ? mix : null;
    } catch (_) {
      return null;
    }
  }

  /// Has the AI choose the mix for alarm [id], and keeps it. One that's being chosen already isn't asked for twice.
  static Future<AiDjMix> choose(int id, String request) {
    final scope = AlarmMixes.scope;
    final going = _choosing[id];
    if (going != null &&
        going.request == request &&
        going.scope == scope &&
        now().difference(going.since).abs() < _joinable) {
      return going.mix;
    }
    final choosing = (request: request, scope: scope, since: now(), mix: chooser(request));
    _choosing[id] = choosing;
    changed.value++;
    return _keep(id, choosing);
  }

  static Future<AiDjMix> _keep(
    int id,
    ({String request, String scope, DateTime since, Future<AiDjMix> mix}) choosing,
  ) async {
    try {
      final mix = await choosing.mix;
      // Not when something else was asked for since.
      if (_choosing[id] == choosing) {
        await _change((kept) => kept["$id"] = {"scope": choosing.scope, "mix": mix.toJson()});
        _logger.info("Songs chosen for alarm $id: ${mix.trackIds.length}");
      }
      return mix;
    } finally {
      if (_choosing[id] == choosing) _choosing.remove(id);
      changed.value++;
    }
  }

  /// Whether [mix] was [played]: then it's not for the next time, unless the alarm was snoozed.
  static Future<void> mark(int id, AiDjMix mix, {required bool played}) async {
    await _change((kept) {
      final current = _of(kept["$id"], mix.request);
      if (current == null || !listEquals(current.trackIds, mix.trackIds)) return;
      (kept["$id"] as Map<String, dynamic>)["played"] = played;
    });
    changed.value++;
  }

  /// [mix] has played: the next time there's another one.
  static Future<void> used(int id, AiDjMix mix) async {
    await _change((kept) {
      final current = _of(kept["$id"], mix.request);
      if (current != null && listEquals(current.trackIds, mix.trackIds)) kept.remove("$id");
    });
    changed.value++;
  }

  /// Forgets the mixes of alarms that are gone.
  static Future<void> retain(Set<int> ids) async {
    if ((await _stored()).keys.every((id) => ids.contains(int.tryParse(id)))) return;
    await _change((kept) => kept.removeWhere((id, _) => !ids.contains(int.tryParse(id))));
  }

  static Future<Map<String, dynamic>> _stored() async {
    try {
      final stored = await SharedPreferencesAsync().getString(_key);
      return stored == null ? {} : jsonDecode(stored) as Map<String, dynamic>;
    } catch (e) {
      _logger.warning("Couldn't read the songs chosen for the alarms", e);
      return {};
    }
  }

  static Future<void> _changing = Future.value();

  /// One change at a time, or two would undo each other.
  static Future<void> _change(void Function(Map<String, dynamic> kept) change) => _changing = _changing.then((_) async {
    try {
      final kept = await _stored();
      change(kept);
      await SharedPreferencesAsync().setString(_key, jsonEncode(kept));
    } catch (e) {
      _logger.warning("Couldn't keep the songs chosen for an alarm", e);
    }
  });
}
