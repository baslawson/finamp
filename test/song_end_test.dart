// What the sleep timer counts as a finished song, and that a quick pause and play aren't undone by a fade.
import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/music_player_background_task.dart';
import 'package:finamp/services/playback_history_service.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import 'player_harness.dart';

class _Queue extends Fake implements QueueService {
  @override
  FinampLoopMode loopMode = FinampLoopMode.none;
}

class _Downloads extends Fake implements DownloadsService {
  @override
  bool? isFavorite(BaseItemDto item) => false;
}

class _History extends Fake implements PlaybackHistoryService {
  @override
  Future<void> reportPlaybackStopped() async {}
}

void main() {
  setUpAll(() async {
    await setUpEverything();
    GetIt.instance.registerSingleton<DownloadsService>(_Downloads());
    GetIt.instance.registerSingleton<PlaybackHistoryService>(_History());
  });
  tearDownAll(() => folder.delete(recursive: true));

  tearDown(() async {
    player.clearSleepTimer();
    queue.reloading = false;
    await player.setRepeatMode(AudioServiceRepeatMode.none);
    FinampSetters.setAudioFadeInDuration(Duration.zero);
    FinampSetters.setAudioFadeOutDuration(Duration.zero);
    FinampSetters.setRadioEnabled(false);
    back();
    await player.clearFinampQueueItems();
    await player.stopPlayback(); // or the next test's player events go nowhere
    await wait(50);
  });

  Future<void> at(Duration position) async {
    native.device!
      ..position = position.inMilliseconds
      ..emit();
    expect(native.device!.disposed, isFalse);
    await wait(50);
  }

  group('a sleep timer of songs', () {
    test('counts a song that repeats', () async {
      final items = await load(['a', 'b']);
      player.mediaItem.add(items.first.item);
      await player.setRepeatMode(AudioServiceRepeatMode.one);
      await wait(50);
      player.startSleepTimer(SleepTimer(0, 3));
      await at(const Duration(minutes: 3, seconds: 59));
      expect(player.sleepTimer!.remainingTracks, 3);
      await at(Duration.zero);
      expect(player.sleepTimer!.remainingTracks, 2);
      // Going back to its start isn't its end.
      await at(const Duration(minutes: 3, seconds: 50));
      await player.seek(Duration.zero);
      await wait(50);
      expect(player.sleepTimer!.remainingTracks, 2);
      await at(const Duration(minutes: 3, seconds: 59));
      await at(Duration.zero);
      expect(player.sleepTimer!.remainingTracks, 1);
      expect(player.paused, isFalse);
      await at(const Duration(minutes: 3, seconds: 59, milliseconds: 800));
      expect(player.paused, isTrue);
    });

    test("doesn't count the same song in a reloaded queue", () async {
      player.mediaItem.add((await load(['a', 'b'])).first.item);
      await wait(50);
      player.startSleepTimer(SleepTimer(0, 3));
      queue.reloading = true;
      player.mediaItem.add(song('a again').item);
      await wait(50);
      expect(player.sleepTimer!.remainingTracks, 3);
      queue.reloading = false;
      player.mediaItem.add(song('b').item);
      await wait(50);
      expect(player.sleepTimer!.remainingTracks, 2);
    });
  });

  for (final mode in [AudioServiceRepeatMode.none, AudioServiceRepeatMode.one, AudioServiceRepeatMode.all]) {
    test('a song loaded again far into it has not ended for the sleep timer, with $mode', () async {
      final items = await load(['a', 'b']);
      player.mediaItem.add(items.first.item);
      await player.setRepeatMode(mode);
      await wait(50);
      player.startSleepTimer(SleepTimer(0, 3));
      await at(const Duration(minutes: 3, seconds: 20));
      online = false;
      native.offline = true;
      native.device!.fail(200000);
      await wait(300);
      back();
      await wait(800);
      expect(player.sleepTimer!.remainingTracks, 3);
    });

    test("opening and leaving karaoke doesn't end a song for the sleep timer, with $mode", () async {
      final items = await load(['a', 'b']);
      player.mediaItem.add(items.first.item);
      await player.setRepeatMode(mode);
      await wait(50);
      player.startSleepTimer(SleepTimer(0, 3));
      await at(const Duration(minutes: 3, seconds: 20));
      await player.setKaraokeMix(queueId: items.first.id, file: File('${folder.path}/karaoke.m4a')..createSync());
      await wait(300);
      expect(player.sleepTimer!.remainingTracks, 3);
      await player.setKaraokeMix(queueId: items.first.id);
      await wait(300);
      expect(player.sleepTimer!.remainingTracks, 3);
    });
  }

  test('no other song follows one that repeats, except on the radio, or the last of the sleep timer', () async {
    final service = _Queue();
    expect(service.endsWithCurrent(player), isFalse);
    service.loopMode = FinampLoopMode.one;
    expect(service.endsWithCurrent(player), isTrue);
    FinampSetters.setRadioEnabled(true);
    expect(service.endsWithCurrent(player), isFalse);
    player.startSleepTimer(SleepTimer(0, 2));
    expect(service.endsWithCurrent(player), isFalse);
    player.sleepTimer!.onTrackCompleted(trackEndedNormally: true);
    expect(service.endsWithCurrent(player), isTrue);
    // Nor while it fades out at the end of the timer, which is gone by then.
    FinampSetters.setAudioFadeOutDuration(const Duration(milliseconds: 400));
    player.clearSleepTimer();
    player.mediaItem.add((await load(['a', 'b'])).first.item);
    await wait(50);
    player.startSleepTimer(SleepTimer(0, 1));
    await at(const Duration(minutes: 3, seconds: 59, milliseconds: 800));
    await wait(50);
    expect((player.sleepTimer, player.paused), (null, false));
    expect(service.endsWithCurrent(player), isTrue);
    await wait(600);
    expect(player.paused, isTrue);
    expect(service.endsWithCurrent(player), isFalse);
  });

  test('nor when the sleep timer ends during a fade-in, which is turned around', () async {
    final service = _Queue();
    FinampSetters.setAudioFadeInDuration(const Duration(milliseconds: 600));
    FinampSetters.setAudioFadeOutDuration(const Duration(milliseconds: 600));
    await load(['a', 'b']);
    await wait(250);
    player.completeSleepTimer();
    await wait(100);
    expect(player.fadeState.value.fadeDirection, FadeDirection.fadeOut);
    expect(service.endsWithCurrent(player), isTrue);
    await wait(700);
    expect(player.paused, isTrue);
    unawaited(player.play());
    await wait(100);
    expect(service.endsWithCurrent(player), isFalse);
  });

  group('with only a fade', () {
    test('out, playing again during it plays on', () async {
      FinampSetters.setAudioFadeOutDuration(const Duration(milliseconds: 400));
      await load(['a']);
      unawaited(player.pause());
      await wait(150);
      expect(player.fadeState.value.fadeDirection, FadeDirection.fadeOut);
      unawaited(player.play());
      await wait(600);
      expect(player.paused, isFalse);
      expect(player.fadeState.value.fadeDirection, FadeDirection.none);
    });

    test('in, one right after another starts from silence and takes its time', () async {
      FinampSetters.setAudioFadeInDuration(const Duration(seconds: 1));
      await load(['a']);
      await wait(700);
      await player.pause();
      unawaited(player.play());
      await wait(600);
      // The first fade doesn't join in, which would have it done by now.
      expect(player.fadeState.value.fadeDirection, FadeDirection.fadeIn);
      expect(player.fadeState.value.fadeVolume, lessThan(0.8));
      await wait(700);
      expect(player.fadeState.value.fadeDirection, FadeDirection.none);
    });

    test('in, pausing and playing during it plays on', () async {
      FinampSetters.setAudioFadeInDuration(const Duration(milliseconds: 400));
      await load(['a']);
      expect(player.fadeState.value.fadeDirection, FadeDirection.fadeIn);
      await player.pause();
      expect(player.paused, isTrue);
      unawaited(player.play());
      await wait(100);
      expect(player.paused, isFalse);
      await wait(600);
      expect(player.paused, isFalse);
      expect(player.fadeState.value.fadeDirection, FadeDirection.none);
    });
  });
}
