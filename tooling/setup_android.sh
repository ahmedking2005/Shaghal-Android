#!/usr/bin/env bash
# Generate the Android scaffold for Shaghal and apply the Android port bits.
# The repository intentionally does not commit the flutter-create scaffold;
# it is generated here (CI or local) so the Dart code stays the single
# source of truth, exactly like the upstream iOS project's setup.sh.
set -euo pipefail
cd "$(dirname "$0")/.."

# 1) App icon: stored base64-encoded so it can travel through text-only
#    tooling; decode it back to the original PNG (byte-identical).
base64 -d assets/icon/icon.png.b64 > assets/icon/icon.png

# 2) Scaffold: --org com.ahmed + project name shaghal gives
#    applicationId / namespace com.ahmed.shaghal.
rm -rf _scaffold
flutter create --platforms=android --org com.ahmed --project-name shaghal _scaffold
rm -rf android
cp -r _scaffold/android ./android
rm -rf _scaffold

# 3) MainActivity with the share-intent bridge (same MethodChannel name and
#    methods as the iOS ShaghalBridge, so the Dart side is unchanged).
mkdir -p android/app/src/main/kotlin/com/ahmed/shaghal
cp tooling/MainActivity.kt android/app/src/main/kotlin/com/ahmed/shaghal/MainActivity.kt

# 4) Manifest: label, permissions, share intent filters, audio_service.
python3 tooling/patch_manifest.py android/app/src/main/AndroidManifest.xml

# 5) Gradle: disable release lint — the lint tool itself crashes on the
#    webview_flutter_android module under the current AGP (run #2 failure:
#    :webview_flutter_android:lintVitalAnalyzeRelease NoSuchMethodError).
python3 tooling/patch_gradle.py android

echo "Android scaffold ready."
