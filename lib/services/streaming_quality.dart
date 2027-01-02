import 'dart:async';
import 'dart:io';

import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:logging/logging.dart';

/// The quality songs stream at on mobile data. Each song is queued with both addresses, and the player chooses as it
/// starts to load one (see `MobileStream.java`), so a queue needs no change when the phone leaves the Wi-Fi.
class StreamingQuality {
  const StreamingQuality({required this.format, required this.bitrate});

  final FinampTranscodingStreamingFormat format;
  final int bitrate;

  /// The bitrates to choose from, in bits per second. 0 is the same as anywhere else.
  static const mobileBitrates = [0, 320000, 256000, 192000, 128000, 96000, 64000];

  static const _channel = EventChannel("com.unicornsonlsd.finamp/mobile_stream");

  @visibleForTesting
  static bool android = Platform.isAndroid;

  /// What to stream at on mobile data, or null when that's no different from anywhere else.
  static StreamingQuality? get mobile {
    final settings = FinampSettingsHelper.finampSettings;
    if (!android || settings.mobileBitrate <= 0) return null;
    final format = settings.transcodingStreamingFormat;
    if (settings.shouldTranscode && !format.lossless && settings.transcodeBitrate <= settings.mobileBitrate) return null;
    return StreamingQuality(
      format: format.lossless ? DefaultSettings.transcodingStreamingFormat : format,
      bitrate: settings.mobileBitrate,
    );
  }

  /// What goes after the # of a song's address: where its [smaller] stream is, the [session] the player tells its
  /// choice for, and where the song's original is on the phone, if it's [kept] by the time it plays.
  static String fragment(Uri smaller, {required String session, String? kept}) => [
    "mobile=${Uri.encodeQueryComponent(smaller.toString())}",
    "id=${Uri.encodeQueryComponent(session)}",
    if (kept != null) "kept=${Uri.encodeQueryComponent(kept)}",
  ].join("&");

  /// The play sessions streaming the smaller one, newest last.
  static final _smaller = <String>{};

  /// Changes whenever the player has chosen a stream.
  static final chosen = ValueNotifier(0);

  static StreamSubscription<Object?>? _listening;

  /// Follows what the player chooses.
  static void start() {
    if (!android || _listening != null) return;
    _listening = _channel.receiveBroadcastStream().listen(
      (event) {
        if (event is! Map) return;
        note(event["id"] as String? ?? "", smaller: event["mobile"] == true);
      },
      onError: (Object e) => Logger("StreamingQuality").info("Couldn't follow which stream is chosen: $e"),
    );
  }

  @visibleForTesting
  static void note(String session, {required bool smaller}) {
    _smaller.remove(session);
    if (smaller) _smaller.add(session);
    // Songs long gone aren't asked about any more.
    while (_smaller.length > 200) {
      _smaller.remove(_smaller.first);
    }
    chosen.value++;
  }

  /// Whether [item] streams the smaller one for mobile data.
  static bool isSmaller(FinampQueueItem? item) => _smaller.contains(item?.item.extras?["playSessionId"]);

  /// Whether the server converts [item] to stream it.
  static bool transcoded(FinampQueueItem item) =>
      (item.item.extras?["shouldTranscode"] as bool? ?? false) || isSmaller(item);
}
