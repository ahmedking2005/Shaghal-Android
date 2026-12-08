package com.ahmed.shaghal

import android.Manifest
import android.app.PendingIntent
import android.app.PictureInPictureParams
import android.app.RemoteAction
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.drawable.Icon
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.storage.StorageManager
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings
import android.util.Rational
import android.view.WindowManager
import androidx.annotation.RequiresApi
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.util.Locale

/**
 * Android port of the iOS Share Extension bridge.
 *
 * iOS: ShareExtension collects shared links into an App Group queue and
 * ShaghalBridge.swift pushes them to Dart over the
 * `com.yalkhodary.shaghal/native` channel (`onSharedUrls` /
 * `consumePendingSharedUrls`).
 *
 * Android: other apps share links via ACTION_SEND / ACTION_SEND_MULTIPLE
 * with text/plain. This activity buffers those URLs and exposes them over
 * the exact same channel and method names, so the Dart side
 * (NativeBridge) works unchanged.
 *
 * The same channel also serves the auto-discovery library:
 * `hasMediaPermission` / `requestMediaPermission` / `queryDeviceMedia`
 * read the device's own music and videos from MediaStore so the library
 * can group them by their real folders on the device.
 *
 * And the fullscreen player's side gestures:
 * `getScreenBrightness` / `setScreenBrightness` read and set this
 * activity window's own brightness (never the system setting).
 *
 * And the "Open with" flow: ACTION_VIEW intents for video/audio files
 * (the manifest filter is added by patch_manifest.py) are resolved to a
 * real file path media_kit can play — content:// URIs are copied into
 * the app cache with their original display name — and delivered over
 * the same channel (`onOpenFile` push when running, or buffered for
 * `consumePendingOpenFile` on cold start; failures via `onOpenFileError`
 * / `consumePendingOpenError`).
 */
class MainActivity : AudioServiceActivity() {

    private var channel: MethodChannel? = null
    private val pendingSharedUrls = mutableListOf<String>()
    private var pendingPermissionResult: MethodChannel.Result? = null
    private var pendingOpenFile: String? = null
    private var pendingOpenError = false
    private var lastOpenUri: String? = null

    // ---- حالة صورة داخل صورة (PiP) ----
    // دارت بيحدّثها من صفحة المشغّل الكاملة: مؤهّل ولا لأ (فيديو شغّال
    // فعليًا، مش متوقّف ومش صوت بس) + أبعاد الفيديو لنسبة عرض النافذة.
    @Volatile private var pipEligible = false
    @Volatile private var pipWidth = 0
    @Volatile private var pipHeight = 0
    @Volatile private var pipPlaying = false
    @Volatile private var pipHasPrev = false
    @Volatile private var pipHasNext = false

    /** أزرار نافذة PiP بتيجي بثّات من النظام؛ بنمرّر الأمر لدارت. */
    private val pipActionReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            val cmd = intent?.getStringExtra(EXTRA_PIP_CMD) ?: return
            channel?.invokeMethod("pipAction", cmd)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        channel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.yalkhodary.shaghal/native"
        )
        channel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "consumePendingSharedUrls" -> {
                    val urls = pendingSharedUrls.toList()
                    pendingSharedUrls.clear()
                    result.success(urls)
                }
                "hasMediaPermission" -> result.success(hasMediaPermission())
                "requestMediaPermission" -> requestMediaPermission(result)
                "queryDeviceMedia" -> queryDeviceMedia(result)
                "getScreenBrightness" -> result.success(currentScreenBrightness())
                "setScreenBrightness" -> {
                    setScreenBrightness((call.arguments as? Number)?.toDouble())
                    result.success(null)
                }
                "consumePendingOpenFile" -> {
                    val path = pendingOpenFile
                    pendingOpenFile = null
                    result.success(path)
                }
                "consumePendingOpenError" -> {
                    val err = pendingOpenError
                    pendingOpenError = false
                    result.success(err)
                }
                "setPipState" -> {
                    // أهلية PiP من صفحة المشغّل: {eligible, playing,
                    // hasPrev, hasNext, width, height}. لو إحنا جوه PiP
                    // أصلًا بنعيد بناء الباراميترز فورًا عشان أيقونة
                    // التشغيل/الإيقاف وأزرار السابق/التالي تتحدّث.
                    val args = call.arguments as? Map<*, *>
                    pipEligible = args?.get("eligible") as? Boolean ?: false
                    pipPlaying = args?.get("playing") as? Boolean ?: false
                    pipHasPrev = args?.get("hasPrev") as? Boolean ?: false
                    pipHasNext = args?.get("hasNext") as? Boolean ?: false
                    pipWidth = (args?.get("width") as? Number)?.toInt() ?: 0
                    pipHeight = (args?.get("height") as? Number)?.toInt() ?: 0
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                        isInPictureInPictureMode
                    ) {
                        try {
                            setPictureInPictureParams(buildPipParams())
                        } catch (e: Exception) {
                            // تجاهل: الأزرار بتتحدّث مع الدخول الجاي.
                        }
                    }
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        // Intent that launched the app (cold start share / open-with).
        handleShareIntent(intent, pushNow = false)
        handleOpenIntent(intent, pushNow = false)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // مستقبِل أوامر أزرار PiP (بثّات PendingIntent بتاعتنا إحنا).
        val pipFilter = IntentFilter().apply {
            addAction(ACTION_PIP_PREVIOUS)
            addAction(ACTION_PIP_TOGGLE)
            addAction(ACTION_PIP_NEXT)
            addAction(ACTION_PIP_FF)
            addAction(ACTION_PIP_REW)
        }
        ContextCompat.registerReceiver(
            this, pipActionReceiver, pipFilter, ContextCompat.RECEIVER_NOT_EXPORTED
        )
        // Make sure a cold-start share intent is buffered even if the
        // engine was configured before onCreate finished.
        handleShareIntent(intent, pushNow = false)
        handleOpenIntent(intent, pushNow = false)
    }

    override fun onDestroy() {
        try {
            unregisterReceiver(pipActionReceiver)
        } catch (e: Exception) {
            // متسجّلش أصلًا — تجاهل.
        }
        super.onDestroy()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleShareIntent(intent, pushNow = true)
        handleOpenIntent(intent, pushNow = true)
    }

    /**
     * المستخدم ساب التطبيق (زر الهوم / إيماءة لفوق) وفيه فيديو شغّال:
     * بندخل PiP بدل ما التطبيق يختفي. الشروط: أهلية محدّثة من دارت
     * (فيديو + تشغيل فعلي) وAPI 26+ (PiP مش موجود قبل كده؛ minSdk 24).
     */
    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        if (!pipEligible) return
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        try {
            enterPictureInPictureMode(buildPipParams())
        } catch (e: Exception) {
            // بعض واجهات الشركات بترفض الدخول أحيانًا — بنكمّل من غير PiP.
        }
    }

    override fun onPictureInPictureModeChanged(
        isInPictureInPictureMode: Boolean,
        newConfig: Configuration
    ) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        // دارت بيخفي كل عناصر التحكم في وضع PiP ويرجّعها عند الخروج.
        channel?.invokeMethod("pipChanged", isInPictureInPictureMode)
    }

    @RequiresApi(Build.VERSION_CODES.O)
    private fun buildPipParams(): PictureInPictureParams {
        return PictureInPictureParams.Builder()
            .setAspectRatio(pipAspectRatio())
            .setActions(pipActions())
            .build()
    }

    /**
     * أزرار تحكم نافذة PiP (RemoteActions) — بتظهر لما المستخدم يلمس
     * النافذة. الترتيب = أولوية العرض: أندرويد بيقتطع لحد أقصى عدد
     * أزرار الجهاز بيسمح بيه (غالبًا 3)، فالأهم الأول: السابق،
     * تشغيل/إيقاف (أيقونة بتعكس الحالة)، التالي، تقديم +10ث، ترجيع
     * −10ث. مفيش سلايدر تقدّم: سطح PiP مش تفاعلي باللمس بتصميم
     * أندرويد نفسه (حتى يوتيوب معندهوش).
     */
    @RequiresApi(Build.VERSION_CODES.O)
    private fun pipActions(): List<RemoteAction> {
        val actions = mutableListOf<RemoteAction>()
        if (pipHasPrev) {
            actions.add(
                pipAction(
                    ACTION_PIP_PREVIOUS, REQ_PIP_PREVIOUS,
                    android.R.drawable.ic_media_previous, "Previous", "previous"
                )
            )
        }
        if (pipPlaying) {
            actions.add(
                pipAction(
                    ACTION_PIP_TOGGLE, REQ_PIP_TOGGLE,
                    android.R.drawable.ic_media_pause, "Pause", "toggle"
                )
            )
        } else {
            actions.add(
                pipAction(
                    ACTION_PIP_TOGGLE, REQ_PIP_TOGGLE,
                    android.R.drawable.ic_media_play, "Play", "toggle"
                )
            )
        }
        if (pipHasNext) {
            actions.add(
                pipAction(
                    ACTION_PIP_NEXT, REQ_PIP_NEXT,
                    android.R.drawable.ic_media_next, "Next", "next"
                )
            )
        }
        actions.add(
            pipAction(
                ACTION_PIP_FF, REQ_PIP_FF,
                android.R.drawable.ic_media_ff, "Forward 10 seconds", "seekForward"
            )
        )
        actions.add(
            pipAction(
                ACTION_PIP_REW, REQ_PIP_REW,
                android.R.drawable.ic_media_rew, "Back 10 seconds", "seekBack"
            )
        )
        return actions
    }

    @RequiresApi(Build.VERSION_CODES.O)
    private fun pipAction(
        action: String,
        requestCode: Int,
        iconRes: Int,
        title: String,
        cmd: String
    ): RemoteAction {
        val intent = Intent(action)
            .setPackage(packageName)
            .putExtra(EXTRA_PIP_CMD, cmd)
        val pending = PendingIntent.getBroadcast(
            this, requestCode, intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        return RemoteAction(
            Icon.createWithResource(this, iconRes), title, title, pending
        )
    }

    private companion object {
        const val EXTRA_PIP_CMD = "pip_cmd"
        const val ACTION_PIP_PREVIOUS = "com.ahmed.shaghal.PIP_PREVIOUS"
        const val ACTION_PIP_TOGGLE = "com.ahmed.shaghal.PIP_TOGGLE"
        const val ACTION_PIP_NEXT = "com.ahmed.shaghal.PIP_NEXT"
        const val ACTION_PIP_FF = "com.ahmed.shaghal.PIP_FF"
        const val ACTION_PIP_REW = "com.ahmed.shaghal.PIP_REW"
        const val REQ_PIP_PREVIOUS = 101
        const val REQ_PIP_TOGGLE = 102
        const val REQ_PIP_NEXT = 103
        const val REQ_PIP_FF = 104
        const val REQ_PIP_REW = 105

        // ثوابت كانت في companion object تاني منفصل (دمج — أندرويد/Kotlin
        // بيسمح بـ companion object واحد بس في الكلاس).
        private val URL_REGEX = Regex("""https?://[^\s<>"']+""")
        private const val REQ_MEDIA_PERMS = 9911
    }

    /**
     * نسبة العرض من أبعاد الفيديو الحقيقية، مقيّدة لنطاق أندرويد
     * المسموح (تقريبًا من 1:2.39 لحد 2.39:1). من غير أبعاد معروفة
     * بنرجع للافتراضي 16:9.
     */
    private fun pipAspectRatio(): Rational {
        var w = pipWidth
        var h = pipHeight
        if (w <= 0 || h <= 0) {
            w = 16
            h = 9
        }
        val ratio = (w.toDouble() / h.toDouble()).coerceIn(0.41841, 2.39000)
        return Rational((ratio * 1000).toInt().coerceAtLeast(1), 1000)
    }

    private fun handleShareIntent(intent: Intent?, pushNow: Boolean) {
        val urls = extractUrls(intent)
        if (urls.isEmpty()) return
        synchronized(pendingSharedUrls) {
            for (u in urls) {
                if (!pendingSharedUrls.contains(u)) pendingSharedUrls.add(u)
            }
        }
        if (pushNow) {
            channel?.invokeMethod("onSharedUrls", urls)
            // Dart consumed them via the push; drop the buffered copies so
            // a later consumePendingSharedUrls does not deliver duplicates.
            synchronized(pendingSharedUrls) { pendingSharedUrls.removeAll(urls.toSet()) }
        }
    }

    private fun extractUrls(intent: Intent?): List<String> {
        if (intent == null) return emptyList()
        val out = mutableListOf<String>()
        fun addText(text: String?) {
            if (text.isNullOrBlank()) return
            // A share payload may contain prose around the link; pull out
            // every http(s) URL, falling back to the raw trimmed text.
            val matches = URL_REGEX.findAll(text).map { it.value }.toList()
            if (matches.isNotEmpty()) out.addAll(matches) else out.add(text.trim())
        }
        when (intent.action) {
            Intent.ACTION_SEND -> addText(intent.getStringExtra(Intent.EXTRA_TEXT))
            Intent.ACTION_SEND_MULTIPLE -> {
                val list = intent.getStringArrayListExtra(Intent.EXTRA_TEXT)
                list?.forEach { addText(it) }
            }
        }
        return out.distinct()
    }

    // ───────────────────── «افتح بـ»: تشغيل ملف من تطبيق تاني ─────────────────────

    /**
     * بيعالج ACTION_VIEW: الملف اللي المستخدم اختار يفتحه بشغّل من
     * قايمة «افتح بـ». الحل بيحصل على خيط خلفي لأن نسخ content:// ممكن
     * يبقى كبير. البداية الباردة بتتخزّن لـ consumePendingOpenFile،
     * والتطبيق الشغّال بياخدها فورًا بـ onOpenFile.
     *
     * إلغاء التكرار: البداية الباردة بتوصلنا مرتين (configureFlutterEngine
     * وonCreate) بنفس الـ URI فبنتجاهل التانية؛ أما onNewIntent فهي فعل
     * مستخدم جديد وبتتعالج دايمًا حتى لو نفس الملف.
     */
    private fun handleOpenIntent(intent: Intent?, pushNow: Boolean) {
        if (intent?.action != Intent.ACTION_VIEW) return
        val uri = intent.data ?: return
        val key = uri.toString()
        if (!pushNow && key == lastOpenUri) return
        lastOpenUri = key
        val mimeHint = intent.type
        Thread {
            val resolved = try {
                resolveOpenUri(uri, mimeHint)
            } catch (e: Exception) {
                null
            }
            Handler(Looper.getMainLooper()).post {
                if (resolved != null) {
                    if (pushNow && channel != null) {
                        channel?.invokeMethod("onOpenFile", resolved)
                    } else {
                        pendingOpenFile = resolved
                    }
                } else {
                    if (pushNow && channel != null) {
                        channel?.invokeMethod("onOpenFileError", null)
                    } else {
                        pendingOpenError = true
                    }
                }
            }
        }.start()
    }

    /** بيحوّل أي URI جاي من «افتح بـ» لمسار يقدر media_kit يشغّله. */
    private fun resolveOpenUri(uri: Uri, mimeHint: String?): String? {
        return when (uri.scheme) {
            "file" -> uri.path?.takeIf { File(it).exists() }
            // روابط مباشرة: media_kit بيشغّلها كما هي.
            "http", "https" -> uri.toString()
            "content" -> resolveContentUri(uri, mimeHint)
            else -> null
        }
    }

    private fun resolveContentUri(uri: Uri, mimeHint: String?): String? {
        // مسار سريع: بعض المزوّدين (MediaStore) بيدّونا مسار الملف
        // الحقيقي مباشرة فمش محتاجين نسخ.
        try {
            contentResolver.query(
                uri,
                arrayOf(MediaStore.MediaColumns.DATA),
                null,
                null,
                null
            )?.use { c ->
                if (c.moveToFirst()) {
                    val idx = c.getColumnIndex(MediaStore.MediaColumns.DATA)
                    val path = if (idx >= 0) c.getString(idx) else null
                    if (!path.isNullOrEmpty() && File(path).exists()) return path
                }
            }
        } catch (e: Exception) {
            // مزوّد مش بيدعم العمود ده؛ بنكمّل لمسار النسخ المضمون.
        }
        // المسار المضمون: نسخ المحتوى لملف في كاش التطبيق بنفس الاسم
        // والامتداد الأصليين (المنحة اللي جاية مع الـ URI بتكفي للقراءة).
        val name = sanitizeFileName(
            queryDisplayName(uri) ?: fallbackOpenName(uri, mimeHint)
        )
        val dir = File(cacheDir, "opened").apply { mkdirs() }
        val out = File(dir, name)
        val input = contentResolver.openInputStream(uri) ?: return null
        input.use { ins ->
            FileOutputStream(out).use { fos -> ins.copyTo(fos) }
        }
        return if (out.length() > 0) out.absolutePath else null
    }

    private fun queryDisplayName(uri: Uri): String? {
        return try {
            contentResolver.query(uri, null, null, null, null)?.use { c ->
                val idx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (idx >= 0 && c.moveToFirst()) {
                    c.getString(idx)?.takeIf { it.isNotBlank() }
                } else {
                    null
                }
            }
        } catch (e: Exception) {
            null
        }
    }

    private fun fallbackOpenName(uri: Uri, mimeHint: String?): String {
        val seg = uri.lastPathSegment?.substringAfterLast('/')
        if (!seg.isNullOrBlank() && seg.contains('.')) return seg
        val mime = mimeHint ?: try {
            contentResolver.getType(uri)
        } catch (e: Exception) {
            null
        }
        val rawExt = when {
            mime == null -> ""
            mime.startsWith("video/") -> mime.removePrefix("video/")
            mime.startsWith("audio/") -> mime.removePrefix("audio/")
            else -> ""
        }
        val ext = rawExt.replace(Regex("[^A-Za-z0-9]"), "")
        return "opened_${System.currentTimeMillis()}." +
            if (ext.isEmpty()) "media" else ext
    }

    private fun sanitizeFileName(name: String): String =
        name.replace(Regex("[/\\\\]"), "_").ifBlank { "opened_file" }

    // ───────────────────── إذن الوسائط وفحص الجهاز ─────────────────────

    private fun mediaPermissions(): Array<String> =
        if (Build.VERSION.SDK_INT >= 33) {
            arrayOf(
                Manifest.permission.READ_MEDIA_AUDIO,
                Manifest.permission.READ_MEDIA_VIDEO
            )
        } else {
            arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE)
        }

    private fun hasMediaPermission(): Boolean =
        mediaPermissions().all {
            ContextCompat.checkSelfPermission(this, it) == PackageManager.PERMISSION_GRANTED
        }

    private fun requestMediaPermission(result: MethodChannel.Result) {
        if (hasMediaPermission()) {
            result.success(true)
            return
        }
        if (pendingPermissionResult != null) {
            // طلب معلّق بالفعل؛ ما نكدّسش طلبات فوق بعض.
            result.success(false)
            return
        }
        pendingPermissionResult = result
        ActivityCompat.requestPermissions(this, mediaPermissions(), REQ_MEDIA_PERMS)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != REQ_MEDIA_PERMS) return
        val pending = pendingPermissionResult ?: return
        pendingPermissionResult = null
        pending.success(hasMediaPermission())
    }

    /**
     * بيرجّع كل ملفات الصوت والفيديو على الجهاز من MediaStore، كل ملف مع
     * فولدره الحقيقي (مسار نسبي من جذر وحدة التخزين). ملفات جذر التخزين
     * نفسها بتتجمّع تحت اسم الوحدة (مثلاً «التخزين الداخلي»)، وملفات أي
     * كارت SD بتتجمّع تحت اسم الكارت كأول مستوى.
     */
    private fun queryDeviceMedia(result: MethodChannel.Result) {
        if (!hasMediaPermission()) {
            result.success(emptyList<Any>())
            return
        }
        Thread {
            val out = mutableListOf<Map<String, Any?>>()
            try {
                out.addAll(queryCollection(video = false))
                out.addAll(queryCollection(video = true))
            } catch (e: Exception) {
                // نرجّع اللي لقيناه بدل ما نوقع المكتبة كلها.
            }
            Handler(Looper.getMainLooper()).post { result.success(out) }
        }.start()
    }

    private fun queryCollection(video: Boolean): List<Map<String, Any?>> {
        val uri = if (Build.VERSION.SDK_INT >= 29) {
            if (video) {
                MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL)
            } else {
                MediaStore.Audio.Media.getContentUri(MediaStore.VOLUME_EXTERNAL)
            }
        } else {
            if (video) MediaStore.Video.Media.EXTERNAL_CONTENT_URI
            else MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
        }
        val projection = mutableListOf(
            MediaStore.MediaColumns.DATA,
            MediaStore.MediaColumns.SIZE,
            MediaStore.MediaColumns.DATE_MODIFIED
        )
        var selection: String? = null
        if (Build.VERSION.SDK_INT >= 29) {
            projection.add(MediaStore.MediaColumns.RELATIVE_PATH)
            projection.add(MediaStore.MediaColumns.VOLUME_NAME)
            selection = "${MediaStore.MediaColumns.IS_PENDING} = 0"
        }
        val labelCache = HashMap<String, String>()
        val rows = mutableListOf<Map<String, Any?>>()
        contentResolver.query(uri, projection.toTypedArray(), selection, null, null)
            ?.use { c ->
                val iData = c.getColumnIndexOrThrow(MediaStore.MediaColumns.DATA)
                val iSize = c.getColumnIndexOrThrow(MediaStore.MediaColumns.SIZE)
                val iMod = c.getColumnIndexOrThrow(MediaStore.MediaColumns.DATE_MODIFIED)
                val iRel = if (Build.VERSION.SDK_INT >= 29) {
                    c.getColumnIndexOrThrow(MediaStore.MediaColumns.RELATIVE_PATH)
                } else {
                    -1
                }
                val iVol = if (Build.VERSION.SDK_INT >= 29) {
                    c.getColumnIndexOrThrow(MediaStore.MediaColumns.VOLUME_NAME)
                } else {
                    -1
                }
                while (c.moveToNext()) {
                    val path = c.getString(iData)
                    if (path.isNullOrEmpty()) continue
                    val rel = if (iRel >= 0) c.getString(iRel) else null
                    val vol = if (iVol >= 0) c.getString(iVol) else null
                    rows.add(
                        mapOf(
                            "path" to path,
                            "folder" to deviceFolder(path, rel, vol, labelCache),
                            "size" to c.getLong(iSize),
                            "modifiedMs" to c.getLong(iMod) * 1000L,
                            "isVideo" to video
                        )
                    )
                }
            }
        return rows
    }

    /** اسم وحدة التخزين كما يعرضه النظام (مخزّن مؤقتًا لكل استعلام). */
    private fun volumeLabel(
        isPrimary: Boolean,
        volumeName: String?,
        path: String,
        cache: HashMap<String, String>
    ): String {
        val key = if (isPrimary) "primary" else (volumeName ?: path)
        cache[key]?.let { return it }
        var label: String? = null
        try {
            val sm = getSystemService(StorageManager::class.java)
            if (sm != null) {
                if (isPrimary) {
                    label = sm.primaryStorageVolume.getDescription(this)
                } else {
                    val vol = sm.storageVolumes.firstOrNull {
                        it.uuid != null && it.uuid == volumeName
                    } ?: sm.storageVolumes.firstOrNull { v ->
                        val dir = if (Build.VERSION.SDK_INT >= 30) {
                            v.directory?.absolutePath
                        } else {
                            null
                        }
                        dir != null && (path == dir || path.startsWith("$dir/"))
                    }
                    label = vol?.getDescription(this)
                }
            }
        } catch (e: Exception) {
            label = null
        }
        val resolved: String = label?.takeIf { it.isNotBlank() } ?: when {
            isPrimary -> "Internal storage"
            Locale.getDefault().language == "ar" -> "بطاقة SD"
            else -> "SD card"
        }
        cache[key] = resolved
        return resolved
    }

    /**
     * بيحوّل (مسار كامل + RELATIVE_PATH + VOLUME_NAME) لاسم فولدر نسبي
     * يصلح للتنقّل مستوى بمستوى في الواجهة:
     * - التخزين الداخلي: الفولدر النسبي كما هو («Music/Rock»)، والملفات
     *   اللي في الجذر نفسه تحت اسم الوحدة.
     * - أي وحدة تانية (SD): اسم الوحدة أول مستوى («بطاقة SD/Music»).
     */
    private fun deviceFolder(
        path: String,
        relPath: String?,
        volumeName: String?,
        labelCache: HashMap<String, String>
    ): String {
        val primaryRoot = Environment.getExternalStorageDirectory().absolutePath
        val isPrimary = volumeName == null ||
            volumeName == MediaStore.VOLUME_EXTERNAL_PRIMARY ||
            path == primaryRoot ||
            path.startsWith("$primaryRoot/")

        var rel = relPath?.trim('/') ?: ""
        if (relPath == null) {
            // أندرويد أقدم من 29: بنشتق الفولدر النسبي من المسار الكامل.
            val root = if (isPrimary) {
                primaryRoot
            } else {
                val marker = "/storage/"
                val idx = if (path.startsWith(marker)) {
                    path.indexOf('/', marker.length)
                } else {
                    -1
                }
                if (idx > 0) path.substring(0, idx) else primaryRoot
            }
            val parent = path.substringBeforeLast('/', "")
            rel = if (parent.startsWith(root)) {
                parent.removePrefix(root).trim('/')
            } else {
                ""
            }
        }

        val label = volumeLabel(isPrimary, volumeName, path, labelCache)
        return if (isPrimary) {
            if (rel.isEmpty()) label else rel
        } else {
            if (rel.isEmpty()) label else "$label/$rel"
        }
    }

    // ───────────────────── سطوع نافذة النشاط (إيماءة ملء الشاشة) ─────────────────────

    /**
     * السطوع الفعّال الحالي 0..1: تجاوز النافذة لو مضبوط، وإلا قيمة
     * النظام من Settings.System. أي خطأ بيرجّع 0.5 كقيمة آمنة.
     */
    private fun currentScreenBrightness(): Double {
        val override = window.attributes.screenBrightness
        if (override >= 0f) return override.toDouble()
        return try {
            val sys = Settings.System.getInt(
                contentResolver,
                Settings.System.SCREEN_BRIGHTNESS,
                128
            )
            (sys / 255.0).coerceIn(0.0, 1.0)
        } catch (e: Exception) {
            0.5
        }
    }

    /**
     * بيضبط سطوع نافذة النشاط دي بس (window-local): قيمة 0..1 مستوى،
     * وقيمة سالبة (أو null) بترجّعها لمتابعة النظام
     * (BRIGHTNESS_OVERRIDE_NONE) فبقية التطبيق والنظام ما يتأثروش —
     * وده اللي بيحصل عند الخروج من ملء الشاشة.
     */
    private fun setScreenBrightness(value: Double?) {
        val attrs = window.attributes
        attrs.screenBrightness = when {
            value == null || value < 0 ->
                WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
            else -> value.coerceIn(0.0, 1.0).toFloat()
        }
        window.attributes = attrs
    }
}
