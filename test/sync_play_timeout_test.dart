// Listen Together, when the server takes a request but never answers.
import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/sync_play_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _Me extends Fake implements FinampUser {
  @override
  String get baseURL => 'http://server';
}

class _User extends Fake implements FinampUserHelper {
  @override
  FinampUser? get currentUser => _Me();
  @override
  String get authorizationHeader => '';
}

void main() {
  setUpAll(() => GetIt.instance.registerSingleton<FinampUserHelper>(_User()));

  /// How long [action] takes to fail, and what it asked.
  (Duration, List<String>) silence(Future<Object?> Function() action) => fakeAsync((async) {
    final asked = <String>[];
    Duration? failed;
    http.runWithClient(
      () => unawaited(
        action().then<void>(
          (_) => fail('there was no answer'),
          onError: (Object e) {
            expect(e, isA<TimeoutException>());
            failed = async.elapsed;
          },
        ),
      ),
      () => MockClient((request) {
        asked.add(request.url.path);
        return Completer<http.Response>().future;
      }),
    );
    async.elapse(const Duration(minutes: 2));
    expect(failed, isNotNull, reason: 'still waiting');
    return (failed!, asked);
  });

  test('finding groups gives up', () {
    final (after, asked) = silence(SyncPlayService.listGroups);
    expect(after, const Duration(seconds: 15));
    expect(asked, ['/SyncPlay/List']);
  });

  test('joining gives up, without trying to find out the time over and over first', () {
    final (after, asked) = silence(() => SyncPlayService.joinGroup('group'));
    expect(after, const Duration(seconds: 20));
    expect(asked, ['/GetUtcTime', '/SyncPlay/Join']);
  });
}
