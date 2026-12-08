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

  Future<void> initShareListener(
    void Function(List<String> urls) onSharedUrls, {
    void Function(String path)? onOpenFile,
    void Function()? onOpenFileError,
    void Function(bool inPip)? onPipChanged,
    void Function(String action)? onPipAction,
  }) async {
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
        } else if (call.method == 'onOpenFile') {
          // ملف اختار المستخدم يفتحه بشغّل من «افتح بـ» والتطبيق شغّال:
          // النيتيف حلّه خلاص لمسار ملف حقيقي جاهز للتشغيل.
          final arg = call.arguments;
          if (arg is String && arg.trim().isNotEmpty) {
            onOpenFile?.call(arg.trim());
          }
        } else if (call.method == 'onOpenFileError') {
          onOpenFileError?.call();
        } else if (call.method == 'pipChanged') {
          // دخول/خروج وضع صورة داخل صورة (PiP).
          final arg = call.arguments;
          if (arg is bool) onPipChanged?.call(arg);
        } else if (call.method == 'pipAction') {
          // زر من أزرار تحكم نافذة PiP (التالي/السابق/تشغيل/تقديم...).
          final arg = call.arguments;
          if (arg is String) onPipAction?.call(arg);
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
      // ملف «افتح بـ» وصل قبل ما دارت يبقى جاهز (بداية باردة): النيتيف
      // مخزّنه لحد ما نستهلكه هنا، والفشل مخزّن بنفس الطريقة.
      try {
        final openPath =
            await _channel.invokeMethod<String>('consumePendingOpenFile');
        if (openPath != null && openPath.trim().isNotEmpty) {
          onOpenFile?.call(openPath.trim());
        } else {
          final openErr =
              await _channel.invokeMethod<bool>('consumePendingOpenError');
          if (openErr == true) onOpenFileError?.call();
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

  // ───────────── وسائط الجهاز (أندرويد): إذن + فحص MediaStore ─────────────

  /// هل إذن الوصول لوسائط الجهاز ممنوح؟ (READ_MEDIA_AUDIO/VIDEO أو
  /// READ_EXTERNAL_STORAGE على النسخ الأقدم). false على أي منصة تانية.
  Future<bool> hasMediaPermission() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('hasMediaPermission') ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// بيطلب إذن الوسائط من المستخدم وبيرجّع النتيجة النهائية.
  Future<bool> requestMediaPermission() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('requestMediaPermission') ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// كل ملفات الصوت والفيديو على الجهاز، كل ملف مع فولدره الحقيقي.
  /// قايمة فاضية لو الإذن مش ممنوح أو على منصة غير أندرويد.
  Future<List<DeviceMediaEntry>> queryDeviceMedia() async {
    if (!Platform.isAndroid) return const [];
    try {
      final raw =
          await _channel.invokeMethod<List<dynamic>>('queryDeviceMedia');
      if (raw == null) return const [];
      final out = <DeviceMediaEntry>[];
      for (final e in raw) {
        if (e is! Map) continue;
        final path = e['path'];
        if (path is! String || path.isEmpty) continue;
        out.add(DeviceMediaEntry(
          path: path,
          folder: (e['folder'] as String?) ?? '',
          size: (e['size'] as num?)?.toInt() ?? 0,
          modifiedMs: (e['modifiedMs'] as num?)?.toInt() ?? 0,
          isVideo: e['isVideo'] == true,
        ));
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  // ───────────── سطوع الشاشة (أندرويد): إيماءة ملء الشاشة في المشغّل ─────────────

  /// السطوع الفعّال الحالي 0..1: تجاوز نافذة النشاط لو مضبوط، وإلا
  /// سطوع النظام. null على أي منصة تانية أو عند أي خطأ.
  Future<double?> getScreenBrightness() async {
    if (!Platform.isAndroid) return null;
    try {
      return await _channel.invokeMethod<double>('getScreenBrightness');
    } catch (_) {
      return null;
    }
  }

  /// بيضبط سطوع نافذة النشاط دي بس (مش سطوع النظام): 0..1 مستوى،
  /// وقيمة سالبة بترجّع النافذة لمتابعة النظام
  /// (BRIGHTNESS_OVERRIDE_NONE) — بتتنادى عند الخروج من ملء الشاشة.
  Future<void> setScreenBrightness(double value) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('setScreenBrightness', value);
    } catch (_) {}
  }

  // ───────────── صورة داخل صورة (PiP): أندرويد ─────────────

  /// حالة PiP للناتيف: الأهلية (فيديو شغّال فعليًا من صفحة المشغّل
  /// الكاملة) + حالة التشغيل ووجود سابق/تالي (بتتبني منها أزرار تحكم
  /// نافذة PiP وأيقونة التشغيل/الإيقاف) + أبعاد الفيديو (نسبة العرض).
  /// صفحة المشغّل بتناديها عند أي تغيّر وهي مركّبة بس.
  Future<void> setPipState({
    required bool eligible,
    required bool playing,
    required bool hasPrev,
    required bool hasNext,
    int width = 0,
    int height = 0,
  }) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('setPipState', {
        'eligible': eligible,
        'playing': playing,
        'hasPrev': hasPrev,
        'hasNext': hasNext,
        'width': width,
        'height': height,
      });
    } catch (_) {}
  }

  void dispose() {
    _linkSub?.cancel();
    _linkSub = null;
  }
}

/// ملف وسائط مكتشف على الجهاز نفسه (برّه فولدر التطبيق).
class DeviceMediaEntry {
  const DeviceMediaEntry({
    required this.path,
    required this.folder,
    required this.size,
    required this.modifiedMs,
    required this.isVideo,
  });

  final String path;

  /// الفولدر الحقيقي على الجهاز، نسبي من جذر وحدة التخزين
  /// (ملفات الجذر نفسها بتتجمّع تحت اسم الوحدة).
  final String folder;
  final int size;
  final int modifiedMs;
  final bool isVideo;
}
