import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:path_provider/path_provider.dart';

/// One bounded, disposable cache for the images displayed by Vybe. No audio,
/// user files or HTTP credentials are written to this directory.
class CoverCache {
  CoverCache(
    this.directory, {
    this.maxBytes = 16 * 1024 * 1024,
    this.maxFiles = 192,
  });

  static final shared = CoverCache(() async {
    final root = await getTemporaryDirectory();
    return Directory('${root.path}/vybe-covers-v1');
  });
  final Future<Directory> Function() directory;
  final int maxBytes;
  final int maxFiles;
  final _entries = <String, int>{};
  final _pending = <String, Future<Uint8List>>{};
  Directory? _root;
  int _used = 0;
  int _epoch = 0;
  Future<void> _tail = Future.value();
  static String _key(String url) => sha256.convert(utf8.encode(url)).toString();

  // Serialize only disk operations. A slow server cannot delay a disk hit.
  Future<T> _disk<T>(Future<T> Function() operation) {
    final future = _tail.then((_) => operation());
    _tail = future.then<void>((_) {}, onError: (Object _) {});
    return future;
  }

  Future<Directory> _open() async {
    if (_root != null) return _root!;
    final dir = await directory();
    await dir.create(recursive: true);
    final entries = <({String name, FileStat stat})>[];
    await for (final file in dir.list(followLinks: false)) {
      if (file is! File) continue;
      final key = file.uri.pathSegments.last;
      if (key.endsWith('.part')) {
        await file.delete();
      } else if (RegExp(r'^[a-f0-9]{64}$').hasMatch(key)) {
        final stat = await file.stat();
        if (stat.type != FileSystemEntityType.file) continue;
        entries.add((name: key, stat: stat));
      }
    }
    entries.sort((a, b) => a.stat.modified.compareTo(b.stat.modified));
    _entries.clear();
    _used = 0;
    for (final entry in entries) {
      _entries[entry.name] = entry.stat.size;
      _used += entry.stat.size;
    }
    await _makeRoom(dir, 0, 0);
    return _root = dir;
  }

  Future<void> _remove(Directory dir, String key) async {
    final file = File('${dir.path}/$key');
    if (await file.exists()) await file.delete();
    _used -= _entries.remove(key) ?? 0;
  }

  Future<void> _makeRoom(Directory dir, int bytes, int count) async {
    while (_entries.isNotEmpty &&
        (_entries.length + count > maxFiles || _used + bytes > maxBytes)) {
      await _remove(dir, _entries.keys.first);
    }
  }

  Future<Uint8List?> read(String url) => _disk(() async {
    try {
      final dir = await _open();
      final key = _key(url);
      final size = _entries[key];
      if (size == null) return null;
      final file = File('${dir.path}/$key');
      if (!await file.exists()) {
        _used -= _entries.remove(key) ?? 0;
        return null;
      }
      final bytes = await file.readAsBytes();
      _entries.remove(key);
      _entries[key] = size;
      try {
        await file.setLastModified(DateTime.now());
      } on FileSystemException {
        /* read-only cache */
      }
      return bytes;
    } catch (_) {
      return null;
    }
  });

  Future<void> remove(String url) => _disk(() async {
    try {
      await _remove(await _open(), _key(url));
    } catch (_) {}
  });

  Future<void> save(String url, Uint8List bytes, {required int epoch}) => _disk(
    () async {
      if (epoch != _epoch ||
          maxFiles < 1 ||
          bytes.isEmpty ||
          bytes.length > maxBytes ||
          bytes.length > 768 * 1024)
        return;
      try {
        final dir = await _open();
        final key = _key(url);
        if (_entries.containsKey(key)) return;
        await _makeRoom(dir, bytes.length, 1);
        final file = File('${dir.path}/$key');
        final temp = File('${file.path}.part');
        await temp.writeAsBytes(bytes);
        await temp.rename(file.path);
        _entries[key] = bytes.length;
        _used += bytes.length;
      } catch (_) {
        // Low storage or an OS purge must never prevent a cover being rendered.
        _root = null;
      }
    },
  );

  int get epoch => _epoch;

  Future<Uint8List> download(String url) => _pending.putIfAbsent(url, () async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
    try {
      return await _download(client, url).timeout(const Duration(seconds: 12));
    } finally {
      client.close(force: true);
      unawaited(_pending.remove(url));
    }
  });

  Future<Uint8List> _download(HttpClient client, String url) async {
    final request = await client.getUrl(Uri.parse(url));
    final response = await request.close();
    if (response.statusCode != 200)
      throw const HttpException('Artwork unavailable');
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response) {
      if (bytes.length + chunk.length > 8 * 1024 * 1024) {
        throw const FormatException('Artwork too large');
      }
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  }

  Future<void> clear() {
    _epoch++;
    return _disk(() async {
      late Directory dir;
      try {
        dir = _root ?? await directory();
      } on MissingPluginException {
        return;
      }
      if (await dir.exists()) await dir.delete(recursive: true);
      _root = null;
      _entries.clear();
      _used = 0;
    });
  }
}
