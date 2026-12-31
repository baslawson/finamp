import 'dart:convert';

/// Lists kept in one preference that sync item by item, so that adding to one on two devices keeps both additions.
abstract final class SettingsLists {
  static const _prefixes = ["listeningChoices.", "aiDjMoodNotes_", "djVoiceStations."];

  static bool isList(String preference) => _prefixes.any(preference.startsWith);

  /// The items in the [preference] with this [value], or null when it can't be understood.
  static Map<String, Object>? items(String preference, String value) {
    try {
      final json = jsonDecode(value);
      if (preference.startsWith("aiDjMoodNotes_")) {
        return {
          for (final note in json as List<dynamic>)
            if ((note as Map)["id"] case final String id) id: note,
        };
      }
      json as Map<String, dynamic>;
      if (preference.startsWith("djVoiceStations.")) return {for (final id in json.keys) id: json[id]! as Object};
      return {
        if (json["everywhere"] case final bool everywhere) "everywhere": everywhere,
        for (final rest in json["rests"] as List<dynamic>? ?? const <dynamic>[])
          "rest ${(rest as Map)["key"] as String}": rest,
        for (final MapEntry(:key, :value) in (json["transitions"] as Map<String, dynamic>? ?? const {}).entries)
          "transition $key": value as Object,
      };
    } catch (_) {
      return null;
    }
  }

  /// The value of the [preference] that has these [items].
  static String value(String preference, Map<String, Object> items) {
    if (preference.startsWith("aiDjMoodNotes_")) {
      int at(Object note) => (note as Map)["at"] as int? ?? 0;
      return jsonEncode(items.values.toList()..sort((a, b) => at(a).compareTo(at(b))));
    }
    if (preference.startsWith("djVoiceStations.")) return jsonEncode(items);
    return jsonEncode({
      "everywhere": ?items["everywhere"],
      "rests": [
        for (final MapEntry(:key, :value) in items.entries)
          if (key.startsWith("rest ")) value,
      ],
      "transitions": {
        for (final MapEntry(:key, :value) in items.entries)
          if (key.startsWith("transition ")) key.substring("transition ".length): value,
      },
    });
  }
}
