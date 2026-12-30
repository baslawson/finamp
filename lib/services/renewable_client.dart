import 'dart:async';
import 'dart:io' show HttpClient, HttpException, SocketException;

import 'package:chopper/chopper.dart' show Chain, Interceptor, Response;
import 'package:finamp/services/network_status.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart' show IOClient;
import 'package:logging/logging.dart';

/// Sends requests over connections it keeps open, and starts with new ones on [renew]. The phone switching between
/// Wi-Fi and mobile data leaves the old ones dead, which a request sent over one can take minutes to find out.
class RenewableClient extends http.BaseClient {
  RenewableClient(this._create) : _connections = _create();

  final HttpClient Function() _create;
  HttpClient _connections;
  late IOClient _client = IOClient(_connections);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => _client.send(request);

  /// How long requests under way get to finish on the old connections. Over a network that's gone they may never.
  @visibleForTesting
  static Duration patience = const Duration(minutes: 2);

  /// Requests under way are left to finish, so the old connections aren't closed right away: even without force, that
  /// cuts off those still being made.
  void renew() {
    final old = _connections;
    Timer(patience, () => old.close(force: true));
    _connections = _create();
    _client = IOClient(_connections);
  }

  @override
  void close() => _client.close();
}

/// Asks once more for what was cut off halfway, as when the phone switches networks. Only for reading: a request that
/// changes something may have arrived.
class CutOffRetry implements Interceptor {
  const CutOffRetry(this.client);

  final RenewableClient client;

  /// How long to give the phone to get onto the other network.
  @visibleForTesting
  static Duration pause = const Duration(seconds: 1);

  static final _logger = Logger("CutOffRetry");

  /// Whether [error] means a connection that was there ended, unlike one that couldn't be made.
  static bool isCutOff(Object error) =>
      NetworkStatus.isCutHandshake(error) ||
      (error is http.ClientException || error is SocketException || error is HttpException) &&
          const [
            "Software caused connection abort",
            "Connection closed",
            "Connection reset",
            "Broken pipe",
          ].any(error.toString().contains);

  @override
  FutureOr<Response<BodyType>> intercept<BodyType>(Chain<BodyType> chain) async {
    try {
      return await chain.proceed(chain.request);
    } catch (error) {
      if (chain.request.method != "GET" || !isCutOff(error)) rethrow;
      _logger.info("Cut off, asking once more: ${chain.request.url.path}");
      client.renew();
      await Future<void>.delayed(pause);
      return await chain.proceed(chain.request);
    }
  }
}
