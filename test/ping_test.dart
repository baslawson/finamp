import 'dart:io';

import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

class _User extends Fake implements FinampUserHelper {
  _User(this.address);
  final String address;

  @override
  FinampUser? get currentUser => FinampUser(
    id: 'me',
    publicAddress: address,
    localAddress: address,
    preferLocalNetwork: false,
    isLocal: false,
    accessToken: 'token',
    serverId: 'server',
  );
  @override
  String get authorizationHeader => 'token';
}

/// The real one, but for what starts its worker.
class _Helper extends Fake implements JellyfinApiHelper {
  @override
  Uri? baseUrlTemp;
}

void main() {
  test("Jellyfin's answer to a ping is told from a login page's", () async {
    HttpOverrides.global = null;
    var answer = '{"IsLocal":false,"IsInNetwork":true}', type = 'application/json', status = 200;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) {
      request.response
        ..statusCode = status
        ..headers.set('content-type', type)
        ..write(answer)
        ..close();
    });
    GetIt.instance
      ..registerSingleton<FinampUserHelper>(_User('http://${server.address.host}:${server.port}'))
      ..registerSingleton<JellyfinApiHelper>(_Helper());
    addTearDown(GetIt.instance.reset);
    final api = JellyfinApi.create(inForeground: true, verboseLogging: false);

    expect(JellyfinApiHelper.isJellyfin(await api.pingServer()), isTrue);
    type = 'text/html';
    answer = '<html>Log in to use the Wi-Fi</html>';
    expect(JellyfinApiHelper.isJellyfin(await api.pingServer()), isFalse);
    status = 503;
    type = 'application/json';
    answer = '{"IsInNetwork":true}';
    expect(JellyfinApiHelper.isJellyfin(await api.pingServer()), isFalse);
  });
}
