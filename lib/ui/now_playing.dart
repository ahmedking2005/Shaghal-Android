import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path/path.dart' as p;

import '../models/media_item.dart';
import '../services/native_bridge.dart';
import '../state/providers.dart';
import 'artwork.dart';
import 'glass.dart';

String formatSize(int bytes) {
  const units = ['B', 'KB', 'MB', 'GB'];
  var v = bytes.toDouble();
  var u = 0;
  while (v >= 1024 && u < units.length - 1) {
    v /= 1024;
    u++;
  }
  return '${v.toStringAsFixed(u == 0 ? 0 : 1)} ${units[u]}';
}

String formatDuration(Duration d) {
  String two(int n) => n.toString().padLeft(2, '0');
  final h = d.inHours;
  final m = d.inMinutes.remainder(60);
  final s = d.inSeconds.remainder(60);
  return h > 0 ? '$h:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
}

bool _fullPlayerRouteOpen = false;

/// بيفتح المشغّل الكامل قدام المستخدم. حارس ضد الفتح المكرر: لو المشغّل
/// مفتوح أصلًا (أو لسه بيتفتح) أي استدعاء تاني بيعدّي — مفيش نسختين منه
/// فوق بعض أبدًا، وبيتصفّر الحارس أول ما المشغّل يتقفل.
void openFullPlayer(BuildContext context) {
  if (_fullPlayerRouteOpen) return;
  _fullPlayerRouteOpen = true;
  Navigator.of(context)
      .push(
        MaterialPageRoute<void>(
          builder: (_) => const FullPlayerPage(),
        ),
      )
      .whenComplete(() => _fullPlayerRouteOpen = false);
}

/// صف في ورقة التفاصيل: عنوان خافت بعرض ثابت + قيمة بتتلف لأسطر لو طويلة.
Widget _detailRow(BuildContext context, String label, String value) {
  return Padding(
    padding: const EdgeInsets.symmetric(vertical: 5),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 100,
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: context.fg54,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            value,
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
          ),
        ),
      ],
    ),
  );
}

class MiniPlayer extends ConsumerWidget {
  const MiniPlayer({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final item = ref.watch(currentItemProvider).value;
    final playing = ref.watch(playingProvider).value ?? false;
    final ctrl = ref.watch(playerProvider);
    if (item == null) return const SizedBox.shrink();

    // opaque: المنطقة الشفافة/الـ platform view بتخلّي اللمس يعدّي للقايمة اللي وراها
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => openFullPlayer(context),
      child: Glass(
        interactive: true,
        radius: 34,
        padding: const EdgeInsets.fromLTRB(10, 8, 8, 8),
        child: Row(
          children: [
            Artwork(
              path: item.path,
              size: 46,
              radius: 23,
              isVideo: item.isVideo,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                item.name,
                // سطرين في الشريط المصغّر: الاسم بيبان أكتر من غير ما
                // الشريط يكسر (الأزرار والغلاف بيتمركزوا رأسيًا عادي).
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
            IconButton(
              icon: Icon(
                playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                size: 30,
              ),
              color: context.fg,
              onPressed: ctrl.player.playOrPause,
            ),
            IconButton(
              icon: const Icon(Icons.skip_next_rounded, size: 30),
              color: context.fg,
              onPressed: ctrl.player.next,
            ),
          ],
        ),
      ),
    );
  }
}

class FullPlayerPage extends ConsumerStatefulWidget {
  const FullPlayerPage({super.key});

  @override
  ConsumerState<FullPlayerPage> createState() => _FullPlayerPageState();
}

class _FullPlayerPageState extends ConsumerState<FullPlayerPage> {
  static const _rates = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0];
  int _rateIndex = 2;

  // أوضاع ملاءمة الفيديو: احتواء (الافتراضي) ← ملء الشاشة (قصّ) ← تمدّد.
  // بتمر لـ Video(fit:) في media_kit_video 1.3.1 (متحقق منها في مصدر الحزمة).
  static const _fits = [BoxFit.contain, BoxFit.cover, BoxFit.fill];
  int _fitIndex = 0;

  // وضع ملء الشاشة: الفيديو لوحده على الشاشة كلها من غير أي علامة،
  // والتحكمات مخفية افتراضيًا وبتظهر باللمس وبتختفي لوحدها بعد ٣ ثواني.
  bool _fullscreen = false;
  bool _fsControls = false;
  Timer? _fsHideTimer;

  // اسم وضع الملاءمة بيومض لحظيًا بعد التبديل وبعدين يختفي.
  String? _fitFlash;
  Timer? _fitFlashTimer;

  // إيماءات جانبية في ملء الشاشة بس: سحب رأسي على النصف اليمين = صوت
  // (media_kit setVolume 0..100)، وعلى النصف الشمال = سطوع نافذة النشاط
  // (قناة النيتيف؛ بيرجع لمتابعة النظام عند الخروج). المؤشر الجانبي
  // بيظهر أثناء السحب ويفضل ثانية واحدة بعد رفع الصباع.
  bool _sideIsVolume = true;
  double _sideLevel = 0;
  bool _sideShow = false;
  Timer? _sideHideTimer;
  double? _brightness; // آخر سطوع معروف 0..1 (بيتقرأ عند دخول ملء الشاشة)

  String _fitName(S s) => switch (_fits[_fitIndex]) {
        BoxFit.cover => s.t('ملء الشاشة', 'Fill screen'),
        BoxFit.fill => s.t('تمدّد', 'Stretch'),
        _ => s.t('احتواء', 'Contain'),
      };

  void _cycleFit(S s) {
    setState(() => _fitIndex = (_fitIndex + 1) % _fits.length);
    _fitFlashTimer?.cancel();
    setState(() => _fitFlash = _fitName(s));
    _fitFlashTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _fitFlash = null);
    });
    if (_fullscreen) _pokeFsControls();
  }

  /// ورقة تفاصيل الملف الحالي (من زرار ⓘ في الترويسة): الاسم الكامل
  /// بالامتداد، النوع، الحجم، المدة، الدقة للفيديو، المجلد والمسار
  /// الكامل، وآخر تعديل. أي قيمة مش معروفة لحظة الفتح بتظهر «—»
  /// بدل قيمة غلط.
  void _showDetails(BuildContext context, MediaItem item) {
    final s = ref.read(stringsProvider);
    final ctrl = ref.read(playerProvider);
    final dur = ctrl.player.state.duration;
    final w = ctrl.player.state.width;
    final h = ctrl.player.state.height;
    final hasRes = item.isVideo && w != null && h != null && w > 0 && h > 0;

    String two(int n) => n.toString().padLeft(2, '0');
    final m = item.modified;
    final modified =
        '${two(m.day)}/${two(m.month)}/${m.year} · ${two(m.hour)}:${two(m.minute)}';

    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      barrierColor: Colors.black.withValues(alpha: 0.55),
      builder: (ctx) => Rtl(
        child: GlassSheet(
          radius: 30,
          child: SafeArea(
            top: false,
            child: Material(
              type: MaterialType.transparency,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Center(
                      child: Container(
                        width: 40,
                        height: 4,
                        decoration: BoxDecoration(
                          color: ctx.fg38,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    Text(
                      s.t('تفاصيل الملف', 'File details'),
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 10),
                    _detailRow(
                      ctx,
                      s.t('الاسم', 'Name'),
                      p.basename(item.path),
                    ),
                    _detailRow(
                      ctx,
                      s.t('النوع', 'Type'),
                      '${item.isVideo ? s.t('فيديو', 'Video') : s.t('موسيقى', 'Music')} · ${item.ext}',
                    ),
                    _detailRow(
                      ctx,
                      s.t('الحجم', 'Size'),
                      item.size > 0 ? formatSize(item.size) : '—',
                    ),
                    _detailRow(
                      ctx,
                      s.t('المدة', 'Duration'),
                      dur > Duration.zero ? formatDuration(dur) : '—',
                    ),
                    if (item.isVideo)
                      _detailRow(
                        ctx,
                        s.t('الدقة', 'Resolution'),
                        hasRes ? '$w × $h' : '—',
                      ),
                    _detailRow(
                      ctx,
                      s.t('المجلد', 'Folder'),
                      item.folder.isEmpty
                          ? s.t('المجلد الرئيسي', 'Main folder')
                          : item.folder,
                    ),
                    _detailRow(
                      ctx,
                      s.t('المسار الكامل', 'Full path'),
                      item.path,
                    ),
                    _detailRow(
                      ctx,
                      s.t('آخر تعديل', 'Modified'),
                      modified,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  // اتجاه ملء الشاشة بيتبع شكل الفيديو نفسه: الطولي يفضل عمودي والعرضي
  // يدوّر أفقي، والمستخدم يقدر يقلبه يدويًا بزر التدوير في التحكمات.
  bool _fsPortrait = false;

  Future<void> _applyFsOrientation() {
    return SystemChrome.setPreferredOrientations(
      _fsPortrait
          ? const [DeviceOrientation.portraitUp]
          : const [
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ],
    );
  }

  Future<void> _enterFullscreen() async {
    // القرار من أبعاد الفيديو الحقيقية في حالة المشغّل (media_kit
    // PlayerState.width/height، متحقق منها في مصدر الحزمة)؛ لو لسه مش
    // معروفة وقت الدخول بنقع على اتجاه الجهاز الحالي.
    final ctrl = ref.read(playerProvider);
    final w = ctrl.player.state.width;
    final h = ctrl.player.state.height;
    if (w != null && h != null && w > 0 && h > 0) {
      _fsPortrait = h > w;
    } else {
      _fsPortrait = MediaQuery.of(context).orientation == Orientation.portrait;
    }
    setState(() {
      _fullscreen = true;
      _fsControls = false;
    });
    // اقرأ السطوع الفعّال الحالي عشان إيماءة الشمال تبدأ من المستوى
    // الحقيقي بدل ما تقفز لقيمة مفترضة.
    NativeBridge.instance.getScreenBrightness().then((v) {
      if (v != null) _brightness = v;
    });
    // إخفاء كامل لواجهة النظام (شريط الحالة والتنقّل).
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    await _applyFsOrientation();
  }

  Future<void> _toggleFsOrientation() async {
    setState(() => _fsPortrait = !_fsPortrait);
    await _applyFsOrientation();
    _pokeFsControls();
  }

  Future<void> _exitFullscreen() async {
    _fsHideTimer?.cancel();
    _sideHideTimer?.cancel();
    _sideShow = false;
    // سطوع الإيماءة محلي على نافذة ملء الشاشة: رجّعه لمتابعة النظام.
    NativeBridge.instance.setScreenBrightness(-1);
    if (mounted) {
      setState(() {
        _fullscreen = false;
        _fsControls = false;
      });
    }
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    await SystemChrome.setPreferredOrientations(const []);
  }

  // سحب شريط الوقت في ملء الشاشة: بداية السحب بتوقف مؤقت الإخفاء عشان
  // التحكمات ما تختفيش من تحت صباع المستخدم، ونهاية السحب بترجّعه.
  void _pauseFsHide() {
    _fsHideTimer?.cancel();
    if (_fullscreen && !_fsControls) setState(() => _fsControls = true);
  }

  // إظهار تحكمات ملء الشاشة مؤقتًا؛ أي تفاعل بيجدّد مهلة الإخفاء (٣ ثواني).
  void _pokeFsControls() {
    _fsHideTimer?.cancel();
    if (!_fsControls) setState(() => _fsControls = true);
    _fsHideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _fullscreen) setState(() => _fsControls = false);
    });
  }

  void _toggleFsControls() {
    if (_fsControls) {
      _fsHideTimer?.cancel();
      setState(() => _fsControls = false);
    } else {
      _pokeFsControls();
    }
  }

  // بداية سحب جانبي: النصف اللي بدأ منه السحب بيحدد هو صوت ولا سطوع،
  // والمؤشر بيظهر بالمستوى الحالي الحقيقي. اللمسة من غير سحب بتفضل
  // onTap (تبديل التحكمات) — منافسة الإيماءات في فلاتر بتحسمها لصالح
  // السحب أول ما الحركة تعدّي حد اللمس، فالسحب مش بيبدّل التحكمات.
  void _sideDragStart(DragStartDetails d, PlayerController ctrl) {
    final w = MediaQuery.of(context).size.width;
    _sideIsVolume = d.globalPosition.dx >= w / 2;
    _sideHideTimer?.cancel();
    final level = _sideIsVolume
        ? ctrl.player.state.volume / 100.0
        : (_brightness ?? 0.5);
    setState(() {
      _sideLevel = level.clamp(0.0, 1.0).toDouble();
      _sideShow = true;
    });
  }

  void _sideDragUpdate(DragUpdateDetails d, PlayerController ctrl) {
    if (!_sideShow) return;
    final h = MediaQuery.of(context).size.height;
    if (h <= 0) return;
    // ارتفاع الشاشة كله = المدى كله (0 ← 100%).
    final frac = -d.delta.dy / h;
    if (_sideIsVolume) {
      final v =
          (ctrl.player.state.volume + frac * 100).clamp(0.0, 100.0).toDouble();
      ctrl.player.setVolume(v);
      setState(() => _sideLevel = v / 100.0);
    } else {
      final b = ((_brightness ?? _sideLevel) + frac).clamp(0.0, 1.0).toDouble();
      _brightness = b;
      NativeBridge.instance.setScreenBrightness(b);
      setState(() => _sideLevel = b);
    }
  }

  // رفع الصباع: المؤشر يفضل ثانية وبعدين يختفي لوحده.
  void _sideDragEnd() {
    _sideHideTimer?.cancel();
    _sideHideTimer = Timer(const Duration(seconds: 1), () {
      if (mounted) setState(() => _sideShow = false);
    });
  }

  // سحب أفقي = تقليب في الزمن (ملء الشاشة + المشغّل العادي للفيديو):
  // بنفتكر موضع البداية، والإزاحة الأفقية بتتحول لفرق زمني — عرض
  // الشاشة الكامل = ١٢٠ ثانية تقديم/ترجيع — والمؤشر الزجاجي بيعرض
  // الهدف والفرق أثناء السحب، والتنفيذ الفعلي (seek) مرة واحدة بس
  // عند رفع الصباع، مش أثناء السحب. الاتجاه فيزيائي: يمين = تقديم
  // وشمال = ترجيع مهما كانت لغة الواجهة. فلاتر بيحسم المنافسة بين
  // الأفقي والرأسي من أول حركة تعدّي حد اللمس، فالمائل بيروح لجهة
  // واحدة بس، واللمسة النظيفة بتفضل تبديل تحكمات زي ما هي.
  bool _scrubShow = false;
  Duration _scrubStart = Duration.zero;
  Duration _scrubTarget = Duration.zero;
  Duration _scrubDuration = Duration.zero;
  Timer? _scrubHideTimer;

  void _scrubDragStart(DragStartDetails d, PlayerController ctrl) {
    _scrubHideTimer?.cancel();
    // إيقاف الإخفاء التلقائي لتحكمات ملء الشاشة أثناء التقليب.
    _fsHideTimer?.cancel();
    _scrubStart = ctrl.player.state.position;
    _scrubDuration = ctrl.player.state.duration;
    _scrubTarget = _scrubStart;
    setState(() => _scrubShow = true);
  }

  void _scrubDragUpdate(DragUpdateDetails d) {
    if (!_scrubShow) return;
    final w = MediaQuery.of(context).size.width;
    if (w <= 0) return;
    final delta =
        Duration(milliseconds: (d.delta.dx / w * 120000).round());
    var t = _scrubTarget + delta;
    if (t < Duration.zero) t = Duration.zero;
    if (_scrubDuration > Duration.zero && t > _scrubDuration) {
      t = _scrubDuration;
    }
    setState(() => _scrubTarget = t);
  }

  void _scrubDragEnd(PlayerController ctrl) {
    if (_scrubShow && _scrubTarget != _scrubStart) {
      ctrl.player.seek(_scrubTarget);
    }
    _scrubHideTimer?.cancel();
    _scrubHideTimer = Timer(const Duration(milliseconds: 600), () {
      if (mounted) setState(() => _scrubShow = false);
    });
    // في ملء الشاشة: رجّع مؤقّت الإخفاء التلقائي بعد التقليب.
    if (_fullscreen) _pokeFsControls();
  }

  // ---- صورة داخل صورة (PiP) ----
  // بنبعت للناتيف حالة الأهلية (فيديو شغّال فعليًا من الصفحة دي) +
  // حالة التشغيل ووجود سابق/تالي (بيتبني منها أزرار تحكم نافذة PiP)
  // + أبعاد الفيديو (لنسبة عرض النافذة). بيتبعت بس عند تغيّر فعلي.
  bool _pipEligible = false;
  bool _pipPlaying = false;
  bool _pipHasPrev = false;
  bool _pipHasNext = false;
  int _pipW = -1;
  int _pipH = -1;

  void _syncPip(PlayerController ctrl, bool playing, MediaItem? item) {
    final pl = ctrl.player.state.playlist;
    final eligible = playing && (item?.isVideo ?? false);
    final hasPrev = pl.index > 0;
    final hasNext = pl.index < pl.medias.length - 1;
    final w = ctrl.player.state.width ?? 0;
    final h = ctrl.player.state.height ?? 0;
    if (eligible == _pipEligible &&
        playing == _pipPlaying &&
        hasPrev == _pipHasPrev &&
        hasNext == _pipHasNext &&
        w == _pipW &&
        h == _pipH) {
      return;
    }
    _pipEligible = eligible;
    _pipPlaying = playing;
    _pipHasPrev = hasPrev;
    _pipHasNext = hasNext;
    _pipW = w;
    _pipH = h;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      NativeBridge.instance.setPipState(
        eligible: eligible,
        playing: playing,
        hasPrev: hasPrev,
        hasNext: hasNext,
        width: w,
        height: h,
      );
    });
  }

  @override
  void dispose() {
    _fsHideTimer?.cancel();
    _fitFlashTimer?.cancel();
    _sideHideTimer?.cancel();
    _scrubHideTimer?.cancel();
    // بره صفحة المشغّل مفيش PiP: بنلغي الأهلية عشان الخروج للتطبيق
    // من المكتبة ما يفتحش نافذة عائمة.
    NativeBridge.instance.setPipState(
      eligible: false,
      playing: false,
      hasPrev: false,
      hasNext: false,
    );
    if (_fullscreen) {
      // الصفحة اتقفلت واحنا في ملء الشاشة: رجّع واجهة النظام والاتجاهات
      // وسطوع النافذة لمتابعة النظام.
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      SystemChrome.setPreferredOrientations(const []);
      NativeBridge.instance.setScreenBrightness(-1);
    }
    super.dispose();
  }

  Widget _fitFlashBadge() {
    return Center(
      child: Glass(
        radius: 20,
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
        child: Text(
          _fitFlash!,
          style: TextStyle(
            color: context.fg,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }

  // مؤشر جانبي زجاجي لإيماءات السحب: أيقونة + مسار مستوى بيتملى من
  // تحت + النسبة. مكانه على نفس جهة الإيماءة (صوت يمين، سطوع شمال)،
  // وبيظهر أثناء السحب وثانية بعده بس. مش تفاعلي خالص.
  Widget _sideIndicator() {
    final isVol = _sideIsVolume;
    final icon = isVol
        ? (_sideLevel <= 0
            ? Icons.volume_off_rounded
            : _sideLevel < 0.5
                ? Icons.volume_down_rounded
                : Icons.volume_up_rounded)
        : Icons.brightness_6_rounded;
    final level = _sideLevel.clamp(0.0, 1.0).toDouble();
    return Positioned(
      top: 0,
      bottom: 0,
      left: isVol ? null : 18,
      right: isVol ? 18 : null,
      child: Center(
        child: IgnorePointer(
          child: AnimatedOpacity(
            opacity: _sideShow ? 1.0 : 0.0,
            duration: const Duration(milliseconds: 200),
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: Glass(
                radius: 22,
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(icon, size: 20, color: context.fg),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: 6,
                      height: 110,
                      child: Stack(
                        children: [
                          Positioned.fill(
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: context.fg24,
                                borderRadius: BorderRadius.circular(3),
                              ),
                            ),
                          ),
                          Positioned(
                            left: 0,
                            right: 0,
                            bottom: 0,
                            height: 110 * level,
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: context.fg,
                                borderRadius: BorderRadius.circular(3),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      '${(level * 100).round()}%',
                      style: TextStyle(
                        fontSize: 11,
                        color: context.fg70,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  // مؤشر التقليب الأفقي: حبّة زجاج في نص الشاشة فيها أيقونة اتجاه +
  // «الهدف / المدة» + الفرق بإشارته (مثلًا ‎(+35s)‎). مش تفاعلي،
  // وبيفضل ٦٠٠ms بعد رفع الصباع. الأرقام والاتجاهات LTR دايمًا
  // لأنها فيزيائية (يمين = تقديم) مش معتمدة على لغة الواجهة.
  Widget _scrubIndicator() {
    final delta = _scrubTarget - _scrubStart;
    final secs = delta.inSeconds.abs();
    final sign = delta.isNegative ? '−' : '+';
    final deltaText = secs < 60
        ? '$sign${secs}s'
        : '$sign${formatDuration(Duration(seconds: secs))}';
    return Center(
      child: IgnorePointer(
        child: AnimatedOpacity(
          opacity: _scrubShow ? 1.0 : 0.0,
          duration: const Duration(milliseconds: 150),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: Glass(
              radius: 22,
              padding:
                  const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    delta.isNegative
                        ? Icons.fast_rewind_rounded
                        : Icons.fast_forward_rounded,
                    size: 20,
                    color: context.fg,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '${formatDuration(_scrubTarget)} / ${formatDuration(_scrubDuration)}',
                    style: TextStyle(
                      fontSize: 15,
                      color: context.fg,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '($deltaText)',
                    style: TextStyle(
                      fontSize: 13,
                      color: context.fg70,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  // عرض ملء الشاشة: بنرجع الشجرة دي بدل الصفحة العادية، فالـ Video بتاع
  // الصفحة العادية بيتمسح منها ومفيش غير Video واحد مربوط بالـ controller
  // في أي لحظة — مفيش تعارض على نفس VideoController. الخلفية سودا والفيديو
  // من الحافة للحافة بوضع الملاءمة المختار، والتحكمات فوقه بتظهر وتختفي.
  Widget _fullscreenBody(PlayerController ctrl, bool playing, S s) {
    // السابق/التالي بيظهروا بس لو فيه سابق/تالي فعلًا في قايمة التشغيل
    // الحالية (media_kit PlayerState.playlist: medias + index — متحقق
    // منها في مصدر الحزمة 1.2.6). الـ index هو ترتيب التشغيل الفعلي
    // اللي previous/next بيشتغلوا عليه، فالشرط مطابق لسلوك الزرين نفسه.
    final pl = ctrl.player.state.playlist;
    final hasPrev = pl.index > 0;
    final hasNext = pl.index < pl.medias.length - 1;

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _toggleFsControls,
      // سحب رأسي = إيماءة جانبية (صوت يمين / سطوع شمال). فلاتر بيحسم
      // المنافسة: اللمسة النظيفة onTap، والحركة الرأسية اللي تعدّي حد
      // اللمس سحب — فنهاية السحب مش بتبدّل التحكمات.
      onVerticalDragStart: (d) => _sideDragStart(d, ctrl),
      onVerticalDragUpdate: (d) => _sideDragUpdate(d, ctrl),
      onVerticalDragEnd: (_) => _sideDragEnd(),
      onVerticalDragCancel: _sideDragEnd,
      // سحب أفقي = تقليب في الزمن. الأفقي والرأسي بيتنافسوا في ساحة
      // الإيماءات وأول جهة تعدّي حد اللمس بتكسب، فالسحب المائل مش
      // بيشغّل الاتنين مع بعض.
      onHorizontalDragStart: (d) => _scrubDragStart(d, ctrl),
      onHorizontalDragUpdate: _scrubDragUpdate,
      onHorizontalDragEnd: (_) => _scrubDragEnd(ctrl),
      onHorizontalDragCancel: () => _scrubDragEnd(ctrl),
      child: Stack(
        fit: StackFit.expand,
        children: [
          Video(
            controller: ctrl.video,
            controls: NoVideoControls,
            fit: _fits[_fitIndex],
          ),
          AnimatedOpacity(
            opacity: _fsControls ? 1.0 : 0.0,
            duration: const Duration(milliseconds: 250),
            child: IgnorePointer(
              ignoring: !_fsControls,
              child: Directionality(
                textDirection: TextDirection.ltr,
                child: Stack(
                  children: [
                    // الشريط العلوي: زر الخروج فوق على الطرف (هو طريق
                    // الرجوع وبيفضل فوق في العمودي والأفقي)، وجنبه على
                    // الطرف التاني التدوير اليدوي والملاءمة.
                    Positioned(
                      top: 12,
                      left: 12,
                      right: 12,
                      child: Row(
                        children: [
                          GlassIconButton(
                            icon: Icons.fullscreen_exit_rounded,
                            size: 46,
                            iconSize: 26,
                            onPressed: _exitFullscreen,
                          ),
                          const Spacer(),
                          GlassIconButton(
                            icon: Icons.screen_rotation_rounded,
                            size: 46,
                            iconSize: 24,
                            onPressed: _toggleFsOrientation,
                          ),
                          const SizedBox(width: 10),
                          GlassIconButton(
                            icon: Icons.aspect_ratio_rounded,
                            size: 46,
                            iconSize: 24,
                            onPressed: () => _cycleFit(s),
                          ),
                        ],
                      ),
                    ),
                    // المنتصف: سابق (لو فيه) — تشغيل/إيقاف — تالي (لو فيه).
                    Center(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          if (hasPrev) ...[
                            GlassIconButton(
                              icon: Icons.skip_previous_rounded,
                              size: 54,
                              iconSize: 30,
                              onPressed: () {
                                ctrl.player.previous();
                                _pokeFsControls();
                              },
                            ),
                            const SizedBox(width: 22),
                          ],
                          GlassIconButton(
                            icon: playing
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                            size: 76,
                            iconSize: 42,
                            tint: const Color(0xFF0A84FF),
                            onPressed: () {
                              ctrl.player.playOrPause();
                              _pokeFsControls();
                            },
                          ),
                          if (hasNext) ...[
                            const SizedBox(width: 22),
                            GlassIconButton(
                              icon: Icons.skip_next_rounded,
                              size: 54,
                              iconSize: 30,
                              onPressed: () {
                                ctrl.player.next();
                                _pokeFsControls();
                              },
                            ),
                          ],
                        ],
                      ),
                    ),
                    // شريط الوقت تحت: نفس كبسولة الزجاج ونفس _SeekBody
                    // بتاعة المشغّل العادي، فالتقديم والترجيع بيشتغلوا
                    // من غير ما نخرج من ملء الشاشة. بداية السحب بتوقف
                    // مؤقت الإخفاء ونهايته بترجّعه.
                    Positioned(
                      left: 16,
                      right: 16,
                      bottom: 16,
                      // ماصّ سحب رأسي فاضي حوالين الكبسولة: أي سحب رأسي
                      // يبدأ فوق شريط الوقت نفسه ما يتحولش لإيماءة
                      // صوت/سطوع (سحب الشريط نفسه أفقي وبيعدّي عادي).
                      child: GestureDetector(
                        onVerticalDragStart: (_) {},
                        onVerticalDragUpdate: (_) {},
                        onVerticalDragEnd: (_) {},
                        child: Glass(
                          radius: 28,
                          padding: const EdgeInsets.fromLTRB(12, 6, 12, 12),
                          child: _SeekBody(
                            onSeekStart: _pauseFsHide,
                            onSeekEnd: _pokeFsControls,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (_fitFlash != null) _fitFlashBadge(),
          _sideIndicator(),
          _scrubIndicator(),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = ref.watch(playerProvider);
    final item = ref.watch(currentItemProvider).value;
    final playing = ref.watch(playingProvider).value ?? false;
    final shuffle = ref.watch(shuffleProvider).value ?? false;
    final s = ref.watch(stringsProvider);
    final isFav = item != null &&
        ref.watch(favoritesProvider.select((f) => f.contains(favKey(item))));

    // بنزامن حالة PiP مع الناتيف كل ما حالة التشغيل/العنصر تتغيّر.
    _syncPip(ctrl, playing, item);

    // وضع PiP: سطح الفيديو بس من الحافة للحافة — أندرويد نفسه بيرسم
    // أزرار التحكم (RemoteActions) لما المستخدم يلمس النافذة، وملهاش
    // سلايدر تقدم بتصميم النظام نفسه.
    if (ref.watch(pipModeProvider) && (item?.isVideo ?? false)) {
      return Rtl(
        child: Scaffold(
          backgroundColor: Colors.black,
          body: Video(
            controller: ctrl.video,
            controls: NoVideoControls,
            fit: _fits[_fitIndex],
          ),
        ),
      );
    }

    // ملء الشاشة: الفيديو لوحده على الشاشة كلها، وزر الرجوع بيخرج منه
    // بدل ما يقفل صفحة المشغّل.
    if (_fullscreen) {
      if (item?.isVideo ?? false) {
        return Rtl(
          child: PopScope(
            canPop: false,
            onPopInvokedWithResult: (didPop, _) => _exitFullscreen(),
            child: Scaffold(
              backgroundColor: Colors.black,
              body: _fullscreenBody(ctrl, playing, s),
            ),
          ),
        );
      }
      // العنصر الحالي مبقاش فيديو (أغنية تالية مثلًا): اخرج من ملء الشاشة.
      WidgetsBinding.instance.addPostFrameCallback((_) => _exitFullscreen());
    }

    return Rtl(child: Scaffold(
      body: GlassBackground(
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                // الرجوع دايماً على الشمال (زي iOS وسحب الحافة)، والأزرار
                // في صف لوحده والعنوان في صف تحته عشان ياخد مساحته كاملة
                // ويتلف لحد ٣ أسطر من غير ما يضغط على الأزرار.
                Row(
                  textDirection: TextDirection.ltr,
                  children: [
                    GlassIconButton(
                      icon: Icons.chevron_left_rounded,
                      size: 46,
                      iconSize: 30,
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                    const SizedBox(width: 10),
                    if (item != null) ...[
                      GlassIconButton(
                        icon: isFav
                            ? Icons.favorite_rounded
                            : Icons.favorite_border_rounded,
                        size: 46,
                        tint: isFav ? const Color(0xFFFF2D55) : null,
                        onPressed: () =>
                            ref.read(favoritesProvider.notifier).toggle(item),
                      ),
                      const SizedBox(width: 12),
                    ],
                    if (item?.isVideo ?? false) ...[
                      GlassIconButton(
                        icon: Icons.aspect_ratio_rounded,
                        size: 46,
                        iconSize: 24,
                        onPressed: () => _cycleFit(s),
                      ),
                      const SizedBox(width: 10),
                      GlassIconButton(
                        icon: Icons.fullscreen_rounded,
                        size: 46,
                        iconSize: 26,
                        onPressed: _enterFullscreen,
                      ),
                      const SizedBox(width: 12),
                    ],
                    const Spacer(),
                    if (item != null)
                      GlassIconButton(
                        icon: Icons.info_outline_rounded,
                        size: 46,
                        iconSize: 24,
                        onPressed: () => _showDetails(context, item),
                      ),
                  ],
                ),
                if (item != null) ...[
                  const SizedBox(height: 12),
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: Text(
                      item.name,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 16),
                Expanded(
                  child: (item?.isVideo ?? false)
                      // سحب أفقي على الفيديو = تقليب في الزمن، زي ملء
                      // الشاشة بالظبط. مفيش إيماءات رأسية هنا أصلًا
                      // فمفيش أي تعارض، ومفيش معالج لمس فاللمسات زي
                      // ما هي.
                      ? GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onHorizontalDragStart: (d) =>
                              _scrubDragStart(d, ctrl),
                          onHorizontalDragUpdate: _scrubDragUpdate,
                          onHorizontalDragEnd: (_) => _scrubDragEnd(ctrl),
                          onHorizontalDragCancel: () => _scrubDragEnd(ctrl),
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(24),
                                child: Video(
                                  controller: ctrl.video,
                                  controls: NoVideoControls,
                                  fit: _fits[_fitIndex],
                                ),
                              ),
                              if (_fitFlash != null) _fitFlashBadge(),
                              _scrubIndicator(),
                            ],
                          ),
                        )
                      : (item == null
                          ? const SizedBox.shrink()
                          : Center(
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(
                                  maxWidth: 340,
                                  maxHeight: 340,
                                ),
                                child: AspectRatio(
                                  aspectRatio: 1,
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      borderRadius: BorderRadius.circular(36),
                                      boxShadow: const [
                                        BoxShadow(
                                          color: Colors.black54,
                                          blurRadius: 40,
                                          offset: Offset(0, 20),
                                        ),
                                      ],
                                    ),
                                    child: LayoutBuilder(
                                      builder: (context, bc) => Artwork(
                                        path: item.path,
                                        size: bc.maxWidth,
                                        radius: 36,
                                        iconSize: bc.maxWidth * 0.35,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            )),
                ),
                const SizedBox(height: 16),
                // الشريط والأزرار دايماً LTR: السابق شمال والتالي يمين، والتقدّم من الشمال لليمين.
                Directionality(
                  textDirection: TextDirection.ltr,
                  child: Column(
                    children: [
                      const Glass(
                        radius: 28,
                        padding: EdgeInsets.fromLTRB(12, 6, 12, 12),
                        child: _SeekBody(),
                      ),
                      const SizedBox(height: 18),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          GlassIconButton(
                            icon: Icons.skip_previous_rounded,
                            size: 54,
                            iconSize: 30,
                            onPressed: ctrl.player.previous,
                          ),
                          GlassIconButton(
                            icon: Icons.replay_10_rounded,
                            size: 54,
                            iconSize: 28,
                            onPressed: () => ctrl.player.seek(
                              ctrl.player.state.position -
                                  const Duration(seconds: 10),
                            ),
                          ),
                          GlassIconButton(
                            icon: playing
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                            size: 76,
                            iconSize: 42,
                            tint: const Color(0xFF0A84FF),
                            onPressed: ctrl.player.playOrPause,
                          ),
                          GlassIconButton(
                            icon: Icons.forward_10_rounded,
                            size: 54,
                            iconSize: 28,
                            onPressed: () => ctrl.player.seek(
                              ctrl.player.state.position +
                                  const Duration(seconds: 10),
                            ),
                          ),
                          GlassIconButton(
                            icon: Icons.skip_next_rounded,
                            size: 54,
                            iconSize: 30,
                            onPressed: ctrl.player.next,
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          GlassIconButton(
                            icon: Icons.shuffle_rounded,
                            size: 46,
                            iconSize: 22,
                            tint: shuffle ? const Color(0xFF0A84FF) : null,
                            onPressed: () => ctrl.player.setShuffle(!shuffle),
                          ),
                          const SizedBox(width: 14),
                          GestureDetector(
                            onTap: () {
                              setState(() =>
                                  _rateIndex = (_rateIndex + 1) % _rates.length);
                              ctrl.player.setRate(_rates[_rateIndex]);
                            },
                            child: Glass(
                              interactive: true,
                              radius: 20,
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 18, vertical: 10),
                              child: Text(
                                '${s.t('السرعة', 'Speed')} ${_rates[_rateIndex]}x',
                                style: TextStyle(
                                  color: context.fg,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ));
  }
}


/// الشريط والأوقات لوحدهم عشان تحديث الموضع (كل أجزاء من الثانية) ما يعيدش بناء
/// باقي الصفحة والزجاج النيتيف، وده كان من أسباب الرعشة.
class _SeekBody extends ConsumerStatefulWidget {
  const _SeekBody({this.onSeekStart, this.onSeekEnd});

  /// بداية/نهاية سحب الشريط: في ملء الشاشة بيتحكموا في مؤقت إخفاء
  /// التحكمات (بداية السحب بتوقفه ونهايته بترجّعه)؛ في المشغّل
  /// العادي بيبقوا null فالسلوك ما بيتغيرش.
  final VoidCallback? onSeekStart;
  final VoidCallback? onSeekEnd;

  @override
  ConsumerState<_SeekBody> createState() => _SeekBodyState();
}

class _SeekBodyState extends ConsumerState<_SeekBody> {
  double? _drag;

  @override
  Widget build(BuildContext context) {
    final ctrl = ref.watch(playerProvider);
    final pos = ref.watch(positionProvider).value ?? Duration.zero;
    final dur = ref.watch(durationProvider).value ?? Duration.zero;

    final max = dur.inMilliseconds > 0 ? dur.inMilliseconds.toDouble() : 1.0;
    final value =
        (_drag ?? pos.inMilliseconds.toDouble()).clamp(0.0, max).toDouble();
    final shown = Duration(milliseconds: value.round());

    return Column(
      children: [
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 4,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
            overlayShape: SliderComponentShape.noOverlay,
            activeTrackColor: context.fg,
            inactiveTrackColor: context.fg24,
            thumbColor: context.fg,
          ),
          child: Slider(
            value: value,
            min: 0,
            max: max,
            onChangeStart: (_) => widget.onSeekStart?.call(),
            onChanged: (v) => setState(() => _drag = v),
            onChangeEnd: (v) {
              ctrl.player.seek(Duration(milliseconds: v.round()));
              setState(() => _drag = null);
              widget.onSeekEnd?.call();
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(formatDuration(shown),
                  style: TextStyle(fontSize: 12, color: context.fg70)),
              Text(formatDuration(dur),
                  style: TextStyle(fontSize: 12, color: context.fg70)),
            ],
          ),
        ),
      ],
    );
  }
}
