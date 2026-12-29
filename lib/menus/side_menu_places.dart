import 'package:finamp/components/SettingsScreen/app_places.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/screens/alarm_screen.dart';
import 'package:finamp/screens/car_mode_screen.dart';
import 'package:finamp/screens/concerts_screen.dart';
import 'package:finamp/screens/downloads_screen.dart';
import 'package:finamp/screens/karaoke_dashboard_screen.dart';
import 'package:finamp/screens/library_health_screen.dart';
import 'package:finamp/screens/listen_together_screen.dart';
import 'package:finamp/screens/new_releases_screen.dart';
import 'package:finamp/screens/on_this_day_screen.dart';
import 'package:finamp/screens/party_mode_screen.dart';
import 'package:finamp/screens/playback_history_screen.dart';
import 'package:finamp/screens/playlist_import_screen.dart';
import 'package:finamp/screens/queue_restore_screen.dart';
import 'package:finamp/screens/quiz_screen.dart';
import 'package:finamp/screens/radio_controls_screen.dart';
import 'package:finamp/screens/running_screen.dart';
import 'package:finamp/screens/saved_karaoke_screen.dart';
import 'package:finamp/screens/server_hub_screen.dart';
import 'package:finamp/screens/skipped_songs_screen.dart';
import 'package:finamp/screens/sleep_sounds_screen.dart';
import 'package:finamp/screens/smart_playlists_screen.dart';
import 'package:finamp/screens/visualizer_screen.dart';
import 'package:finamp/screens/year_in_music_screen.dart';
import 'package:finamp/services/alarm_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_tabler_icons/flutter_tabler_icons.dart';

/// The features in the side menu, in order. Settings go on the Settings screen instead ([settingsGroups]), whose
/// search finds these too.
List<AppPlaceGroup> sideMenuGroups(AppLocalizations l, {bool? alarm}) => [
  AppPlaceGroup(l.sideMenuListen, [
    AppPlace(title: l.downloads, icon: Icons.file_download, route: DownloadsScreen.routeName),
    AppPlace(title: l.playbackHistory, icon: TablerIcons.clock, route: PlaybackHistoryScreen.routeName),
    AppPlace(title: l.queuesScreen, icon: Icons.auto_delete, route: QueueRestoreScreen.routeName),
    AppPlace(
      title: l.radioControls,
      icon: Icons.radio,
      onOpen: (context) =>
          Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const RadioControlsScreen())),
      options: [
        l.radioDiscovery,
        l.radioGenres,
        l.radioEnergy,
        l.radioStations,
        l.radioMatchTimeOfDay,
        l.genreFitTitle,
        l.listenBrainzDiscovery,
        l.offlineMixDownload,
      ],
    ),
    AppPlace(title: l.carMode, icon: TablerIcons.car, route: CarModeScreen.routeName),
    AppPlace(title: l.runningMode, icon: TablerIcons.run, route: RunningScreen.routeName),
    AppPlace(
      title: l.sleepSounds,
      icon: TablerIcons.moon_stars,
      route: SleepSoundsScreen.routeName,
      options: [l.sleepSoundsFollowMusic],
    ),
    if (alarm ?? AlarmService.supported)
      AppPlace(
        title: l.alarm,
        icon: TablerIcons.alarm,
        route: AlarmScreen.routeName,
        otherWords: {l.alarm: "wake up clock"},
      ),
    AppPlace(title: l.visualizer, icon: TablerIcons.wave_sine, route: VisualizerScreen.routeName),
  ]),
  AppPlaceGroup(l.sideMenuDiscover, [
    AppPlace(title: l.newReleases, icon: TablerIcons.calendar_star, route: NewReleasesScreen.routeName),
    AppPlace(
      title: l.concerts,
      icon: TablerIcons.ticket,
      route: ConcertsScreen.routeName,
      options: [l.concertsApiKey, l.concertsCountry, l.concertsCity, l.concertsNotify],
    ),
    AppPlace(title: l.onThisDay, icon: TablerIcons.calendar_heart, route: OnThisDayScreen.routeName),
    AppPlace(title: l.yearInMusic, icon: TablerIcons.confetti, route: YearInMusicScreen.routeName),
  ]),
  AppPlaceGroup(l.sideMenuKaraokeParty, [
    AppPlace(
      title: l.karaokeDashboard,
      icon: Icons.queue_music,
      onOpen: (context) =>
          Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const KaraokeDashboardScreen())),
    ),
    AppPlace(title: l.karaokeSavedLibrary, icon: TablerIcons.microphone_2, route: SavedKaraokeScreen.routeName),
    AppPlace(
      title: l.serverHub,
      icon: Icons.dns,
      route: ServerHubScreen.routeName,
      // These aren't translated on the page either.
      options: const ["TV karaoke", "Sync across devices", "Saved queue", "Create a station introduction"],
      otherWords: {l.serverHub: "server radio backups"},
    ),
    AppPlace(title: l.partyMode, icon: TablerIcons.balloon, route: PartyModeScreen.routeName),
    AppPlace(title: l.quiz, icon: TablerIcons.bulb, route: QuizScreen.routeName, otherWords: {l.quiz: "quiz game"}),
    AppPlace(title: l.listenTogether, icon: TablerIcons.users_group, route: ListenTogetherScreen.routeName),
  ]),
  AppPlaceGroup(l.sideMenuLibraryTools, [
    AppPlace(title: l.smartPlaylists, icon: TablerIcons.playlist, route: SmartPlaylistsScreen.routeName),
    AppPlace(title: l.importPlaylist, icon: TablerIcons.playlist_add, route: PlaylistImportScreen.routeName),
    AppPlace(
      title: l.libraryHealth,
      icon: TablerIcons.stethoscope,
      route: LibraryHealthScreen.routeName,
      otherWords: {l.libraryHealth: "broken duplicate songs"},
    ),
    AppPlace(title: l.skippedSongs, icon: TablerIcons.player_skip_forward, route: SkippedSongsScreen.routeName),
  ]),
];
