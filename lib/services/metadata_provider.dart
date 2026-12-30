import 'package:collection/collection.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/services/item_by_id_provider.dart';
import 'package:finamp/services/network_status.dart';
import 'package:finamp/services/self_repair.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:get_it/get_it.dart';
import 'package:logging/logging.dart';

import '../models/jellyfin_models.dart';
import 'downloads_service.dart';
import 'finamp_settings_helper.dart';
import 'jellyfin_api_helper.dart';

final metadataProviderLogger = Logger("MetadataProvider");

/// A storage container for metadata about a track.  The codec information will reflect
/// the downloaded file if appropriate, even for transcoded downloads.  Online
/// transcoding will not be reflected.
class MetadataProvider {
  static const speedControlGenres = ["audiobook", "podcast", "speech"];
  static const speedControlLongTrackDuration = Duration(minutes: 15);
  static const speedControlLongAlbumDuration = Duration(hours: 3);

  final PlaybackInfoResponse playbackInfo;
  final BaseItemDto item;
  final LyricDto? lyrics;
  bool isDownloaded;
  bool qualifiesForPlaybackSpeedControl;
  double? albumNormalizationGain;
  final List<BaseItemPerson>? people;

  MetadataProvider({
    required this.item,
    required this.playbackInfo,
    this.lyrics,
    this.isDownloaded = false,
    this.qualifiesForPlaybackSpeedControl = false,
    this.albumNormalizationGain,
    this.people,
  });

  MediaSourceInfo get mediaSourceInfo => playbackInfo.mediaSources!.first;

  /// Whether the server has lyrics for this track.
  bool get serverHasLyrics => mediaSourceInfo.mediaStreams.any((e) => e.type == "Lyric");

  /// Whether lyrics are available, from the server or found on LRCLIB.
  bool get hasLyrics => serverHasLyrics || lyrics != null;

  MetadataProvider withLyrics(LyricDto lyrics) => _copyWith(lyrics: lyrics);

  MetadataProvider withPeople(List<BaseItemPerson> people) => _copyWith(people: people);

  MetadataProvider _copyWith({LyricDto? lyrics, List<BaseItemPerson>? people}) => MetadataProvider(
    item: item,
    playbackInfo: playbackInfo,
    lyrics: lyrics ?? this.lyrics,
    isDownloaded: isDownloaded,
    qualifiesForPlaybackSpeedControl: qualifiesForPlaybackSpeedControl,
    albumNormalizationGain: albumNormalizationGain,
    people: people ?? this.people,
  );
}

/// The lyrics the server has for a track, or those downloaded with it when offline. Null if there are none. Apart from
/// [metadataProvider], so the details don't wait for the lyrics.
final serverLyricsProvider = FutureProvider.autoDispose.family<LyricDto?, BaseItemDto>((ref, item) async {
  final offline = ref.watch(finampSettingsProvider.isOffline);

  final details = offline || item.hasLyrics != true ? ref.watch(metadataProvider(item).future) : null;

  //!!! only use offline metadata if the app is in offline mode
  // Finamp should always use the server metadata when online, if possible
  if (offline) {
    final downloaded = (await details)?.serverHasLyrics ?? false
        ? await GetIt.instance<DownloadsService>().getLyricsDownload(baseItem: item)
        : null;
    metadataProviderLogger.fine("${downloaded == null ? "No" : "Got"} offline lyrics for '${item.name}'");
    return downloaded?.lyricDto;
  }

  try {
    return await retryOnceConnected(ref, () async {
      // Usually known beforehand, which saves waiting for the details.
      if (details != null) {
        final loaded = await details;
        // Not known, rather than none. Once the details are there, this starts over.
        if (loaded == null) throw StateError("the details couldn't be loaded");
        if (!loaded.serverHasLyrics) return null;
      }
      metadataProviderLogger.fine("Fetching lyrics for '${item.name}' (${item.id})");
      return await GetIt.instance<JellyfinApiHelper>().getLyrics(itemId: item.id);
    });
  } catch (e) {
    metadataProviderLogger.warning("Failed to fetch lyrics for '${item.name}' (${item.id})", e);
    rethrow;
  }
});

/// Everyone who worked on a track, if the player shows them. Not part of the item in lists.
final trackPeopleProvider = FutureProvider.autoDispose.family<List<BaseItemPerson>?, BaseItemDto>((ref, item) async {
  final chipConfig = ref.watch(finampSettingsProvider.featureChipsConfiguration);
  if (ref.watch(finampSettingsProvider.isOffline) ||
      !chipConfig.enabled ||
      !chipConfig.features.contains(FinampFeatureChipType.additionalPeople)) {
    return item.people;
  }
  try {
    final items = await retryOnceConnected(
      ref,
      () => GetIt.instance<JellyfinApiHelper>().getItems(itemIds: [item.id], fields: "People"),
    );
    return items?.firstOrNull?.people;
  } catch (e) {
    metadataProviderLogger.warning("Failed to fetch people for '${item.name}' (${item.id})", e);
    rethrow;
  }
});

final AutoDisposeFutureProviderFamily<MetadataProvider?, BaseItemDto> metadataProvider = FutureProvider.autoDispose
    .family<MetadataProvider?, BaseItemDto>((ref, item) async {
      Future<BaseItemDto?>? parentFuture;
      if (item.parentId != null) {
        parentFuture = ref.watch(itemByIdProvider(item.parentId!).future);
      }

      final jellyfinApiHelper = GetIt.instance<JellyfinApiHelper>();
      final downloadsService = GetIt.instance<DownloadsService>();

      metadataProviderLogger.fine("Fetching metadata for '${item.name}' (${item.id})");

      //!!! only use offline metadata if the app is in offline mode
      // Finamp should always use the server metadata when online, if possible
      final offline = ref.watch(finampSettingsProvider.isOffline);
      final serverPlaybackInfo = offline
          ? null
          : retryOnceConnected(ref, () => jellyfinApiHelper.getPlaybackInfo(item.id)).then<PlaybackInfoResponse?>(
              (info) => info,
              onError: (Object e) {
                metadataProviderLogger.failure("Failed to fetch metadata for '${item.name}' (${item.id})", e);
                return null;
              },
            );

      PlaybackInfoResponse? playbackInfo;
      PlaybackInfoResponse? localPlaybackInfo;

      final downloadStub = await downloadsService.getTrackInfo(id: item.id);
      if (downloadStub != null) {
        final downloadItem = await ref.watch(downloadsService.itemProvider(downloadStub).future);
        if (downloadItem != null && downloadItem.state.isComplete) {
          metadataProviderLogger.fine("Got offline metadata for '${item.name}'");
          var profile = downloadItem.fileTranscodingProfile;
          var audioStream =
              downloadItem.baseItem!.mediaStreams?.firstWhereOrNull((s) => s.type == "Audio") ??
              downloadItem.baseItem!.mediaStreams?.firstOrNull;
          // We could explicitly get a mediaSource of type Default, but just grabbing
          // the first seems to generally work?
          var codec = profile?.codec != FinampTranscodingCodec.original ? profile?.codec.name : audioStream?.codec;
          var container = profile?.codec != FinampTranscodingCodec.original
              ? profile?.codec.container
              : downloadItem.baseItem!.mediaSources?.firstOrNull?.container;
          var bitrate = profile?.codec != FinampTranscodingCodec.original
              ? profile?.stereoBitrate
              : downloadItem.baseItem!.mediaSources?.firstOrNull?.bitrate;

          // We cannot create accurate MediaStreams for a transcoded item,so
          // just return the lyrics stream, as those are not affected and will not
          // be shown if the mediaStream is not present
          List<MediaStream> mediaStream = profile?.codec != FinampTranscodingCodec.original
              ? [
                      MediaStream(
                        index: 0,
                        type: "Audio",
                        codec: codec,
                        bitRate: bitrate,
                        sampleRate: null,
                        channels: null,
                        // Lossy formats do not have a fixed bit depth
                        //bitDepth: audioStream?.bitDepth,
                        bitDepth: null,
                        isInterlaced: false,
                        isDefault: true,
                        isForced: false,
                        isExternal: false,
                        isTextSubtitleStream: false,
                        supportsExternalStream: false,
                      ),
                    ]
                    .followedBy(downloadItem.baseItem!.mediaStreams?.where((x) => x.type == "Lyric").toList() ?? [])
                    .toList()
              : downloadItem.baseItem!.mediaStreams ?? [];

          localPlaybackInfo = PlaybackInfoResponse(
            mediaSources: [
              MediaSourceInfo(
                id: downloadItem.baseItem!.id,
                protocol: "File",
                type: "Default",
                isRemote: false,
                supportsTranscoding: false,
                supportsDirectStream: false,
                supportsDirectPlay: true,
                isInfiniteStream: false,
                requiresOpening: false,
                requiresClosing: false,
                requiresLooping: false,
                supportsProbing: false,
                mediaStreams: mediaStream,
                readAtNativeFramerate: false,
                ignoreDts: false,
                ignoreIndex: false,
                genPtsInput: false,
                bitrate: bitrate,
                container: container,
                name: downloadItem.baseItem!.mediaSources?.first.name,
                size: await downloadsService.getFileSize(downloadStub),
              ),
            ],
          );
        }
      }

      if (offline) {
        playbackInfo = localPlaybackInfo;
      } else {
        playbackInfo = await serverPlaybackInfo;

        // update **PARTS** of playbackInfo with localPlaybackInfo if available
        if (playbackInfo != null && localPlaybackInfo != null && (playbackInfo.mediaSources?.isNotEmpty ?? false)) {
          playbackInfo.mediaSources!.first.protocol = localPlaybackInfo.mediaSources!.first.protocol;
          playbackInfo.mediaSources!.first.bitrate = localPlaybackInfo.mediaSources!.first.bitrate;
          var remoteBitDepth = playbackInfo.mediaSources!.first.mediaStreams
              .firstWhereOrNull((x) => x.type == "Audio")
              ?.bitDepth;
          // Use lyrics mediastream from online item, but take all other streams
          // from downloaded item
          playbackInfo.mediaSources!.first.mediaStreams = playbackInfo.mediaSources!.first.mediaStreams
              .where((x) => x.type == "Lyric")
              .toList();
          playbackInfo.mediaSources!.first.mediaStreams.addAll(
            localPlaybackInfo.mediaSources!.first.mediaStreams.where((x) => x.type != "Lyric"),
          );
          var audioStream = playbackInfo.mediaSources!.first.mediaStreams.firstWhereOrNull((x) => x.type == "Audio");
          // we don't specify a bit depth when downloading, so the remote bit depth should be accurate
          if (audioStream != null) {
            audioStream.bitDepth = remoteBitDepth;
          }
          playbackInfo.mediaSources!.first.container = localPlaybackInfo.mediaSources!.first.container;
          playbackInfo.mediaSources!.first.size = localPlaybackInfo.mediaSources!.first.size;
        }
      }

      if (playbackInfo == null) {
        metadataProviderLogger.warning("Couldn't load metadata for '${item.name}' (${item.id})");
        return null;
      }

      BaseItemDto? parent;
      if (parentFuture != null) {
        parent = await parentFuture;
      }

      final metadata = MetadataProvider(
        item: item,
        playbackInfo: playbackInfo,
        isDownloaded: localPlaybackInfo != null,
        albumNormalizationGain: parent?.normalizationGain,
        people: item.people,
      );

      for (final genre in item.genres ?? []) {
        if (MetadataProvider.speedControlGenres.contains(genre.toLowerCase())) {
          metadata.qualifiesForPlaybackSpeedControl = true;
          break;
        }
      }
      if (!metadata.qualifiesForPlaybackSpeedControl &&
          (metadata.mediaSourceInfo.runTimeTicks ?? 0) >
              MetadataProvider.speedControlLongTrackDuration.inMicroseconds * 10) {
        // we might want playback speed control for long tracks (like podcasts or audiobook chapters)
        metadata.qualifiesForPlaybackSpeedControl = true;
      }

      // check if item qualifies for having playback speed control available
      if (!metadata.qualifiesForPlaybackSpeedControl &&
          parent != null &&
          (parent.runTimeTicks ?? 0) > MetadataProvider.speedControlLongAlbumDuration.inMicroseconds * 10) {
        metadata.qualifiesForPlaybackSpeedControl = true;
      }

      metadataProviderLogger.fine("Fetched metadata for '${item.name}' (${item.id})");

      return metadata;
    });
