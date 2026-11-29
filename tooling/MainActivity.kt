package com.ahmed.shaghal

import android.content.Intent
import android.os.Bundle
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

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
 */
class MainActivity : AudioServiceActivity() {

    private var channel: MethodChannel? = null
    private val pendingSharedUrls = mutableListOf<String>()

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        channel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.yalkhodary.shaghal/native"
        )
        channel?.setMethodCallHandler { call, result ->
            if (call.method == "consumePendingSharedUrls") {
                val urls = pendingSharedUrls.toList()
                pendingSharedUrls.clear()
                result.success(urls)
            } else {
                result.notImplemented()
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

    companion object {
        private val URL_REGEX = Regex("""https?://[^\s<>"']+""")
    }
}
