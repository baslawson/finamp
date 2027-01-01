// Finding songs from elsewhere (an imported playlist, a spoken request) in a library searched the way Jellyfin does.
import 'dart:io';

import 'package:diacritic/diacritic.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/library_matcher.dart';
import 'package:finamp/services/music_player_background_task.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:finamp/services/voice_control_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

BaseItemDto _item(String type, String name, String artist) =>
    BaseItemDto(id: BaseItemId('$name|$artist'), name: name, type: type, albumArtist: artist, artists: [artist]);

/// Names as Jellyfin keeps them to search in: a space for each run of punctuation, no accents, but an "ß" stays.
String _stored(String name) => name
    .split('ß')
    .map(removeDiacritics)
    .join('ß')
    .toLowerCase()
    .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ')
    .trim();

class _Server extends Fake implements JellyfinApiHelper {
  List<BaseItemDto> library = [];
  final searched = <String>[];

  /// How many searches still fail, and how.
  int failures = 0;
  Object failure = const SocketException('Failed host lookup');

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #getItems) return super.noSuchMethod(invocation);
    final parent = invocation.namedArguments[#parentItem] as BaseItemDto?;
    final term = invocation.namedArguments[#searchTerm] as String?;
    final type = invocation.namedArguments[#includeItemTypes] as String?;
    if (term != null) searched.add(term);
    if (term != null && failures > 0) {
      failures--;
      return Future<List<BaseItemDto>?>.error(failure);
    }
    return Future<List<BaseItemDto>?>.value([
      if (parent != null)
        _item('Audio', 'Song of ${parent.name} by ${parent.albumArtist}', parent.albumArtist ?? '')
      else
        for (final item in library)
          if (item.type == type && _stored(item.name!).contains(_stored(term!))) item,
    ]);
  }
}

class _User extends Fake implements FinampUserHelper {
  @override
  FinampUser? get currentUser => null;
}

class _Player extends Fake implements MusicPlayerBackgroundTask {
  final favorites = <bool?>[];
  @override
  Future<void> toggleFavoriteStatusOfCurrentTrack({bool? favorite}) async => favorites.add(favorite);
}

class _Queue extends Fake implements QueueService {
  final played = <String>[];
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #startPlayback) return super.noSuchMethod(invocation);
    played.addAll([for (final item in invocation.namedArguments[#items] as List<BaseItemDto>) item.name!]);
    return Future<void>.value();
  }
}

void main() {
  late _Server server;
  late _Queue queue;
  late _Player player;
  final messages = VoiceControlMessages(
    unavailable: '',
    nothingPlaying: '',
    nowPlaying: (title, artist) => '',
    volume: (volume) => '',
    shufflingFavorites: '',
    shufflingEverything: '',
    playing: (name) => 'playing $name',
    notFound: (name) => 'no $name',
    notUnderstood: (name) => '',
  );

  setUp(() {
    LibraryMatcher.retryAfter = Duration.zero;
    GetIt.instance.registerSingleton<JellyfinApiHelper>(server = _Server());
    GetIt.instance.registerSingleton<FinampUserHelper>(_User());
    GetIt.instance.registerSingleton<QueueService>(queue = _Queue());
    GetIt.instance.registerSingleton<MusicPlayerBackgroundTask>(player = _Player());
  });
  tearDown(() => GetIt.instance.reset());

  for (final (wanted, inLibrary) in [
    ("Don't Stop Me Now", "Don't Stop Me Now"),
    ("I’m Still Standing", "I'm Still Standing"),
    ("Don't", "Don't"),
    ("Rock & Roll", "Rock & Roll"),
    ("Rock & Roll", "Rock and Roll"),
    ("Rock and Roll", "Rock & Roll"),
    ("Don't Stop Me Now - Remastered 2011", "Don't Stop Me Now"),
    ("Under Pressure (feat. David Bowie)", "Under Pressure"),
    ("Yellow", "Yellow"),
    ("L'ete indien", "L'été indien"),
    ("Déjà vu", "Deja Vu"),
    ("Heißer Sand", "Heißer Sand"),
    ("Bjo\u0308rk", "Björk"),
  ]) {
    test('"$wanted" is found as "$inLibrary"', () async {
      server.library = [_item('Audio', inLibrary, 'Queen'), _item('Audio', inLibrary, 'Somebody Else')];
      final found = await LibraryMatcher.find(SongRef(title: wanted, artist: 'Queen'));
      expect(found?.albumArtist, 'Queen');
    });
  }

  test('artists are the same with and without accents', () async {
    server.library = [_item('Audio', 'Halo', 'Beyoncé')];
    expect(await LibraryMatcher.find(const SongRef(title: 'Halo', artist: 'Beyonce')), isNotNull);
  });

  test('Jellyfin is asked for names the way it keeps them', () {
    expect(LibraryMatcher.searchTerms("Don't Stop Me Now").first, 'don t stop me now');
    expect(LibraryMatcher.searchTerms('Rock & Roll'), ['rock roll', 'rock and roll']);
  });

  group('a lost connection', () {
    const songs = [SongRef(title: 'One', artist: 'A'), SongRef(title: 'Two', artist: 'A')];
    setUp(() => server.library = [for (final song in songs) _item('Audio', song.title, 'A')]);
    test('of a moment is tried again', () async {
      server.failures = 1;
      expect((await LibraryMatcher.findAll(songs)).map((song) => song?.name), ['One', 'Two']);
    });
    test('says so, rather than that the songs are not in the library', () async {
      server.failures = 100;
      await expectLater(LibraryMatcher.findAll(songs), throwsA(isA<SocketException>()));
    });
    test('is not what a search the server refuses is: only that song is missing', () async {
      server
        ..failures = 1
        ..failure = StateError('server error');
      expect((await LibraryMatcher.findAll(songs)).map((song) => song?.name), [null, 'Two']);
    });
    test('makes voice control say so', () async {
      server.failures = 100;
      await expectLater(
        VoiceControlService.run(VoiceControlService.parse('play the album one'), messages: messages),
        throwsA(isA<SocketException>()),
      );
    });
  });

  group('voice control', () {
    setUp(
      () => server.library = [
        _item('MusicAlbum', 'Nevermind', 'Somebody Else'),
        _item('MusicAlbum', 'Nevermind', 'Nirvana'),
        _item('MusicAlbum', 'Stand by Me', 'Ben E. King'),
        _item('MusicAlbum', 'Rock & Roll', 'Nirvana'),
        _item('MusicArtist', 'Simon & Garfunkel', 'Simon & Garfunkel'),
      ],
    );
    for (final (spoken, album, artist) in [
      ('play the album Nevermind by Nirvana', 'Nevermind', 'Nirvana'),
      ('play the Nevermind album by Nirvana', 'Nevermind', 'Nirvana'),
      ('play the album Stand by Me', 'Stand by Me', 'Ben E. King'),
      ('play the album Nevermind', 'Nevermind', 'Somebody Else'),
      ('play the album rock and roll by Nirvana', 'Rock & Roll', 'Nirvana'),
      ('play Simon and Garfunkel', 'Simon & Garfunkel', 'Simon & Garfunkel'),
    ]) {
      test(spoken, () async {
        expect(await VoiceControlService.run(VoiceControlService.parse(spoken), messages: messages), 'playing $album');
        expect(queue.played, ['Song of $album by $artist']);
      });
    }
    test('finds the album of the artist named', () async {
      final command = VoiceControlService.parse('play the album Nevermind by Nirvana') as PlayCommand;
      expect((command.query, command.kind, command.artist), ('nevermind', BaseItemDtoType.album, 'nirvana'));
    });
    test('"love this song" only ever adds a favorite', () async {
      await VoiceControlService.run(VoiceControlService.parse('love this song'), messages: messages);
      expect(player.favorites, [true]);
    });
  });
}
