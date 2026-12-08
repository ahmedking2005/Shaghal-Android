import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:liquid_design/liquid_design.dart'
    show LiquidGlassService, LiquidGlassStyle;
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/media_item.dart';
import '../services/importer.dart' as importer;
import '../services/importer.dart' show ImportResult;
import '../services/library_scanner.dart';
import '../services/native_bridge.dart';
import '../services/thumbnails.dart';

// ───────────────────────── المكتبة ─────────────────────────

final libraryProvider =
    AsyncNotifierProvider<LibraryNotifier, List<MediaItem>>(LibraryNotifier.new);

class LibraryNotifier extends AsyncNotifier<List<MediaItem>> {
  @override
  Future<List<MediaItem>> build() => _scan();

  /// المكتبة = ملفات فولدر التطبيق + وسائط الجهاز المكتشفة تلقائيًا،
  /// مدموجة ومتشال منها التكرار بالمسار (ملف التطبيق له الأولوية).
  Future<List<MediaItem>> _scan() async {
    final root = await libraryRootPath();
    // الفحصان مستقلين تمامًا (ملفات فولدر التطبيق + وسائط الجهاز من
    // MediaStore) فبيشتغلوا بالتوازي بدل ما زمن فحص الإقلاع يبقى
    // مجموع زمن الاتنين؛ الدمج بعدهم زي ما هو.
    final results = await Future.wait<List<MediaItem>>([
      compute(scanDirectory, root),
      _scanDevice(root),
    ]);
    final own = results[0];
    final device = results[1];
    if (device.isEmpty) return own;
    final byPath = <String, MediaItem>{for (final i in own) i.path: i};
    for (final i in device) {
      byPath.putIfAbsent(i.path, () => i);
    }
    return byPath.values.toList();
  }

  /// وسائط الجهاز نفسه (أندرويد): المزيكا والفيديوهات اللي على الجهاز
  /// برّه فولدر التطبيق، بفولدراتها الحقيقية. بتتطلب إذن الوصول للوسائط؛
  /// من غيره المكتبة بتفضل شغّالة بملفات التطبيق بس.
  Future<List<MediaItem>> _scanDevice(String appRoot) async {
    if (!Platform.isAndroid) return const [];
    try {
      var granted = await NativeBridge.instance.hasMediaPermission();
      if (!granted) {
        granted = await NativeBridge.instance.requestMediaPermission();
      }
      if (!granted) return const [];
      final entries = await NativeBridge.instance.queryDeviceMedia();
      return [
        for (final e in entries)
          if (!e.path.startsWith(appRoot))
            MediaItem(
              path: e.path,
              folder: e.folder,
              modified: DateTime.fromMillisecondsSinceEpoch(e.modifiedMs),
              size: e.size,
              isVideo: e.isVideo,
            ),
      ];
    } catch (_) {
      return const [];
    }
  }

  Future<void> refresh() async {
    state = const AsyncLoading();
    state = await AsyncValue.guard(_scan);
  }

  Future<ImportResult> importFiles() async {
    final r = await importer.importFiles(await libraryRootPath());
    await refresh();
    return r;
  }

  Future<ImportResult> importFolder() async {
    final r = await importer.importFolder(await libraryRootPath());
    await refresh();
    return r;
  }

  /// يضيف ملفات جوّه فولدر معيّن (مسار نسبي من جذر المكتبة).
  Future<ImportResult> importFilesInto(String relFolder) async {
    final root = await libraryRootPath();
    final r = await importer.importFiles(p.join(root, relFolder));
    await refresh();
    return r;
  }

  /// يحذف ملف نهائياً من الجهاز ويحدّث الحالة والمفضلة والمشغّل فوراً.
  /// لو الحذف نفسه فشل (ملف وسائط على الجهاز مش مملوك للتطبيق مثلاً)
  /// بيرمي StateError من غير ما يلمس الحالة، والواجهة بتبلّغ المستخدم.
  Future<void> deleteItem(MediaItem item) async {
    final f = File(item.path);
    if (await f.exists()) {
      try {
        await f.delete();
      } catch (_) {
        // هنعرف من وجود الملف لسه تحت إن الحذف ما تمّش.
      }
      if (await f.exists()) throw StateError('delete_failed');
    }
    await ref.read(playerProvider).onFileDeleted(item.path);
    await ref.read(favoritesProvider.notifier).removeKey(favKey(item));
    final cur = state.value;
    if (cur != null) {
      state = AsyncData(cur.where((x) => x.path != item.path).toList());
    } else {
      await refresh();
    }
  }

  /// ينقل ملف أو مجموعة ملفات إلى فولدر آخر ('' = المجلد الرئيسي).
  Future<int> moveItems(List<MediaItem> items, String destRelFolder) async {
    if (items.isEmpty) return 0;
    final root = await libraryRootPath();
    final destDir = destRelFolder.isEmpty ? root : p.join(root, destRelFolder);
    await Directory(destDir).create(recursive: true);

    var moved = 0;
    final updatedByOldPath = <String, MediaItem>{};

    for (final item in items) {
      if (item.folder == destRelFolder) continue;
      final src = File(item.path);
      if (!await src.exists()) continue;

      final newPath = _uniqueMovePath(destDir, p.basename(item.path));
      try {
        await src.rename(newPath);
      } on FileSystemException {
        await src.copy(newPath);
        try {
          await src.delete();
        } catch (_) {
          // ملف جهاز مش مملوك للتطبيق: النسخة وصلت المكتبة والأصل
          // هيفضل مكانه وهيظهر في فحص الجهاز الجاي كعنصر جهاز.
        }
      }

      final newItem = MediaItem(
        path: newPath,
        folder: destRelFolder,
        modified: item.modified,
        size: item.size,
        isVideo: item.isVideo,
      );
      updatedByOldPath[item.path] = newItem;
      await ref
          .read(favoritesProvider.notifier)
          .remapKey(favKey(item), favKey(newItem));
      await ref.read(playerProvider).onFileMoved(item.path, newItem);
      moved++;
    }

    if (moved > 0) {
      final cur = state.value;
      if (cur != null) {
        state = AsyncData([
          for (final x in cur) updatedByOldPath[x.path] ?? x,
        ]);
      } else {
        await refresh();
      }
    }
    return moved;
  }

  String _uniqueMovePath(String dir, String fileName) {
    final base = p.basenameWithoutExtension(fileName);
    final ext = p.extension(fileName);
    var candidate = p.join(dir, fileName);
    var n = 2;
    while (File(candidate).existsSync()) {
      candidate = p.join(dir, '$base ($n)$ext');
      n++;
    }
    return candidate;
  }
}

/// جذر المكتبة. iOS: Documents بتاع التطبيق (بيظهر في تطبيق «الملفات»).
/// غيره (للتجربة على Windows): فولدر Shaghal جوّه Documents.
Future<String> libraryRootPath() async {
  final docs = await getApplicationDocumentsDirectory();
  if (!Platform.isIOS) {
    final root = p.join(docs.path, 'Shaghal');
    Directory(root).createSync(recursive: true);
    return root;
  }
  // iOS بيعرض فولدر التطبيق في «الملفات» بس لما يبقى فيه ملف، فبنحط README.
  final readme = File(p.join(docs.path, 'README.txt'));
  if (!readme.existsSync()) {
    readme.writeAsStringSync(
      'Put your music and videos here (folders are kept).\n',
    );
  }
  return docs.path;
}

/// يجمع كل الفولدرات الموجودة داخل جذر المكتبة (بما فيها الفولدرات الفاضية).
Future<List<String>> listLibraryFolders() async {
  final root = await libraryRootPath();
  final out = <String>{};
  final pending = <Directory>[Directory(root)];
  while (pending.isNotEmpty) {
    final dir = pending.removeLast();
    List<FileSystemEntity> entries;
    try {
      entries = dir.listSync(followLinks: false);
    } on FileSystemException {
      continue;
    }
    for (final e in entries) {
      if (e is! Directory) continue;
      if (p.basename(e.path).startsWith('.')) continue;
      final rel = p.relative(e.path, from: root);
      if (rel != '.' && rel.isNotEmpty) out.add(rel);
      pending.add(e);
    }
  }
  return out.toList()..sort(naturalCompare);
}


// ───────────────────────── اللغة ─────────────────────────

enum AppLang { ar, en }

class LangNotifier extends Notifier<AppLang> {
  @override
  AppLang build() {
    _load();
    return AppLang.ar;
  }

  Future<File> _file() async {
    final d = await getApplicationSupportDirectory();
    await d.create(recursive: true);
    return File(p.join(d.path, 'lang.txt'));
  }

  Future<void> _load() async {
    try {
      final f = await _file();
      if (await f.exists() && (await f.readAsString()).trim() == 'en') {
        state = AppLang.en;
      }
    } catch (_) {}
  }

  Future<void> toggle() async {
    state = state == AppLang.ar ? AppLang.en : AppLang.ar;
    try {
      await (await _file()).writeAsString(state == AppLang.en ? 'en' : 'ar');
    } catch (_) {}
  }
}

final langProvider =
    NotifierProvider<LangNotifier, AppLang>(LangNotifier.new);

/// ترجمة بسيطة: s.t('عربي', 'English').
class S {
  const S(this.lang);
  final AppLang lang;
  bool get ar => lang == AppLang.ar;
  String t(String arabic, String english) => ar ? arabic : english;
}

final stringsProvider = Provider<S>((ref) => S(ref.watch(langProvider)));


// ───────────────────────── المظهر ─────────────────────────

Future<Directory>? _supportDirFuture;

Future<Directory> _resolveSupportDir() async {
  final d = await getApplicationSupportDirectory();
  await d.create(recursive: true);
  return d;
}

/// ملف إعدادات صغير (نص واحد) في مجلد التطبيق. مسار مجلد الدعم بيتحلّ
/// مرة واحدة وبيتخزّن: saveState بتاعة المشغّل بتتنادى كل ٤ ثواني أثناء
/// التشغيل (وغير أحداث القايمة/التشغيل)، وكانت بتعيد استدعاء المنصة
/// وإنشاء المجلد في كل مرة على الفاضي.
Future<File> _prefFile(String name) async {
  final d = await (_supportDirFuture ??= _resolveSupportDir());
  return File(p.join(d.path, name));
}

class ThemeModeNotifier extends Notifier<ThemeMode> {
  @override
  ThemeMode build() {
    _load();
    return ThemeMode.dark;
  }

  Future<void> _load() async {
    try {
      final f = await _prefFile('theme.txt');
      if (await f.exists()) {
        state = switch ((await f.readAsString()).trim()) {
          'light' => ThemeMode.light,
          'system' => ThemeMode.system,
          _ => ThemeMode.dark,
        };
      }
    } catch (_) {}
  }

  Future<void> set(ThemeMode m) async {
    state = m;
    try {
      await (await _prefFile('theme.txt')).writeAsString(m.name);
    } catch (_) {}
  }
}

final themeModeProvider =
    NotifierProvider<ThemeModeNotifier, ThemeMode>(ThemeModeNotifier.new);

/// نمط الزجاج: شفاف (clear) أو عادي (regular). بيتحفظ ويتطبّق على كل الزجاج في التطبيق.
class GlassStyleNotifier extends Notifier<LiquidGlassStyle> {
  @override
  LiquidGlassStyle build() {
    _load();
    return LiquidGlassStyle.clear;
  }

  Future<void> _load() async {
    try {
      final f = await _prefFile('glass.txt');
      if (await f.exists()) {
        final v = (await f.readAsString()).trim() == 'regular'
            ? LiquidGlassStyle.regular
            : LiquidGlassStyle.clear;
        state = v;
        LiquidGlassService.instance.setStyle(v);
      }
    } catch (_) {}
  }

  Future<void> set(LiquidGlassStyle v) async {
    state = v;
    LiquidGlassService.instance.setStyle(v);
    try {
      await (await _prefFile('glass.txt')).writeAsString(v.name);
    } catch (_) {}
  }
}

final glassStyleProvider =
    NotifierProvider<GlassStyleNotifier, LiquidGlassStyle>(
        GlassStyleNotifier.new);

// ───────────────────────── الفرز والفلترة ─────────────────────────

const kDownloadsFolder = 'Downloads';

bool isDownloadsFolder(String folder) {
  final norm = folder.replaceAll('\\', '/');
  return norm == kDownloadsFolder || norm.startsWith('$kDownloadsFolder/');
}

enum SortMode { folder, date, name }

enum KindFilter { all, audio, video, download, converter, favorites, settings }

class SortModeNotifier extends Notifier<SortMode> {
  @override
  SortMode build() => SortMode.folder;
  void set(SortMode m) => state = m;
}

class KindFilterNotifier extends Notifier<KindFilter> {
  @override
  KindFilter build() => KindFilter.audio; // التابات: مزيكا / فيديو / مفضلة
  void set(KindFilter k) => state = k;
}

final sortModeProvider =
    NotifierProvider<SortModeNotifier, SortMode>(SortModeNotifier.new);
final kindFilterProvider =
    NotifierProvider<KindFilterNotifier, KindFilter>(KindFilterNotifier.new);

const _months = [
  'يناير', 'فبراير', 'مارس', 'أبريل', 'مايو', 'يونيو',
  'يوليو', 'أغسطس', 'سبتمبر', 'أكتوبر', 'نوفمبر', 'ديسمبر',
];

const _monthsEn = [
  'January', 'February', 'March', 'April', 'May', 'June',
  'July', 'August', 'September', 'October', 'November', 'December',
];

/// نمط تقسيم الأرقام/النصوص للمقارنة الطبيعية — بيتبني مرة واحدة بس.
/// كان بيتبني جوّه naturalCompare نفسها، والفرز بيستدعي المقارنة
/// O(n log n) مرة، فكانت كل عملية فرز لمكتبة كبيرة تعيد تجميع النمط
/// آلاف المرات على خيط الواجهة.
final _naturalPartsRe = RegExp(r'(\d+|\D+)');

/// مقارنة طبيعية: "track 2" قبل "track 10".
int naturalCompare(String a, String b) {
  final pa =
      _naturalPartsRe.allMatches(a.toLowerCase()).map((m) => m[0]!).toList();
  final pb =
      _naturalPartsRe.allMatches(b.toLowerCase()).map((m) => m[0]!).toList();
  for (var i = 0; i < pa.length && i < pb.length; i++) {
    final nx = int.tryParse(pa[i]);
    final ny = int.tryParse(pb[i]);
    final c = (nx != null && ny != null)
        ? nx.compareTo(ny)
        : pa[i].compareTo(pb[i]);
    if (c != 0) return c;
  }
  return pa.length.compareTo(pb.length);
}

final sectionsProvider = Provider<AsyncValue<List<MediaSection>>>((ref) {
  final lib = ref.watch(libraryProvider);
  final sort = ref.watch(sortModeProvider);
  final kind = ref.watch(kindFilterProvider);
  final s = ref.watch(stringsProvider);

  return lib.whenData((all) {
    final items = all.where((i) {
      switch (kind) {
        case KindFilter.all:
        case KindFilter.download:
        case KindFilter.converter:
        case KindFilter.favorites:
        case KindFilter.settings:
          return true;
        case KindFilter.audio:
          return !i.isVideo;
        case KindFilter.video:
          return i.isVideo;
      }
    }).toList();

    switch (sort) {
      case SortMode.folder:
        final byFolder = SplayTreeMap<String, List<MediaItem>>(
          (a, b) => a.isEmpty
              ? (b.isEmpty ? 0 : -1)
              : (b.isEmpty ? 1 : naturalCompare(a, b)),
        );
        for (final i in items) {
          byFolder.putIfAbsent(i.folder, () => []).add(i);
        }
        return [
          for (final e in byFolder.entries)
            MediaSection(
              e.key.isEmpty
                  ? s.t('المجلد الرئيسي', 'Main folder')
                  : (e.key == kDownloadsFolder
                      ? s.t('التحميلات', 'Downloads')
                      : e.key),
              e.value..sort((a, b) => naturalCompare(a.name, b.name)),
            ),
        ];
      case SortMode.date:
        items.sort((a, b) => b.modified.compareTo(a.modified));
        final groups = LinkedHashMap<String, List<MediaItem>>();
        for (final i in items) {
          final m = (s.ar ? _months : _monthsEn)[i.modified.month - 1];
          final key = '$m ${i.modified.year}';
          groups.putIfAbsent(key, () => []).add(i);
        }
        return [for (final e in groups.entries) MediaSection(e.key, e.value)];
      case SortMode.name:
        items.sort((a, b) => naturalCompare(a.name, b.name));
        return [if (items.isNotEmpty) MediaSection(s.t('كل الملفات', 'All files'), items)];
    }
  });
});


// ───────────────────────── المفضلة ─────────────────────────

/// مفتاح ثابت للملف (الفولدر النسبي + اسم الملف) عشان المفضلة تفضل صح
/// حتى لو مسار الـ Documents على الجهاز اتغيّر بعد تحديث التطبيق.
String favKey(MediaItem i) =>
    p.posix.join(i.folder.replaceAll('\\', '/'), p.basename(i.path));

class FavoritesNotifier extends Notifier<Set<String>> {
  @override
  Set<String> build() {
    _load();
    return <String>{};
  }

  Future<File> _file() async {
    final d = await getApplicationSupportDirectory();
    await d.create(recursive: true);
    return File(p.join(d.path, 'favorites.json'));
  }

  Future<void> _load() async {
    try {
      final f = await _file();
      if (await f.exists()) {
        final list = jsonDecode(await f.readAsString()) as List;
        state = {...state, ...list.cast<String>()};
      }
    } catch (_) {}
  }

  Future<void> toggle(MediaItem item) async {
    final k = favKey(item);
    final next = {...state};
    if (!next.remove(k)) next.add(k);
    state = next;
    try {
      await (await _file()).writeAsString(jsonEncode(next.toList()));
    } catch (_) {}
  }

  Future<void> removeKey(String key) async {
    if (!state.contains(key)) return;
    final next = {...state}..remove(key);
    state = next;
    try {
      await (await _file()).writeAsString(jsonEncode(next.toList()));
    } catch (_) {}
  }

  Future<void> remapKey(String oldKey, String newKey) async {
    if (!state.contains(oldKey) || oldKey == newKey) return;
    final next = {...state}..remove(oldKey)..add(newKey);
    state = next;
    try {
      await (await _file()).writeAsString(jsonEncode(next.toList()));
    } catch (_) {}
  }
}

final favoritesProvider =
    NotifierProvider<FavoritesNotifier, Set<String>>(FavoritesNotifier.new);

/// كل الملفات المفضّلة (اللي لسه موجودة في المكتبة).
final favoriteItemsProvider = Provider<AsyncValue<List<MediaItem>>>((ref) {
  final lib = ref.watch(libraryProvider);
  final favs = ref.watch(favoritesProvider);
  return lib.whenData(
    (all) => all.where((i) => favs.contains(favKey(i))).toList(),
  );
});

// ───────────────────────── المشغّل ─────────────────────────

class PlayerController {
  PlayerController() {
    player = Player();
    video = VideoController(player);
    // بنحفظ مكان التشغيل عشان نكمّل منه بعد ما التطبيق يتقفل
    player.stream.playlist.listen((_) => saveState());
    player.stream.playing.listen((playing) {
      saveState();
      _ticker?.cancel();
      if (playing) {
        _ticker = Timer.periodic(
            const Duration(seconds: 4), (_) => saveState());
      }
    });
  }

  Timer? _ticker;
  String? _lastKey;
  bool _restored = false;

  /// مفتاح ثابت للأغنية: مسار التطبيق على iOS بيتغيّر مع كل تثبيت، فبنستخدم
  /// الفولدر + اسم الملف بدل المسار الكامل.
  String _key(MediaItem t) => p.join(t.folder, p.basename(t.path));

  Future<void> saveState() async {
    final cur = itemFor(player.state.playlist);
    if (cur == null || queue.isEmpty) return;
    final key = _key(cur);
    // لو الأغنية اتغيّرت، الـ position القديم بتاع اللي قبلها
    final pos = key == _lastKey ? player.state.position.inMilliseconds : 0;
    _lastKey = key;
    try {
      final f = await _prefFile('last_play.json');
      await f.writeAsString(jsonEncode({
        'queue': [for (final t in queue) _key(t)],
        'current': key,
        'pos': pos,
      }));
    } catch (_) {}
  }

  /// بيرجّع آخر أغنية كانت شغّالة (واقفة، من غير تشغيل تلقائي) عند فتح التطبيق.
  Future<void> restore(List<MediaItem> all) async {
    if (_restored) return;
    _restored = true;
    if (player.state.playlist.medias.isNotEmpty) return;
    try {
      final f = await _prefFile('last_play.json');
      if (!await f.exists()) return;
      final m = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      final byKey = {for (final t in all) _key(t): t};
      final items = <MediaItem>[
        for (final k in (m['queue'] as List))
          if (byKey[k] != null) byKey[k]!,
      ];
      final current = m['current'] as String?;
      final idx = items.indexWhere((t) => _key(t) == current);
      if (idx < 0) return;
      final pos = Duration(milliseconds: (m['pos'] as num?)?.toInt() ?? 0);

      queue = items;
      _lastKey = current;
      await player.open(
        Playlist([for (final i in items) Media(i.path)], index: idx),
        play: false,
      );
      if (pos <= Duration.zero) return;
      if (player.state.duration == Duration.zero) {
        await player.stream.duration
            .firstWhere((d) => d > Duration.zero)
            .timeout(const Duration(seconds: 6));
      }
      // لو المستخدم شغّل حاجة تانية في الأثناء منكمّلش
      final now = itemFor(player.state.playlist);
      if (now != null && _key(now) == current) await player.seek(pos);
    } catch (_) {}
  }

  late final Player player;
  late final VideoController video;
  List<MediaItem> queue = const [];

  Future<void> playQueue(List<MediaItem> items, int index) async {
    queue = items;
    await _activateSession();
    await player.open(
      Playlist([for (final i in items) Media(i.path)], index: index),
    );
  }

  Future<void> onFileDeleted(String path) async {
    final cur = itemFor(player.state.playlist);
    if (cur?.path == path) {
      queue = const [];
      _lastKey = null;
      await player.stop();
      try {
        final f = await _prefFile('last_play.json');
        if (await f.exists()) await f.delete();
      } catch (_) {}
      return;
    }
    if (queue.any((t) => t.path == path)) {
      queue = queue.where((t) => t.path != path).toList();
      await saveState();
    }
  }

  Future<void> onFileMoved(String oldPath, MediaItem updated) async {
    if (!queue.any((t) => t.path == oldPath)) return;
    final wasCurrent = itemFor(player.state.playlist)?.path == oldPath;
    final pos = player.state.position;
    final wasPlaying = player.state.playing;
    queue = [
      for (final t in queue)
        if (t.path == oldPath) updated else t,
    ];
    if (wasCurrent) {
      final idx = queue.indexWhere((t) => t.path == updated.path);
      if (idx >= 0) {
        await player.open(
          Playlist([for (final i in queue) Media(i.path)], index: idx),
          play: wasPlaying,
        );
        if (pos > Duration.zero) {
          try {
            if (player.state.duration == Duration.zero) {
              await player.stream.duration
                  .firstWhere((d) => d > Duration.zero)
                  .timeout(const Duration(seconds: 4));
            }
            await player.seek(pos);
          } catch (_) {}
        }
      }
    }
    await saveState();
  }

  /// العنصر الحالي من الـ playlist. بنطابق بالمسار (مش بالرقم) عشان الـ shuffle
  /// بيغيّر ترتيب الـ playlist عن ترتيب القايمة الأصلية.
  MediaItem? itemFor(Playlist pl) {
    final i = pl.index;
    if (i < 0 || i >= pl.medias.length) return null;
    final uri = pl.medias[i].uri;
    for (final t in queue) {
      if (t.path == uri) return t;
    }
    final decoded = Uri.decodeFull(uri);
    for (final t in queue) {
      if (t.path == decoded || Uri.file(t.path).toString() == uri) return t;
    }
    return i < queue.length ? queue[i] : null;
  }

  Future<void> _activateSession() async {
    if (!(Platform.isIOS || Platform.isAndroid || Platform.isMacOS)) return;
    try {
      await (await AudioSession.instance).setActive(true);
    } catch (_) {}
  }

  Future<void> dispose() {
    _ticker?.cancel();
    return player.dispose();
  }
}

final playerProvider = Provider<PlayerController>((ref) {
  final c = PlayerController();
  ref.onDispose(c.dispose);
  return c;
});

// الـ streams بتاعة media_kit مش بتعيد آخر قيمة، فبنبدأ كل provider بالحالة الحالية
// (وإلا الوقت والمدة بيفضلوا 00:00 لو الصفحة اتفتحت بعد ما القيمة اتبعتت).
final currentItemProvider = StreamProvider<MediaItem?>((ref) async* {
  final c = ref.watch(playerProvider);
  yield c.itemFor(c.player.state.playlist);
  yield* c.player.stream.playlist.map(c.itemFor);
});

final shuffleProvider = StreamProvider<bool>((ref) async* {
  final pl = ref.watch(playerProvider).player;
  yield pl.state.shuffle;
  yield* pl.stream.shuffle;
});

final playingProvider = StreamProvider<bool>((ref) async* {
  final pl = ref.watch(playerProvider).player;
  yield pl.state.playing;
  yield* pl.stream.playing;
});

final positionProvider = StreamProvider<Duration>((ref) async* {
  final pl = ref.watch(playerProvider).player;
  yield pl.state.position;
  yield* pl.stream.position;
});

final durationProvider = StreamProvider<Duration>((ref) async* {
  final pl = ref.watch(playerProvider).player;
  yield pl.state.duration;
  yield* pl.stream.duration;
});

/// true وقت ما المستخدم بيسكرول (الخلفية بتوقف حركتها عشان السكرول يفضل ناعم).
class ScrollingNotifier extends Notifier<bool> {
  @override
  bool build() => false;
  void set(bool v) {
    if (state != v) state = v;
  }
}

final scrollingProvider =
    NotifierProvider<ScrollingNotifier, bool>(ScrollingNotifier.new);

/// مسار الصورة المصغّرة لملف (أو null). بتتولّد مرة واحدة وبتتخزّن.
final thumbProvider = FutureProvider.family<String?, String>(
  (ref, path) => Thumbnails.get(path),
);

// ───────────────────────── التحميل والمشاركة ─────────────────────────

/// رابط جاي من Share Sheet أو Deep Link (shaghal://download?url=...).
class IncomingShareUrlNotifier extends Notifier<String?> {
  @override
  String? build() => null;
  void set(String? url) => state = url;
  void clear() => state = null;
}

final incomingShareUrlProvider =
    NotifierProvider<IncomingShareUrlNotifier, String?>(
  IncomingShareUrlNotifier.new,
);

/// ملف وسائط اتفتح من تطبيق تاني («افتح بـ» / ACTION_VIEW): مسار حقيقي
/// جاهز للتشغيل، بيتلعب كعنصر لوحده من غير ما يدخل المكتبة نهائيًا.
class IncomingOpenFileNotifier extends Notifier<String?> {
  @override
  String? build() => null;
  void set(String? path) => state = path;
  void clear() => state = null;
}

final incomingOpenFileProvider =
    NotifierProvider<IncomingOpenFileNotifier, String?>(
  IncomingOpenFileNotifier.new,
);

/// عدّاد أخطاء فتح ملف خارجي — كل زيادة فيه بتطلّع رسالة للمستخدم.
class IncomingOpenErrorNotifier extends Notifier<int> {
  @override
  int build() => 0;
  void bump() => state++;
}

final incomingOpenErrorProvider =
    NotifierProvider<IncomingOpenErrorNotifier, int>(
  IncomingOpenErrorNotifier.new,
);

/// هل التطبيق دلوقتي في وضع صورة داخل صورة (PiP)؟ الناتيف بيبلّغ
/// (pipChanged) وصفحة المشغّل بتعرض سطح الفيديو بس في الوضع ده.
class PipModeNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  void set(bool v) => state = v;
}

final pipModeProvider =
    NotifierProvider<PipModeNotifier, bool>(PipModeNotifier.new);

/// فولدرات الصوت المتاحة في المكتبة (باستثناء Downloads).
final audioFoldersProvider = Provider<List<String>>((ref) {
  final all = ref.watch(libraryProvider).value ?? const <MediaItem>[];
  final set = <String>{};
  for (final i in all) {
    if (!i.isVideo && i.folder.isNotEmpty && !isDownloadsFolder(i.folder)) {
      set.add(i.folder);
    }
  }
  return set.toList()..sort(naturalCompare);
});

/// فولدرات الفيديو المتاحة في المكتبة (باستثناء Downloads).
final videoFoldersProvider = Provider<List<String>>((ref) {
  final all = ref.watch(libraryProvider).value ?? const <MediaItem>[];
  final set = <String>{};
  for (final i in all) {
    if (i.isVideo && i.folder.isNotEmpty && !isDownloadsFolder(i.folder)) {
      set.add(i.folder);
    }
  }
  return set.toList()..sort(naturalCompare);
});

/// رابط سيرفر استخراج خارجي اختياري (Cobalt / yt-dlp API) لو المستخدم أضافه في الإعدادات.
class CustomApiUrlNotifier extends Notifier<String> {
  @override
  String build() {
    _load();
    return '';
  }

  Future<void> _load() async {
    try {
      final f = await _prefFile('extractor_api.txt');
      if (await f.exists()) {
        state = (await f.readAsString()).trim();
      }
    } catch (_) {}
  }

  Future<void> set(String url) async {
    final clean = url.trim();
    state = clean;
    try {
      await (await _prefFile('extractor_api.txt')).writeAsString(clean);
    } catch (_) {}
  }
}

final customApiUrlProvider =
    NotifierProvider<CustomApiUrlNotifier, String>(CustomApiUrlNotifier.new);
