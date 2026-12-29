import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vybe/screens/home_page.dart';
import 'package:vybe/screens/user_songs_page.dart';
import 'package:vybe/services/common_services.dart';
import 'package:vybe/services/cover_cache.dart';
import 'package:vybe/services/home_feed_service.dart';
import 'package:vybe/services/home_snapshot.dart';
import 'package:vybe/services/settings_manager.dart';
import 'package:vybe/utilities/artwork_provider.dart';
import 'package:vybe/widgets/browse_all_grid.dart';
import 'package:vybe/widgets/queue_list_view.dart';

import '../support/ui_fixture.dart';

class _Player extends UiTestAudioHandler {
  @override
  int get currentQueueIndex => 1;
  @override
  Stream<List<Map>> get queueAsMapStream => Stream.value([
    for (var i = 0; i < 5; i++)
      {
        'ytid': 'track-$i',
        'title': 'Track $i',
        'queueEntryId': 'id$i',
        'queueSourceTitle': 'Collection',
        'artist': 'Artist',
      },
  ]);
  (String, int)? moved;
  @override
  Future<void> reorderQueueById(String queueEntryId, int targetIndex) async {
    moved = (queueEntryId, targetIndex);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final player = _Player();
  late Directory directory;
  setUpAll(() async {
    directory = await openUiLibrary(player);
  });
  tearDownAll(() async {
    await player.close();
    await Hive.close();
    await directory.delete(recursive: true);
  });
  test('offline image decode reads disk after memory eviction', () async {
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          ..setMockMethodCallHandler(channel, (call) async => directory.path);
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      offlineMode.value = false;
    });
    const url = 'https://example.invalid/cover.png';
    final bytes = base64Decode((await makeCoverData()).first.split(',').last);
    final disk = CoverCache.shared;
    await disk.save(url, bytes, epoch: disk.epoch);
    ArtworkProvider.clearCache();
    offlineMode.value = true;
    await warmArtwork([url]);
    ArtworkProvider.clearCache();
    await disk.clear();
    expect(await disk.read(url), isNull);
  });

  test('covers survive a new reader, evict least recent, and clear ignores late writes', () async {
    CoverCache cache() => CoverCache(
      () async => Directory('${directory.path}/covers'),
      maxBytes: 6,
      maxFiles: 2,
    );
    final first = cache();
    Future<void> save(String key, int size) =>
        first.save(key, Uint8List(size), epoch: 0);
    await save('a', 3);
    await save('b', 3);
    expect(await first.read('a'), hasLength(3));
    await save('c', 3);
    expect(await first.read('b'), isNull);
    expect(await cache().read('a'), hasLength(3));
    await save('d', 6);
    expect(await first.read('c'), isNull);
    await first.clear();
    await save('late', 3);
    expect(await cache().read('late'), isNull);
    expect(await cache().read('d'), isNull);
  });
  test('home saves only card metadata and scopes it to the account and preferences', () async {
    const scope = HomeSnapshot('one', 'IN', true);
    final items = <HomeItem>[
      for (var i = 0; i < 50; i++)
        (
          kind: HomeItemKind.song,
          data: {
            'ytid': 'song$i',
            'title': 'Song',
            'image': 'https://example.org/p.jpg',
            'url': 'private',
            'highResImage': 'data:image/png;base64,large',
          },
        ),
    ];
    await scope.write([(title: 'Charts', subtitle: null, items: items)]);
    await scope.write([]);
    expect(scope.read().single.items, hasLength(12));
    expect(
      scope.read().single.items.first.data.keys,
      unorderedEquals(['title', 'ytid', 'image']),
    );
    expect(const HomeSnapshot('two', 'IN', true).read(), isEmpty);
    expect(const HomeSnapshot('one', 'IN', false).read(), isEmpty);
    await Hive.box('cache').put(HomeSnapshot.key, '{bad');
    expect(scope.read(), isEmpty);
  });
  testWidgets(
    'offline Home restores saved cards without requesting any feed sources',
    (tester) async {
      final country = PlatformDispatcher.instance.locale.countryCode ?? 'IN';
      final scope = HomeSnapshot(null, country, externalRecommendations.value);
      var requests = 0;
      final feed = HomeFeedService(
        loadProfile: (_) async => null,
        loadAlbum: (_) async => null,
        loadRelated: (_) async => [],
        loadGeneral: () async => [],
        loadCharts: (_) async {
          requests++;
          return [];
        },
        loadExplore: () async => [],
      );
      await scope.write([
        (
          title: 'Last visit',
          subtitle: null,
          items: [
            (
              kind: HomeItemKind.song,
              data: {'ytid': 'known', 'title': 'Saved track'},
            ),
          ],
        ),
      ]);
      offlineMode.value = true;
      addTearDown(() => offlineMode.value = false);
      await tester.pumpWidget(uiApp(HomePage(feedService: feed)));
      await tester.pumpAndSettle();
      expect(find.text('Saved track'), findsOneWidget);
      expect(find.text('Offline songs'), findsOneWidget);
      expect(requests, 0);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets('liked filters, search and play use the displayed songs', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    userLikedSongsList.value = [
      {'title': 'First', 'artist': 'One', 'ytid': 'first', 'mood': 'Calm'},
      {'title': 'Second', 'artist': 'Two', 'ytid': 'second', 'mood': 'Fast'},
    ];
    await tester.pumpWidget(uiApp(const UserSongsPage(page: 'liked')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Filter'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Fast'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Fast'));
    await tester.pumpAndSettle();
    expect(find.text('First'), findsNothing);
    await tester.tap(find.byIcon(Icons.play_arrow));
    expect(player.selectedSongs.last['ytid'], 'second');
    await tester.enterText(find.byType(TextField), 'missing');
    await tester.pumpAndSettle();
    expect(find.text('Second'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    userLikedSongsList.value = [];
  });
  testWidgets(
    'queue header separates current song and reordering uses full indices',
    (tester) async {
      offlineMode.value = true;
      addTearDown(() => offlineMode.value = false);
      await tester.pumpWidget(
        uiApp(const Scaffold(body: QueueWidget(isBottomSheet: true))),
      );
      await tester.pumpAndSettle();
      expect(find.text('Track 0'), findsNothing);
      expect(find.text('Track 1'), findsOneWidget);
      expect(find.text('Track 2'), findsOneWidget);
      expect(find.text('Timer'), findsOneWidget);
      final list = tester.widget<ReorderableListView>(
        find.byType(ReorderableListView),
      );
      list.onReorderItem!(0, 2);
      await tester.pumpAndSettle();
      expect(player.moved, ('id2', 4));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets('browse and discovery tiles open the right searches', (
    tester,
  ) async {
    String? query;
    await tester.pumpWidget(
      uiApp(
        Scaffold(
          body: SingleChildScrollView(
            child: BrowseAllGrid(onTap: (s) => query = s),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hindi'));
    expect(query, 'Hindi');
    await tester.ensureVisible(find.text('#hindi pop'));
    await tester.tap(find.text('#hindi pop'));
    expect(query, 'Hindi pop');
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
