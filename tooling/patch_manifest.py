#!/usr/bin/env python3
"""Patch the flutter-create-generated AndroidManifest.xml for Shaghal.

- App label: "Shaghal - شغّل"
- Permissions: internet, media/storage read, notifications, foreground
  service (media playback), wake lock.
- Share intent filters on MainActivity: ACTION_SEND / ACTION_SEND_MULTIPLE
  with text/plain (the Android equivalent of the iOS Share Extension).
- "Open with" intent filter on MainActivity: ACTION_VIEW for file/content
  URIs with video/* and audio/* mime types, so Shaghal appears in the
  system chooser (file managers, galleries, downloads...) and the user
  can set it as the default player ("Always"). BROWSABLE is not needed.
- audio_service background service + media button receiver.
"""
import sys
import xml.etree.ElementTree as ET

ANDROID = "http://schemas.android.com/apk/res/android"
ET.register_namespace("android", ANDROID)


def a(name):
    return f"{{{ANDROID}}}{name}"


def el(tag, attrs=None):
    e = ET.Element(tag)
    for k, v in (attrs or {}).items():
        e.set(a(k), v)
    return e


def main(path):
    tree = ET.parse(path)
    root = tree.getroot()

    permissions = [
        ("android.permission.INTERNET", None),
        ("android.permission.ACCESS_NETWORK_STATE", None),
        ("android.permission.POST_NOTIFICATIONS", None),
        ("android.permission.FOREGROUND_SERVICE", None),
        ("android.permission.FOREGROUND_SERVICE_MEDIA_PLAYBACK", None),
        ("android.permission.WAKE_LOCK", None),
        ("android.permission.READ_MEDIA_AUDIO", None),
        ("android.permission.READ_MEDIA_VIDEO", None),
        ("android.permission.READ_EXTERNAL_STORAGE", "32"),
    ]
    existing = {
        p.get(a("name")) for p in root.findall("uses-permission")
    }
    insert_at = 0
    for name, max_sdk in permissions:
        if name in existing:
            continue
        attrs = {"name": name}
        if max_sdk:
            attrs["maxSdkVersion"] = max_sdk
        root.insert(insert_at, el("uses-permission", attrs))
        insert_at += 1

    app = root.find("application")
    if app is None:
        raise SystemExit("no <application> in manifest")
    app.set(a("label"), "Shaghal - شغّل")

    # audio_service background service + media button receiver.
    if not any(
        s.get(a("name")) == "com.ryanheise.audioservice.AudioService"
        for s in app.findall("service")
    ):
        service = el(
            "service",
            {
                "name": "com.ryanheise.audioservice.AudioService",
                "foregroundServiceType": "mediaPlayback",
                "exported": "true",
            },
        )
        filt = el("intent-filter")
        filt.append(el("action", {"name": "android.media.session.MediaButtonReceiver"}))
        service.append(filt)
        app.append(service)

    if not any(
        r.get(a("name")) == "com.ryanheise.audioservice.MediaButtonReceiver"
        for r in app.findall("receiver")
    ):
        receiver = el(
            "receiver",
            {
                "name": "com.ryanheise.audioservice.MediaButtonReceiver",
                "exported": "true",
            },
        )
        filt = el("intent-filter")
        filt.append(el("action", {"name": "android.intent.action.MEDIA_BUTTON"}))
        receiver.append(filt)
        app.append(receiver)

    # Share intent filters on the launcher activity (.MainActivity).
    activity = None
    for act in app.findall("activity"):
        if act.get(a("name")) in (".MainActivity", "com.ahmed.shaghal.MainActivity"):
            activity = act
            break
    if activity is None:
        raise SystemExit("MainActivity not found in manifest")

    # صورة داخل صورة (PiP): الفيديو الشغّال بيكمّل في نافذة عائمة لما
    # المستخدم يسيب التطبيق. الدخول نفسه بيحصل من MainActivity
    # (onUserLeaveHint) بشروط الأهلية اللي دارت بيبعتها.
    activity.set(a("supportsPictureInPicture"), "true")
    # دخول/خروج PiP بيبدّل حجم النافذة واتجاهها: من غير أعلام
    # configChanges دي النشاط بيُعاد إنشاؤه وبيفقد حالة المشغّل.
    # اللي بيولّده flutter create فيه معظمها أصلًا، فبنضيف الناقص بس.
    cc_parts = [t for t in (activity.get(a("configChanges")) or "").split("|") if t]
    for token in ("orientation", "screenSize", "smallestScreenSize", "screenLayout"):
        if token not in cc_parts:
            cc_parts.append(token)
    activity.set(a("configChanges"), "|".join(cc_parts))

    have = set()
    for filt in activity.findall("intent-filter"):
        for act_el in filt.findall("action"):
            have.add(act_el.get(a("name")))

    for action in ("android.intent.action.SEND", "android.intent.action.SEND_MULTIPLE"):
        if action in have:
            continue
        filt = el("intent-filter")
        filt.append(el("action", {"name": action}))
        filt.append(el("category", {"name": "android.intent.category.DEFAULT"}))
        filt.append(el("data", {"mimeType": "text/plain"}))
        activity.append(filt)

    # «افتح بـ» (Open with): ACTION_VIEW لأي ملف فيديو/صوت بيخلي شغّل
    # يظهر في قايمة اختيار المشغّل ويقدر المستخدم يثبّته افتراضي.
    # سمات <data> المتعددة بتندمج: scheme ∈ {file, content} × النوعين.
    if "android.intent.action.VIEW" not in have:
        filt = el("intent-filter")
        filt.append(el("action", {"name": "android.intent.action.VIEW"}))
        filt.append(el("category", {"name": "android.intent.category.DEFAULT"}))
        filt.append(el("data", {"scheme": "file"}))
        filt.append(el("data", {"scheme": "content"}))
        filt.append(el("data", {"mimeType": "video/*"}))
        filt.append(el("data", {"mimeType": "audio/*"}))
        activity.append(filt)

    tree.write(path, encoding="utf-8", xml_declaration=True)
    print(f"patched {path}")


if __name__ == "__main__":
    main(sys.argv[1])
