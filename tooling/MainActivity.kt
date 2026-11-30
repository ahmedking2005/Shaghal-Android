package com.ahmed.shaghal

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.storage.StorageManager
import android.provider.MediaStore
import android.provider.Settings
import android.view.WindowManager
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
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
 */
class MainActivity : AudioServiceActivity() {

    private var channel: MethodChannel? = null
    private val pendingSharedUrls = mutableListOf<String>()
    private var pendingPermissionResult: MethodChannel.Result? = null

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
                else -> result.notImplemented()
            }
        }
        // Intent that launched the app (cold start share).
        handleShareIntent(intent, pushNow = false)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Make sure a cold-start share intent is buffered even if the
        // engine was configured before onCreate finished.
        handleShareIntent(intent, pushNow = false)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleShareIntent(intent, pushNow = true)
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

    companion object {
        private val URL_REGEX = Regex("""https?://[^\s<>"']+""")
        private const val REQ_MEDIA_PERMS = 9911
    }
}
