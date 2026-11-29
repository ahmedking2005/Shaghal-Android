import 'dart:async';
import 'dart:io';

import 'package:app_links/app_links.dart';
import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:flutter/services.dart';

class NativeBridge {
  NativeBridge._();
  static final NativeBridge instance = NativeBridge._();

  static const _channel = MethodChannel('com.yalkhodary.shaghal/native');
  final _appLinks = AppLinks();
  StreamSubscription<Uri>? _linkSub;
  bool _initialized = false;

  Future<void> initShareListener(void Function(List<String> urls) onSharedUrls) async {
    if (_initialized) return;
    _initialized = true;

    void handleUri(Uri? uri) {
      if (uri == null) return;
      final q = uri.queryParameters['url'];
      if (q != null && q.trim().isNotEmpty) {
        onSharedUrls([q.trim()]);
        return;
      }
      if (uri.scheme == 'http' || uri.scheme == 'https') {
        onSharedUrls([uri.toString()]);
      }
    }

    // Android port: MainActivity (Kotlin) forwards ACTION_SEND / SEND_MULTIPLE
    // text intents through the same channel methods as the iOS Share Extension.
    if (Platform.isIOS || Platform.isAndroid) {
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'onSharedUrls') {
          final arg = call.arguments;
          if (arg is List) {
            final urls = arg
                .whereType<String>()
                .map((e) => e.trim())
                .where((e) => e.isNotEmpty)
                .toList();
            if (urls.isNotEmpty) onSharedUrls(urls);
          }
        } else if (call.method == 'onSharedUrl') {
          final arg = call.arguments;
          if (arg is String && arg.trim().isNotEmpty) {
            onSharedUrls([arg.trim()]);
          }
        }
      });
      try {
        final pending =
            await _channel.invokeListMethod<String>('consumePendingSharedUrls');
        final urls = (pending ?? const [])
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList();
        if (urls.isNotEmpty) {
          onSharedUrls(urls);
        }
      } catch (_) {}
    }

    try {
      handleUri(await _appLinks.getInitialLink());
    } catch (_) {}

    _linkSub = _appLinks.uriLinkStream.listen(
      handleUri,
      onError: (_) {},
    );
  }

  /// Android port: no system ffmpeg binary exists, so run the same
  /// arguments through FFmpegKit (bundled FFmpeg) like the converter does.
  Future<void> _runFfmpegKit(List<String> args, String what) async {
    final done = Completer<void>();
    await FFmpegKit.executeWithArgumentsAsync(args, (session) async {
      final rc = await session.getReturnCode();
      if (ReturnCode.isSuccess(rc)) {
        if (!done.isCompleted) done.complete();
      } else {
        final logs = await session.getAllLogsAsString();
        final tail = logs == null || logs.length <= 240
            ? (logs ?? 'ffmpeg $what failed ($rc)')
            : logs.substring(logs.length - 240);
        if (!done.isCompleted) {
          done.completeError(Exception('ffmpeg $what failed: ${tail.trim()}'));
        }
      }
    });
    return done.future;
  }

  Future<void> muxVideoAndAudio({
    required String videoPath,
    required String audioPath,
    required String outputPath,
  }) async {
    if (Platform.isIOS) {
      await _channel.invokeMethod('muxVideoAndAudio', {
        'videoPath': videoPath,
        'audioPath': audioPath,
        'outputPath': outputPath,
      });
      return;
    }
    if (Platform.isAndroid) {
      await _runFfmpegKit(
        ['-y', '-i', videoPath, '-i', audioPath, '-c', 'copy', outputPath],
        'mux',
      );
      return;
    }

    final res = await Process.run('ffmpeg', [
      '-y',
      '-i',
      videoPath,
      '-i',
      audioPath,
      '-c',
      'copy',
      outputPath,
    ]);
    if (res.exitCode != 0) {
      throw Exception('ffmpeg mux failed: ${res.stderr}');
    }
  }

  Future<void> extractAudio({
    required String inputPath,
    required String outputPath,
  }) async {
    if (Platform.isIOS) {
      await _channel.invokeMethod('extractAudio', {
        'inputPath': inputPath,
        'outputPath': outputPath,
      });
      return;
    }
    if (Platform.isAndroid) {
      await _runFfmpegKit(
        ['-y', '-i', inputPath, '-vn', '-c:a', 'aac', '-b:a', '192k', outputPath],
        'audio extract',
      );
      return;
    }

    final res = await Process.run('ffmpeg', [
      '-y',
      '-i',
      inputPath,
      '-vn',
      '-c:a',
      'aac',
      '-b:a',
      '192k',
      outputPath,
    ]);
    if (res.exitCode != 0) {
      throw Exception('ffmpeg audio extract failed: ${res.stderr}');
    }
  }

  void dispose() {
    _linkSub?.cancel();
    _linkSub = null;
  }
}
