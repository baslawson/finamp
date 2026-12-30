import 'package:finamp/components/HomeScreen/quick_action_layout.dart';
import 'package:finamp/components/PlayerScreen/genre_chip.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/audio_service_helper.dart';
import 'package:finamp/services/generate_subtitle.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

NameLongIdPair _named(String name, String id) => NameLongIdPair(name: name, id: BaseItemId(id));

void main() {
  test('shuffling all offline queues as many songs as asked for, also with just one more downloaded', () {
    List<int> songs(int count) => List.generate(count, (i) => i);
    expect(AudioServiceHelper.upTo(100, songs(101)), hasLength(100));
    expect(AudioServiceHelper.upTo(100, songs(100)), hasLength(100));
    expect(AudioServiceHelper.upTo(100, songs(3)), [0, 1, 2]);
    expect(AudioServiceHelper.upTo(100, songs(500)), hasLength(100));
  });

  test('a genre a song has twice is shown once, and ones without an id by their name', () {
    final shown = GenreChips.distinct([
      _named('Disco', '1'),
      _named('Funk', '2'),
      _named('Disco', '1'),
      _named('Just added', ''),
      _named('Also added', ''),
      _named('Just added', ''),
    ]);
    expect(shown.map((it) => it.name), ['Disco', 'Funk', 'Just added', 'Also added']);
  });

  testWidgets("an album's artists are in the album's own order", (tester) async {
    late String? subtitle;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Builder(
          builder: (context) {
            subtitle = generateSubtitle(
              context: context,
              item: BaseItemDto(
                id: const BaseItemId('album'),
                type: 'MusicAlbum',
                albumArtist: 'Queen',
                albumArtists: [
                  NameIdPair(name: 'Queen', id: const BaseItemId('q')),
                  NameIdPair(name: 'David Bowie', id: const BaseItemId('b')),
                ],
              ),
            );
            return const SizedBox();
          },
        ),
      ),
    );
    expect(subtitle, 'Queen, David Bowie');
  });

  group("Home's quick actions", () {
    ({double width, bool vertical}) layout(double usable, int count, int index) =>
        quickActionLayout(usableWidth: usable, maxWidth: 600, count: count, index: index);

    test('never have a negative width, as before there is a screen', () {
      for (var count = 1; count <= 9; count++) {
        for (var index = 0; index < count; index++) {
          expect(layout(0, count, index).width, 0);
          expect(layout(0, count, index).vertical, layout(400, count, index).vertical, reason: '$index of $count');
        }
      }
    });

    test('fill each row: three tall ones, two wide ones, or one', () {
      List<int> perRow(int count) => [
        for (var i = 0; i < count; i++)
          count == 1
              ? 1
              : layout(428, count, i).vertical
              ? 3
              : 2,
      ];
      expect(perRow(1), [1]);
      expect(perRow(2), [2, 2]);
      expect(perRow(3), [3, 3, 3]);
      expect(perRow(4), [2, 2, 2, 2]);
      expect(perRow(5), [3, 3, 3, 2, 2]);
      expect(perRow(6), [3, 3, 3, 3, 3, 3]);
      expect(perRow(7), [3, 3, 3, 2, 2, 2, 2]);
      expect(perRow(8), [3, 3, 3, 3, 3, 3, 2, 2]);
      // On a 428 wide phone there's 400 for the row.
      expect(layout(428, 3, 0).width, closeTo(400 / 3 - 10, 0.01));
      expect(layout(428, 4, 0).width, 192);
      expect(layout(428, 1, 0).width, 400);
    });
  });
}
