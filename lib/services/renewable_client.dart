import 'dart:async';
import 'dart:io'
    show ConnectionTask, HttpClient, HttpException, Platform, RawSocketOption, SecureSocket, Socket, SocketException;

import 'package:chopper/chopper.dart' show Chain, Interceptor, Response;
import 'package:finamp/services/network_status.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart' show IOClient;
import 'package:logging/logging.dart';

/// Sends requests over connections it keeps open, and starts with new ones on [renew]. The phone switching between
/// Wi-Fi and mobile data leaves the old ones dead, which a request sent over one can take minutes to find out.
class RenewableClient extends http.BaseClient {
  RenewableClient(this._create) {
    _open();
  }

  final HttpClient Function() _create;
  late HttpClient _connections;
  late IOClient _client;

  /// How long a connection is kept without being used. A new one costs several trips to the server, which away from
  /// home takes about a second; Dart's own 15 seconds had nearly every new song pay that. Longer than this, routers and
  /// mobile networks may have forgotten the connection, and Caddy closes it after 5 minutes. A server that closes it
  /// sooner, as Jellyfin does by itself, says so, and it's no longer used.
  static const keepUnused = Duration(minutes: 4);

  static final _noticesSilence = Platform.isAndroid || Platform.isLinux;

  /// The time of day, which unlike a timer goes on while the phone sleeps.
  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  DateTime? _lastUsed;

  void _open() {
    // Where [connect] can't notice a forgotten connection, Dart's own limit stays.
    _connections = _create();
    if (_noticesSilence) _connections.idleTimeout = keepUnused;
    _client = IOClient(_connections);
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final time = now();
    // The phone may have slept through the end of these, and would only find out by waiting for an answer.
    if (_lastUsed case final last? when time.difference(last) > keepUnused) renew();
    _lastUsed = time;
    return _client.send(request);
  }

  /// How long requests under way get to finish on the old connections. Over a network that's gone they may never.
  @visibleForTesting
  static Duration patience = const Duration(minutes: 2);

  /// Requests under way are left to finish, so the old connections aren't closed right away: even without force, that
  /// cuts off those still being made.
  void renew() {
    final old = _connections;
    Timer(patience, () => old.close(force: true));
    _open();
  }

  @override
  void close() => _client.close();

  /// How long what's sent may stay without any sign that it arrived. Not how long the answer may take.
  static const unheard = Duration(seconds: 20);

  /// For [HttpClient.connectionFactory]: connects as it does by itself, but gives up on a connection after [unheard]. A
  /// router or mobile network that forgot an unused one doesn't say so, and a request over it would hang for minutes.
  static Future<ConnectionTask<Socket>> connect(Uri url, String? proxyHost, int? proxyPort) async {
    final task = proxyHost != null
        ? await Socket.startConnect(proxyHost, proxyPort!)
        : url.isScheme("https")
        ? await SecureSocket.startConnect(url.host, url.port)
        : await Socket.startConnect(url.host, url.port);
    return ConnectionTask.fromSocket(
      task.socket.then((socket) {
        if (_noticesSilence) {
          try {
            socket.setRawOption(
              RawSocketOption.fromInt(RawSocketOption.levelTcp, tcpUserTimeout, unheard.inMilliseconds),
            );
          } on SocketException catch (e) {
            Logger("RenewableClient").warning("Couldn't limit how long a connection may be silent", e);
          }
        }
        return socket;
      }),
      task.cancel,
    );
  }

  /// Linux' TCP_USER_TIMEOUT.
  @visibleForTesting
  static const tcpUserTimeout = 18;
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
            "Connection timed out",
            "Broken pipe",
          ].any(error.toString().contains);

  /// Does [ask], and once more over new connections of [client] when it's cut off. [what] is for the log.
  static Future<T> once<T>(http.Client client, String what, Future<T> Function() ask) async {
    final before = client is RenewableClient ? client._connections : null;
    try {
      return await ask();
    } catch (error) {
      if (!isCutOff(error)) rethrow;
      _logger.info("Cut off, asking once more: $what");
      // Several cut off together need new connections only once.
      if (client is RenewableClient && client._connections == before) client.renew();
      await Future<void>.delayed(pause);
      return await ask();
    }
  }

  @override
  FutureOr<Response<BodyType>> intercept<BodyType>(Chain<BodyType> chain) async {
    if (chain.request.method != "GET") return chain.proceed(chain.request);
    return once(client, chain.request.url.path, () async => chain.proceed(chain.request));
  }
}
