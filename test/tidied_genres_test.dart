// Genres that came after "Tidy genres" can be picked as well.
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/ai_dj_service.dart';
import 'package:finamp/services/genre_mix.dart';
import 'package:flutter_test/flutter_test.dart';

BaseItemDto _genre(String name, [String? id]) => BaseItemDto(id: BaseItemId(id ?? name), name: name, type: 'MusicGenre');

void main() {
  final groups = [
    const GenreGroup(name: 'Rock', genreIds: [BaseItemId('Hard Rock'), BaseItemId('Gone')]),
    const GenreGroup(name: 'Electronic', genreIds: [BaseItemId('House')]),
  ];
  Map<String, List<String>> choices(List<BaseItemDto> genres) => {
    for (final choice in tidiedChoices(groups, genres)) choice.name: [for (final id in choice.ids) id.raw],
  };

  test('new genres are under their own name, in place', () {
    final all = choices([_genre('Hard Rock'), _genre('House'), _genre('Jazz')]);
    expect(all, {
      'Electronic': ['House'],
      'Jazz': ['Jazz'],
      'Rock': ['Hard Rock', 'Gone'],
    });
    expect(all.keys, ['Electronic', 'Jazz', 'Rock']);
    final jazz = tidiedChoices(groups, [_genre('Jazz')]).firstWhere((choice) => choice.name == 'Jazz');
    expect(jazz.tags, {'Jazz'});
  });

  test('one named like a group joins it, and two of the same name are one', () {
    final all = choices([_genre('rock'), _genre('Jazz', '1'), _genre('jazz', '2'), _genre(' ')]);
    expect(all['Rock'], ['Hard Rock', 'Gone', 'rock']);
    expect(all['Jazz'], ['1', '2']);
    expect(all, hasLength(3));
    // What was tidied stays as it was.
    expect(groups.first.genreIds, hasLength(2));
  });
}
