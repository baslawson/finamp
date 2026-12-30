import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:chopper/chopper.dart' as chopper;
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/l10n/app_localizations_en.dart';
import 'package:finamp/services/network_manager.dart';
import 'package:finamp/services/network_status.dart';
import 'package:finamp/services/renewable_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

void main() {
  /// A server that cuts off the first [cutOff] requests halfway through their answer.
  Future<(HttpServer, List<(String, int)>)> server({int cutOff = 0}) async {
    final asked = <(String, int)>[]; // the method, and the port it came from: another one is another connection
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      asked.add((request.method, request.connectionInfo!.remotePort));
      if (asked.length > cutOff) {
        request.response.write('"ok"');
        return request.response.close();
      }
      final socket = await request.response.detachSocket(writeHeaders: false);
      socket.write("HTTP/1.1 200 OK\r\ncontent-length: 1000\r\n\r\nhalf of it");
      await socket.flush();
      socket.destroy();
    });
    return (server, asked);
  }

  chopper.ChopperClient client(HttpServer server, RenewableClient connections) => chopper.ChopperClient(
    client: connections,
    baseUrl: Uri.parse("http://${server.address.host}:${server.port}"),
    interceptors: [CutOffRetry(connections)],
  );

  setUp(() {
    // Real connections: Flutter's tests get none otherwise.
    HttpOverrides.global = null;
    CutOffRetry.pause = const Duration(milliseconds: 5);
  });

  test("requests share a connection, and get a new one after the phone changed networks", () async {
    final (at, asked) = await server();
    final connections = RenewableClient(HttpClient.new);
    final url = Uri.parse("http://${at.address.host}:${at.port}/");
    await connections.get(url);
    await connections.get(url);
    expect(asked[1].$2, asked[0].$2);
    connections.renew();
    await connections.get(url);
    expect(asked[2].$2, isNot(asked[0].$2));
    connections.close();
  });

  group("connections that aren't being used", () {
    late DateTime time;
    setUp(() {
      time = DateTime(2026);
      RenewableClient.now = () => time;
    });
    tearDown(() => RenewableClient.now = DateTime.now);

    test("are kept for minutes, not Dart's 15 seconds", () {
      final made = <HttpClient>[];
      final connections = RenewableClient(() {
        made.add(HttpClient());
        return made.last;
      });
      connections.renew();
      expect(made, hasLength(2));
      expect(made.map((it) => it.idleTimeout), everyElement(const Duration(minutes: 4)));
      connections.close();
    }, skip: !Platform.isLinux);

    test("are used again within that time, and not after it", () async {
      final (at, asked) = await server();
      final connections = RenewableClient(HttpClient.new);
      final url = Uri.parse("http://${at.address.host}:${at.port}/");
      await connections.get(url);
      time = time.add(const Duration(minutes: 3, seconds: 50));
      await connections.get(url);
      expect(asked[1].$2, asked[0].$2);
      // Since the last request, not the first.
      time = time.add(const Duration(minutes: 3, seconds: 50));
      await connections.get(url);
      expect(asked[2].$2, asked[0].$2);
      // As when the phone slept, so no timer ran.
      time = time.add(const Duration(minutes: 4, seconds: 1));
      await connections.get(url);
      expect(asked[3].$2, isNot(asked[0].$2));
      connections.close();
    });

    test("don't take a request that's still under way with them", () async {
      final answer = Completer<void>(), arrived = Completer<void>();
      var asked = 0;
      final at = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => at.close(force: true));
      at.listen((request) async {
        if (++asked == 1) {
          arrived.complete();
          await answer.future;
        }
        request.response.write("ok");
        await request.response.close();
      });
      final connections = RenewableClient(HttpClient.new);
      final url = Uri.parse("http://${at.address.host}:${at.port}/");
      final slow = connections.get(url);
      await arrived.future;
      time = time.add(const Duration(minutes: 5));
      expect((await connections.get(url)).body, "ok");
      answer.complete();
      expect((await slow).body, "ok");
      connections.close();
    });

    test("don't take one that's still connecting with them either", () async {
      final (at, _) = await server();
      final connected = Completer<Socket>();
      var cancelled = false;
      var made = 0;
      final connections = RenewableClient(() {
        final client = HttpClient();
        if (++made > 1) return client;
        return client
          ..connectionFactory = (url, _, _) async =>
              ConnectionTask.fromSocket(connected.future, () => cancelled = true);
      });
      final url = Uri.parse("http://${at.address.host}:${at.port}/");
      final telling = connections.post(url, body: "x");
      await pumpEventQueue();
      time = time.add(const Duration(minutes: 5));
      await connections.get(url);
      expect(cancelled, isFalse);
      connected.complete(await Socket.connect(at.address, at.port));
      expect((await telling).statusCode, 200);
      connections.close();
    });

    test("nor let one that hangs do so for ever", () async {
      RenewableClient.patience = const Duration(milliseconds: 50);
      addTearDown(() => RenewableClient.patience = const Duration(minutes: 2));
      var asked = 0;
      final at = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => at.close(force: true));
      at.listen((request) {
        // The first is never answered.
        if (++asked > 1) (request.response..write("ok")).close();
      });
      final connections = RenewableClient(HttpClient.new);
      final url = Uri.parse("http://${at.address.host}:${at.port}/");
      final hanging = expectLater(connections.get(url), throwsA(isA<http.ClientException>()));
      while (asked == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      time = time.add(const Duration(minutes: 5));
      await connections.get(url);
      await hanging.timeout(const Duration(seconds: 5));
      connections.close();
    });

    test("are given up on if they stay silent", () async {
      final (at, asked) = await server();
      final url = Uri.parse("http://${at.address.host}:${at.port}/");
      final task = await RenewableClient.connect(url, null, null);
      final socket = await task.socket;
      final option = RawSocketOption.fromInt(RawSocketOption.levelTcp, RenewableClient.tcpUserTimeout, 0);
      expect(socket.getRawOption(option).buffer.asByteData().getInt32(0, Endian.host), 20000);
      socket.destroy();
      final connections = RenewableClient(() => HttpClient()..connectionFactory = RenewableClient.connect);
      expect((await connections.get(url)).body, '"ok"');
      expect(asked, hasLength(1));
      connections.close();
    }, skip: !Platform.isLinux);

    test("through a proxy, the proxy is connected to", () async {
      final (at, _) = await server();
      final task = await RenewableClient.connect(Uri.parse("https://music.example.test/"), at.address.host, at.port);
      final socket = await task.socket;
      expect(socket.remotePort, at.port);
      socket.destroy();
    });

    test("and one given up on counts as cut off, so what only reads is asked once more", () {
      expect(CutOffRetry.isCutOff(const HttpException("Connection timed out")), isTrue);
    });

    test("and that the server closed sooner aren't used, also not to change something", () async {
      final (at, asked) = await server();
      at.idleTimeout = const Duration(milliseconds: 50);
      final connections = RenewableClient(HttpClient.new);
      final url = Uri.parse("http://${at.address.host}:${at.port}/");
      await connections.get(url);
      // The server may take twice its limit.
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect((await connections.post(url, body: "x")).statusCode, 200);
      expect(asked.map((it) => it.$1), ["GET", "POST"]);
      expect(asked[1].$2, isNot(asked[0].$2));
      connections.close();
    });
  });

  test("a request under way isn't cut off by getting new connections", () async {
    final answer = Completer<void>(), arrived = Completer<void>();
    final at = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => at.close(force: true));
    at.listen((request) async {
      arrived.complete();
      await answer.future;
      request.response.write("ok");
      await request.response.close();
    });
    final connections = RenewableClient(HttpClient.new);
    final asking = connections.get(Uri.parse("http://${at.address.host}:${at.port}/"));
    await arrived.future;
    connections.renew();
    answer.complete();
    expect((await asking).body, "ok");
    connections.close();
  });

  test("nor is one whose connection is still being made", () async {
    final (at, asked) = await server();
    final connected = Completer<Socket>();
    var cancelled = false;
    final connections = RenewableClient(
      () =>
          HttpClient()
            ..connectionFactory = (url, _, _) async =>
                ConnectionTask.fromSocket(connected.future, () => cancelled = true),
    );
    final telling = connections.post(Uri.parse("http://${at.address.host}:${at.port}/"), body: "x");
    await pumpEventQueue();
    connections.renew();
    expect(cancelled, isFalse);
    connected.complete(await Socket.connect(at.address, at.port));
    expect((await telling).statusCode, 200);
    expect(asked.map((it) => it.$1), ["POST"]);
    connections.close();
  });

  test("a request over a network that's gone doesn't wait for ever", () async {
    RenewableClient.patience = const Duration(milliseconds: 50);
    addTearDown(() => RenewableClient.patience = const Duration(minutes: 2));
    final asked = <String>[];
    final at = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => at.close(force: true));
    at.listen((request) {
      asked.add(request.method);
      // The first is never answered.
      if (asked.length > 1) (request.response..write('"ok"')).close();
    });
    final connections = RenewableClient(HttpClient.new);
    final asking = client(at, connections).get<String, String>(Uri.parse("/Items"));
    while (asked.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    connections.renew();
    expect((await asking.timeout(const Duration(seconds: 5))).body, contains("ok"));
    expect(asked, ["GET", "GET"]);
    connections.close();
  });

  test("a connection cut off while it's secured is one too, but a bad certificate isn't", () {
    const cut = HandshakeException("Connection terminated during handshake");
    const bad = HandshakeException("Handshake error in client", OSError("CERTIFICATE_VERIFY_FAILED"));
    expect([CutOffRetry.isCutOff(cut), NetworkStatus.isNetworkFailure(cut)], [true, true]);
    expect([CutOffRetry.isCutOff(bad), NetworkStatus.isNetworkFailure(bad)], [false, false]);
  });

  test("a list cut off halfway is asked for once more, over a new connection", () async {
    final (at, asked) = await server(cutOff: 1);
    final connections = RenewableClient(HttpClient.new);
    final response = await client(at, connections).get<String, String>(Uri.parse("/Items"));
    expect(response.body, contains("ok"));
    expect(asked.map((it) => it.$1), ["GET", "GET"]);
    connections.close();
  });

  test("only once more, and then it says so", () async {
    final (at, asked) = await server(cutOff: 5);
    final connections = RenewableClient(HttpClient.new);
    await expectLater(
      client(at, connections).get<String, String>(Uri.parse("/Items")),
      throwsA(isA<http.ClientException>()),
    );
    expect(asked, hasLength(2));
    connections.close();
  });

  test("what changes something isn't sent twice: it may have arrived", () async {
    for (final send in [
      (chopper.ChopperClient it) => it.post<String, String>(Uri.parse("/Sessions/Playing"), body: "x"),
      (chopper.ChopperClient it) => it.delete<String, String>(Uri.parse("/Items/1")),
    ]) {
      final (at, asked) = await server(cutOff: 1);
      final connections = RenewableClient(HttpClient.new);
      await expectLater(send(client(at, connections)), throwsA(isA<http.ClientException>()));
      expect(asked, hasLength(1));
      connections.close();
    }
  });

  test("a connection that couldn't be made at all isn't one that was cut off", () {
    for (final error in [
      const SocketException("Failed host lookup: 'server'"),
      http.ClientException("HTTP connection timed out after 0:00:10"),
      TimeoutException("too slow"),
      const FormatException("Connection closed"),
    ]) {
      expect(CutOffRetry.isCutOff(error), isFalse, reason: "$error");
    }
    for (final error in [
      http.ClientException("Software caused connection abort"),
      http.ClientException("Connection closed while receiving data"),
      const HttpException("Connection closed before full header was received"),
      const SocketException("Connection reset by peer"),
    ]) {
      expect(CutOffRetry.isCutOff(error), isTrue, reason: "$error");
    }
  });

  test("only another network counts as a change, not the many reports about the same one", () {
    final networks = NetworkChanges();
    const wifi = ConnectivityResult.wifi, mobile = ConnectivityResult.mobile, none = ConnectivityResult.none;
    expect(networks.isNew([wifi]), isFalse, reason: "nothing was connected before the first");
    expect(networks.isNew([wifi]), isFalse);
    expect(networks.isNew([mobile]), isTrue);
    expect(networks.isNew([mobile]), isFalse);
    expect(networks.isNew([none]), isFalse, reason: "nothing to connect over yet");
    expect(networks.isNew([mobile]), isTrue, reason: "back after being gone");
    expect(networks.isNew([ConnectivityResult.vpn, mobile]), isTrue);
    expect(networks.isNew([mobile, ConnectivityResult.vpn]), isFalse, reason: "the order says nothing");
  });

  group("what's shown when the connection fails", () {
    final l10n = AppLocalizationsEn();
    final cutOff = http.ClientException("Software caused connection abort", Uri.parse("https://server.example/Items"));

    test("is a sentence, and the app's own messages stay as they are", () {
      expect(NetworkStatus.describe(cutOff, l10n), l10n.connectionFailed);
      expect(NetworkStatus.describe("No songs found", l10n), "No songs found");
    });

    testWidgets("in the bar at the bottom, without the address and such", (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: GlobalSnackbar.rawMaterialAppNavigatorKey,
          scaffoldMessengerKey: GlobalSnackbar.rawMaterialAppScaffoldKey,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: const Scaffold(),
        ),
      );
      GlobalSnackbar.error(cutOff);
      await tester.pumpAndSettle();
      expect(find.text(l10n.connectionFailed), findsOneWidget);
      expect(find.byType(SnackBarAction), findsNothing);

      await tester.pump(const Duration(seconds: 10));
      await tester.pumpAndSettle();
      GlobalSnackbar.error(StateError("Something else"));
      await tester.pumpAndSettle();
      expect(find.text(l10n.anErrorHasOccured), findsOneWidget);
      await tester.tap(find.byType(SnackBarAction));
      await tester.pumpAndSettle();
      expect(find.textContaining("Something else"), findsOneWidget);
    });
  });
}
