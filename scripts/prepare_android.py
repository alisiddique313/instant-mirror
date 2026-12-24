from pathlib import Path
import re
import shutil

manifest = Path("android/app/src/main/AndroidManifest.xml")
if not manifest.exists():
    raise SystemExit("Flutter Android manifest was not generated")

text = manifest.read_text(encoding="utf-8")
permissions = [
    "android.permission.INTERNET",
    "android.permission.ACCESS_NETWORK_STATE",
    "android.permission.CHANGE_NETWORK_STATE",
    "android.permission.MODIFY_AUDIO_SETTINGS",
    "android.permission.ACCESS_WIFI_STATE",
    "android.permission.CHANGE_WIFI_MULTICAST_STATE",
    "android.permission.WAKE_LOCK",
    "android.permission.FOREGROUND_SERVICE",
    "android.permission.FOREGROUND_SERVICE_MEDIA_PROJECTION",
    "android.permission.FOREGROUND_SERVICE_MICROPHONE",
    "android.permission.POST_NOTIFICATIONS",
    "android.permission.RECORD_AUDIO",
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
service_declaration = (
    '        <service android:name=".ScreenCaptureService" '
    'android:exported="false" '
    'android:foregroundServiceType="mediaProjection|microphone" />'
)
service_pattern = re.compile(
    r'<service\b(?=[^>]*android:name="[^"]*ScreenCaptureService")[^>]*/>'
)
if service_pattern.search(text):
    text = service_pattern.sub(service_declaration.strip(), text, count=1)
else:
    text = text.replace("</application>", f"{service_declaration}\n    </application>")

# Keep the Flutter activity alive during display rotation. Recreating the
# activity can detach MediaProjection/WebRTC capture and leave the Windows
# receiver with a permanently black renderer after switching orientation.
activity_pattern = re.compile(
    r'<activity\b(?=[^>]*android:name="[^"]*MainActivity")[^>]*>',
    re.DOTALL,
)
activity_match = activity_pattern.search(text)
if activity_match is None:
    raise SystemExit("Could not find the Android MainActivity declaration")

activity_tag = activity_match.group(0)
required_config_changes = [
    "orientation",
    "keyboardHidden",
    "screenSize",
    "smallestScreenSize",
    "screenLayout",
    "uiMode",
    "density",
    "locale",
    "layoutDirection",
    "fontScale",
]
config_match = re.search(r'android:configChanges="([^"]*)"', activity_tag)
if config_match:
    existing = config_match.group(1).split("|")
    merged = list(dict.fromkeys(existing + required_config_changes))
    new_config = "|".join(merged)
    updated_tag = activity_tag[:config_match.start(1)] + new_config + activity_tag[config_match.end(1):]
else:
    new_config = "|".join(required_config_changes)
    updated_tag = activity_tag[:-1] + f' android:configChanges="{new_config}">'

# Keep Android's natural orientation so portrait/landscape changes reach MediaProjection.
text = text[:activity_match.start()] + updated_tag + text[activity_match.end():]
manifest.write_text(text, encoding="utf-8")

package_dir = Path("android/app/src/main/kotlin/com/alisiddique/instant_mirror")
package_dir.mkdir(parents=True, exist_ok=True)
for source_name in ("MainActivity.kt", "ScreenCaptureService.kt"):
    source = Path("platform/android") / source_name
    if not source.exists():
        raise SystemExit(f"Missing Android source template: {source}")
    shutil.copy2(source, package_dir / source_name)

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
