# Shaghal - شغّل (Android)

Android port of [Shaghal](https://github.com/UserJoo9/Shaghal), the Liquid
Glass audio/video player, downloader and converter originally built for
iPhone with Flutter (MIT, © Youssef Alkhodary). The UI, themes, backgrounds
and app icon are unchanged from the original; only the platform layer was
adapted:

- **Same Dart code** — the whole `lib/` tree (library, player, downloader,
  converter, glass UI, dark/light/system themes) is the original code.
- **Glass** — `liquid_design` falls back to its frosted-blur rendering on
  Android, visually matching the iOS glass surfaces.
- **Share queue** — the iOS Share Extension is replaced by Android
  `ACTION_SEND` / `ACTION_SEND_MULTIPLE` text intents, forwarded by
  `MainActivity` over the exact same MethodChannel
  (`com.yalkhodary.shaghal/native`), so links shared from YouTube, TikTok,
  Instagram or a browser queue up the same way.
- **Muxing / audio extraction** — the iOS AVFoundation bridge calls run
  through FFmpegKit on Android (see `lib/services/native_bridge.dart`).
- **Background playback** — `audio_service` with a media-playback
  foreground service; `MainActivity` extends `AudioServiceActivity`.

## Identity

- applicationId: `com.ahmed.shaghal`
- App label: `Shaghal - شغّل`
- Version: 1.0.0+1

## Build

The Android scaffold is **generated**, not committed (same approach as the
upstream project's `setup.sh`):

```bash
bash tooling/setup_android.sh   # decode icon, flutter create, apply port
flutter pub get
dart run flutter_launcher_icons # original icon -> Android launcher icons
flutter build apk --release
```

GitHub Actions (`.github/workflows/build-apk.yml`) runs exactly these steps
on every push to `main` and publishes the APK as an artifact and a Release.

The app icon is stored as `assets/icon/icon.png.b64` (base64 of the original
1024×1024 PNG) so it survives text-only tooling; the setup script decodes it
byte-identically before building.

## Build fixes

- **video_thumbnail removed (run #1 failure).** `video_thumbnail 0.5.6` is
  unmaintained and its Android `build.gradle` calls `jcenter()`, which was
  removed from modern Gradle, so project evaluation failed with
  "Could not find method jcenter()". Video frame thumbnails are now
  extracted with the FFmpeg the app already bundles
  (`ffmpeg_kit_flutter_new`, see `lib/services/thumbnails.dart`) — same
  behaviour (JPEG frame at ~1s, max width 360), and it also covers
  mkv/webm/avi, which the old iOS path could not thumbnail.

## Signing

No fixed signing key is configured yet: the APK is signed with the default
key generated for the generated scaffold's release build (debug key
fallback by Flutter template). It installs directly, but a fixed keystore
should be added before distributing updates, otherwise future builds cannot
upgrade an installed copy.
