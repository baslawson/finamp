# Finamp+ status (started 2026-11-09, last updated 2027-01-02)

Working notes for this fork. This repository is public: no server addresses, account IDs, keys or log contents here.

## Where things are

- Branch `library-search`, pushed to the `fork` remote (`baslawson/finamp`). `origin` is upstream `jmshrv/finamp`.
- Latest release: **1.6.119** (`4e0392e3`), built on `b94c237b`: less mobile data, For you, Undo, and work that goes on after leaving the app. Not tried on a phone before the release. Before it, 1.6.118 (`4ade5041`): the alarm after a restart, volume without a crossfade, sync and accounts.
- Release steps:
  1. Commit the change. Its message body becomes the release notes, so write it for users.
  2. Commit the `pubspec.yaml` version bump as `Release X.Y.Z`, directly after it.
  3. Tag `vX.Y.Z` and push the branch and the tag. `release-plus.yml` tests, builds the signed APKs and publishes.
- **GitHub Actions doesn't run for this repository** (since 1.6.103, and still so for 1.6.119). Pushing the tag started nothing, and starting it by hand answered "Actions has been disabled for this repository", although the settings say it's on. The reason has to be looked up in the repository's Actions tab or GitHub's email. Until then releases are tested, built, signed and published from the devbox, and the clean-up of old releases that the workflow does isn't happening.
- Leave a blank line after a commit's subject. `03a86560` has none, so its first paragraph became part of the title; its notes were put on the release page by hand.
- Never leave a notes-only commit directly before a `Release` commit: its message would become the release notes.
- Flutter is at `~/flutter/bin` on the devbox. `flutter test` takes about 2 minutes (2,417 tests on 2027-01-02). If screen tests all fail on `ink_sparkle.frag`, delete `build/unit_test_assets` and run one test alone first: several runs at once can spoil it after a package update. The analyzer's 289 Python tests run from `analyzer/.venv`. Debian 12's own `fpcalc` (1.5.1) exits with 3 on every file, which fails 7 landmark tests there: put a wrapper that ignores it first on the `PATH`.

## Servers

- **Jellyfin server** (the `jellyfin` entry in AgentReclaim's settings): runs Jellyfin 12.4.0 and the `finamp-analyzer` and `finamp-karaoke` containers.
- Logs uploaded from the phone are on that server, under the analyzer's `data/hub/reports/<jellyfin-user-id>/`. Each is a `logs-*.zip`. `Logs/` in this folder only holds old manual copies from October and isn't tracked.
- The **home** server in AgentReclaim's settings is the trading server and has nothing of Finamp's on it.
- The analyzer's Jellyfin API key has no signed-in user. Jellyfin refuses it for anything needing one, such as moving a song within a playlist. It only accepts the `Authorization: MediaBrowser Token="..."` header.

### Server changes (2026-11-10)

- **Unfinished downloads hidden from Jellyfin.** qBittorrent now adds `.!qB` to files that aren't complete, so Jellyfin skips them. The James Reyne download stopped at 67% with no seeders. Jellyfin couldn't read many of its files and logged about 150 errors a day. Now 44 of its 186 songs are in the library. The rest come back if the download ever finishes.
- **The VM's CPU type is `host`** (it was the default QEMU CPU). It now has AVX, AVX2 and AVX-512, which speeds up loudness measurement, the analyzer and karaoke. Changing it in Proxmox needs a Shutdown and Start from Proxmox; a reboot from inside the VM isn't enough. No GPU (Dell R640, Xeon Gold 6140 without built-in graphics), so video conversion runs on the CPU.
- **The VM has 12 cores** (it had 6).
- **Video conversion:** 4K HDR to SDR tone-mapping, tested with Jellyfin's own settings, runs at 1.4× on 12 cores (0.98× on 6). It only uses about 8 of the 12, so more cores would add little. One 4K HDR stream plays smoothly; two at once would stutter, so direct play on a device that handles HEVC and HDR is the fix for that. Music conversion to Opus runs at 30–70×.
- **Updated and restarted** onto the new kernel. Every container came back by itself. The analyzer logs "Library scan unavailable" for about a minute while Jellyfin starts, then carries on.
- **Docker cleanup** freed about 10 GB: old untagged images, older rollback images, and build cache older than 7 days. The rollback images kept are `finamp-analyzer:before-linkstop` and `finamp-karaoke:before-linkstop`.

- **Jellyfin pinned** to `lscr.io/linuxserver/jellyfin:12.4ubu2604-ls58` (was `latest`), in its Portainer stack. Done because the 1.6.101 playlist skip relied on how Jellyfin 12.4 sets a playlist's Etag. Since 1.6.102 Finamp checks that itself after any Jellyfin upgrade, so the pin is no longer needed for Finamp; it can go to `version-12.4ubu2604` or back to `latest`. The pin also stops operating-system updates inside the image: bump the `-lsNN` number by hand now and then. `version-12.4ubu2604` would stay on 12.4 and still get them.

Not done yet:

- Tugtainer's settings haven't been checked. They're in its main instance, which needs a login. Since 7 November its agent has only listed containers and inspected images, never updated one. With Jellyfin pinned, this only matters for the other containers.
- The lyrics plugin gets many rate-limit replies (HTTP 429) from LRCLIB. They're harmless.
- One add-to-playlist failed on 8 November with a database error (`FOREIGN KEY constraint failed`). It hasn't happened again.

## 1.6.119: smoother everyday use (2027-01-02)

The analyzer's Audio health page needed a fix too (see 7). **On the server since 2027-01-02** (image `finamp-analyzer:runtime-20270102`, the previous one with only `hub.py` replaced). Jellyfin answered 500 songs at once with HTTP 414, and 200 work. To go back: `compose.yaml.before-health-list`, with image `runtime-20261231`.

1. **Going on after you leave the app** (`background_work.dart`, `BackgroundWorkService.kt`): downloading an app update and adding downloads go on when the app is left, with a notification that shows how far it is. Android takes an app's network away 5 seconds after it leaves the screen otherwise. A download that lost its connection is taken up when the app is back. The message that blamed a phone setting for that is gone.
2. **Less mobile data** (`streaming_quality.dart`, `MobileStream.java`): "Quality on mobile data" under Transcoding, Android only, "no difference" until it's set. Each song is queued with both addresses (the smaller one after the `#`), and the player chooses when it starts to load a song, so a queue needs no change when the phone leaves the Wi-Fi. It chooses again when a song is played another time, except for one song on repeat, which is loaded again while it still plays. A song that's downloaded or kept plays as it is. The quality label in the player follows what was chosen. Covers in the player load at the size of the screen's shorter side instead of the original.
3. **Finding things:** "Add to playlist" has "New playlist" first, then the last used playlists, and a search box from 8 playlists on (`recent_playlists.dart`). Playlists have a search box of their own. Library search finds artist and title together, and falls back on the server's spelling.
4. **Fewer dead ends:** Play, Shuffle, taps and swipes say so when they fail (`GlobalSnackbar.trying`), and a swipe only says it's done once it is. Clearing the queue and removing a song have Undo (`clearQueueUndoably`, `removeUndoably`). Playlists, albums, artists, genres and searches that can't load show why, with Retry (`load_failed.dart`).
5. **Menus:** the song menu has the common entries on top and the rest in groups, one open at a time (`menu_group_entry.dart`). Settings is at the top of the side menu. Radio's page has an on/off switch first, then the stations. Tapping a smart playlist plays it; the pencil edits it, and leaving with changes asks first.
6. **For you** (`for_you_service.dart`): a row on Home with two mixes of 40 songs, made once a week from Monday and kept in `for_you.json`, for each account its own. "Old favorites" were played at least 3 times or are favorites, and not for 60 days. "New to you" were never played: what the analyzer says sounds like the songs played most lately, filled up from the top genres. A mix of fewer than 15 songs isn't shown. It can be hidden on the row itself and in the Home screen settings. Holding the app's icon offers Shuffle all, Right now, Search and Downloads (`AppShortcuts.kt`), and there's a quick settings tile for play and pause (`PlaybackTileService.kt`).
7. **Less used features:**
   - Songs on compilations are logged and scrobbled under their own artist. Older "Various Artists" listens count as no artist. Ordinary albums are still scrobbled under the album's artist.
   - Listen Together: play, pause, seek and previous go to the group while its queue plays here. Without an answer in 5 seconds they happen on this device only, and a message says so. What the app does by itself stays local (`SyncPlayService.locally`).
   - The screen stays on in car mode, and leaving car mode, running, the visualizer or karaoke no longer cancels "keep screen on" (`keepScreenOn(by:)`).
   - A party can start with only the server hub's link. The quiz scrolls in landscape and with large text. Sleep sounds do what was pressed last. Importing a playlist reads files saved as Latin-1, and says when a Spotify link stopped at 100 songs.
   - Other Jellyfin apps can set volume, mute, repeat and shuffle here, and are only told of commands that work.
   - One listen that ListenBrainz refuses no longer holds up the rest. Concerts of other artists are found when one lookup fails. "On this day" works around New Year.
   - Filters "Downloaded" and "Unplayed" work in a playlist, and a genre mix starts without the genres of the one before.
   - Analyzer (`hub.py`): Audio health asks Jellyfin for 200 songs at a time. All at once gave an error on a large library.
8. **Translations:** about 5,500 texts from upstream, with Galician and Slovak new.

`finamp_models.g.dart` was edited by hand again for field 163 (`mobileBitrate`).

Checked by Codex and a second reviewer. They found, and it was fixed: the stream chosen only once per song, kept songs ignored when converting, mixes made from everyone's listening on the phone, a listen from before the clock was set right lost, Undo not saved while paused, a tick lost while searching playlists, and confirmations when nothing was added. Left as it is: with songs kept ahead, one that was being saved while it played on Wi-Fi can come in full size once if the phone then switches to mobile data (`queue_reserve_cache.dart` `_selection`).

Without a test: the song menu's groups, Radio's switch, everything in Kotlin except that it compiles (shortcuts, the tile, the notification), and which stream the player really takes on mobile data.

## 1.6.118: alarm after a restart, sync and accounts (2027-01-02)

No analyzer update needed. All fixes, found by reading the code, as no phone log had arrived since 1.6.117.

1. **Alarm** (`MusicAlarm.kt`): it also rings on a phone that restarted in the night and is still locked, with the phone's own alarm sound: the app can't open before the first unlock. The alarms are kept in storage that can be read then ("device protected"), and are moved there at the first start.
2. **Volume without a crossfade** (`NormalizationSettings.java`, `CrossfadeAudioSink.java`): a song starts at its own volume, instead of at the one before's for a moment. The app only hears of a new song once it's heard, so the next one's level is sent ahead and switched to where that song's sound begins. Going back within the song, or jumping to another, is told the player first.
3. **Widget and headset:** Next and Previous load the saved queue when Android had closed the app, as Play did. The widget no longer shows a pause button after a restart. The DJ's phone voice tries again after it failed to start. Closing the app during "What's this song?" ends the recording.
4. **Sync:** a saved station has its own tuning while it plays here (`radio.playing.*`, not synced), so Radio's own, which is synced, stays as it was. A smart playlist changed or deleted elsewhere isn't refreshed with the old rules before the next start. "Resume here" gets the latest queue, and the right song when one is in it twice.
5. **Accounts:** keys of Ticketmaster and Last.fm are left out of logs. A smart playlist belongs to the account that made it, and others don't see it. Logins and AI keys set up by another account are only synced when this one turns that on. If another account changed or removed them meanwhile, that isn't sent: the ones on the hub come back (`settingsKeysAccount`, `SettingsSyncMerge.restoreHubs`). Saved queues are shown to the account that played them (`FinampStorableQueueInfo.userId`, field 10). The login goes only to the analyzer of the account's own server, told by the server's ID (`analyzerServer`). An analyzer set up before belongs to the first account that asks. After setting up Jellyfin anew, the analyzer's address has to be saved again in the app.
6. **Lists:** a smart playlist keeps the library it was made in, and all its matching songs when one artist dominates. Random lists show nothing twice and end. "Shuffle some" draws from the whole genre. Play on a Home row of genres plays some of each, up to the number of songs set for shuffling.
7. **Queue and downloads:** going offline keeps the full queue among the saved ones, and a reload that fails leaves the queue as it is. Clearing Next Up while shuffled takes the right songs, and a queue whose Next Up was rearranged while shuffled can be restored (`nextUpTogether`). Downloads go on once there's room again. Unticking "Transcode" works when "always" is set.
8. **Screens:** open playlists and albums follow what's added and removed. "Playing from", "Remove from playlist" (now only for a known entry) and "Reset filters" work in every list. From upstream: the sleep timer's page isn't cut off (`e5d848a4`), and closing the player while seeking gives no error (`bdb4ada7`).

Old saved queues don't say whose they are, so every account on the phone sees them. Old smart playlists get the library selected when they're next saved; until then they don't refresh by themselves if the account has more than one.

`build_runner` can't read the newer Dart syntax in some screens, so field 10 was added to `finamp_models.g.dart` by hand.

Checked by Codex and a second reviewer, with rechecks of the fixes. Most of what they found was about logins on a phone with two accounts. The last of it (a sync that is still reading as the next account logs in, `_checkInUse`) was fixed and tested, but not reviewed again. Left as it is:

- A login changed just before logging out, with the hub not reached, is undone when the next account also changes one.
- After songs of Next Up were moved while shuffled, a song added to Next Up can land further down (`NextUpShuffleOrder.insert`). That was so before.
- A restored shuffled queue with songs from several lists can show the wrong "Playing from" for a song (`loadSavedQueue` reads the sources in another order than they're saved in). Also from before.

Without a test: open playlists and albums refreshing, the download dialog, "Playing from" for a Home row that's gone, downloads after a full disk, and everything in Kotlin except that it compiles.

To try on a phone: restart it with an alarm set a few minutes ahead and leave it locked; quiet and loud songs after each other with the crossfade off; Next on the widget after swiping the app away; the alarm after the update, without opening the app first.

## 1.6.117: music that starts sooner (2027-01-01)

No analyzer update needed.

1. **An alarm with an AI DJ mix starts quickly** (`alarm_mixes.dart`): its songs are chosen ahead, when the alarm is saved, when the app opens, and again after it was heard, also when nobody answers the alarm in the app. They're chosen for one account and library. That's about one AI request per ring, plus one per change. What's kept is checked when it rings: songs that are gone, blocked or heard since are left out. If nothing is ready, or nothing of it can play, the AI is asked then, as before. An AI that refuses is asked again after an hour.
2. **AI mixes get their full length** (`ai_dj_service.dart`): the AI is told which songs were heard lately. Before, about half of what it chose was dropped for that.
3. **Music starts sooner** (`playback_buffer_policy.dart`): 2 s of audio before the start instead of 5 s. After running dry it's 10 s, as it was.
4. **Running mode** (`running_service.dart`): Radio no longer takes over after a few songs, turning off "Set the pace myself" follows the steps again, a change of pace only replaces the songs running mode chose, and leaving the page while it looks for songs gives the start up. What's changed on the page meanwhile counts.
5. **Lyrics and karaoke:** LRCLIB's timed lyrics are only used for a recording of the same length (3 s), otherwise just the words (`lrclib_service.dart`). A song on a compilation is looked up by its own artist. Saved karaoke plays when the karaoke server can't be reached, and its timed lyrics aren't replaced by plain ones.
6. **Car** (`android_auto_helper.dart`): without a connection, Tracks lists the downloaded songs, Playlists only those with any, and an artist only their own songs. "Play song by artist" works without an album. A search only takes over a voice request's details when it asks for the same.
7. **Smaller:** Done in the genre editor adds what was typed. A single song played again after its end counts again, also when the queue was reloaded in between. Offline, a song that ended the queue isn't logged again when songs are added after it. The quiz waits for the connection. The headphone page follows the device that connects. Hearts aren't kept for the next account. The Home section editor shows the sorting of the collection picked. An offline mix that lost its connection halfway takes the same playlist when tried again. Going back waits for a login that's running (30 s at most), with Quick Connect too.

`radio_refill_test.dart` ("a Radio being started goes on …") failed once, on a busy machine: a delayed refill ran after the test before it had closed its storage. It passed three times in a row after that. Only the test's clean-up is involved.

Checked by Codex and a second reviewer, with one recheck. What that found was fixed and tested, but not reviewed again: when a start of running mode or an alarm's mix can still be given up (`stillWanted`, asked just before the queue is replaced), and hearts after switching between accounts. Left as it was: a song whose length Jellyfin doesn't know can still get the timing of another version.

To try on a phone: an alarm with an AI mix (the edit page says when its songs are chosen), how soon songs start at home and on mobile data, a run with Radio on, and the car's lists in offline mode.

## 1.6.116: the right song, and nothing lost on the way (2027-01-01)

Fixes only, no analyzer update needed.

1. **Playing songs:**
   - A song tapped in the Songs tab played one up to 20 rows higher when the list had to be completed first: `PreCachedPlayableSlice.resolve` (`music_slices.dart`) gave up where to start.
   - Retuning Radio (Radio controls) fetches the new songs before the old ones leave the queue (`retuneRadio` in `radio_service_helper.dart`). With none that can follow the song playing, the queue stays.
   - "Start radio" counts what the listener asks for (`_radioRequests`), so a change of song no longer cancels it.
   - "More like this" counts as a mix, so blocks and resting apply, and keeps its order. So do the top songs of Year in Music, also when one artist has several in a row. Radio controls list every genre.
2. **Finding songs** (`library_matcher.dart`): Jellyfin keeps names with a space for punctuation ("don t stop me now"), so searches are written the same. "&" and "and" find each other, and so do names with and without accents. Without a connection an import says so, instead of "Not in your library". Voice control knows "the album … by …", and "love this song" only adds.
3. **Things that got lost:**
   - Liner notes stay until the new ones are there.
   - Changes made while a Bluetooth sound profile is active are kept in that profile (`device_sound_profiles.dart`): the DJ's at once, the rest when the device goes, or at the next start if Android stopped the app. An open DJ page shows the other settings when a device connects or goes.
   - An interrupted update keeps its `.part` file, and the next try carries on from it (`update_service.dart`). The checksum decides whether the whole is right.
   - Karaoke saved from the jobs list keeps lyrics: Jellyfin's or LRCLIB's.
4. **Widget and messages:** the stats widget gets the days its lines hold for, and starts at zero by itself after midnight (`StatsWidgetProvider.kt`). New releases are announced once: `new_releases.json` keeps the ones known, also of artists who aren't looked up for a while. An artist who couldn't be looked up keeps what was found before, and the next check is a day later. Concerts of artists with a space in their name are found now: they never were. The first check after the update only notes what there is. Concerts keep a list of what was announced; more than five at once, or one that couldn't be announced, follow with the next checks.
5. **Playing together** (`sync_play_service.dart`): the server doesn't know when a song ends, so Finamp+ tells it (`NextItem`), as soon as the next song has been on for 0.25 s, and again until the server has heard it. If the group missed more than one song, it's brought to the one playing here. After a lost connection it asks whether it's still in the group. "Play next" and "Add to queue" from another Jellyfin app keep their order.
6. **Smaller:** genre and album names in the player, and songs in Library health, say when there's no connection. A failed look at the AI models is tried again after a minute. The models used until then are Gemini 3.8: Google ended 2.5 Flash on 1 December 2026, and its speech model ends on 30 January 2027.

Checked by Codex and a second reviewer. Their last findings (an "ö" written as two characters, a headset that drops out and is back at once, a repeating group without a connection for a whole song) were fixed and tested, but not reviewed again.

`connection_loss_test.dart` ("another queue chosen while waiting plays") failed once in a full run and never again, also not in 18 runs under load. It depends on exact timing.

Left as they are:
- After being dropped from a Listen Together group, Finamp+ doesn't join again by itself, as that would replace what's playing.
- When the last song of a group that doesn't repeat ends, Jellyfin goes on counting it as playing, so Play has to be tapped twice then.

## 1.6.115: a better alarm (2027-01-01)

No analyzer update needed.

1. **Always a sound** (`MusicAlarmService.kt`): a service runs from the moment an alarm rings until music is heard or it's dealt with. The app gets 30 s to start music (80 s for an AI DJ mix), then it's the phone's own alarm sound. That sound starts straight away while the phone is in use, and when Android won't open the app by itself. Stop, Snooze and Play music are on the notification. Without an answer it stops after 10 minutes and leaves a "Missed alarm" notification. A check every minute starts the service again after a crash; then the app isn't opened by itself, as it could crash again.
2. **Several alarms** (`MusicAlarm.kt`, `alarm_service.dart`): kept as JSON in the native preferences, each with its time, days and music. Only the first one due is scheduled; the next gets its turn when that has rung. Each can be snoozed by itself. The alarm from before stays as the first one.
3. **Every ring has its time (`at`)**: calls between Android and the app carry it, so an alarm that's stopped late can't end the next one, and the same alarm doesn't ring twice.
4. **Wake-up volume**: the media volume is set when the music starts, and put back on stop or snooze unless it was changed by hand.
5. **Skip the next one, snooze length** (5 to 20 minutes), and picking a **playlist** without a connection.
6. **Backups** have all alarms. The first one is also written the way 1.6.114 knows it. Old backups still work.

`./gradlew :app:testAlarmTimes` tests when alarms ring; the rest of the Android side has no automatic tests.

Left as they are:
- If Bluetooth connects while the alarm rings, the speaker's media volume can stay raised: Android keeps a volume for each output.
- "Do Not Disturb" set to total silence also silences alarms.

## 1.6.114: the alarm, and fixes for a bad connection (2027-01-01)

Fixes only, no analyzer update needed.

1. **Alarm** (`alarm_service.dart`, `MusicAlarm.kt`): without a connection it was silent. Each way of waking up now has to be heard within a time limit: the server (15 s, an AI DJ mix 1 minute), then the downloads, then the last queue, and otherwise the phone's own alarm sound. An answer that comes too late no longer replaces or pauses other music. `MainActivity` drops the intent it was first opened with when Android recreates it, as that rang the alarm again. Switching the alarm off cancels its snooze; the alarm page shows a snooze, with Cancel, and it survives a restart of the phone.
2. **Starting music:** a song tapped in Android Auto plays with similar songs after it. Radio stays on when a song in a list is tapped. Running mode ends when another queue plays, or after a minute without a song. The rest of a "Top songs" row is added when the page is left early.
3. **Listening history:** the song that plays is kept in `listening_log_current.json` every half minute, when it pauses, and once it counts as a scrobble. It's logged at the next start if the app was closed before another song started.
4. **Smart playlists, On this day, genres:** rules on play counts go on asking the server until enough songs match. On this day isn't kept for the day when a service couldn't be reached, and leaves out other accounts' listens. Genres from after "Tidy genres" can be picked.
5. **Bad connection:** artist and genre pages and searches load by themselves once connected; a search says it couldn't connect. Quick Connect goes on after a short loss.
6. **Sleep sounds** stop when earbuds disconnect (or pause, when they follow the music) and pause during a call.

Left as they are:
- Sleep sounds don't ask Android for the sound themselves, as that would stop another app's music. So without any music played in Finamp+ before, a call is left to Android.
- A song cut off by closing the app and played on later counts as two listens.
- `MusicAlarm.kt` and `MainActivity.kt` have no automatic tests.

## 1.6.113: radio, sleep timer, downloads and sorting (2026-12-31)

Fixes only, no analyzer update needed.

1. **Radio** (`queue_service.dart`, `_removeFromPlayer`): turning it off or retuning removes only the radio's songs. It took the listener's own songs between them too, and when shuffled even others; a single radio song stayed. Places are looked up again before each removal, as the song can change meanwhile.
2. **Sleep timer** (`music_player_background_task.dart`): a song that repeats counts (`positionDiscontinuityStream`, as `mediaItem` doesn't change). That stream also reports karaoke and a reload after an error as a finished song, so anything from or to loading is left out. `endsWithCurrent` tells crossfade and the DJ that no other song follows: the timer's last song, its fade-out, or Repeat one without the radio. "Finish last track" does what its box shows.
3. **Downloads** (`_advanceQueue`): each song is looked up again when its turn comes, so what's deleted meanwhile isn't downloaded. Going offline, a full phone or deleting stops the rest of the batch; connection errors don't, as one download that works lets the others go on.
4. **Sorting:** "Cancel changes" and a genre filter no longer reset the saved sorting. Offline, turning the order around keeps "Play count" and such. Offline favourites with none known shows nothing instead of everything.
5. **Smaller:** a quick pause and play with only one of the fades on; two fades running into each other; an error when closing the queue while it scrolls; leaving karaoke without a connection; Save in the Home section editor follows the title as it's typed.

Left as they are:
- Offline, "Favourite genres" shows all genres: they aren't filtered there at all.
- Retuning the radio keeps the listener's Next Up songs.
- A song moved in the queue in the same instant the radio is turned off could still make it remove the wrong one: the player package works out places before its own lock.
- The download queue and the favourites queries have no unit test, since they need the on-device database.

## 1.6.112: listening history of all devices together (2026-12-31)

Part of Server hub → Sync settings, with a switch of its own ("Combine listening history", on unless turned off). **No analyzer update needed**: it uses the vault from 1.6.111. A device on 1.6.111 stops syncing until it's updated, once another one with 1.6.112 has sent something.

1. **What's combined** (`synced_history.dart`, and `_mergeHistory` in `settings_sync_service.dart`): the listening log, the learned skips and the songs heard lately ("Don't repeat songs"). It only grows, so devices put it together right away, without a restart. The last 100 listens or fewer go with the settings, older ones in an encrypted file for each month. Listens alone are sent at most every 10 minutes, and when the app is left. `_State.months` holds which files were read here, and how many of their listens this device has as another account's.
2. **Skips** (`skip_service.dart`): each device counts its own, so they add up however often they're exchanged. Forgetting a song (or all) keeps a time: skips from before don't count, also when they arrive later. Skips from before 1.6.112 get a name made from what was counted, so the same backup on two devices counts once.
3. **Accounts:** listens (`u`) and skip counts (`:<account>`) say whose they are and only go to that account's devices. Older ones become the first account's that syncs. On the device itself everything still counts together, as before.
4. **One restart fewer:** `fetchAtStart` asks the hub while the app starts, for at most a second, so changes are made right away. It runs before user and client certificates are installed: a hub that needs those is asked later, as in 1.6.111.
5. **Lists per item** (`settings_lists.dart`): blocked artists, resting songs, song transitions, mood notes and DJ voices per station. Lists as 1.6.111 synced them are taken apart, on the hub and in what a device remembers.
6. **Undoing a join** leaves the listening log, skips and heard songs alone. In 1.6.111 it put the log back to the day of joining. An undo point made by 1.6.111 still does.

Trouble with the history never holds up the settings: it's tried again after 10 minutes, or an hour when the hub has no room (300 files, DJ recordings go first).

Left as they are:
- "Play On" and SyncPlay count on the device that plays, as before.
- Two devices whose clocks differ order listens by their own clocks.

## 1.6.111: the same settings on every device (2026-12-31)

Server hub → Sync settings. Off until turned on, with a password entered once on each device. **Needs the analyzer update** (`hub_vault.py`, `/api/vault`); without it the app says the server needs updating. **On the server since 2026-12-31** (image `finamp-analyzer:runtime-20261231`, the previous one with `hub.py`, `hub_core.py` and `hub_vault.py`). To go back: `compose.yaml.before-settings-sync` and the two `.before-settings-sync` files, with image `runtime-20261230`; it ignores the two new tables.

1. **The hub only stores bytes** (`hub_vault.py`): per account one encrypted settings blob with a revision, and encrypted files. A save names the revision it was merged with, so of two devices saving at once the second merges again. A file nothing names any more goes after a day.
2. **Encryption** (`settings_vault.dart`): Argon2id and AES-256-GCM. The device keeps the key, not the password. A file's name on the hub is an HMAC, so it says nothing about the file. Another password makes a new vault: other devices then ask for it.
3. **Merging** (`settings_sync_merge.dart`, no storage or network): per setting, against what this device and the hub last agreed on. Changed on both sides, the newest wins, by the hub's clock, from when the change was first noticed (also offline). The main settings are split by their storage field numbers (`settings_fields.dart`). A field that's new in an app update never wins from another device's choice.
4. **Taking over** (`settings_sync_service.dart`) only as the app starts, through the backup's own all-or-nothing import (`SettingsBackupService.applyChanges`), as services keep settings in memory. Only joining can be undone, and undo turns the sync off, or the old settings would go to every device.
5. **New settings sync by themselves.** What must stay on a device has to be listed in `ownPreferences`, `ownPreferencePrefixes` or `ownFields`. A device with an older version of the app stops syncing until it's updated.

Reviews: Codex found 8 problems and an independent agent 9 and 5 suspicions. The most serious ones: what the DJ said lately and the sound settings a Bluetooth profile switches were synced as if chosen by the user, a damaged smart playlists file removed them everywhere, and settings of another account on the device were included. The rechecks found ten smaller gaps, mostly for a start cut short at the wrong moment. All fixed, each with a test. Left as they are:
- When two devices change the same setting within half a minute, the one that syncs last wins, as a change counts from when it's noticed.
- Lists such as blocked artists were one setting (per item since 1.6.112).
- A new quick action offered in an update (`_addPlusQuickActions`) changes the home layout as if the user did. When adding one, make sure a device that updates late doesn't send its old layout.

## 1.6.110: failed taps say so, smart playlists stay whole (2026-12-31)

Found by reading the code: what was wrong in 1.6.109 occurred in other places too.

1. **Failed taps** always say so now: over 80 places use `GlobalSnackbar.actionFailed`. `GlobalSnackbar.error` stays for what loads by itself, and keeps quiet about most lost connections. New code that answers a tap needs `actionFailed`.
2. **Smart playlists** (`smart_playlist_service.dart`): any failed update was taken for "deleted on the server" and made a second playlist; now only a 404 is. A refresh that finds nothing leaves the songs. Rules changed or deleted during a refresh or save stay that way: the rules are saved first, and afterwards only which playlist they fill. Refreshes and saves go one at a time, with a limit for each step. `userId` says whose playlist it is, so other accounts leave it alone. It's unknown for those from before 1.6.110, until their next refresh; those aren't made again by themselves.
3. **Files** with learned skips, smart playlists and waiting scrobbles are written with `SafeFile` (a new file, then a swap), as Android can end the app halfway. One that can't be understood is kept as `.unreadable`. One that can't be reached isn't overwritten.
4. **Voice search** started the playlist asked for, and then replaced it with a song mix. Now a playlist of that name stays on. Otherwise songs go first, and a playlist that only has the words in its name is the fallback. Saying "playlist" always means one.
5. **Listen Together** gives up after 15 s without an answer. "Send now" for scrobbles says when it failed.

Reviews: Codex reported 9 problems and an independent agent 7, partly the same, among them that saving a smart playlist by hand could bring back a deleted one, and five taps that were missed. The recheck found four small ones. All real ones are fixed, nearly all with a test. Left as they are: a voice request that fails is only logged; a smart playlist saved from another account moves to that account, so the first one no longer refreshes its own; damaged lines among the waiting scrobbles are dropped.

## 1.6.109: playlists keep their order, covers don't wait for each other (2026-12-31)

Found by reading the code after the 1.6.103 log had nothing left to show.

1. **Editing a playlist** (`playlist_edit_screen.dart`) started from the list in the order playlists were last *viewed* in, and saving puts back exactly that list: removing one song from a playlist viewed by name rewrote its whole order. It also kept following that list, so switching to offline mode replaced it with only the downloaded songs. Now `getPlaylistTracksToEdit` loads the playlist's own order from the server, once; a failure shows why, with Retry. While saving nothing can be changed, by touch or by keyboard (it wouldn't be saved), and leaving during or just after it shows no error and closes nothing else.
2. **Covers** (`cover_download.dart`): the cache library fetches ten at once without any time limit, so ten without an answer kept all others waiting. Each now gets 30 s of silence at most, and they go over the API's own connections (`RenewableClient`), so also the 4 minutes of 1.6.108. The player's covers keep the library's cache name (`DefaultCacheManager.key`), so what's saved is still found: nothing else may use that cache. An answer the library doesn't read (an error) is ended by hand, or its connection stays open.
3. **The add-to-playlist menu** finishes a change when it's closed too soon, and always shows the result. `GlobalSnackbar.error` keeps quiet about most lost connections on purpose; what the user asked for goes through `GlobalSnackbar.actionFailed`, which doesn't. Adding songs also says so now when the server refuses (`addInSlices`): that was shown as added.

Reviews: Codex found 2 problems and an independent agent 6, with 2 in common, among them "Added" when the server refused, and "failed" when only looking up the playlist afterwards did. The recheck found two small ones: a new playlist that couldn't be looked up was shown unticked, and the name could still be changed by keyboard while saving. All fixed, each with a test. Left as it is: adding more than 200 songs goes in parts, so when a later part fails, the earlier ones are in the playlist already.

## 1.6.108: less waiting for the server (2026-12-30)

Built on 2026-12-30. In the phone's log (still from 1.6.103) the server answered in about 0.03 s while the phone waited 0.7–1.2 s: about 0.3 s right after another request, 1.3 s after a pause. A song's details with lyrics took 2.6 s, one in ten more than 6.5 s.

1. **Unused connections are kept for 4 minutes** instead of Dart's 15 s (`RenewableClient.keepUnused`; on Android and Linux only, the others can't notice a forgotten one), so the next song usually doesn't need a new one. Not longer, as routers and mobile networks may forget them and Caddy's default limit is 5 minutes (not measured on the public address). Jellyfin itself closes them after about 130 s; one the server closed isn't used again. The time of day is checked before each request, as timers stand still while the phone sleeps.
   - A router or mobile network that forgot a connection doesn't say so, and a request over it would hang for minutes. So a connection is given up on once what was sent goes 20 s without any sign of arriving (`RenewableClient.connect`, Linux' TCP_USER_TIMEOUT), and a request that only reads is sent once more. Tried between two private networks, with the limit at 5 s: over after 5 s, against still hanging after 25 s without it.
2. **A song's details, credits and lyrics are asked for at the same time** and each shows once it's there (`metadataProvider`, `trackPeopleProvider`, `serverLyricsProvider`). The labels in the player and the song's menu read `currentTrackDetailsProvider`, which doesn't wait for lyrics; whoever needs lyrics still reads `currentTrackMetadataProvider`.
3. **Each of them, and LRCLIB, loads again by itself** after a lost connection (`retryOnceConnected`). Lyrics from LRCLIB stay on screen until the server's are there. While music plays this also goes on in the background, for the lock screen (`SelfRepair.playing`). Riverpod only recalculates with the next frame, and with the screen off there are none, so the current track's provider is read by hand then (`refreshTrackInBackground`). A test for this needs an `UncontrolledProviderScope` on a paused screen: a bare container recalculates by itself. A lyrics translation belongs to the exact lines it was made from, as they can now change during a song.
4. **Verbose logs leave out the end of long answers** (over 2,000 characters), which were 10 of the log's 17 MB. Only cut between two values, so an address or token is never cut in half: half of one wouldn't be recognized and hidden.

Reviews: Codex found 4 problems and an independent agent 4 and 3 suspicions, with 3 in common. The most serious ones: lyrics from LRCLIB vanished while a song's details loaded again, and a forgotten connection could hang. The recheck found that trying again in the background did nothing (see above), and three smaller gaps. All fixed, each with a test. Left as it is: something that changes data, such as marking a favorite, now fails after 20 s without a connection instead of waiting on; and with the phone asleep between requests, a connection can be used that's older than 4 minutes, which now costs 20 s at most.

## 1.6.107: Home opens at once, and fixes for lost connections (2026-12-30)

Built on 2026-12-30, from what the phone's logs showed: Home's lists took 1.4–7.7 s to appear, and on three days all of them failed at once and stayed failed; about 20 requests were cut off around a switch between Wi-Fi and mobile data.

1. **Home opens with what it showed last** (`home_cache.dart`, `PagedContent` in `music_screen_provider.dart`) and swaps in the new lists when they're there.
   - Saved in `home.json` in the cache folder, for the user logged in only: at most 20 lists of 25 and 60 single items. Favorites and play counts are left out, as old ones would look current. Only used online.
   - A list in random order opens with a selection fetched the time before, so it doesn't change under the finger; the next one is fetched meanwhile. Pulling down still gives a new one. A playlist or artist in random order isn't shown from last time while it loads, as it would be shuffled under the finger; only when the server is out of reach.
   - Playing a list that's still being refreshed waits for the new one. If the server is out of reach, only what's shown is played: later pages may not follow on from it.
   - The songs shown in the saved queues were asked for one by one at every start (about 10 requests); now once a day. The library is no longer asked for before each list.
   - **What failed loads again by itself** (`self_repair.dart`): after 5 s, 10 s, up to every minute, and at once when a network comes back or the app is opened. Only for a lost connection or a server error (5xx), and only while someone looks at it. A provider gets this by wrapping its request in `retryOnceConnected`.
2. **Automatic offline mode really starts with the app** (`auto_offline_switch.dart`, `AutoOffline.startWatching`). It only started once its setting was changed, so for most people never; that also goes for preferring the local address.
   - Offline after 7 s without a network, after 5 minutes while a song from the server plays (as long as playback waits), and not when Android only cuts off the app in the background. Online again after 2 s. A gap has to last by itself: two short ones don't add up.
   - "Opened again" is `onAppOpened` (`app_opened.dart`), not Flutter's `onShow`: that one isn't called after the app was swiped away while music played.
   - Switching by hand still pauses it. The coloured row under the Offline mode switch in the side menu turns it on again.
3. **New connections after a change of network** (`renewable_client.dart`), and a cut-off request that only reads is sent once more. The old connections aren't closed by hand, as that also cuts off those still being made; they get 2 minutes for what's under way. A lost connection is told in a sentence instead of the raw error.
4. **"Download again"** in the menu of downloaded songs, albums, artists, playlists and genres. Asks first above 500 MB. The old files go first, so it doesn't start unless Jellyfin answers, nor on mobile data when downloads wait for Wi-Fi. It waits for a sync under way to end, as a sync looks at nothing twice, and then checks the server and Wi-Fi again. If the app is closed during that wait, the request is forgotten and everything stays as it was. A song in the queue whose file is gone is streamed instead of skipped: the queue is reloaded once (`isFileMissing` in `playback_recovery.dart`).
5. **Four small fixes:** Shuffle all offline could queue one song too many, a genre could be shown twice, artists were listed by name instead of in the album's order, and an error when a car starts the app.

Reviews: Codex found 6 problems and an independent agent 8, of which 2 were the same (a random playlist jumping on Home, and "Download again" during a sync). The most serious one: "Download again" on a playlist deleted its songs while Jellyfin was out of reach. All were checked against the code and fixed, each with a test. The recheck found one more of that kind (the server or Wi-Fi gone while it waited for a sync) and some small ones, fixed too. In the last check neither found anything open.

Left as it is: with a downloaded song playing and streamed ones after it, a gap of 7 s already counts, and with "reload queue automatically" on (it's off by default) the streamed songs then leave the queue.

To check on a phone: open Home on a slow connection; swipe the app away while music plays and open it again; switch off all networks for ten seconds with Home open, and again while a streamed song plays; "Download again" on an album that's playing.

## 1.6.106: plays without a signal, and small fixes (2026-12-30)

1. **Plays Jellyfin didn't hear about are sent later** (`missed_plays_service.dart`, `_Play` in `playback_history_service.dart`). Jellyfin 12.4 counts a play when it's told a song *started*, so only a start that never arrived loses one; a failed stop report doesn't. That happens without a signal and in offline mode.
   - A play is kept after 30 s heard (half of a song shorter than a minute), in `missed_plays.jsonl`, so closing the app doesn't lose it. It's sent as soon as Jellyfin answers something again, or by itself after 1, 2, 4… up to 16 minutes, with `POST /UserPlayedItems/{id}` and the time it started. That endpoint adds 1 to the play count and sets the date it's given, also an older one, so the later of the two dates is sent.
   - Never twice: if a start may have arrived (its answer got lost), the song's last-played date on the server decides, and if the answer to a sent play got lost, its play count does. In doubt it isn't sent. A report or play still on its way (a request can hang for minutes) isn't sent another way until that has ended. A song in a reloaded queue, as on going offline, is still the same listen (`QueueService.isReloadOf`); before, reloading the queue also counted it twice while online.
   - Offline listens stored by earlier versions aren't sent: 1.6.103 and older kept barely heard ones too.
   - Left out of the settings backup, like the ListenBrainz and Last.fm queue: two phones would send them twice.
2. **Android 17: play buttons on headsets, the notification and Android Auto stopped working** once Android had put the playback service away and started it again. `audio_service` is now at finamp-app's `cb680333` (ryanheise/audio_service PR 1177).
3. **Up to 10 upcoming songs kept ready** (Settings > Keep upcoming songs ready: 1, 2, 3, 5 or 10; still 3 unless changed). Room for 11 files of 128 MB. DJ announcements are still prepared for the first 3 only, as a voice provider may charge for them. A song may take 10 minutes to come in instead of 2: on a weak connection it was stopped and started over. If the queue changes, it goes on with the songs that come next now, and it stops getting a song that has started streaming.
4. **The automatic resync waits for a usable connection.** If Jellyfin's version can't be read within 5 seconds, the resync is left for the next time the app opens or goes online, and isn't noted as run. After a week without one it runs anyway.
5. **Four fixes that upstream made too:** letter jumps in the song list with Jellyfin 12 (`nameForSorting` follows its CleanName), other artists' songs on an artist's page offline, a paused song starting over after a change to the queue and a restart, and a queue without any downloaded song emptied by going offline. `sortItems` and `libraryOrder` work out each song's sort name once: that name is slow to make, and 20,000 songs took seconds.

Reviews: Codex and an independent agent found 12 separate problems in the first round (a play counted twice after a queue reload or by a request that hung, plays lost when the app closed or a proxy answered 404, slow name sorting, among others). All were fixed, and the recheck found no serious one left. The eight small, rare cases it did find are fixed and tested, but those last fixes had no review of their own.

To check on a phone: headset and notification buttons on Android 17 after a long pause, and a play made in airplane mode turning up in Jellyfin.

## 1.6.105: Settings and the side menu in groups (2026-12-29)

- **Settings holds settings, the side menu holds features**, each in groups with headings. What's in them is listed in `settings_places.dart` and `side_menu_places.dart`; the screens draw those lists. Saved settings didn't change, only the places.
- **A search at the top of Settings** finds an option by name, and the features in the side menu too (`searchPlaces` in `app_places.dart`). A new option has to be added to its page's `options` in `settings_places.dart`; `test/settings_places_test.dart` fails if a switch or field isn't there. It doesn't see sliders whose name includes their value: add those by hand.
- **"Listening enhancements" is gone.** Its options are on Songs to leave out (repeats, other versions, blocked artists), Bluetooth sound profiles, Keep upcoming songs ready, and Radio & mixes (don't learn from this session). The old route opens Songs to leave out.
- **DJ transitions** moved from the analyzer page to Song transitions, next to crossfade, and harmonic mixing for Radio to Radio & mixes. The analyzer page links to both.
- **Server hub** is in the side menu under Karaoke & party, and the analyzer page links to it. The server's own web page (`analyzer/hub_web/hub.js`) no longer says it's in Settings. **On the server since 2026-12-30** (image `finamp-analyzer:runtime-20261230`, the previous one with only `hub.js` replaced). To go back: `compose.yaml.before-hub-text`, with image `runtime-20261229`.
- Reviewed by Codex and an independent reviewer. The last three small fixes after their final check (the expired-link text, the keyboard with a screen reader on rows such as Language, sliders found by their whole name) are tested but weren't reviewed again.
- Not tried on a phone yet. To check there: the Android-only rows (Headphone EQ, Music alarm, Car, night & lock screen, Updates), and that the keyboard stays away after opening a search result and going back.

## 1.6.104: four fixes from the logs (2026-12-29)

Found in the phone's log of 28 November to 28 December (1.6.102) and the server's logs.

1. **Smart Downloads couldn't create its playlist.** Jellyfin answered 400 because `Ids` was sent as null; it's an empty list now (`SmartDownloadsService.emptyPlaylist`).
2. **119 songs had no analysis.** `fpcalc` reports an error for tags it can't read after the music, though the fingerprint is complete. `fingerprint()` in `analyzer/app.py` now takes it if it covers at least 80% of the song. **On the server since 2026-12-29** (image `finamp-analyzer:runtime-20261229`, the previous one with only `app.py` replaced). Tried on the 117 songs that had failed this way: 116 work, one is really damaged. Failed songs are tried again by themselves within three days. To go back: `compose.yaml.before-fingerprint` and `app.py.before-fingerprint`, with image `runtime-20261022`.
3. **A disco compilation stopped about 20 s early on every song** ("The Best Disco Party Album in the World... Ever!", 64 MP3s). A large tag after the music counted as sound, so Jellyfin took each song to be longer than it is, and failed at its end. The files were rewritten without re-encoding: the sound is the same, apart from up to 0.03 s of silence at the very end, and so are the tags and covers. Jellyfin has the right length for all 64. The originals are on the server, outside the library, in `finamp-disco-repair/originals`; delete them once a few songs have been played.
4. **Without a signal the app skipped through the queue.** Now it waits and goes on with the same song where it was (`ConnectionWait` and `loadEntry` in `playback_recovery.dart`, `_waitForConnection` in `music_player_background_task.dart`):
   - It waits up to 5 minutes, then pauses and keeps the place; Play goes on from there.
   - Next, Previous, seeking and choosing another song or queue work meanwhile and are tried at once, so downloaded songs play. It doesn't go to a downloaded song by itself.
   - A timeout while the phone does have a network still skips the song, as before. After a real loss of connection, a song that times out is tried again for those 5 minutes instead.
   - Android is told "buffering" instead of "idle" while waiting. On idle it would take away the notification, and with it the app's network.
   - Offline listens need 30 s heard, or half of a song shorter than a minute. The listening log counts what was heard, without pauses and waiting.

`packages/just_audio` changed too, which touches every song that loads:

- A newer request while the native player starts up no longer leaves the player stuck.
- Only a new queue is shuffled. Loading the same queue again, as after an error, keeps its order.
- The player is available as soon as it has been told to load, so a song that hangs no longer holds up the next choice.

`test/connection_loss_test.dart` drives the real handler and player over a stand-in for Android's side (`test/player_harness.dart`).

Reviews: Codex and an independent agent reviewed all four fixes. The first round found 11 significant or medium problems in the waiting and the listening history (a player that locked up after two quick skips, a reshuffled queue, "idle" still reaching Android, among others), the recheck 4 more. All were fixed, and both confirmed the last version with nothing significant open. One older, minor bug was left: a song added to or removed from the queue in the first moment of the player starting up is applied twice on Android's side (`insertAll` and the removals in `just_audio.dart`).

Not tried on a real phone yet; see "To check next".

## 1.6.101: automatic resyncs skip unchanged playlists

An automatic resync used to send one request per playlist (about 297 requests, up to 166 s, at most every 12 hours). About 249 of those playlists are info-only (the song list is kept, the songs aren't downloaded). Those are now left out when unchanged. That also saves about 3,177 song syncs that followed from them.

A playlist is left out only when all of these hold (`_unchangedPlaylistTracks` and `playlistUnchanged` in `downloads_service_backend.dart`):

- It's info-only, and this is an automatic resync with quick sync on.
- Its Etag and its details (`mostlyEqual`) match what's stored, and the server's track count matches the stored links.
- The Etag has been confirmed reliable on the server's Jellyfin version (below).
- Its song list has been stored at least once.
- Neither it nor a direct child (song, cover) has failed.

`DownloadsService.skipUnchangedPlaylists` turns this on just before an automatic resync. It stays off for the weekly full check (`fullPlaylistCheckInterval`) and when other sync work is running or left over. It's cleared when the user starts a sync and when the run ends.

### 1.6.102: the skip checks itself

The skip relies on Jellyfin giving a playlist a new Etag whenever its tracks change. Finamp now checks that itself, so it doesn't depend on Jellyfin staying at 12.4 (`etagPlan`, `etagCheckResult` and `recordEtagCheck` in `downloads_service.dart`; `_checkPlaylistEtag` in `downloads_service_backend.dart`):

- Before each automatic resync it reads Jellyfin's version (`/System/Info/Public`). On a cold start that happens with the sync, 10 s after the app opens, so opening isn't delayed.
- The first resync on a version it hasn't checked, or after an upgrade, is a full check. So is any resync where the version can't be read.
- During each full check, every playlist that would have been left out has its fresh track list compared with the stored one. Different tracks count against the Etag only if the playlist, asked for again, still has the same Etag; a new one means it was edited during the check.
- One playlist changed without a new Etag: the log says `Playlist skip turned off: …` (stored as `off|<version>` under `downloadsPlaylistEtagCheck`), and nothing is left out until Jellyfin's version changes.
- All the same, at least one compared, and the check finished (no sync left queued, every candidate compared): the Etag is confirmed (`ok|<version>`), and playlists are left out until the next full check.
- Anything less (offline partway, syncing paused, failures, nothing compared): the stored result is cleared and the log says `Playlist skip not confirmed …`, so the next automatic resync checks everything again.
- Log lines to look for: `Playlist skip checked on Jellyfin <version>: …` or `Playlist skip turned off: …`, and `<playlist> changed without a new etag.` for each mismatch.
- Known limit: reordering a playlist counts as changed. If Jellyfin didn't give it a new Etag (moving wasn't tested live), that turns the skip off, which is right, since a left-out playlist would keep its old order.
- Known limit: a library rescan that gives a song a new ID without a new playlist Etag also counts as a mismatch. That turns the skip off until the next Jellyfin version: safe, but it saves nothing meanwhile.
- After installing it, the first automatic resync is a full check, since no version has been checked yet.

Reviews: Codex and an independent agent (standing in for claude-checker, which isn't on the devbox) reviewed it, then rechecked three times. They found 8 bugs and 3 concerns: an interrupted or empty check recording `ok`; an edit during the check counting as a miss; a 5 s startup delay; a gap at the end of a run; a resync lost if the app closed within 10 s; a joined run confirming or dropping results; a user sync in the first 10 s going unnoticed. All were fixed, and both reviewers confirmed the final version with nothing open.

Confirmed working on 2026-12-28, from an uploaded log covering 28 November to 28 December (phone time):

| Automatic resync | Result | Time |
|---|---|---|
| 19 December | Full check: `Playlist skip checked on Jellyfin 12.4.0: all 334 unchanged playlists really were.` | 4 min 48 s |
| 21, 22, 23, 26 and 27 December | `Left out 334 unchanged playlists.` each time, with no `/Playlists/{id}/Items` requests | about 2–5 s each |
| 24 December | Full sync, nothing left out: Jellyfin's version couldn't be read | about 8 min 20 s |

- No `turned off`, `not confirmed` or `changed without a new etag` lines. The log starts on 28 November, so it doesn't show the first check after the update.
- On 24 December the phone's connection was dropping, and reading the version timed out after 5 s. Checking everything is the intended fallback, but it has two side effects: a weak connection when the app opens sets off the slow sync, and that sync restarts the 7-day timer without checking the Etags. So the next full check is due from 31 December, not 26 December.
- Since 1.6.106 the resync is left for next time when the version can't be read.

Evidence for relying on the Etag:

- Live test on the Jellyfin server with a throwaway playlist, since deleted: the Etag stayed the same with no edit and changed on add and on remove.
- Jellyfin's `master` source: the Etag is a hash of `DateLastSaved`, and add, remove and move all go through `UpdatePlaylistInternal`.

Also in 1.6.101: a burst of `/Playlists/{id}/Items` requests logs the first three in full, then one summary line (`RequestBurst` in `chopper_aggregate_logger.dart`). Failures always log in full.

Reviews: Codex and an independent agent reviewed it and rechecked the fixes. All confirmed bugs were fixed. The final fix (`mayLeaveOutPlaylists`) is what both suggested, and it has no review pass of its own.

### Known limits

- Moving a song within a playlist wasn't tested live, only read in the source.
- The source read was `master`; the `v12.4.0` tag wasn't available.
- `_unchangedPlaylistTracks` (was `_canSkipUnchangedPlaylist`), `_checkPlaylistEtag` and the recording in `executeSyncs` have no unit test, since they need the on-device database. Their decisions are tested through `playlistUnchanged`, `mayLeaveOutPlaylists`, `etagPlan`, `etagCheckResult` and `sameTracks`.
- A failed cover on an info-only song is retried only by the weekly check or a manual sync.
- If the user starts a sync during an automatic one, playlists already left out in that run stay left out until the next check.
- A playlist opened during a resync can show only in the summary count.
- A playlist with the same song twice is never left out, because its links are fewer than its track count. Safe, but saves nothing.
- A song swapped on the server with no change to the playlist's Etag or count waits for the weekly check.

## To check next

- **1.6.119 on the phone:** start an app update or a playlist download and leave the app: a notification should show how far it is, and it should finish. Set "Quality on mobile data" under Transcoding, switch Wi-Fi off and look at the quality label at the next song, then back on Wi-Fi. Hold the app's icon and try all four. Add the quick settings tile and use it with the app closed. Clear the queue while it plays and press Undo. Look at the song menu, the side menu and Radio's page. Listen Together on two devices: pause, seek and previous on one should reach the other.
- **1.6.118 on the phone:** open the app once after the update, set an alarm ten minutes ahead, restart the phone and leave it locked: it should ring with the phone's own alarm sound. With the crossfade off, play quiet and loud songs after each other, also with repeat one and after skipping: each should start at its own volume. Swipe the app away and press Next on the widget. With a second account on the phone: its Smart playlists and Saved queues should show nothing new of the first one's.
- **1.6.117 on the phone:** an alarm with an AI mix, how soon songs start at home and on mobile data, a run with Radio on, and the car's lists in offline mode.
- **1.6.116 on the phone:** tap a song far down in the Songs tab: that one should play. In Radio controls, tap "More like this" in airplane mode: the queue should stay. Connect headphones with a sound profile, change the DJ's volume and disconnect: your own setting should be back, and theirs again when they reconnect. Add the stats widget and look at it after midnight without opening Finamp+. Listen Together on two devices: let a song end, and both should go on to the next one together.
- **1.6.115 on the phone:** set an alarm two minutes ahead for each of these. Locked: the music starts over the lock screen. In use: the phone's alarm sound starts at once; try Stop, Snooze and Play music, and let the snoozed one ring. With media volume at zero: it should be heard, and the volume be zero again after Stop. Two alarms a minute apart. Skip one morning of a repeating alarm. Restart the phone with an alarm set.
- **1.6.114 on the phone:** the alarm in airplane mode with downloads (it should play those), and with none (the phone's own alarm sound). Snooze it, and cancel that on the alarm page. Open the app again hours after the alarm: it shouldn't ring. In the car, tap a song in a list. Sleep sounds: disconnect the earbuds. Close the app halfway through a song, open it, and see whether it's in Year in Music.
- **1.6.113 on the phone:** delete an album while it downloads: nothing of it should come back, and other downloads should go on. Offline, filter on favourites, and turn the order around with "Play count" chosen. Sleep timer on "After current track" with crossfade on: no bit of the next song. Turn the radio off with songs of your own queued.
- **1.6.112 on two devices:** both on 1.6.112. Play and skip some songs on one: the other's Year in Music and learned skips should show them after both have synced (up to 10 minutes later). Change a setting on one and open the app on the other: it should be there right away, without a restart. Block an artist on each before syncing: both should stay blocked.
- **1.6.111 on two devices:** turn on Server hub → Sync settings on one, join from the other, and see that both have the same theme and home screen. Change something on one: the other should say so within half a minute while it's open, and have it after "Restart now". Also: connect a Bluetooth device with a sound profile, which shouldn't change the other device.
- **1.6.110 on the phone:** in airplane mode (not the app's offline mode), tap "More like this" or "Go to album": it should say it couldn't connect. Ask for a playlist by voice in the car: it should stay on.
- **1.6.109 on the phone:** view a playlist sorted by name, edit it and take out one song: the others should keep the playlist's own order. Scroll through covers with a bad signal: they should come back by themselves. Untick a playlist in the add-to-playlist menu and close it straight away.
- **1.6.108 on the phone:** a new log after a day of use, to compare with 1.6.103 (1.3 s for a request after a pause, 2.6 s for a song's details with lyrics); lock-screen lyrics after a lost connection with the screen off.
- **1.6.107 on the phone:** swipe the app away while music plays and open it again; no network for ten seconds with Home open, and again while streaming; "Download again" on an album that's playing; the coloured row under Offline mode in the side menu (automatic offline mode may be paused).
- **Backup & restore (1.6.103):** export on one phone and import on another; check the logins, keys and settings.
- **The connection fix (1.6.104):** play a streamed song with the screen off and switch off Wi-Fi and mobile data for a minute. It should stay on the same song, keep its notification, and go on by itself. Also: Next twice quickly while waiting with shuffle on, pause and play while waiting, and a phone call while waiting.
- **Smart Downloads (1.6.104):** turn it on and see the playlist appear.
- **Analyzer:** from 1 January the number of failed songs should be down from 119 to about 3.
- **GitHub Actions:** find out why it's off (see the release steps).
- Nothing open for the playlist skip: it was confirmed on 2026-12-28 (see 1.6.102 above). The next weekly full check, due from 31 December, should log `Playlist skip checked on Jellyfin 12.4.0: …` again.
- If `Left out N unchanged playlists.` ever shows N near 0, find which condition fails. The most likely causes are the Etag not confirmed yet, `mostlyEqual` differing, or the stored links not matching the track count.

## What the logs showed (reviewed 2026-11-09)

Reviewed: the six October uploads in `Logs/` (24–28 October, up to 1.6.71) and the two latest uploads (28 October to 9 November, up to 1.6.100). 1.6.100 had no errors and one harmless warning, over only 4 plays.

1.6.101 (checked 2026-11-10, same upload): no errors and no failed requests. Three warnings, all normal: two `_buildQueueFromNativePlayerQueue` ignores and one WebSocket reconnect right after the update installed. Crossfade did 8 transitions with no underruns.

Already fixed, or not seen again. No need to re-investigate unless they come back:

| Problem | Status |
|---|---|
| `POST /Playlists` 400 on `IsPublic` | Fixed: an empty value is left out. Last seen 28 October. The 400 on 28 November was about `Ids`, see "1.6.104" |
| Play On retrying without a network | Fixed in 1.6.92 (`waitForNetwork`). Last seen 2 November |
| `MissingPluginException` on background engines | `BackgroundChannels.kt` registers them. Last seen 31 October |
| Screen wakelock `PlatformException` | Goes through `screen_wakelock.dart` now. Seen once, 5 November |
| Songs skipped on HTTP 500 and 404 | None since 29 October. Cause never established. The skips of 26 December were the disco compilation and lost signal, see "1.6.104" |
| `bool`/`double?` cast in `ScrollPosition.restoreScrollOffset` | Not seen since 26 October (115 times in one hour). Most likely a text field without a key of its own in a list that remembers its place (`dj_voice_settings_screen.dart`), fixed in 1.6.92 |
| Null check in `scrollToKey` (`queue_list.dart:85`) | The queue was closed before it had scrolled. Fixed in 1.6.113 |

Normal, no change needed:

- LRCLIB 502/503 failures come from its own service, and the app already retries them.
- `Ignoring call to _buildQueueFromNativePlayerQueue` is the app deliberately ignoring a call during a queue swap.
- Crossfade is healthy: 2 underruns in 1,283 readings.
