import 'dart:io';

import 'package:finamp/components/SettingsScreen/app_places.dart';
import 'package:finamp/components/SettingsScreen/settings_places.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/l10n/app_localizations_en.dart';
import 'package:finamp/menus/side_menu_places.dart';
import 'package:finamp/screens/car_mode_screen.dart';
import 'package:finamp/screens/car_mode_settings_screen.dart';
import 'package:finamp/screens/songs_to_leave_out_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

final AppLocalizations l = AppLocalizationsEn();
final settings = settingsGroups(l, android: true, ios: false);
final menu = sideMenuGroups(l, alarm: true);

List<AppPlace> _all(List<AppPlaceGroup> groups) {
  final places = <AppPlace>[];
  void add(AppPlace place) {
    places.add(place);
    place.pages.forEach(add);
  }

  for (final group in groups) {
    group.places.forEach(add);
  }
  return places;
}

/// The English texts, as "key": "text" in the arb file.
final _texts = {
  for (final match in RegExp(
    r'^\s+"(\w+)": "((?:[^"\\]|\\.)*)"',
    multiLine: true,
  ).allMatches(File("lib/l10n/app_en.arb").readAsStringSync()))
    match[1]!: match[2]!.replaceAll(r'\"', '"').replaceAll("''", "'"),
};

/// The route names in lib, by the class that has them.
final _routes = {
  for (final file in Directory("lib").listSync(recursive: true).whereType<File>())
    if (file.path.endsWith("screen.dart") || file.path.endsWith("view_selector.dart"))
      for (final match in RegExp(
        r"""class (\w+) extends [^{]+\{(?:(?!\nclass )[\s\S])*?static const (?:String )?routeName = ["']([^"']+)["']""",
      ).allMatches(file.readAsStringSync()))
        match[1]!: match[2]!,
};

List<String> _found(String query) => [
  for (final hit in [
    ...searchPlaces(settings, query, within: l.settings),
    ...searchPlaces(menu, query, path: [l.sideMenu]),
  ])
    [...hit.path, hit.name].join(" › "),
];

void main() {
  test("the groups are the ones agreed on", () {
    expect(
      [for (final group in settings) group.title],
      [
        null,
        "Sound",
        "Playback & transitions",
        "Radio & DJ",
        "Downloads & offline",
        "Look & layout",
        "Car, night & lock screen",
        "Server & accounts",
        "App",
      ],
    );
    expect([for (final group in menu) group.title], ["Listen", "Discover", "Karaoke & party", "Library tools"]);
  });

  test("nothing is listed twice, and features and settings aren't mixed", () {
    final titles = [
      for (final group in [...settings, ...menu])
        for (final place in group.places) place.title,
    ];
    final twice = titles.where((title) => titles.where((other) => other == title).length > 1).toSet();
    // Car mode opens the player from the side menu and its settings from Settings. Downloads likewise.
    expect(twice, {l.carMode, l.downloads});
    final settingsRoutes = _all(settings).map((place) => place.route).nonNulls.toSet();
    final menuRoutes = _all(menu).map((place) => place.route).nonNulls.toSet();
    expect(settingsRoutes.intersection(menuRoutes), isEmpty);
    expect(settingsRoutes, contains(CarModeSettingsScreen.routeName));
    expect(menuRoutes, contains(CarModeScreen.routeName));
  });

  test("an iPhone or computer isn't offered what only Android has", () {
    final elsewhere = settingsGroups(l, android: false, ios: true);
    final titles = _all(elsewhere).map((place) => place.title);
    expect(elsewhere.map((group) => group.title), isNot(contains(l.settingsGroupCar)));
    for (final title in [l.headphoneEq, l.updates, l.carMode, l.nightMode, l.lockScreenLyrics]) {
      expect(titles, isNot(contains(title)));
    }
    expect(searchPlaces(elsewhere, l.systemAccentColor), isEmpty);
    expect(_all(sideMenuGroups(l, alarm: false)).map((place) => place.title), isNot(contains(l.alarm)));
  });

  test("every page that's listed can be opened", () {
    final registered = {
      for (final match in RegExp(r"(\w+)\.routeName: \(context\)").allMatches(File("lib/main.dart").readAsStringSync()))
        _routes[match[1]!],
    };
    for (final place in [..._all(settings), ..._all(menu)]) {
      if (place.route != null) expect(registered, contains(place.route), reason: place.title);
    }
    // Links to the page "Listening enhancements" was.
    expect(File("lib/main.dart").readAsStringSync(), contains("SongsToLeaveOutScreen.oldRouteName: (context)"));
    expect(SongsToLeaveOutScreen.oldRouteName, "/settings/listening-enhancements");
  });

  group("the search finds every option", () {
    // Pages that aren't settings, or whose texts are listed under another page.
    const leftOut = {
      "lib/screens/quick_settings_screen.dart",
      "lib/components/DownloadLocationSettingsScreen/download_location_delete_dialog.dart",
      // Not used on any page.
      "lib/components/VolumeNormalizationSettingsScreen/volume_normalization_ios_base_gain_editor.dart",
      "lib/components/VolumeNormalizationSettingsScreen/volume_normalization_mode_selector.dart",
    };
    const notOptions = {
      // Dialogs and their fields.
      "areYouSure", "cannotDeleteLocation", "colorCode", "password", "settingsBackupRepeatPassword",
      "settingsBackupConfirmTitle", "noRepeatsCustomLabel",
      // What something is now.
      "featureChipName", "scrobblingConnectedAs", "headphoneEqActive", "noRepeatsHeardCount", "listeningReserveReady",
      // Part of connecting ListenBrainz, and a radio station's own DJ settings.
      "scrobblingUserToken", "djUseStationSettings",
      // Fields of an option that's listed: Voice API, Station jingle, News feed, News chime, Pronunciation dictionary
      // and Compare voices.
      "aiApiKey", "djJingleWords", "djNewsCustomFeed", "djNewsSecondCustomFeed", "djNewsChimePrimary",
      "djNewsChimeSecondary", "djOriginalName", "djSayAs", "djComparisonText",
      // A link to the headphone EQ.
      "listeningFineTune",
    };
    final names = {
      for (final place in _all(settings)) ...[place.title, ...place.options],
      // Links to features, and what's shared with them.
      for (final place in _all(menu)) ...[place.title, ...place.options],
    };
    final title = RegExp(
      r"\b(?:title|labelText):\s*(?:const\s+)?(?:Text\(|\(\w+\)\s*=>\s*)?\s*"
      r"(?:AppLocalizations\.of\(\s*context,?\s*\)!|context\.l10n|l10n|l)\s*\.(\w+)",
    );
    final pages = [
      for (final file in [
        ...Directory("lib/screens").listSync(),
        for (final file in Directory("lib/components").listSync().whereType<File>())
          if (RegExp(
            r"/(dj_\w+_controls|headphone_tone_controls|ai_voice_provider_controls|ai_usage_panel|genre_fit_switch)\.dart$",
          ).hasMatch(file.path))
            file,
        for (final folder in Directory("lib/components").listSync().whereType<Directory>())
          if (folder.path.endsWith("SettingsScreen")) ...folder.listSync(recursive: true),
      ].whereType<File>())
        if (RegExp(
              r"(_settings_screen|headphone_eq_screen|sound_profiles_screen|offline_reserve_screen|leave_out_screen)\.dart$",
            ).hasMatch(file.path) ||
            file.path.contains("/components/"))
          if (!leftOut.contains(file.path)) file,
    ];

    test("there are pages to check", () => expect(pages.length, greaterThan(50)));
    for (final page in pages) {
      final options = {for (final match in title.allMatches(page.readAsStringSync())) match[1]!}
        ..removeWhere((key) => notOptions.contains(key) || RegExp(r"(Subtitle|Description|Help)$").hasMatch(key));
      if (options.isEmpty) continue;
      test(page.path, () {
        for (final key in options) {
          expect(names, contains(_texts[key]), reason: "$key isn't in settingsGroups, so the search can't find it");
        }
      });
    }

    test("by its own name", () {
      for (final place in _all(settings)) {
        for (final option in {place.title, ...place.options}) {
          final hits = searchPlaces(settings, option);
          expect(hits.map((hit) => hit.name), contains(option));
          expect(hits.first.name, option, reason: "the exact name comes first");
        }
      }
    });
  });

  group("search", () {
    test("says where an option is", () {
      expect(_found("one version"), ["Playback & transitions › Songs to leave out › One version of each song"]);
      expect(_found("lyrics font size"), ["Look & layout › Layout & Theme › Lyrics View › Lyrics font size"]);
    });

    test("finds the features in the side menu too", () {
      expect(_found("karaoke"), [
        "Side menu › Karaoke & party › Karaoke dashboard",
        "Side menu › Karaoke & party › Saved karaoke",
        "Side menu › Karaoke & party › Server hub › TV karaoke",
      ]);
      expect(_found("skipped"), ["Side menu › Library tools › Skipped songs"]);
    });

    test("a page can be asked for with the word settings", () {
      expect(_found("network settings").first, "Server & accounts › Network");
      expect(_found("dj settings").first, "Radio & DJ › DJ voice");
      expect(_found("settings crossfade").first, "Playback & transitions › Song transitions › Crossfade");
      expect(_found("settings"), ["Quick Settings"]);
    });

    test("finds what's inside the sections of a page", () {
      for (final (query, page) in [
        ("voice boost", "DJ voice"),
        ("music under", "DJ voice"),
        ("voice volume", "DJ voice"),
        ("news feed", "DJ voice"),
        ("headlines in each", "DJ voice"),
        ("co-host", "DJ voice"),
        ("daily limit", "DJ voice"),
        ("talk over", "DJ voice"),
        ("jingle chance", "DJ voice"),
        ("chime under", "DJ voice"),
        ("co-host chance", "DJ voice"),
        ("fallback voice", "DJ voice"),
        ("warmth", "Headphone EQ"),
        ("clarity", "Headphone EQ"),
        ("match the sound", "Radio controls"),
      ]) {
        expect(_found(query), contains(contains("› $page ›")), reason: query);
      }
    });

    test("finds a slider by its whole name, without its value", () {
      for (final (name, option) in [
        (l.djVoiceVolume(0), "Voice volume"),
        (l.djMusicUnderVoice(0), "Music under DJ"),
        (l.djAnnouncementChance(0), l.djTwoHosts),
        (l.djSecondaryChance(0), l.djStationJingle),
        (l.djSecondaryChance(0), l.djNewsSting),
        (l.djJingleChance(0), l.djStationJingle),
        (l.djTalkOverJingle(0), l.djStationJingle),
        (l.djUnderVoiceJingle(0), l.djStationJingle),
        (l.djTalkOverChime(0), l.djNewsSting),
        (l.djUnderVoiceChime(0), l.djNewsSting),
      ]) {
        final query = name.replaceAll("0%", "");
        expect(_found(query), contains("Radio & DJ › DJ voice › $option"), reason: query);
      }
    });

    test("wifi is found however it's written", () {
      final found = _found("wifi");
      expect(found.join("\n"), allOf(contains(l.listeningWifiOnly), contains(l.requireWifiForDownloads)));
      expect(found, contains("Server & accounts › Network"));
      for (final query in ["Wi-Fi", "wi fi", "WiFi"]) {
        expect(_found(query), found, reason: query);
      }
      expect(_found("wifi only").first, contains(l.listeningWifiOnly));
    });

    test("ignores capitals, accents, punctuation and extra spaces", () {
      final place = _found("Don't repeat songs").first;
      expect(place, "Playback & transitions › Songs to leave out › Don't repeat songs");
      for (final query in ["dont repeat", "DON’T  REPEAT", " don't répeat "]) {
        expect(_found(query), [place], reason: query);
      }
    });

    test("puts the best name first and pages before their options", () {
      expect(_found("crossfade").first, "Playback & transitions › Song transitions › Crossfade");
      expect(_found("download").first, "Downloads & offline › Downloads");
      expect(_found("network").first, "Server & accounts › Network");
    });

    test("finds things by other words", () {
      expect(_found("equalizer"), ["Sound › Headphone EQ"]);
      expect(_found("dark mode"), ["Look & layout › Layout & Theme › Theme"]);
      expect(_found("export"), ["App › Backup & restore"]);
      expect(_found("listenbrainz").first, "Server & accounts › Scrobbling › ListenBrainz");
      expect(_found("api key"), contains("Radio & DJ › DJ voice › Voice API"));
    });

    test("one or two letters only count at the start of a word", () {
      expect(_found("eq"), [
        "Sound › Headphone EQ",
        "Sound › Headphone EQ › Automatic EQ per genre",
        "Sound › Bluetooth sound profiles",
      ]);
      expect(_found("eq"), isNot(contains(contains("Frequency"))));
    });

    test("a word may be in the page's name, but not all of them", () {
      expect(_found("artist order"), contains("Look & layout › Layout & Theme › Artist Screen › Item Sections Order"));
      expect(_found("headphone genre"), ["Sound › Headphone EQ › Automatic EQ per genre"]);
      expect(_found("look layout"), ["Look & layout › Layout & Theme"]);
    });

    test("finds nothing for nothing, and for what isn't there", () {
      for (final query in ["", "   ", "+", "zzzz", "crossfade zzzz"]) {
        expect(_found(query), isEmpty, reason: query);
      }
    });

    test("works in a language without spaces or the Latin alphabet", () {
      final groups = [
        const AppPlaceGroup("音", [AppPlace(title: "音量の正規化", icon: Icons.abc, route: "/a")]),
        const AppPlaceGroup("Звук", [AppPlace(title: "Громкость", icon: Icons.abc, route: "/b")]),
      ];
      expect(searchPlaces(groups, "正規").single.place.route, "/a");
      expect(searchPlaces(groups, "громк").single.place.route, "/b");
    });
  });
}
