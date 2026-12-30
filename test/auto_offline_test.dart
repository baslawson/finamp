import 'package:fake_async/fake_async.dart';
import 'package:finamp/services/auto_offline_switch.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late bool enabled, network, offline, cutOff, streaming;
  late List<bool> switched, waiting;
  late AutoOfflineSwitch automation;
  late Duration answer; // how long it takes to find out, as asking the server does

  setUp(() {
    enabled = network = true;
    offline = cutOff = streaming = false;
    switched = [];
    waiting = [];
    answer = Duration.zero;
    automation = AutoOfflineSwitch(
      enabled: () => enabled,
      wanted: () async {
        if (answer > Duration.zero) await Future<void>.delayed(answer);
        return !network;
      },
      isOffline: () => offline,
      set: (value) => switched.add(offline = value),
      cutOff: () => cutOff,
      streaming: () => streaming,
      onWaiting: waiting.add,
    );
  });

  void run(void Function(FakeAsync time) body) => fakeAsync((time) {
    body(time);
    time.elapse(const Duration(hours: 1));
    expect(time.pendingTimers, isEmpty, reason: "it doesn't keep checking for nothing");
    expect(waiting.where((it) => it).length, waiting.where((it) => !it).length, reason: "the menu's sign goes again");
  });

  test("with no network it goes offline, once that has lasted", () {
    run((time) {
      network = false;
      automation.check();
      time.elapse(const Duration(seconds: 6));
      expect(switched, isEmpty);
      expect(waiting, [true]);
      time.elapse(const Duration(seconds: 2));
      expect(switched, [true]);
      expect(waiting, [true, false]);
    });
  });

  test("a short gap changes nothing", () {
    run((time) {
      network = false;
      automation.check();
      time.elapse(const Duration(seconds: 4));
      network = true;
      automation.check();
      time.elapse(const Duration(minutes: 1));
      expect(switched, isEmpty);
    });
  });

  test("nor do two short gaps in a row, though the second is there as the time is up", () {
    run((time) {
      void change(bool to, {required int after}) {
        time.elapse(Duration(seconds: after));
        network = to;
        automation.check();
      }

      change(false, after: 0);
      change(true, after: 4);
      change(false, after: 2);
      change(true, after: 4);
      expect(switched, isEmpty);
      change(false, after: 60);
      time.elapse(const Duration(seconds: 20));
      expect(switched, [true], reason: "a long one still does");
    });
  });

  test("a network that's there when the app starts brings it back online soon", () {
    run((time) {
      offline = true;
      automation.check();
      time.elapse(const Duration(seconds: 3));
      expect(switched, [false]);
    });
  });

  test("paused by the listener's own switch, it leaves offline mode alone, also when paused meanwhile", () {
    run((time) {
      network = enabled = false;
      automation.check();
      time.elapse(const Duration(minutes: 1));
      expect(switched, isEmpty);

      enabled = true;
      automation.check();
      time.elapse(const Duration(seconds: 3));
      enabled = false;
      time.elapse(const Duration(minutes: 1));
      expect(switched, isEmpty);
    });
  });

  test("switched by hand while it's still finding out, it stays as the listener set it", () {
    run((time) {
      network = false;
      answer = const Duration(seconds: 4);
      automation.check();
      time.elapse(const Duration(seconds: 13)); // asking for the second time
      enabled = false;
      time.elapse(const Duration(minutes: 1));
      expect(switched, isEmpty);
    });
  });

  test("kept off the network in the background, it waits until the app is opened", () {
    run((time) {
      network = false;
      cutOff = true;
      automation.check();
      time.elapse(const Duration(minutes: 10));
      expect(switched, isEmpty);

      // Opened, and Android gives it its network back a moment later.
      cutOff = false;
      automation.check();
      time.elapse(const Duration(seconds: 2));
      network = true;
      time.elapse(const Duration(minutes: 1));
      expect(switched, isEmpty);
    });
  });

  test("sent to the background while it waits, it doesn't go offline there either", () {
    run((time) {
      network = false;
      automation.check();
      time.elapse(const Duration(seconds: 3));
      cutOff = true;
      time.elapse(const Duration(minutes: 1));
      expect(switched, isEmpty);
    });
  });

  test("while music from the server plays it waits as long as the music does", () {
    run((time) {
      network = false;
      cutOff = streaming = true;
      automation.check();
      time.elapse(const Duration(minutes: 4, seconds: 50));
      expect(switched, isEmpty);
      time.elapse(const Duration(seconds: 30));
      expect(switched, [true], reason: "even in the background: it isn't cut off while it plays");
    });
  });

  test("music stopping meanwhile ends the long wait", () {
    run((time) {
      network = false;
      streaming = true;
      automation.check();
      time.elapse(const Duration(minutes: 1));
      expect(switched, isEmpty);
      streaming = false;
      time.elapse(const Duration(seconds: 15));
      expect(switched, [true]);
    });
  });

  test("a change while it's deciding is looked at after", () {
    run((time) {
      network = false;
      automation.check();
      time.elapse(const Duration(seconds: 8));
      expect(switched, [true]);
      network = true;
      automation.check();
      automation.check();
      time.elapse(const Duration(seconds: 1));
      network = false;
      automation.check();
      time.elapse(const Duration(minutes: 1));
      expect(switched, [true]);
      network = true;
      automation.check();
      time.elapse(const Duration(seconds: 5));
      expect(switched, [true, false]);
    });
  });
}
