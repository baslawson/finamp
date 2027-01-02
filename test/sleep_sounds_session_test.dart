// Sleep sounds go silent with the earbuds, and wait for a call.
// ignore_for_file: experimental_member_use
import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:finamp/services/sleep_sounds_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'player_harness.dart';

class _Session extends Fake implements AudioSession {
  final noisy = StreamController<void>.broadcast();
  final interruptions = StreamController<AudioInterruptionEvent>.broadcast();
  final devices = StreamController<AudioDevicesChangedEvent>.broadcast();
  @override
  Stream<void> get becomingNoisyEventStream => noisy.stream;
  @override
  Stream<AudioInterruptionEvent> get interruptionEventStream => interruptions.stream;
  @override
  Stream<AudioDevicesChangedEvent> get devicesChangedEventStream => devices.stream;
}

void main() {
  final session = _Session();
  final calls = <String>[];

  setUpAll(() async {
    await setUpEverything();
    SleepSoundsService.audioSession = () async => session;
    Directory('${folder.path}/sleep_sounds').createSync();
    for (final sound in SleepSound.values) {
      File('${folder.path}/sleep_sounds/${sound.name}.wav').writeAsBytesSync([0]);
    }
    // Only the sound's own player says anything here.
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('com.ryanheise.just_audio.methods'), (call) async {
      if (call.method != 'init') return <String, Object?>{};
      final id = (call.arguments as Map)['id'] as String;
      final device = Device(native);
      messenger.setMockStreamHandler(
        EventChannel('com.ryanheise.just_audio.events.$id'),
        MockStreamHandler.inline(
          onListen: (_, sink) {
            device.sink = sink;
            if (!device.ready.isCompleted) device.ready.complete();
          },
        ),
      );
      messenger.setMockStreamHandler(
        EventChannel('com.ryanheise.just_audio.data.$id'),
        MockStreamHandler.inline(onListen: (_, _) {}),
      );
      messenger.setMockMethodCallHandler(MethodChannel('com.ryanheise.just_audio.methods.$id'), (call) {
        if (call.method == 'play' || call.method == 'pause') calls.add(call.method);
        return device.handle(call);
      });
      return <String, Object?>{};
    });
  });
  tearDownAll(() => folder.delete(recursive: true));
  tearDown(SleepSoundsService.stop);

  Future<void> start({bool follow = false}) async {
    await SleepSoundsService.saveSettings((sound: SleepSound.rain, volume: 0.5, followMusic: follow));
    await SleepSoundsService.start();
    await wait(50);
    calls.clear();
  }

  AudioDevicesChangedEvent removed(AudioDeviceType type) => AudioDevicesChangedEvent(
    devicesRemoved: {AudioDevice(id: '1', name: 'x', isInput: false, isOutput: true, type: type)},
  );

  test('stop when headphones are unplugged', () async {
    await start();
    session.noisy.add(null);
    await wait(50);
    expect(SleepSoundsService.isOn, isFalse);
  });

  test('stop when earbuds disconnect, but not another device', () async {
    await start();
    session.devices.add(removed(AudioDeviceType.hdmi));
    await wait(50);
    expect(SleepSoundsService.isOn, isTrue);
    session.devices.add(removed(AudioDeviceType.bluetoothA2dp));
    await wait(50);
    expect(SleepSoundsService.isOn, isFalse);
  });

  test('that follow the music only pause, so they come back with it', () async {
    player.playbackState.add(PlaybackState(playing: true));
    await start(follow: true);
    session.noisy.add(null);
    await wait(50);
    expect(SleepSoundsService.isOn, isTrue);
    expect(calls, ['pause']);
    player.playbackState.add(PlaybackState());
    player.playbackState.add(PlaybackState(playing: true));
    await wait(50);
    expect(calls.last, 'play');
  });

  test('stay off when stopped while the sound is still being made', () async {
    File('${folder.path}/sleep_sounds/${SleepSound.rain.name}.wav').deleteSync();
    calls.clear();
    final starting = SleepSoundsService.start();
    await SleepSoundsService.stop();
    await starting;
    await wait(50);
    expect(SleepSoundsService.isOn, isFalse);
    expect(calls, isNot(contains('play')));
  });

  test('wait during a call', () async {
    await start();
    session.interruptions.add(AudioInterruptionEvent(true, AudioInterruptionType.pause));
    await wait(50);
    expect(SleepSoundsService.isOn, isTrue);
    expect(calls, ['pause']);
    session.interruptions.add(AudioInterruptionEvent(false, AudioInterruptionType.pause));
    await wait(50);
    expect(calls, ['pause', 'play']);
  });

  test("don't come back after a call when switched off during it", () async {
    await start();
    session.interruptions.add(AudioInterruptionEvent(true, AudioInterruptionType.pause));
    await wait(50);
    await SleepSoundsService.stop();
    session.interruptions.add(AudioInterruptionEvent(false, AudioInterruptionType.pause));
    await wait(50);
    expect(calls, isNot(contains('play')));
  });
}
