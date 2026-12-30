import 'dart:async';
import 'dart:io' show HttpException, HttpStatus;
import 'dart:typed_data';

import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/renewable_client.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:get_it/get_it.dart';
import 'package:http/http.dart' as http;

/// Fetches covers over the connections the app keeps open to the server, and gives up on one that stays silent. The
/// cache library fetches ten covers at once without any time limit: ten that never got an answer, as when the signal
/// was lost, kept every other cover waiting until a restart.
class CoverDownload extends FileService {
  /// How long the server may take to answer, and how long the cover may then stand still.
  @visibleForTesting
  static Duration silence = const Duration(seconds: 30);

  @visibleForTesting
  static http.Client Function() client = () => GetIt.instance<JellyfinApiHelper>().jellyfinApi.client.httpClient;

  static Future<http.StreamedResponse> _send(String url, [Map<String, String>? headers]) {
    final connections = client();
    return CutOffRetry.once(connections, "a cover", () async {
      final givenUp = Completer<void>();
      Never giveUp() {
        // Also ends the request itself, which would otherwise keep its connection busy.
        if (!givenUp.isCompleted) givenUp.complete();
        throw TimeoutException("The server didn't send the cover", silence);
      }

      final request = http.AbortableRequest("GET", Uri.parse(url), abortTrigger: givenUp.future);
      if (headers != null) request.headers.addAll(headers);
      final response = await connections.send(request).timeout(silence, onTimeout: giveUp);
      return http.StreamedResponse(
        response.stream.timeout(
          silence,
          onTimeout: (sink) {
            try {
              giveUp();
            } on TimeoutException catch (e) {
              sink.addError(e);
            }
            sink.close();
          },
        ),
        response.statusCode,
        contentLength: response.contentLength,
        request: response.request,
        headers: response.headers,
        reasonPhrase: response.reasonPhrase,
      );
    });
  }

  /// Ends an answer nobody reads, which would otherwise keep its connection.
  static void _drop(http.StreamedResponse response) => unawaited(response.stream.listen(null).cancel());

  @override
  Future<FileServiceResponse> get(String url, {Map<String, String>? headers}) async {
    final response = await _send(url, headers);
    // The cache library only reads the answers that hold a cover.
    if (const [HttpStatus.ok, HttpStatus.accepted].contains(response.statusCode)) return HttpGetResponse(response);
    _drop(response);
    return HttpGetResponse(
      http.StreamedResponse(
        const Stream.empty(),
        response.statusCode,
        headers: response.headers,
        request: response.request,
      ),
    );
  }

  /// The cover at [url], not kept.
  static Future<Uint8List> bytes(String url) async {
    final response = await _send(url);
    if (response.statusCode != HttpStatus.ok) {
      _drop(response);
      throw HttpException('Cover request answered ${response.statusCode}');
    }
    return response.stream.toBytes();
  }
}
