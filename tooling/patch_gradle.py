#!/usr/bin/env python3
"""Patch the generated Android scaffold's Gradle files.

Two patches:

1. Disable release lint. Build run #2 failed in
   :webview_flutter_android:lintVitalAnalyzeRelease with a
   NoSuchMethodError inside Android's own lint tool
   (ProjectDescription.getAllUnresolvedDependencies) — a lint/AGP
   incompatibility in the plugin's module, not an app-code error.
   Release APKs do not need lint vital checks, so:
   a. app module (android/app/build.gradle[.kts]): lint
      checkReleaseBuilds = false inside the android block.
   b. root project (android/build.gradle[.kts]): append a subprojects
      block that disables every task whose name starts with
      "lintVital" in every subproject (covers plugin library modules
      such as webview_flutter_android, whose build files we cannot
      edit).

2. Restrict native ABIs to arm64-v8a in the app module's
   defaultConfig (ndk abiFilters). Ahmed's final deliverable is a
   single universal APK containing arm64-v8a only (2026-11-29): the
   split-per-abi build (#8) was rejected by his phone's installer
   ("package appears invalid") and the earlier --target-platform
   build (#7) still bundled all three ABIs. abiFilters in the app
   module is the reliable single-APK way to ship arm64 only;
   minSdk stays 24.

Usage: patch_gradle.py <path-to-android-dir>
Idempotent: re-running does not duplicate the patches.
"""
import pathlib
import sys

APP_KTS_SNIPPET = """    lint {
        checkReleaseBuilds = false
        abortOnError = false
    }
"""
APP_GROOVY_SNIPPET = """    lintOptions {
        checkReleaseBuilds false
        abortOnError false
    }
"""
# ABI restriction, inserted inside the app module's defaultConfig block:
# ship arm64-v8a only in a single universal APK (Ahmed, 2026-11-29).
APP_KTS_ABI_SNIPPET = """        ndk {
            abiFilters += listOf("arm64-v8a")
        }
"""
APP_GROOVY_ABI_SNIPPET = """        ndk {
            abiFilters 'arm64-v8a'
        }
"""
ROOT_KTS_BLOCK = """
// Shaghal port: disable lintVital tasks in all subprojects — the lint
// tool itself crashes on some plugin modules (NoSuchMethodError in
// lint checks infrastructure, e.g. :webview_flutter_android under AGP 9).
// NOTE (run #4 fix): no afterEvaluate wrapper — some subprojects are
// already evaluated when this block runs ("Cannot run
// Project.afterEvaluate(Action) when the project is already
// evaluated"). tasks.configureEach is a lazy registration that applies
// when each task is created, so it is safe without afterEvaluate.
subprojects {
    tasks.configureEach {
        if (name.startsWith("lintVital")) {
            enabled = false
        }
    }
}
"""
ROOT_GROOVY_BLOCK = """
// Shaghal port: disable lintVital tasks in all subprojects (see above).
// No afterEvaluate wrapper — see the Kotlin DSL note (run #4 fix).
subprojects {
    tasks.configureEach {
        if (it.name.startsWith("lintVital")) {
            it.enabled = false
        }
    }
}
"""
OLD_KTS_BLOCK = """
// Shaghal port: disable lintVital tasks in all subprojects — the lint
// tool itself crashes on some plugin modules (NoSuchMethodError in
// lint checks infrastructure, e.g. :webview_flutter_android under AGP 9).
subprojects {
    afterEvaluate {
        tasks.configureEach {
            if (name.startsWith("lintVital")) {
                enabled = false
            }
        }
    }
}
"""
OLD_GROOVY_BLOCK = """
// Shaghal port: disable lintVital tasks in all subprojects (see above).
subprojects {
    afterEvaluate {
        tasks.configureEach {
            if (it.name.startsWith("lintVital")) {
                it.enabled = false
            }
        }
    }
}
"""


def patch_app_module(android_dir: pathlib.Path) -> str:
    for name, snippet, abi_snippet in (
        ("build.gradle.kts", APP_KTS_SNIPPET, APP_KTS_ABI_SNIPPET),
        ("build.gradle", APP_GROOVY_SNIPPET, APP_GROOVY_ABI_SNIPPET),
    ):
        f = android_dir / "app" / name
        if f.exists():
            text = f.read_text(encoding="utf-8")
            results = []
            if "checkReleaseBuilds" in text:
                results.append("lint already patched")
            else:
                anchor = "android {"
                idx = text.find(anchor)
                if idx < 0:
                    raise SystemExit(f"ERROR: 'android {{' block not found in {f}")
                insert_at = idx + len(anchor)
                text = text[:insert_at] + "\n" + snippet + text[insert_at:]
                results.append("lint checkReleaseBuilds disabled")
            if "abiFilters" in text:
                results.append("abiFilters already present")
            else:
                anchor = "defaultConfig {"
                idx = text.find(anchor)
                if idx < 0:
                    raise SystemExit(f"ERROR: 'defaultConfig {{' block not found in {f}")
                insert_at = idx + len(anchor)
                text = text[:insert_at] + "\n" + abi_snippet + text[insert_at:]
                results.append("abiFilters restricted to arm64-v8a")
            f.write_text(text, encoding="utf-8")
            return f"{f}: " + "; ".join(results)
    raise SystemExit(f"ERROR: no app build.gradle(.kts) under {android_dir}/app")


def patch_root(android_dir: pathlib.Path) -> str:
    for name, block, old_block in (
        ("build.gradle.kts", ROOT_KTS_BLOCK, OLD_KTS_BLOCK),
        ("build.gradle", ROOT_GROOVY_BLOCK, OLD_GROOVY_BLOCK),
    ):
        f = android_dir / name
        if f.exists():
            text = f.read_text(encoding="utf-8")
            if old_block.strip() in text:
                # Upgrade a scaffold patched by the run-#4 (broken)
                # version: swap the afterEvaluate block for the new one.
                f.write_text(text.replace(old_block.strip(), block.strip()),
                             encoding="utf-8")
                return f"{f}: lintVital block upgraded (afterEvaluate removed)"
            if "lintVital" in text and "Shaghal port" in text:
                # Match the actual call, not the word: the new block's
                # comment mentions afterEvaluate in prose.
                if "afterEvaluate {" in text:
                    raise SystemExit(
                        f"ERROR: {f} has a Shaghal lintVital block with "
                        "afterEvaluate in an unrecognised shape; fix manually")
                return f"{f}: already patched"
            f.write_text(text.rstrip() + "\n" + block, encoding="utf-8")
            return f"{f}: lintVital subproject tasks disabled"
    raise SystemExit(f"ERROR: no root build.gradle(.kts) under {android_dir}")


def main() -> None:
    android_dir = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "android")
    print(patch_app_module(android_dir))
    print(patch_root(android_dir))


if __name__ == "__main__":
    main()
