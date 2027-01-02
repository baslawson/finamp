import 'dart:io' show Platform;

import 'package:finamp/components/SettingsScreen/app_places.dart';
import 'package:finamp/components/SettingsScreen/logout_list_tile.dart';
import 'package:finamp/components/SettingsScreen/settings_tiles.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/menus/quick_connect_authorization_menu.dart';
import 'package:finamp/menus/server_sharing_menu.dart';
import 'package:finamp/screens/accessibility_settings_screen.dart';
import 'package:finamp/screens/album_settings_screen.dart';
import 'package:finamp/screens/analyzer_settings_screen.dart';
import 'package:finamp/screens/artist_settings_screen.dart';
import 'package:finamp/screens/audio_service_settings_screen.dart';
import 'package:finamp/screens/backup_settings_screen.dart';
import 'package:finamp/screens/bug_reports_settings_screen.dart';
import 'package:finamp/screens/car_mode_settings_screen.dart';
import 'package:finamp/screens/content_view_type_settings_screen.dart';
import 'package:finamp/screens/crossfade_settings_screen.dart';
import 'package:finamp/screens/customization_settings_screen.dart';
import 'package:finamp/screens/dj_voice_settings_screen.dart';
import 'package:finamp/screens/downloads_location_screen.dart';
import 'package:finamp/screens/downloads_settings_screen.dart';
import 'package:finamp/screens/genre_settings_screen.dart';
import 'package:finamp/screens/headphone_eq_screen.dart';
import 'package:finamp/screens/home_screen_settings_screen.dart';
import 'package:finamp/screens/interaction_settings_screen.dart';
import 'package:finamp/screens/layout_settings_screen.dart';
import 'package:finamp/screens/lyrics_settings_screen.dart';
import 'package:finamp/screens/mixes_settings_screen.dart';
import 'package:finamp/screens/network_settings_screen.dart';
import 'package:finamp/screens/night_mode_settings_screen.dart';
import 'package:finamp/screens/offline_reserve_screen.dart';
import 'package:finamp/screens/playback_reporting_settings_screen.dart';
import 'package:finamp/screens/player_settings_screen.dart';
import 'package:finamp/screens/quick_settings_screen.dart';
import 'package:finamp/screens/scrobbling_settings_screen.dart';
import 'package:finamp/screens/smart_downloads_screen.dart';
import 'package:finamp/screens/songs_to_leave_out_screen.dart';
import 'package:finamp/screens/sound_profiles_screen.dart';
import 'package:finamp/screens/tabs_settings_screen.dart';
import 'package:finamp/screens/transcoding_settings_screen.dart';
import 'package:finamp/screens/updates_settings_screen.dart';
import 'package:finamp/screens/volume_normalization_settings_screen.dart';
import 'package:finamp/utils/platform_helper.dart';
import 'package:flutter/material.dart';
import 'package:flutter_tabler_icons/flutter_tabler_icons.dart';

/// The name of a slider whose text ends with its value, as in "Voice volume: 80%".
String _withoutValue(String text) => text.split(":").first;

/// Everything on the Settings screen, in order. Features go in the side menu instead ([sideMenuGroups]).
///
/// A new option belongs in its page's options here too, or the search in Settings won't find it.
List<AppPlaceGroup> settingsGroups(AppLocalizations l, {bool? android, bool? ios}) {
  final isAndroid = android ?? Platform.isAndroid;
  final isIos = ios ?? Platform.isIOS;
  return [
    AppPlaceGroup(null, [
      AppPlace(
        title: l.quickSettingsScreen,
        icon: TablerIcons.sparkles,
        route: QuickSettingsScreen.routeName,
        arguments: QuickSettingsScreen.fromSettingsScreen,
      ),
    ]),
    AppPlaceGroup(l.settingsGroupSound, [
      AppPlace(
        title: l.volumeNormalizationSettingsTitle,
        icon: Icons.equalizer_rounded,
        route: VolumeNormalizationSettingsScreen.routeName,
        options: [l.volumeNormalizationSwitchTitle, l.normalizationScope],
        otherWords: {l.volumeNormalizationSettingsTitle: "loudness level replay gain lufs"},
      ),
      if (isAndroid)
        AppPlace(
          title: l.headphoneEq,
          icon: Icons.headphones,
          route: HeadphoneEqScreen.routeName,
          options: [l.genreEq, l.listeningBass, l.listeningWarmth, l.listeningClarity],
          otherWords: {l.headphoneEq: "equalizer equaliser tone autoeq", l.listeningClarity: "treble"},
        ),
      AppPlace(
        title: l.soundProfiles,
        summary: l.soundProfilesSummary,
        icon: Icons.bluetooth_audio,
        route: SoundProfilesScreen.routeName,
        options: [l.listeningDeviceProfiles],
        otherWords: {l.soundProfiles: "car headphones eq"},
      ),
      AppPlace(
        title: l.transcoding,
        summary: l.transcodingSettingsSummary,
        icon: Icons.compress,
        route: TranscodingSettingsScreen.routeName,
        options: [
          l.enableTranscoding,
          l.transcodingStreamingFormatTitle,
          l.bitrate,
          if (android ?? Platform.isAndroid) l.mobileBitrateTitle,
          l.downloadTranscodeEnableTitle,
          l.downloadTranscodeCodecTitle,
          l.downloadBitrate,
          l.multichannelHandlingTitle,
        ],
        otherWords: {
          l.transcoding: "quality data usage",
          l.mobileBitrateTitle: "cellular data usage saver bitrate",
          l.bitrate: "quality",
          l.downloadBitrate: "quality",
        },
      ),
    ]),
    AppPlaceGroup(l.settingsGroupPlayback, [
      AppPlace(
        title: l.audioService,
        summary: l.audioServiceSettingsSummary,
        icon: Icons.music_note,
        route: AudioServiceSettingsScreen.routeName,
        options: [
          if (isAndroid) l.enterLowPriorityStateOnPause,
          if (isAndroid) l.duckOnAudioInterruptionTitle,
          if (isAndroid) l.forceAudioOffloadingOnAndroidTitle,
          l.shuffleAllTrackCount,
          l.shuffleRandomnessTitle,
          l.audioFadeInDurationSettingTitle,
          l.audioFadeOutDurationSettingTitle,
          if (isAndroid) l.bufferSizeTitle,
          l.bufferDuration,
          l.bufferDisableSizeConstraintsTitle,
          l.autoloadLastQueueOnStartup,
          l.autoplayRestoredQueueTitle,
          l.autoReloadQueueTitle,
          l.clearQueueOnStopEventTitle,
        ],
        otherWords: {l.shuffleRandomnessTitle: "shuffle"},
      ),
      AppPlace(
        title: l.songTransitions,
        summary: l.songTransitionsSummary,
        icon: TablerIcons.arrows_shuffle_2,
        route: CrossfadeSettingsScreen.routeName,
        options: [l.crossfade, l.crossfadeKeepAlbums, l.tempoMatchedTransitions, l.djTransitions],
        otherWords: {l.crossfade: "overlap fade", l.djTransitions: "beat matched fade"},
      ),
      AppPlace(
        title: l.songsToLeaveOut,
        summary: l.songsToLeaveOutSummary,
        icon: Icons.block,
        route: SongsToLeaveOutScreen.routeName,
        options: [l.noRepeatsTitle, l.noRepeatsFor, l.oneVersionTitle, l.listeningResting],
        otherWords: {l.noRepeatsTitle: "recently heard", l.oneVersionTitle: "duplicates"},
      ),
    ]),
    AppPlaceGroup(l.settingsGroupRadioDj, [
      AppPlace(
        title: l.djVoice,
        icon: TablerIcons.microphone_2,
        route: DjVoiceSettingsScreen.routeName,
        options: [
          l.djSettingsTiming,
          l.djVoiceWhen,
          l.djRandomTiming,
          l.djAnnouncementLength,
          l.djHitThePost,
          l.djStationIds,
          l.djContextAware,
          l.djWeatherCity,
          l.djNews,
          l.djNewsFeed,
          l.djNewsSecondFeed,
          l.djNewsCount,
          l.djNewsStyle,
          l.djNewsSting,
          l.djNewsDetail,
          l.djNewsGentle,
          l.djNewsPause,
          l.djSettingsVoice,
          l.djVoiceAiVoice,
          l.djVoiceApi,
          l.djVoicePrimaryApi,
          l.djVoiceFallbackApis,
          l.djVoiceBoost,
          l.aiUsage,
          l.aiUsageDailyLimit,
          l.djSettingsLevels,
          _withoutValue(l.djVoiceVolume(0)),
          _withoutValue(l.djMusicUnderVoice(0)),
          l.djVoiceStudio,
          l.djPreferredApi,
          l.djBackupApi,
          l.djCompareVoices,
          l.djPronunciation,
          l.djShowSettings,
          l.djTwoHosts,
          l.djCoHost,
          l.djStationIdentity,
          l.djStationName,
          l.djStationIntro,
          l.djStationJingle,
          l.djJinglePrimary,
          l.djJingleSecondary,
          l.djFavouriteVoices,
          l.djRotateFavourites,
          l.djListeningPresets,
        ],
        otherWords: {
          l.djVoice: "announcer presenter",
          l.djVoiceApi: "ai key openai gemini",
          l.djSettingsLevels: "voice level",
          // The sliders under these, whose names have their value in the middle.
          l.djNewsSting: "${l.djSecondaryChance(0)} ${l.djTalkOverChime(0)} ${l.djUnderVoiceChime(0)}",
          l.djTwoHosts: l.djAnnouncementChance(0),
          l.djStationJingle:
              "${l.djSecondaryChance(0)} ${l.djJingleChance(0)} ${l.djTalkOverJingle(0)} ${l.djUnderVoiceJingle(0)}",
        },
      ),
      AppPlace(
        title: l.radioAndMixes,
        summary: l.radioAndMixesSummary,
        icon: Icons.radio,
        route: MixesSettingsScreen.routeName,
        options: [l.harmonicMixingRadio, l.harmonicStrengthTitle, l.listeningDontLearn],
        otherWords: {l.harmonicMixingRadio: "key tempo", l.listeningDontLearn: "private incognito"},
      ),
    ]),
    AppPlaceGroup(l.settingsGroupDownloads, [
      AppPlace(
        title: l.downloadSettings,
        icon: Icons.download,
        route: DownloadsSettingsScreen.routeName,
        options: [
          if (isAndroid || isIos) l.requireWifiForDownloads,
          l.trackOfflineFavorites,
          l.saveCoversOnPhone,
          l.allPlaylistsInfoSetting,
          l.cacheLibraryImagesSettings,
          l.downloadFavoritesSetting,
          l.downloadAllPlaylistsSetting,
          l.fiveLatestAlbumsSetting,
          l.syncOnStartupSwitch,
          l.preferQuickSyncSwitch,
          l.redownloadTitle,
          l.showNullLibraryItemsTitle,
          l.downloadsWorkersSetting,
          l.maxConcurrentDownloads,
          l.downloadSizeWarningCutoff,
        ],
        pages: [AppPlace(title: l.downloadLocations, icon: Icons.folder, route: DownloadsLocationScreen.routeName)],
      ),
      AppPlace(
        title: l.smartDownloads,
        icon: TablerIcons.sparkles,
        route: SmartDownloadsScreen.routeName,
        options: [l.smartDownloadsLimit, l.smartDownloadsSources],
        otherWords: {l.smartDownloads: "automatic"},
      ),
      AppPlace(
        title: l.keepSongsReady,
        summary: l.keepSongsReadySummary,
        icon: Icons.offline_pin_outlined,
        route: OfflineReserveScreen.routeName,
        options: [l.listeningReserve, l.listeningReserveSongs, l.listeningWifiOnly, l.listeningReserveDj],
        otherWords: {l.keepSongsReady: "offline signal"},
      ),
    ]),
    AppPlaceGroup(l.settingsGroupLook, [
      AppPlace(
        title: l.layoutAndTheme,
        icon: Icons.widgets,
        route: LayoutSettingsScreen.routeName,
        options: [
          l.theme,
          l.amoledTheme,
          l.useMonochromeIcon,
          l.accentColor,
          if (!isIos) l.systemAccentColor,
          l.viewType,
          l.gridImageSizeTitle,
          l.homeScreenImageSizeTitle,
          l.showTextOnGridView,
          l.useCoverAsBackground,
          l.showArtistChipImage,
          l.allowSplitScreenTitle,
          l.showProgressOnNowPlayingBarTitle,
        ],
        otherWords: {l.theme: "dark light mode", l.viewType: "grid list"},
        pages: [
          AppPlace(
            title: l.customizationSettingsTitle,
            icon: TablerIcons.sparkles,
            route: CustomizationSettingsScreen.routeName,
            options: [
              l.playbackSpeedControlSetting,
              if (!isIos) l.showStopButtonOnMediaNotificationTitle,
              if (!isIos) l.showShuffleButtonOnMediaNotificationTitle,
              if (!isIos) l.showFavoriteButtonOnMediaNotificationTitle,
              l.showSeekControlsOnMediaNotificationTitle,
              l.oneLineMarqueeTextButton,
              l.releaseDateFormatTitle,
              l.additionalBaseItemInfoTitle,
            ],
          ),
          AppPlace(
            title: l.playerScreen,
            icon: Icons.play_circle_outline,
            route: PlayerSettingsScreen.routeName,
            options: [
              l.showFeatureChipsToggleTitle,
              l.showAlbumReleaseDateOnPlayerScreenTitle,
              l.playerScreenMinimumCoverPaddingEditorTitle,
              l.suppressPlayerPadding,
              l.prioritizePlayerCover,
              l.hidePlayerBottomActions,
            ],
          ),
          AppPlace(
            title: l.lyricsScreen,
            icon: TablerIcons.microphone_2,
            route: LyricsSettingsScreen.routeName,
            options: [
              l.showLyricsTimestampsTitle,
              l.showLyricsScreenAlbumPreludeTitle,
              l.lyricsAlignmentTitle,
              l.lyricsFontSizeTitle,
            ],
          ),
          AppPlace(
            title: l.albumScreen,
            icon: TablerIcons.disc,
            route: AlbumSettingsScreen.routeName,
            options: [l.showCoversOnAlbumScreenTitle],
          ),
          AppPlace(
            title: l.artistScreen,
            icon: TablerIcons.user,
            route: ArtistSettingsScreen.routeName,
            options: [l.showArtistsTracksSection, l.itemSectionsOrder, l.artistItemSectionFilterChipOrderTitle],
          ),
          AppPlace(
            title: l.genreScreen,
            icon: TablerIcons.color_swatch,
            route: GenreSettingsScreen.routeName,
            options: [
              l.itemSectionsOrder,
              l.genreFilterArtistScreens,
              l.genreFilterPlaylistScreens,
              l.genreItemSectionFilterChipOrderTitle,
              l.genreListsInheritSorting,
            ],
          ),
          AppPlace(
            title: l.tabs,
            icon: Icons.tab,
            route: TabsSettingsScreen.routeName,
            otherWords: {l.tabs: l.quickSettingsTabsLink},
          ),
          AppPlace(
            title: l.perTabGridModeScreen,
            icon: TablerIcons.layout,
            route: ContentViewTypeSettingsScreen.routeName,
          ),
        ],
      ),
      AppPlace(
        title: l.homeScreenSettingsTitle,
        icon: TablerIcons.home,
        route: HomeScreenSettingsScreen.routeName,
        options: [l.quickActions, l.forYou, l.sectionsMenu],
      ),
      AppPlace(
        title: l.interactions,
        summary: l.interactionsSettingsSummary,
        icon: Icons.gesture,
        route: InteractionSettingsScreen.routeName,
        options: [
          l.swipeLeftToRightAction,
          l.swipeRightToLeftAction,
          l.startInstantMixForIndividualTracksSwitchTitle,
          l.applyFilterOnGenreChipTapTitle,
          l.autoSwitchItemCurationTypeTitle,
          l.showFastScroller,
          l.autoExpandPlayerScreenTitle,
          l.allowDeleteFromServerTitle,
          l.keepScreenOn,
          l.keepScreenOnWhilePluggedIn,
          l.preferAddingToFavoritesOverPlaylistsTitle,
          l.preferNextUpPrependingTitle,
          l.rememberLastUsedPlaybackActionRowPageTitle,
          l.previousTracksPersistenceModeSelectorTitle,
        ],
      ),
      AppPlace(
        title: l.accessibility,
        icon: TablerIcons.accessible,
        route: AccessibilitySettingsScreen.routeName,
        options: [l.useHighContrastColorsTitle, l.disableGesture, l.enableVibration],
        otherWords: {l.enableVibration: "haptic"},
      ),
    ]),
    if (isAndroid)
      AppPlaceGroup(l.settingsGroupCar, [
        AppPlace(
          title: l.carMode,
          icon: TablerIcons.car,
          route: CarModeSettingsScreen.routeName,
          options: [l.carModeAutoOpen, l.carModeDevice],
        ),
        AppPlace(
          title: l.nightMode,
          icon: TablerIcons.moon,
          route: NightModeSettingsScreen.routeName,
          options: [l.nightModeStart, l.nightModeEnd],
        ),
        AppPlace(title: l.lockScreenLyrics, icon: TablerIcons.lock_square, tile: const LockScreenLyricsSwitch()),
      ]),
    AppPlaceGroup(l.settingsGroupServer, [
      AppPlace(
        title: l.networkSettingsTitle,
        icon: Icons.wifi,
        route: NetworkSettingsScreen.routeName,
        options: [
          l.autoOfflineSettingTitle,
          l.preferLocalNetworkActiveAddressInfoText,
          l.preferLocalNetworkPublicAddressSettingTitle,
          l.preferLocalNetworkEnableSwitchTitle,
          l.preferLocalNetworkTargetAddressLocalSettingTitle,
        ],
        otherWords: {l.networkSettingsTitle: "server address url wifi"},
      ),
      AppPlace(title: l.selectMusicLibraries, icon: Icons.library_music, tile: const SelectLibrariesTile()),
      AppPlace(
        title: l.playbackReportingSettingsTitle,
        icon: TablerIcons.cast,
        route: PlaybackReportingSettingsScreen.routeName,
        options: [
          l.enablePlayonTitle,
          l.periodicPlaybackSessionUpdateFrequency,
          l.reportQueueToServer,
          l.playOnStaleDelay,
          l.playOnReconnectionDelay,
          if (isDesktop) l.discordRPCSettingTitle,
          if (isDesktop) l.discordRPCIconSettingTitle,
        ],
      ),
      AppPlace(
        title: l.scrobbling,
        icon: TablerIcons.broadcast,
        route: ScrobblingSettingsScreen.routeName,
        options: const ["ListenBrainz", "Last.fm"],
        otherWords: const {"Last.fm": "lastfm"},
      ),
      AppPlace(
        title: l.analyzerSettings,
        summary: l.analyzerSettingsSummary,
        icon: Icons.graphic_eq,
        route: AnalyzerSettingsScreen.routeName,
        options: [l.analyzerUrl, l.analyzerToken],
      ),
      AppPlace(
        title: l.serverSharingMenuButtonTitle,
        icon: TablerIcons.access_point,
        onOpen: (context) => showServerSharingPanel(context: context),
      ),
      AppPlace(
        title: l.quickConnectAuthorizationMenuButtonTitle,
        icon: TablerIcons.lock_bolt,
        onOpen: (context) => showQuickConnectAuthorizationMenu(context: context),
      ),
      AppPlace(title: l.clientCertificate, icon: TablerIcons.certificate, tile: const ClientCertificateTile()),
      AppPlace(
        title: l.logOut,
        icon: Icons.logout,
        tile: const LogoutListTile(),
        otherWords: {l.logOut: "sign out account"},
      ),
    ]),
    AppPlaceGroup(l.settingsGroupApp, [
      if (isAndroid)
        AppPlace(
          title: l.updates,
          icon: TablerIcons.download,
          route: UpdatesSettingsScreen.routeName,
          options: [l.updateAllowInstall, l.updateModeTitle, l.updateBackground],
          otherWords: {l.updates: "new version"},
        ),
      AppPlace(
        title: l.settingsBackup,
        summary: l.settingsBackupSubtitle,
        icon: TablerIcons.database_export,
        route: BackupSettingsScreen.routeName,
        options: [l.settingsBackupSave, l.settingsBackupShare, l.settingsBackupImport, l.settingsBackupUndo],
        otherWords: {l.settingsBackup: "export import transfer"},
      ),
      AppPlace(title: l.language, icon: Icons.language, tile: const LanguageTile()),
      AppPlace(
        title: l.bugReports,
        icon: TablerIcons.bug,
        route: BugReportsSettingsScreen.routeName,
        options: [l.uploadLogsNow, l.uploadLogsAutomatically, l.bugButton],
      ),
    ]),
  ];
}
