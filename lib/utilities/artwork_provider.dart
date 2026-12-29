import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:vybe/services/cover_cache.dart';
import 'package:vybe/services/settings_manager.dart' show offlineMode;

class ArtworkProvider {
  ArtworkProvider._();

  static final Map<String, ImageProvider> _cache = {};
  static const _maxCachedProviders = 256;

  static ImageProvider get(String artwork) {
    if (artwork.isEmpty) throw ArgumentError('artwork must not be empty');

    final cached = _cache.remove(artwork);
    if (cached != null) {
      _cache[artwork] = cached;
      return cached;
    }

    late ImageProvider provider;
    try {
      if (artwork.startsWith('http')) {
        provider = _CoverImage(artwork);
      } else if (artwork.startsWith('data:image')) {
        final commaIdx = artwork.indexOf(',');
        if (commaIdx == -1) throw Exception('invalid base64 image');
        final bytes = base64Decode(artwork.substring(commaIdx + 1));
        provider = MemoryImage(bytes);
      } else if (!kIsWeb &&
          (artwork.startsWith('file://') || artwork.startsWith('/'))) {
        final path = artwork.startsWith('file://')
            ? Uri.parse(artwork).toFilePath()
            : artwork;
        provider = FileImage(File(path));
      } else {
        provider = AssetImage(artwork);
      }
    } catch (_) {
      provider = const AssetImage('assets/placeholder.png');
    }

    if (_cache.length >= _maxCachedProviders) _cache.remove(_cache.keys.first);
    _cache[artwork] = provider;
    return provider;
  }

  static void clearCache() {
    for (final image in _cache.values.whereType<_CoverImage>()) {
      PaintingBinding.instance.imageCache.evict(image);
    }
    _cache.clear();
  }
}

class _CoverImage extends ImageProvider<_CoverImage> {
  const _CoverImage(this.url);
  final String url;

  @override
  Future<_CoverImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    _CoverImage key,
    ImageDecoderCallback decode,
  ) => MultiFrameImageStreamCompleter(codec: _load(decode), scale: 1);

  Future<ui.Codec> _load(ImageDecoderCallback decode) async {
    final cache = CoverCache.shared;
    final epoch = cache.epoch;
    try {
      final saved = await cache.read(url);
      if (saved != null) {
        try {
          return await decode(await ui.ImmutableBuffer.fromUint8List(saved));
        } catch (_) {
          await cache.remove(url);
        }
      }
      if (offlineMode.value) throw const SocketException('Artwork not cached');
      final fresh = await cache.download(url);
      final codec = await decode(await ui.ImmutableBuffer.fromUint8List(fresh));
      unawaited(cache.save(url, fresh, epoch: epoch));
      return codec;
    } catch (_) {
      scheduleMicrotask(() => PaintingBinding.instance.imageCache.evict(this));
      rethrow;
    }
  }

  @override
  int get hashCode => url.hashCode;

  @override
  bool operator ==(Object other) => other is _CoverImage && other.url == url;
}
