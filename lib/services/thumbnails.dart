import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/media_formats.dart';

/// بيشتغل في isolate: بيطلّع غلاف الألبوم المدمج في ملف الصوت (ID3 / MP4 / FLAC / OGG).
Future<Uint8List?> _extractAudioCover(String path) async {
  try {
    final dynamic r = readMetadata(File(path), getImage: true);
    final dynamic md = r is Future ? await r : r;
    final pics = md.pictures as List;
    if (pics.isEmpty) return null;
    final bytes = pics.first.bytes as Uint8List;
    return bytes.isEmpty ? null : bytes;
  } catch (_) {
    return null;
  }
}

Future<Uint8List?> _videoFrame(String path) async {
  // Android port: video_thumbnail 0.5.6 is unmaintained and its Android
  // build.gradle uses jcenter(), removed from modern Gradle, which broke
  // the whole release build. Extract the frame with the FFmpeg that the
  // app already bundles (ffmpeg_kit_flutter_new) instead — same behaviour
  // (JPEG frame at ~1s, max width 360) and it also covers mkv/webm/avi.
  Directory? tmp;
  try {
    tmp = await Directory.systemTemp.createTemp('shaghal_thumb');
    final out = p.join(tmp.path, 'frame.jpg');
    final session = await FFmpegKit.executeWithArguments([
      '-y',
      '-ss',
      '1',
      '-i',
      path,
      '-frames:v',
      '1',
      '-vf',
      'scale=360:-2',
      '-q:v',
      '3',
      out,
    ]);
    final rc = await session.getReturnCode();
    if (!ReturnCode.isSuccess(rc)) return null;
    final f = File(out);
    if (!await f.exists()) return null;
    final bytes = await f.readAsBytes();
    return bytes.isEmpty ? null : bytes;
  } catch (_) {
    return null;
  } finally {
    try {
      await tmp?.delete(recursive: true);
    } catch (_) {}
  }
}

class _Pool {
  _Pool(this.max);
  final int max;
  int _running = 0;
  final Queue<Completer<void>> _waiting = Queue();

  Future<T> run<T>(Future<T> Function() job) async {
    if (_running >= max) {
      final c = Completer<void>();
      _waiting.add(c);
      await c.future;
    }
    _running++;
    try {
      return await job();
    } finally {
      _running--;
      if (_waiting.isNotEmpty) _waiting.removeFirst().complete();
    }
  }
}

/// صور مصغّرة بتتحفظ على القرص (كاش) وبتتولّد بالتدريج لما الصف يظهر.
class Thumbnails {
  Thumbnails._();

  static Directory? _dir;
  static final _pool = _Pool(2);

  static Future<Directory> _cacheDir() async {
    final base = await getApplicationCacheDirectory();
    final d = Directory(p.join(base.path, 'thumbs'));
    if (!d.existsSync()) d.createSync(recursive: true);
    return d;
  }

  static String _key(String s) {
    var h = 0xcbf29ce484222325; // FNV-1a 64
    for (final b in utf8.encode(s)) {
      h = (h ^ b) * 0x100000001b3;
    }
    return h.toUnsigned(64).toRadixString(16);
  }

  /// مسار صورة JPG مصغّرة، أو null لو الملف مفيهوش غلاف.
  static Future<String?> get(String path) async {
    try {
      final dir = _dir ??= await _cacheDir();
      final st = File(path).statSync();
      final key = _key('$path|${st.modified.millisecondsSinceEpoch}|${st.size}');
      final img = File(p.join(dir.path, '$key.jpg'));
      final none = File(p.join(dir.path, '$key.none'));
      if (img.existsSync()) return img.path;
      if (none.existsSync()) return null;

      return await _pool.run(() async {
        final isVideo = MediaFormats.isVideo(path) ?? false;
        final bytes = isVideo
            ? await _videoFrame(path)
            : await compute(_extractAudioCover, path);
        if (bytes == null || bytes.isEmpty) {
          none.createSync();
          return null;
        }
        await img.writeAsBytes(bytes, flush: true);
        return img.path;
      });
    } catch (_) {
      return null;
    }
  }

  /// يحفظ صورة مصغّرة جاهزة في الكاش لملف لسه نازل.
  static Future<void> put(String path, Uint8List bytes) async {
    if (bytes.isEmpty) return;
    try {
      final dir = _dir ??= await _cacheDir();
      final st = File(path).statSync();
      final key = _key('$path|${st.modified.millisecondsSinceEpoch}|${st.size}');
      final img = File(p.join(dir.path, '$key.jpg'));
      final none = File(p.join(dir.path, '$key.none'));
      if (none.existsSync()) none.deleteSync();
      await img.writeAsBytes(bytes, flush: true);
    } catch (_) {}
  }
}
