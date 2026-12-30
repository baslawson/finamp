import 'dart:async';
import 'dart:io';

import 'package:chopper/chopper.dart' as chopper;
import 'package:finamp/services/network_status.dart';
import 'package:finamp/services/self_repair.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:rxdart/rxdart.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final inFront = SelfRepair.inFront;
  late ProviderContainer container;
  late StreamController<bool> changes;
  late List<Object?> results; // an error to fail with, or null to load
  var online = true;
  var loads = 0;

  final list = FutureProvider.autoDispose<String>(
    (ref) => retryOnceConnected(ref, () async {
      loads++;
      await Future<void>.delayed(const Duration(milliseconds: 1));
      final error = results.isEmpty ? null : results.removeAt(0);
      if (error != null) throw error;
      return "loaded";
    }),
  );
  // As Home's sections are, made from an item that has to be loaded first.
  final section = FutureProvider.autoDispose<String>((ref) async => "section, ${await ref.watch(list.future)}");

  const lost = SocketException("Failed host lookup: 'server'");
  Object status(int code) => chopper.ChopperHttpException(chopper.Response<Object>(http.Response("", code), null));

  setUp(() {
    container = ProviderContainer();
    changes = StreamController<bool>.broadcast();
    online = true;
    loads = 0;
    results = [];
    NetworkStatus.changes = () => changes.stream;
    NetworkStatus.hasNetwork = () async => online;
    NetworkStatus.recheckEvery = const Duration(minutes: 5);
    SelfRepair.firstPause = const Duration(milliseconds: 40);
    SelfRepair.longestPause = const Duration(milliseconds: 160);
    SelfRepair.inFront = () async {};
  });

  tearDown(() async {
    container.dispose();
    await changes.close();
  });

  Future<void> pass(int milliseconds) => Future<void>.delayed(Duration(milliseconds: milliseconds));

  test("a list that failed for want of a connection loads by itself, and what's made from it too", () async {
    results = [lost];
    container.listen(section, (_, _) {});
    await pass(20);
    expect(container.read(section).hasError, isTrue);
    await pass(100);
    expect(container.read(section).value, "section, loaded");
    expect(loads, 2);
    await pass(300);
    expect(loads, 2, reason: "nothing left to repair");
  });

  test("without a network it waits for one, and then goes at once", () async {
    // Long enough that it's the network that has it try again.
    SelfRepair.firstPause = SelfRepair.longestPause = const Duration(minutes: 1);
    online = false;
    results = [lost];
    container.listen(list, (_, _) {});
    await pass(300);
    expect(loads, 1);
    online = true;
    changes.add(true);
    await pass(20);
    expect(container.read(list).value, "loaded");
  });

  test("it's tried less and less often", () async {
    results = List.filled(20, lost, growable: true);
    container.listen(list, (_, _) {});
    // After 40, 120, 280 and 440 ms, and each 160 ms from then on.
    await pass(700);
    expect(loads, inInclusiveRange(4, 6));
    results.clear();
    await pass(300);
    expect(container.read(list).value, "loaded");
  });

  test("a server that's starting is tried again, a song that's gone isn't", () async {
    results = [status(503)];
    container.listen(list, (_, _) {});
    await pass(150);
    expect(container.read(list).value, "loaded");

    loads = 0;
    for (final error in [status(404), status(401), StateError("a mistake in the app")]) {
      results = [error];
      container.invalidate(list);
      await pass(150);
      expect(container.read(list).hasError, isTrue, reason: "$error");
    }
    expect(loads, 3);
  });

  test("a list nobody looks at any more isn't loaded again", () async {
    results = [lost];
    final looking = container.listen(list, (_, _) {});
    await pass(10);
    looking.close();
    await pass(200);
    expect(loads, 1);
  });

  test("the app in the background isn't kept busy, and gets its lists as it's opened", () async {
    final opened = Completer<void>();
    SelfRepair.inFront = () => opened.future;
    results = [lost];
    container.listen(list, (_, _) {});
    await pass(300);
    expect(loads, 1);
    opened.complete();
    await pass(60);
    expect(container.read(list).value, "loaded");
  });

  test("while music plays it also goes on in the background, as the lock screen can show what's missing", () async {
    final playing = SelfRepair.playing;
    addTearDown(() => SelfRepair.playing = playing);
    final music = BehaviorSubject.seeded(true);
    addTearDown(music.close);
    SelfRepair.playing = () => music;
    SelfRepair.inFront = inFront;
    Future<void> phone(String state) =>
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
          "flutter/lifecycle",
          const StringCodec().encodeMessage("AppLifecycleState.$state"),
          (_) {},
        );
    await phone("resumed");
    await phone("paused");
    results = [lost];
    container.listen(list, (_, _) {});
    await pass(150);
    expect(container.read(list).value, "loaded");
    music.add(false);
    results = [lost];
    container.invalidate(list);
    await pass(300);
    expect(loads, 3, reason: "not without music");
    music.add(true);
    await pass(150);
    expect(container.read(list).value, "loaded", reason: "played again from the lock screen");
    expect(music.hasListener, isFalse);
    await phone("resumed");
  });

  for (final away in ["paused", "detached"]) {
    test("opened again after its screen was $away, the app gets its lists", () async {
      Future<void> phone(String state) =>
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
            "flutter/lifecycle",
            const StringCodec().encodeMessage("AppLifecycleState.$state"),
            (_) {},
          );
      SelfRepair.inFront = inFront;
      SelfRepair.firstPause = const Duration(minutes: 1);
      results = [lost];
      await phone("resumed");
      await phone(away);
      container.listen(list, (_, _) {});
      await pass(1100); // long enough to have been away
      expect(loads, 1);
      await phone("resumed");
      await pass(50);
      expect(container.read(list).value, "loaded");
    });
  }

  test("asked for by hand, it goes at once", () async {
    SelfRepair.firstPause = SelfRepair.longestPause = const Duration(minutes: 1);
    results = [lost];
    container.listen(section, (_, _) {});
    await pass(20);
    SelfRepair.instance.retryNow();
    await pass(20);
    expect(container.read(section).value, "section, loaded");
  });
}
