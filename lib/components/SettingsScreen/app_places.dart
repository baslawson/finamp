import 'package:diacritic/diacritic.dart';
import 'package:flutter/material.dart';

/// A page, menu or switch that Settings or the side menu lists. [options] names what's on it, so the search in
/// Settings can find it there.
class AppPlace {
  const AppPlace({
    required this.title,
    required this.icon,
    this.summary,
    this.route,
    this.arguments,
    this.onOpen,
    this.tile,
    this.options = const [],
    this.pages = const [],
    this.otherWords = const {},
  }) : assert(route != null || onOpen != null || tile != null);

  final String title;
  final IconData icon;

  /// What's in it, for a title that doesn't say enough.
  final String? summary;

  /// How it opens: a named route with [arguments], or [onOpen].
  final String? route;
  final Object? arguments;
  final void Function(BuildContext context)? onOpen;

  /// The row itself, when a plain one that opens something isn't enough, such as a switch.
  final Widget? tile;

  /// The names of the options on it.
  final List<String> options;

  /// Pages that open from it, each with its own options.
  final List<AppPlace> pages;

  /// Other words to find it by, for its own title or one of its [options].
  final Map<String, String> otherWords;

  void open(BuildContext context) {
    if (onOpen != null) {
      onOpen!(context);
    } else if (route != null) {
      Navigator.of(context).pushNamed(route!, arguments: arguments);
    }
  }
}

/// The places under one heading, or above the first one without a [title].
class AppPlaceGroup {
  const AppPlaceGroup(this.title, this.places);

  final String? title;
  final List<AppPlace> places;
}

/// Something the search found: [place] itself, or the [option] with that name on it.
class AppPlaceHit {
  const AppPlaceHit(this.place, this.option, this.path);

  final AppPlace place;
  final String? option;

  /// Where it is, as the headings and pages that lead to it.
  final List<String> path;

  String get name => option ?? place.title;
}

/// [text] without accents, capitals and punctuation: "Don't" is "dont", and "Wi-Fi" is "wifi" however it's written.
String _plain(String text) => removeDiacritics(text)
    .toLowerCase()
    .replaceAll(RegExp("['’]"), "")
    .replaceAll(RegExp(r"[^\p{L}\p{M}\p{N}]+", unicode: true), " ")
    .replaceAll(RegExp(r"\bwi fi\b"), "wifi")
    .trim();

final _shortLatin = RegExp(r"^[a-z0-9]{1,2}$");

/// Whether [word] is in [text]. One or two letters only count at the start of a word, so "eq" isn't "frequency".
bool _has(String text, String word) => _shortLatin.hasMatch(word) ? " $text".contains(" $word") : text.contains(word);

/// What in [groups] is called [query], or has all of its words in its name, best first. A word may also be in the
/// name of the page it's on ("headphone genre") or in [within], what all of [groups] is called ("network settings"),
/// as long as another one is in its own. [path] leads to [groups] and is shown before theirs.
List<AppPlaceHit> searchPlaces(
  List<AppPlaceGroup> groups,
  String query, {
  List<String> path = const [],
  String within = "",
}) {
  final phrase = _plain(query);
  if (phrase.isEmpty) return const [];
  final words = phrase.split(" ");
  final found = <(int, int, AppPlaceHit)>[];

  void check(AppPlace place, String? option, List<String> path) {
    final name = _plain(option ?? place.title);
    final own = "$name ${_plain(place.otherWords[option ?? place.title] ?? "")}";
    if (!words.any((word) => _has(own, word))) return;
    final all = "$own ${_plain([...path, within].join(" "))}";
    if (!words.every((word) => _has(all, word))) return;
    final rank = name == phrase
        ? 0
        : name.startsWith(phrase)
        ? 1
        : " $name".contains(" $phrase")
        ? 2
        : words.every((word) => _has(name, word))
        ? 3
        : words.every((word) => _has(own, word))
        ? 4
        : 5;
    found.add((rank, found.length, AppPlaceHit(place, option, path)));
  }

  void visit(AppPlace place, List<String> path) {
    check(place, null, path);
    final inside = [...path, place.title];
    for (final option in place.options) {
      if (option != place.title) check(place, option, inside);
    }
    for (final page in place.pages) {
      visit(page, inside);
    }
  }

  for (final group in groups) {
    for (final place in group.places) {
      visit(place, [...path, ?group.title]);
    }
  }
  // Pages before options with an equally good name, then in the order they're listed.
  found.sort((a, b) {
    final rank = a.$1.compareTo(b.$1);
    if (rank != 0) return rank;
    final page = (a.$3.option == null ? 0 : 1).compareTo(b.$3.option == null ? 0 : 1);
    return page != 0 ? page : a.$2.compareTo(b.$2);
  });
  return [for (final (_, _, hit) in found) hit];
}

/// The heading above a group of rows.
class PlaceGroupHeading extends StatelessWidget {
  const PlaceGroupHeading(this.title, {super.key, this.padding = const EdgeInsets.fromLTRB(16, 20, 16, 4)});

  final String title;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) => Semantics(
    header: true,
    child: Padding(
      padding: padding,
      child: Text(
        title,
        style: TextTheme.of(
          context,
        ).titleSmall?.copyWith(color: ColorScheme.of(context).primary, fontWeight: FontWeight.w600),
      ),
    ),
  );
}
