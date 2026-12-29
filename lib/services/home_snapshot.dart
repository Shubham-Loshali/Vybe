import 'dart:convert';

import 'package:hive_ce/hive_ce.dart';
import 'package:vybe/services/home_feed_service.dart';

/// A single, replaceable snapshot. Track URLs, embedded artwork, private file
/// paths and arbitrary server fields do not belong in this cache.
class HomeSnapshot {
  const HomeSnapshot(this.owner, this.country, this.personalized);

  final String? owner;
  final String country;
  final bool personalized;
  static const key = 'home_shelves_v1';
  static const maxBytes = 160 * 1024;

  Map<String, dynamic> _card(Map source, {bool mix = false}) {
    final card = <String, dynamic>{};
    for (final key in [
      'id',
      'ytid',
      'title',
      'artist',
      'artistId',
      'album',
      'albumId',
      'year',
      'author',
      'duration',
      'isArtist',
      'isAlbum',
      'isChartPlaylist',
      'source',
      'lowResImage',
      'image',
      'highResImage',
    ]) {
      final value = source[key];
      if (value is bool || value is int) card[key] = value;
      if (value is String &&
          value.length <= 1024 &&
          !value.startsWith('data:') &&
          !value.startsWith('file:') &&
          !value.startsWith('/')) {
        card[key] = value;
      }
    }
    if (mix && source['list'] is List) {
      card['list'] = (source['list'] as List)
          .whereType<Map>()
          .take(14)
          .map(_card)
          .where((song) => homeItemId(song).isNotEmpty)
          .toList();
    }
    return card;
  }

  Future<void> write(List<HomeShelf> shelves) async {
    if (shelves.isEmpty || !Hive.isBoxOpen('cache')) return;
    final rows = <Map>[];
    final payload = {
      'owner': owner,
      'country': country,
      'personalized': personalized,
      'rows': rows,
    };
    var remaining = maxBytes - utf8.encode(jsonEncode(payload)).length;
    for (final shelf in shelves.take(12)) {
      final row = {
        'title': shelf.title,
        'subtitle': shelf.subtitle,
        'items': [
          for (final item in shelf.items.take(12))
            {
              'kind': item.kind.name,
              'card': _card(item.data, mix: item.kind == HomeItemKind.mix),
            },
        ],
      };
      final size = utf8.encode(jsonEncode(row)).length + 1;
      if (size > remaining || shelf.items.isEmpty) continue;
      remaining -= size;
      rows.add(row);
    }
    if (rows.isEmpty) return;
    final box = Hive.box('cache');
    final encoded = jsonEncode(payload);
    if (box.get(key) == encoded) return;
    await box.putAll({key: encoded, '${key}_date': DateTime.now()});
  }

  List<HomeShelf> read() {
    if (!Hive.isBoxOpen('cache')) return [];
    final value = Hive.box('cache').get(key);
    if (value is! String || value.length > maxBytes) return [];
    try {
      final payload = jsonDecode(value) as Map;
      if (payload['owner'] != owner ||
          payload['country'] != country ||
          payload['personalized'] != personalized)
        return [];
      final result = <HomeShelf>[];
      for (final row in (payload['rows'] as List).whereType<Map>()) {
        final items = <HomeItem>[];
        for (final entry in (row['items'] as List).whereType<Map>()) {
          final kind = HomeItemKind.values
              .where((kind) => kind.name == entry['kind'])
              .firstOrNull;
          final card = entry['card'];
          if (kind == null ||
              card is! Map ||
              homeItemId(card).isEmpty ||
              card['title'] is! String)
            continue;
          if (kind == HomeItemKind.mix &&
              (card['list'] is! List || (card['list'] as List).isEmpty))
            continue;
          items.add((kind: kind, data: card));
        }
        if (items.isNotEmpty)
          result.add((
            title: row['title'] as String,
            subtitle: row['subtitle'] as String?,
            items: items,
          ));
      }
      return result;
    } on Object {
      return [];
    }
  }

  @override
  bool operator ==(Object other) =>
      other is HomeSnapshot &&
      owner == other.owner &&
      country == other.country &&
      personalized == other.personalized;
  @override
  int get hashCode => Object.hash(owner, country, personalized);
}
