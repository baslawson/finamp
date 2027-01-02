import 'dart:async';

import 'package:finamp/services/background_work.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel("com.unicornsonlsd.finamp/background_work");
  late List<MethodCall> calls;
  late bool allowed;

  void leave() {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
  }

  void comeBack() {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  }

  setUp(() {
    calls = [];
    allowed = true;
    BackgroundWork.reset();
    BackgroundWork.android = true;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == "show" ? allowed : null;
    });
  });
  tearDown(() {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    BackgroundWork.reset();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  });

  test("work in the app shows nothing, leaving keeps it connected until it's done", () async {
    final done = Completer<int>();
    final work = BackgroundWork.run((_) => "Busy", (task) => done.future);
    expect(calls, isEmpty);

    leave();
    await pumpEventQueue();
    expect(calls.single.method, "show");
    expect(calls.single.arguments, {"title": "Busy", "progress": -1});

    done.complete(3);
    expect(await work, 3);
    await pumpEventQueue();
    expect(calls.last.method, "stop");
  });

  test("coming back takes it away, leaving again shows it again", () async {
    final done = Completer<void>();
    final work = BackgroundWork.run((_) => "Busy", (task) => done.future);
    leave();
    comeBack();
    leave();
    await pumpEventQueue();
    expect([for (final call in calls) call.method], ["show", "stop", "show"]);
    done.complete();
    await work;
  });

  test("progress is told per percent, and failing work ends it too", () async {
    late BackgroundTask running;
    final done = Completer<void>();
    final work = BackgroundWork.run((_) => "Busy", (task) {
      running = task;
      return done.future;
    });
    leave();
    running.progress = 0.101;
    running.progress = 0.102;
    running.progress = 0.11;
    await pumpEventQueue();
    expect([for (final call in calls) (call.arguments as Map)["progress"]], [-1, 10, 11]);
    done.completeError(StateError("no"));
    await expectLater(work, throwsStateError);
    await pumpEventQueue();
    expect(calls.last.method, "stop");
  });

  test("when Android says no it isn't asked again until the next time the app is left", () async {
    allowed = false;
    late BackgroundTask running;
    final done = Completer<void>();
    final work = BackgroundWork.run((_) => "Busy", (task) {
      running = task;
      return done.future;
    });
    leave();
    await pumpEventQueue();
    running.progress = 0.5;
    await pumpEventQueue();
    expect(calls, hasLength(1));
    comeBack();
    leave();
    await pumpEventQueue();
    expect(calls.where((call) => call.method == "show"), hasLength(2));
    done.complete();
    await work;
  });
}
