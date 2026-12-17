from pathlib import Path

manifest = Path("android/app/src/main/AndroidManifest.xml")
if not manifest.exists():
    raise SystemExit("Flutter Android manifest was not generated")

text = manifest.read_text(encoding="utf-8")
permissions = [
    "android.permission.INTERNET",
    "android.permission.ACCESS_NETWORK_STATE",
    "android.permission.CHANGE_NETWORK_STATE",
    "android.permission.ACCESS_WIFI_STATE",
    "android.permission.CHANGE_WIFI_MULTICAST_STATE",
    "android.permission.WAKE_LOCK",
    "android.permission.FOREGROUND_SERVICE",
    "android.permission.FOREGROUND_SERVICE_MEDIA_PROJECTION",
    "android.permission.POST_NOTIFICATIONS",
]
for permission in permissions:
    tag = f'    <uses-permission android:name="{permission}" />'
    if permission not in text:
        text = text.replace("<application", f"{tag}\n    <application", 1)

text = text.replace(
    'android:label="instant_mirror"',
    'android:label="Instant Mirror"',
)
if "android:usesCleartextTraffic" not in text:
    text = text.replace(
        "<application",
        '<application android:usesCleartextTraffic="true"',
        1,
    )
manifest.write_text(text, encoding="utf-8")

# flutter_webrtc requires Android API 23 or newer.
kotlin_gradle = Path("android/app/build.gradle.kts")
groovy_gradle = Path("android/app/build.gradle")
if kotlin_gradle.exists():
    gradle = kotlin_gradle.read_text(encoding="utf-8")
    gradle = gradle.replace("minSdk = flutter.minSdkVersion", "minSdk = 23")
    kotlin_gradle.write_text(gradle, encoding="utf-8")
elif groovy_gradle.exists():
    gradle = groovy_gradle.read_text(encoding="utf-8")
    gradle = gradle.replace(
        "minSdkVersion flutter.minSdkVersion",
        "minSdkVersion 23",
    )
    groovy_gradle.write_text(gradle, encoding="utf-8")
else:
    raise SystemExit("Flutter Android Gradle file was not generated")
