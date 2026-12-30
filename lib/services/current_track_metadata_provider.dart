import 'dart:async';

import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/app_opened.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/lrclib_service.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:flutter/widgets.dart' show WidgetsBinding;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:get_it/get_it.dart';

import 'metadata_provider.dart';

/// Has Riverpod bring the current track's details and lyrics up to date while the app isn't on screen. It does so by
/// itself with the next frame, and in the background there are none: https://github.com/rrousselGit/riverpod/issues/2671
void refreshTrackInBackground() {
  if (isAppOnScreen(WidgetsBinding.instance.lifecycleState) || !GetIt.instance.isRegistered<ProviderContainer>()) {
    return;
  }
  final container = GetIt.instance<ProviderContainer>();
  // Not if it's gone because nobody listens: reading it would start it again.
  if (container.exists(currentTrackMetadataProvider)) container.read(currentTrackMetadataProvider);
}

/// Provider to handle pre-fetching metadata for upcoming tracks
final currentTrackMetadataProvider = AutoDisposeProvider<AsyncValue<MetadataProvider?>>((ref) {
  // Called as soon as anything below changed. Not at once, as it can be while providers are being built.
  ref.onDispose(() => Timer.run(refreshTrackInBackground));

  final List<FinampQueueItem> precacheItems = GetIt.instance<QueueService>().peekQueue(
    next: 3,
    previous: 1,
    current: true,
  );
  for (final itemToPrecache in precacheItems) {
    BaseItemDto? base = itemToPrecache.baseItem;
    for (final part in [metadataProvider(base), serverLyricsProvider(base), trackPeopleProvider(base)]) {
      ref.listen(part, (_, _) {});
      ref.read(part); // forces it even in background
    }
  }

  final currentTrack = ref.watch(currentTrackProvider).value;
  if (currentTrack?.baseItem == null) return const AsyncValue.data(null);
  final metadata = ref.watch(metadataProvider(currentTrack!.baseItem));
  final value = metadata.valueOrNull;
  if (value == null) return metadata;

  final serverLyrics = ref.watch(serverLyricsProvider(currentTrack.baseItem));
  if (serverLyrics.valueOrNull case final lyrics?) return AsyncValue.data(value.withLyrics(lyrics));
  // Only the first time: when they load again, lyrics from LRCLIB stay until the server's are there.
  if (serverLyrics.isLoading && !serverLyrics.hasValue && !serverLyrics.hasError) {
    return const AsyncLoading<MetadataProvider?>().copyWithPrevious(metadata);
  }

  // Fall back to LRCLIB when the server has no lyrics (or failed to give them), online only.
  if (ref.watch(finampSettingsProvider.isOffline)) return metadata;
  return switch (ref.watch(lrclibLyricsProvider(value.item))) {
    AsyncData(value: final lyrics?) => AsyncValue.data(value.withLyrics(lyrics)),
    AsyncLoading() => const AsyncLoading<MetadataProvider?>().copyWithPrevious(metadata),
    _ => metadata,
  };
});

/// The current track's details and credits, without waiting for its lyrics.
final currentTrackDetailsProvider = AutoDisposeProvider<MetadataProvider?>((ref) {
  final item = ref.watch(currentTrackProvider).value?.baseItem;
  if (item == null) return null;
  final details = ref.watch(metadataProvider(item)).valueOrNull;
  final people = ref.watch(trackPeopleProvider(item)).valueOrNull;
  return people == null ? details : details?.withPeople(people);
});

final currentTrackProvider = StreamProvider((_) => GetIt.instance<QueueService>().getCurrentTrackStream());
