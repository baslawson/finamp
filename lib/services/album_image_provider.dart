import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:file/file.dart' as cache;
import 'package:finamp/services/artwork_file_cache.dart';
import 'package:finamp/services/cover_cache.dart';
import 'package:finamp/services/cover_download.dart';
import 'package:finamp/services/theme_provider.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:get_it/get_it.dart';
import 'package:logging/logging.dart';

import '../models/jellyfin_models.dart';
import 'downloads_service.dart';
import 'finamp_settings_helper.dart';
import 'jellyfin_api_helper.dart';

final albumImageProviderLogger = Logger("AlbumImageProvider");

class AlbumImageRequest {
  const AlbumImageRequest({required this.item, this.maxWidth, this.maxHeight});

  final BaseItemDto item;

  final int? maxWidth;

  final int? maxHeight;

  bool get fullQuality => maxWidth == null && maxHeight == null;

  @override
  bool operator ==(Object other) {
    return other is AlbumImageRequest &&
        other.maxHeight == maxHeight &&
        other.maxWidth == maxWidth &&
        other.item.id == item.id;
  }

  @override
  int get hashCode => Object.hash(item.id, maxHeight, maxWidth);
}

final Map<String?, AlbumImageRequest> albumRequestsCache = {};

// This caches mappings between cache keys and files on the player screen, to avoid the async delay of checking if
// the cached file actually exists when transitioning between non-precached items with identical images.
// Keeps the name of the library's own cache, so covers saved before are still found. Nothing else may use that one: the
// audio service gets a [StubImageCache].
final _imageCache = CacheManager(Config(DefaultCacheManager.key, fileService: CoverDownload()));
final _playerImageCache = ArtworkFileCache(
  read: (key) => _imageCache.getFileFromCache(key),
  download: (url, key) => _imageCache.downloadFile(url, key: key),
);

const _infiniteHeight = 999999;

final AutoDisposeProviderFamily<AlbumImageInfo, AlbumImageRequest>
albumImageProvider = Provider.autoDispose.family<AlbumImageInfo, AlbumImageRequest>((ref, request) {
  String? requestCacheKey = request.item.blurHash ?? request.item.imageId;
  // We currently only support square image requests
  assert(request.maxWidth == request.maxHeight);
  if (albumRequestsCache.containsKey(requestCacheKey)) {
    final cacheRequestHeight = albumRequestsCache[requestCacheKey]!.maxHeight;
    if ((request.maxHeight ?? _infiniteHeight) > (cacheRequestHeight ?? _infiniteHeight)) {
      albumRequestsCache[requestCacheKey] = request;
    }
  } else {
    albumRequestsCache[requestCacheKey] = request;
  }
  ref.onDispose(() {
    if (albumRequestsCache.containsKey(requestCacheKey)) {
      if (albumRequestsCache[requestCacheKey] == request) {
        albumRequestsCache.remove(requestCacheKey);
      }
    }
  });

  if (request.item.imageId == null) {
    return AlbumImageInfo.empty(request);
  }

  final jellyfinApiHelper = GetIt.instance<JellyfinApiHelper>();
  final isardownloader = GetIt.instance<DownloadsService>();

  File? downloadedImage = isardownloader.getImageDownload(item: request.item)?.file;

  String key;
  bool blurhashKey = false;
  if (request.item.blurHash != null) {
    key = request.item.blurHash! + request.maxWidth.toString() + request.maxHeight.toString();
    blurhashKey = true;
  } else {
    key = request.item.imageId! + request.maxWidth.toString() + request.maxHeight.toString();
  }

  downloadedImage ??= _playerImageCache.peek(key)?.file;

  if (downloadedImage == null) {
    final offline = ref.watch(finampSettingsProvider.isOffline);

    // TODO maybe we can reuse cached player images or existing sufficiently larger image requests instead of fetching from server

    Uri? imageUrl;

    if (offline) {
      imageUrl = null;
    } else if (request.fullQuality) {
      // No larger than it's shown: an original can be many megabytes.
      final side = artworkToFetch();
      imageUrl = jellyfinApiHelper.getImageUrl(item: request.item, maxWidth: side, maxHeight: side);
    } else {
      imageUrl = jellyfinApiHelper.getImageUrl(
        item: request.item,
        maxWidth: request.maxWidth,
        maxHeight: request.maxHeight,
      );
    }

    if (!offline && imageUrl == null) {
      return AlbumImageInfo.empty(request);
    }

    if (offline || request.fullQuality) {
      // If we want full quality player images, retrieve them via the image cache instead of linking directly.
      // In most cases, the initial null value will only be seen by the precache logic.
      var active = true;
      ref.onDispose(() => active = false);
      unawaited(
        Future<void>.sync(() async {
          final imageFile = offline
              // Offline, a small cover saved on the phone shows even when it's old.
              ? (!request.fullQuality && CoverCache.enabled
                    ? await CoverCache.saved(key)
                    : await _playerImageCache.readCached(key))
              : await _playerImageCache.load(key, imageUrl.toString());
          if (imageFile == null) return;
          // Only online loads come from the player cache; offline, a cover may come from the covers kept on the phone.
          if (blurhashKey && !offline && imageFile.source == FileSource.Online) {
            // The default validTill length is 7 days.  Images fetched by blurhash cannot change, as that would change the
            // blurhash, so update vaildTill to one year.
            var cacheObject = await _imageCache.store.retrieveCacheData(key);
            cacheObject = cacheObject!.copyWith(validTill: DateTime.now().add(Duration(days: 365)));
            await _imageCache.store.putFile(cacheObject);
          }
          if (active) {
            ref.state = _albumImageFromFile(imageFile.file, request);
          }
        }).catchError((Object error, StackTrace stack) {
          albumImageProviderLogger.warning('Unable to prepare cached artwork', error, stack);
        }),
      );
      // Temporary result for the frame or so the cache loads
      return AlbumImageInfo(null, request, null, fullQuality: request.fullQuality);
    } else {
      // Allow drawing albums up to 4X intrinsic size by setting scale
      return AlbumImageInfo(
        CachedImage(NetworkImage(imageUrl.toString(), scale: 0.25), key, stable: blurhashKey),
        request,
        imageUrl,
        fullQuality: request.fullQuality,
      );
    }
  }

  return _albumImageFromFile(downloadedImage, request);
});

AlbumImageInfo _albumImageFromFile(File file, AlbumImageRequest request) {
  // Downloads are already de-duped by blurHash and do not need CachedImage.
  return AlbumImageInfo(artworkFromFile(file, request), request, Uri.file(file.path), fullQuality: request.fullQuality);
}

/// The artwork in [file], decoded no larger than it's drawn: twice a sized request, and for a full-quality one (the
/// player's, which also fills the screen when zoomed) the screen's longest side, [fullLimit] by default.
@visibleForTesting
ImageProvider artworkFromFile(File file, AlbumImageRequest request, {int? fullLimit}) {
  // Allow drawing albums up to 4X intrinsic size by setting scale
  final out = FileImage(file, scale: 0.25);
  if (!request.fullQuality) {
    // Limit memory cached image size to twice displayed size
    // This helps keep cache usage by fileImages in check
    // Caching smaller at 2X size results in blurriness comparable to
    // NetworkImages fetched with display size
    return ResizeImage(
      out,
      width: request.maxWidth! * 2,
      height: request.maxHeight! * 2,
      policy: ResizeImagePolicy.fit,
    );
  }
  // A 4000-pixel cover would otherwise take 64 MB decoded. Smaller ones decode as they are.
  final limit = fullLimit ?? fullArtworkLimit();
  return ResizeImage(out, width: limit, height: limit, policy: ResizeImagePolicy.fit, allowUpscaling: false);
}

/// The longest side of the largest screen connected, in pixels: full-quality artwork fills no more than that (zoomed in
/// on it can be a little softer). Every screen counts, not only the one showing the app, so a window moved to a larger
/// one still gets sharp artwork.
@visibleForTesting
int fullArtworkLimit() => artworkLimit(
  displays: [for (final display in PlatformDispatcher.instance.displays) (display.size, display.devicePixelRatio)],
  views: [for (final view in PlatformDispatcher.instance.views) view.physicalSize],
  appPixels: !kIsWeb && Platform.isLinux,
);

/// The longest side a full-quality cover is fetched at, in pixels: it's never shown larger than the shorter side of the
/// screen.
@visibleForTesting
int artworkToFetch() => artworkLimit(
  displays: [
    for (final display in PlatformDispatcher.instance.displays)
      (Size.square(display.size.shortestSide), display.devicePixelRatio),
  ],
  views: [for (final view in PlatformDispatcher.instance.views) Size.square(view.physicalSize.shortestSide)],
  appPixels: !kIsWeb && Platform.isLinux,
);

/// The longest side among [displays] (each a size and pixel ratio) and the [views] showing the app, in pixels; at least
/// 1024, and 2048 with none known. [appPixels] when displays are sized in scaled pixels rather than real ones, as on Linux.
@visibleForTesting
int artworkLimit({required Iterable<(Size, double)> displays, required Iterable<Size> views, required bool appPixels}) {
  var longest = 0.0;
  for (final (size, ratio) in displays) {
    longest = max(longest, max(size.width, size.height) * (appPixels ? ratio : 1));
  }
  for (final size in views) {
    longest = max(longest, max(size.width, size.height));
  }
  return longest <= 0 ? 2048 : max(1024, longest.ceil());
}

class CachedImage extends ImageProvider<CachedImage> {
  CachedImage(ImageProvider base, this.cacheKey, {this.stable = false}) : _base = base;

  final ImageProvider _base;

  final String? cacheKey;

  /// Whether [cacheKey] names this exact image (a blurhash), so a saved copy can be kept long.
  final bool stable;

  double get scale => switch (_base) {
    NetworkImage() => _base.scale,
    FileImage() => _base.scale,
    _ => throw UnsupportedError("Unsupported base image provider $_base"),
  };

  String get location => switch (_base) {
    NetworkImage() => _base.url,
    FileImage() => _base.file.path,
    _ => throw UnsupportedError("Unsupported base image provider $_base"),
  };

  @override
  ImageStreamCompleter loadImage(CachedImage key, ImageDecoderCallback decode) {
    final base = key._base;
    final cacheKey = key.cacheKey;
    // A cover from the server is kept on the phone, so it doesn't have to be fetched again after a restart. Turned off,
    // it still comes over the app's own connections.
    if (base is NetworkImage && cacheKey != null) {
      var saved = false;
      final completer = MultiFrameImageStreamCompleter(
        codec: () async {
          Uint8List bytes;
          if (!CoverCache.enabled) {
            return decode(await ui.ImmutableBuffer.fromUint8List(await CoverCache.fetch(base.url)));
          }
          try {
            bytes = await CoverCache.bytes(base.url, cacheKey, stable: key.stable);
            saved = true;
          } catch (e) {
            if (CoverCache.isNetworkFailure(e)) rethrow;
            // Keeping covers is optional: with the phone's storage failing, the cover still comes from the server.
            albumImageProviderLogger.fine('Cover not kept, fetching it directly', e);
            bytes = await CoverCache.fetch(base.url);
          }
          return decode(await ui.ImmutableBuffer.fromUint8List(bytes));
        }(),
        scale: base.scale,
        debugLabel: base.url,
      );
      // A kept cover that won't decode, whether at once or only at its frame (a cut-off file), is deleted. Any failure
      // also leaves Flutter's image cache, as NetworkImage's do, so the cover is asked for again next time instead of
      // staying blank until a restart.
      completer.addEphemeralErrorListener((_, _) {
        if (saved) unawaited(CoverCache.discard(cacheKey));
        scheduleMicrotask(() => PaintingBinding.instance.imageCache.evict(key));
      });
      return completer;
    }
    return base.loadImage(base, decode);
  }

  @override
  Future<CachedImage> obtainKey(ImageConfiguration configuration) => SynchronousFuture<CachedImage>(this);

  @override
  bool operator ==(Object other) {
    if (other.runtimeType != runtimeType) {
      return false;
    }
    if (cacheKey != null) {
      return other is CachedImage && other.cacheKey == cacheKey && other.scale == scale;
    }
    return other is CachedImage && other.location == location && other.scale == scale;
  }

  @override
  int get hashCode => Object.hash(cacheKey ?? location, scale);

  @override
  String toString() => 'CachedImage("$location", scale: ${scale.toStringAsFixed(1)})';
}

@immutable
class AlbumImageInfo extends FinampImage {
  const AlbumImageInfo(super.image, this.albumRequest, this.uri, {required super.fullQuality});

  const AlbumImageInfo.empty(this.albumRequest) : uri = null, super(null, fullQuality: true);

  final AlbumImageRequest albumRequest;

  final Uri? uri;

  FinampThemeImage asTheme(ThemeInfo themeRequest) => FinampThemeImage(image, themeRequest, fullQuality: fullQuality);

  @override
  BaseItemDto get item => albumRequest.item;
}

/// This cache implementation does nothing but throw errors.  It is fed to audio service, which should not try to use
/// it due to our player image caching logic.  audio service cannot deduplicate images by blurhash, so we should
/// avoid feeding it network images directly.
class StubImageCache implements BaseCacheManager {
  @override
  Future<void> dispose() {
    throw UnsupportedError("This cache should not be used");
  }

  @override
  Future<FileInfo> downloadFile(String url, {String? key, Map<String, String>? authHeaders, bool force = false}) {
    throw UnsupportedError("This cache should not be used");
  }

  @override
  Future<void> emptyCache() {
    throw UnsupportedError("This cache should not be used");
  }

  @override
  Stream<FileInfo> getFile(String url, {String? key, Map<String, String>? headers}) {
    throw UnsupportedError("This cache should not be used");
  }

  @override
  Future<FileInfo?> getFileFromCache(String key, {bool ignoreMemCache = false}) {
    throw UnsupportedError("This cache should not be used");
  }

  @override
  Future<FileInfo?> getFileFromMemory(String key) {
    throw UnsupportedError("This cache should not be used");
  }

  @override
  Stream<FileResponse> getFileStream(String url, {String? key, Map<String, String>? headers, bool? withProgress}) {
    throw UnsupportedError("This cache should not be used");
  }

  @override
  Future<cache.File> getSingleFile(String url, {String? key, Map<String, String>? headers}) {
    throw UnsupportedError("This cache should not be used");
  }

  @override
  Future<cache.File> putFile(
    String url,
    Uint8List fileBytes, {
    String? key,
    String? eTag,
    Duration maxAge = const Duration(days: 30),
    String fileExtension = 'file',
  }) {
    throw UnsupportedError("This cache should not be used");
  }

  @override
  Future<cache.File> putFileStream(
    String url,
    Stream<List<int>> source, {
    String? key,
    String? eTag,
    Duration maxAge = const Duration(days: 30),
    String fileExtension = 'file',
  }) {
    throw UnsupportedError("This cache should not be used");
  }

  @override
  Future<void> removeFile(String key) {
    throw UnsupportedError("This cache should not be used");
  }
}
