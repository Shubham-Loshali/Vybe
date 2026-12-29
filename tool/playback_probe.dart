// Run only on a dedicated Android test install:
// flutter run --debug --flavor github -t tool/playback_probe.dart
// Uses a loopback PCM stream. The first URL disconnects and then returns 403.
// Add --dart-define=PROBE=suite for pause, skip, stop, outage and stall tests.
// Look for VybeProbe in logcat. No external audio or account is needed.
import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:just_audio/just_audio.dart';
import 'package:vybe/main.dart' as app;
import 'package:vybe/services/audio_service.dart';
import 'package:vybe/services/settings_manager.dart';

const _rate = 16000;
const _seconds = 300;
const _length = 44 + _rate * _seconds;
const _cut = 44 + _rate * 10;
const _mode = String.fromEnvironment('PROBE', defaultValue: 'recover');

// Exercise header forwarding on the same native player the app uses.
class _ProbeHandler extends VybeAudioHandler {
  _ProbeHandler({required super.resolveStream});

  @override
  Future<AudioSource?> buildAudioSource(
    Map song,
    String songUrl,
    bool isOffline, {
    List<Map<String, int>>? preloadedSegments,
  }) async {
    final source = await super.buildAudioSource(
      song,
      songUrl,
      isOffline,
      preloadedSegments: preloadedSegments,
    );
    if (source is! UriAudioSource) return source;
    return AudioSource.uri(
      source.uri,
      tag: source.tag,
      headers: const {'X-Vybe-Probe': 'local', 'user-agent': 'VybeProbe'},
    );
  }
}

void _log(String line) => debugPrint('VybeProbe $line');

Uint8List _wav() {
  final data = ByteData(_length);
  void word(int index, int value) =>
      data.setUint32(index, value, Endian.little);
  final bytes = data.buffer.asUint8List()..setAll(0, 'RIFF'.codeUnits);
  word(4, _length - 8);
  bytes.setAll(8, 'WAVEfmt '.codeUnits);
  word(16, 16);
  word(20, 0x00010001);
  word(24, _rate ~/ 2);
  word(28, _rate);
  word(32, 0x00100002);
  bytes.setAll(36, 'data'.codeUnits);
  word(40, _length - 44);
  return bytes;
}

Future<void> main() async {
  if (!kDebugMode) throw StateError('Debug builds only');
  WidgetsFlutterBinding.ensureInitialized();
  final status = ValueNotifier<String>('Starting local playback probe');
  runApp(
    Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: ValueListenableBuilder<String>(
          valueListenable: status,
          builder: (_, text, child) => Text(
            text,
            style: const TextStyle(color: Color(0xffffffff), fontSize: 18),
          ),
        ),
      ),
    ),
  );
  await Hive.initFlutter('playback_probe');
  for (final box in ['settings', 'user', 'userNoBackup', 'cache']) {
    await Hive.openBox(box);
  }
  playNextSongAutomatically.value = false;
  sponsorBlockSupport.value = false;
  crossfadeSeconds.value = 0;
  offlineMode.value = false;
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final wav = _wav();
  var scenario = _mode;
  var attempts = 0;
  var sourceErrors = 0;
  var missingHeaders = false;
  var failures = 0;
  var droppedSession = false;
  var watchingSession = false;
  var resumedAt = 0;
  void check(bool ok, String label) {
    if (!ok) failures++;
    _log("${ok ? 'PASS' : 'FAIL'} $scenario $label");
  }

  var interrupted = false;
  server.listen((req) async {
    final response = req.response;
    final start =
        int.tryParse(
          req.headers.value('range')?.split('=').last.split('-').first ?? '',
        ) ??
        0;
    _log('GET ${req.uri.path} offset=$start');
    try {
      if (req.headers.value('x-vybe-probe') != 'local' ||
          req.headers.value('user-agent') != 'VybeProbe') {
        missingHeaders = true;
      }
      if (req.uri.path != '/1.wav' && start > 44) {
        resumedAt = (start - 44) * 1000 ~/ _rate;
      }
      final broken =
          scenario != 'stable' &&
          (req.uri.path == '/1.wav' || scenario == 'fail');
      if (broken && interrupted) {
        response.statusCode = 403;
        await response.close();
        return;
      }
      response.headers.set('Accept-Ranges', 'bytes');
      response.headers.set('Content-Type', 'audio/wav');
      response.contentLength = _length - start;
      if (start > 0) {
        response.statusCode = 206;
        response.headers.set(
          'Content-Range',
          'bytes $start-${_length - 1}/$_length',
        );
      }
      if (broken) {
        final socket = await response.detachSocket();
        socket.add(Uint8List.sublistView(wav, start, _cut));
        await socket.flush();
        if (scenario == 'stall') {
          for (var i = 0; i < 12; i++) {
            await Future<void>.delayed(const Duration(seconds: 4));
            if (scenario != 'stall') break;
            socket.add([0, 0]);
            await socket.flush();
          }
          socket.destroy();
          return;
        }
        await Future<void>.delayed(const Duration(seconds: 7));
        interrupted = true;
        _log('disconnect');
        socket.destroy();
      } else {
        response.add(Uint8List.sublistView(wav, start));
        await response.close();
      }
    } catch (error) {
      _log('server $error');
    }
  });
  app.audioHandler = await AudioService.init(
    builder: () => _ProbeHandler(
      resolveStream: (id, live) async {
        final attempt = ++attempts;
        _log('resolve $scenario $attempt');
        if (attempt == 2 &&
            ['pause', 'quick', 'stop', 'skip'].contains(scenario)) {
          await Future<void>.delayed(const Duration(seconds: 3));
        }
        return 'http://127.0.0.1:${server.port}/$attempt.wav';
      },
    ),
    config: const AudioServiceConfig(
      androidNotificationChannelId: 'com.vybe.music',
      androidNotificationChannelName: 'Vybe',
      androidNotificationIcon: 'drawable/ic_launcher_foreground',
      androidResumeOnClick: false,
      androidStopForegroundOnPause: false,
    ),
  );
  final handler = app.audioHandler;
  final player = handler.audioPlayer;
  final track = <String, dynamic>{
    'ytid': 'local-test1',
    'title': 'Local PCM probe',
    'artist': 'Vybe',
    'duration': _seconds,
  };
  player.errorStream.listen((e) {
    sourceErrors++;
    _log(
      'error ${e.code} at ${player.position.inMilliseconds} playing=${player.playing}',
    );
    if (sourceErrors == 1 &&
        ['pause', 'quick', 'skip', 'stop'].contains(scenario)) {
      Timer(const Duration(milliseconds: 300), () async {
        if (scenario == 'pause') await handler.pause();
        if (scenario == 'quick') {
          await handler.pause();
          await Future<void>.delayed(const Duration(milliseconds: 200));
          await handler.play();
        }
        if (scenario == 'stop') await handler.stop();
        if (scenario == 'skip') {
          await handler.addPlaylistToQueue([
            {...track, 'ytid': 'local-test2'},
          ], replace: true);
        }
      });
    }
  });
  handler.playbackState.listen((s) {
    if (watchingSession && s.processingState == AudioProcessingState.idle) {
      droppedSession = true;
    }
  });
  handler.playbackState
      .map((s) => '${s.processingState} playing=${s.playing}')
      .distinct()
      .listen(_log);
  Timer.periodic(const Duration(seconds: 2), (timer) {
    final line =
        '$scenario | attempts $attempts | ${player.processingState.name} | ${player.position.inMilliseconds} ms | playing=${player.playing}';
    status.value = line;
    _log(line);
  });
  for (final mode
      in _mode == 'suite'
          ? ['pause', 'quick', 'skip', 'stop', 'fail', 'stall', 'recover']
          : [_mode]) {
    scenario = mode;
    attempts = sourceErrors = resumedAt = 0;
    interrupted = droppedSession = missingHeaders = false;
    _log('start $mode');
    await handler.addPlaylistToQueue([track], replace: true);
    watchingSession = true;
    if (mode == 'fail') {
      // ExoPlayer itself retries each HTTP request before returning an error.
      // Wait for the final failure and check again after the app retry delay.
      await handler.playbackState
          .firstWhere(
            (s) => !s.playing && s.processingState == AudioProcessingState.idle,
          )
          .timeout(
            const Duration(seconds: 32),
            onTimeout: () => handler.playbackState.value,
          );
      await Future<void>.delayed(const Duration(seconds: 3));
    } else {
      await Future<void>.delayed(Duration(seconds: mode == 'stall' ? 43 : 18));
    }
    watchingSession = false;
    check(!missingHeaders && attempts > 0, 'native HTTP headers');
    if (mode == 'fail') {
      check(
        attempts == 3 &&
            !player.playing &&
            player.processingState == ProcessingState.idle,
        'bounded failure',
      );
    } else if (mode == 'pause' || mode == 'stop') {
      check(!player.playing && attempts == 2, 'no unintended resume');
      if (mode == 'pause') {
        await handler.play();
        await Future<void>.delayed(const Duration(seconds: 3));
        check(
          player.playing && player.position.inSeconds >= 11,
          'manual resume',
        );
      }
    } else if (mode == 'quick') {
      check(
        attempts == 3 && player.playing && player.position.inSeconds >= 11,
        'immediate pause and resume',
      );
    } else if (mode == 'skip') {
      check(
        handler.currentSong?['ytid'] == 'local-test2' &&
            player.playing &&
            attempts == 3,
        'skip wins',
      );
    } else {
      check(
        !droppedSession && player.playing && player.position.inSeconds > 11,
        'continuous media service and progress',
      );
      if (mode != 'stable') {
        check(
          attempts == 2 && resumedAt >= 9000 && resumedAt <= 11000,
          'resumed at ${resumedAt}ms',
        );
      }
    }
    if (mode != 'recover' && _mode == 'suite') {
      await handler.stop();
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
  }
  _log('RESULT failures=$failures');
}
