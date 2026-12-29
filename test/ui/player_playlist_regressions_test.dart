import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vybe/screens/now_playing_page.dart';
import 'package:vybe/screens/playlist_page.dart';
import 'package:vybe/services/common_services.dart';
import 'package:vybe/services/playlists_manager.dart';
import 'package:vybe/services/settings_manager.dart';
import 'package:vybe/widgets/edit_playlist_dialog.dart';
import 'package:vybe/widgets/mini_player.dart';
import 'package:vybe/widgets/playback_icon_button.dart';
import 'package:vybe/widgets/playlist_page/add_songs_sheet.dart';
import 'package:vybe/widgets/playlist_page/playlist_detail_header.dart';
import 'package:vybe/widgets/position_slider.dart';
import 'package:vybe/widgets/queue_list_view.dart';
import 'package:vybe/widgets/song_artwork.dart';
import 'package:vybe/widgets/song_bar.dart';

import '../support/ui_fixture.dart';

class _Audio extends UiTestAudioHandler {
  @override
  bool get hasPrevious => false;
  @override
  Stream<List<Map>> get queueAsMapStream => Stream.value(<Map>[]);
  @override
  int get currentQueueIndex => 0;
  @override
  Future<void> addToQueue(Map song, {bool playNext = false}) async {
    selectedSongs.add(song);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final audio = _Audio();
  late Directory directory;
  setUpAll(() async {
    directory = await openUiLibrary(audio);
  });
  tearDownAll(() async {
    await audio.close();
    await Hive.close();
    await directory.delete(recursive: true);
  });

  for (final size in const [Size(360, 800), Size(320, 640), Size(800, 360)]) {
    testWidgets('Full player has artwork and controls at $size', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      offlineMode.value = true;
      addTearDown(() => offlineMode.value = false);
      audio.mediaItem.add(
        const MediaItem(
          id: 'one',
          title: 'Low Fade',
          artist: 'Artist',
          extras: {'ytid': 'test-1'},
          duration: Duration(minutes: 3),
        ),
      );
      await audio.play();
      await tester.pumpWidget(
        uiApp(
          MediaQuery(
            data: MediaQueryData(size: size),
            child: const NowPlayingPage(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.takeException(), isNull);
      expect(find.byType(PositionSlider), findsOneWidget);
      expect(find.byType(PlaybackIconButton), findsOneWidget);
      await tester.ensureVisible(find.byType(PlaybackIconButton));
      await tester.tap(find.byType(PlaybackIconButton));
      await tester.pump();
      expect(audio.playbackState.value.playing, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
  void phone(WidgetTester tester, {Size size = const Size(360, 800)}) {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  testWidgets('Tapped result appears before the old decoder is replaced', (
    tester,
  ) async {
    phone(tester);
    offlineMode.value = true;
    addTearDown(() => offlineMode.value = false);
    const old = MediaItem(id: 'previous', title: 'Previous');
    const pending = MediaItem(id: 'pending', title: 'Pending', artist: 'A');
    audio.mediaItem.add(old);
    audio.queue.add([pending]);
    audio.playbackState.add(
      PlaybackState(
        processingState: AudioProcessingState.loading,
        playing: true,
        queueIndex: 0,
      ),
    );
    await tester.pumpWidget(uiApp(const MiniPlayer()));
    await tester.pump();
    expect(find.text('Pending'), findsWidgets);
    expect(audio.mediaItem.value, old);
    await tester.tap(find.byType(SongArtworkWidget).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(NowPlayingPage), findsOneWidget);
    expect(find.byType(PositionSlider), findsNothing);
    expect(find.byType(PlaybackIconButton), findsOneWidget);
    audio.mediaItem.add(pending);
    await audio.play();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(PositionSlider), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'A failed first load can be closed and a new selection reopens the mini player',
    (tester) async {
      phone(tester);
      offlineMode.value = true;
      addTearDown(() => offlineMode.value = false);
      const song = MediaItem(id: 'retry', title: 'Second try');
      audio.mediaItem.add(null);
      audio.queue.add([song]);
      audio.playbackState.add(
        PlaybackState(
          processingState: AudioProcessingState.loading,
          queueIndex: 0,
        ),
      );
      await tester.pumpWidget(uiApp(const MiniPlayer()));
      await tester.pump();
      await tester.tap(find.byType(SongArtworkWidget).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      audio.playbackState.add(
        PlaybackState(
          processingState: AudioProcessingState.error,
          errorCode: 1,
        ),
      );
      audio.queue.add([]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await tester.tap(find.byTooltip('Back'));
      await tester.pumpAndSettle();
      expect(find.byType(NowPlayingPage), findsNothing);
      expect(find.text('Second try'), findsNothing);
      audio.queue.add([song]);
      audio.mediaItem.add(song);
      await audio.play();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(tester.takeException(), isNull);
      expect(find.text('Second try'), findsWidgets);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test('Duration uses actual tracks and never reports a partial total', () {
    expect(
      playlistLength([
        {'duration': '1:09:03'},
        {'duration': '03:12'},
      ]),
      '1h 12min',
    );
    expect(
      playlistLength([
        {'duration': 210},
        {},
      ]),
      isNull,
    );
    expect(playlistLength([]), isNull);
  });

  Map<String, dynamic> setupPlaylist() {
    final playlist = <String, dynamic>{
      'ytid': 'customId-local-qa',
      'source': 'user-created',
      'ownerName': 'Ada',
      'title': 'Road trip',
      'list': <Map>[
        {'ytid': 'abc-1', 'title': 'Zinc', 'artist': 'Alpha', 'duration': 160},
        {
          'ytid': 'abc-2',
          'title': 'Copper',
          'artist': 'Beta',
          'duration': '04:25',
        },
        {
          'ytid': 'abc-3',
          'title': 'Teal',
          'artist': 'Gamma',
          'duration': '3:14',
        },
      ],
    };
    final previous = userCustomPlaylists.value;
    userCustomPlaylists.value = [playlist];
    offlineMode.value = true;
    addTearDown(() {
      userCustomPlaylists.value = previous;
      offlineMode.value = false;
      audio.selectedSongs.clear();
    });
    return playlist;
  }

  testWidgets('Sort, play, search and edit keep the right playlist songs', (
    tester,
  ) async {
    phone(tester);
    final playlist = setupPlaylist();
    await tester.pumpWidget(uiApp(PlaylistPage(playlistData: playlist)));
    await tester.pumpAndSettle();
    expect(find.text('Road trip'), findsOneWidget);
    expect(find.text('Ada'), findsOneWidget);
    expect(find.text('3 songs • 10min'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.text('Sort'));
    await tester.tap(find.text('Sort'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Name'));
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(find.text('Copper')).dy,
      lessThan(tester.getTopLeft(find.text('Zinc')).dy),
    );
    expect(playlist['list'].first['title'], 'Zinc');
    await tester.tap(find.text('Copper'));
    await tester.pumpAndSettle();
    expect(audio.selectedSongs.single['ytid'], 'abc-2');
    await tester.ensureVisible(find.text('Search'));
    await tester.tap(find.text('Search'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'gamma');
    await tester.pumpAndSettle();
    expect(find.text('Teal'), findsOneWidget);
    expect(find.text('Zinc'), findsNothing);
    await tester.tap(find.text('Teal'));
    await tester.pumpAndSettle();
    expect(audio.selectedSongs.last['ytid'], 'abc-3');
    await tester.ensureVisible(find.text('Edit'));
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.drag_handle), findsNWidgets(3));
    final editor = tester.widget<SliverReorderableList>(
      find.byType(SliverReorderableList),
    );
    editor.onReorderItem!(0, 2);
    await tester.pumpAndSettle();
    expect(userCustomPlaylists.value.single['list'].map((s) => s['ytid']), [
      'abc-2',
      'abc-3',
      'abc-1',
    ]);
    expect(find.byType(TextField), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    playlistSortSetting = PlaylistSortType.default_.name;
  });

  testWidgets('Playlist add and name actions open the intended editors', (
    tester,
  ) async {
    phone(tester);
    final playlist = setupPlaylist();
    final recent = userRecentlyPlayed.value;
    userRecentlyPlayed.value = [
      {'ytid': 'abc-4', 'title': 'Gold', 'artist': 'E'},
    ];
    addTearDown(() => userRecentlyPlayed.value = recent);
    await tester.pumpWidget(uiApp(PlaylistPage(playlistData: playlist)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    expect(find.byType(AddSongsSheet), findsOneWidget);
    await tester.tap(find.text('Gold'));
    await tester.pumpAndSettle();
    expect(playlist['list'].last['title'], 'Gold');
    await tester.tap(find.byIcon(Icons.close).last);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Name & details'));
    await tester.tap(find.text('Name & details'));
    await tester.pumpAndSettle();
    expect(find.byType(EditPlaylistDialog), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Track menu uses the selected song and available actions', (
    tester,
  ) async {
    phone(tester);
    var removed = false;
    final song = <String, dynamic>{
      'ytid': 'qa-track',
      'title': 'Night ride',
      'artist': 'River',
      'albumId': 'MPRE123',
      'album': 'Sky',
    };
    await tester.pumpWidget(
      uiApp(SongBar(song, true, onRemove: () => removed = true)),
    );
    await tester.pumpAndSettle();
    Future<void> open() async {
      await tester.tap(find.byTooltip('More options'));
      await tester.pumpAndSettle();
    }

    await open();
    expect(find.text('River • Sky'), findsOneWidget);
    expect(find.text('Share'), findsOneWidget);
    expect(find.text('Add to liked songs'), findsOneWidget);
    expect(find.text('Go to album'), findsOneWidget);
    expect(find.text('Go to artist'), findsOneWidget);
    expect(find.text('Go to Queue'), findsOneWidget);
    expect(find.byType(ListTile).first, findsOneWidget);
    await tester.tap(find.text('Add to queue'));
    await tester.pumpAndSettle();
    expect(audio.selectedSongs.last['ytid'], 'qa-track');
    audio.selectedSongs.clear();
    await open();
    await tester.tap(find.text('Remove from playlist'));
    await tester.pumpAndSettle();
    expect(removed, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Now playing keeps timer and opens queue from the same menu', (
    tester,
  ) async {
    phone(tester);
    offlineMode.value = true;
    addTearDown(() => offlineMode.value = false);
    audio.mediaItem.add(
      const MediaItem(
        id: 'active',
        title: 'Night drive',
        artist: 'River',
        extras: {'ytid': 'song-1'},
      ),
    );
    await audio.play();
    await tester.pumpWidget(uiApp(const NowPlayingPage()));
    await tester.pump();
    await tester.tap(find.byTooltip('More options'));
    await tester.pumpAndSettle();
    expect(find.text('Share'), findsOneWidget);
    expect(find.text('Sleep timer'), findsOneWidget);
    expect(find.text('Remove from playlist'), findsNothing);
    await tester.tap(find.text('Go to Queue'));
    await tester.pumpAndSettle();
    expect(find.byType(QueueWidget), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
