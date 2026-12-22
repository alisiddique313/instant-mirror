from pathlib import Path
import os
import re

PACKAGE_VERSION = "1.8.0"
RELATIVE_SOURCE = Path(
    "android/src/main/java/com/cloudwebrtc/webrtc/OrientationAwareScreenCapturer.java"
)
BASE_PATCH_MARKER = "rotationResizeRunsOnCaptureThread"
PATCH_MARKER = "rotationCallbacksOwnCaptureDimensions"


def cache_roots():
    roots = []
    if os.environ.get("PUB_CACHE"):
        roots.append(Path(os.environ["PUB_CACHE"]))
    roots.extend([
        Path.home() / ".pub-cache",
        Path.home() / "AppData/Local/Pub/Cache",
        Path(os.environ.get("LOCALAPPDATA", "")) / "Pub/Cache"
        if os.environ.get("LOCALAPPDATA") else Path("/nonexistent"),
    ])
    return roots


def locate_package():
    for root in cache_roots():
        hosted = root / "hosted" / "pub.dev"
        if not hosted.exists():
            continue
        for package in hosted.glob("flutter_webrtc-*"):
            manifest = package / "pubspec.yaml"
            if not manifest.exists():
                continue
            version = re.search(
                r"^version:\\s*([^\\s]+)",
                manifest.read_text(encoding="utf-8"),
                re.M,
            )
            if version and version.group(1) == PACKAGE_VERSION:
                return package
    raise SystemExit(
        f"Could not find flutter_webrtc {PACKAGE_VERSION} in the Pub cache. "
        "Run flutter pub get before this script."
    )


def main():
    package = locate_package()
    source = package / RELATIVE_SOURCE
    text = source.read_text(encoding="utf-8")

    if PATCH_MARKER in text:
        print("Android capture resize ownership patch already applied")
        return
    if BASE_PATCH_MARKER not in text:
        raise SystemExit(
            "The base Android rotation patch must run first; refusing to patch "
            "an unexpected flutter_webrtc capturer."
        )

    field_anchor = "    private boolean isPortrait;\\n"
    if field_anchor not in text:
        raise SystemExit("Could not find capturer orientation state")
    text = text.replace(
        field_anchor,
        field_anchor
        + "    private volatile boolean rotationCallbacksInstalled = false;\\n",
        1,
    )

    listener_anchor = (
        "            displayManager.registerDisplayListener("
        "displayListener, surfaceTextureHelper.getHandler());\\n"
        "        }"
    )
    listener_replacement = (
        "            displayManager.registerDisplayListener("
        "displayListener, surfaceTextureHelper.getHandler());\\n"
        "            rotationCallbacksInstalled = true;\\n"
        "        }\\n"
        "        // Android 14+ supplies the authoritative captured-content size.\\n"
        "        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {\\n"
        "            rotationCallbacksInstalled = true;\\n"
        "        }"
    )
    if listener_anchor not in text:
        raise SystemExit("Could not find the serialized display-listener registration")
    text = text.replace(listener_anchor, listener_replacement, 1)

    orientation_block = """        this.isPortrait = isDeviceOrientationPortrait();
        final int max = Math.max(this.height, this.width);
        final int min = Math.min(this.height, this.width);
        final int newW = this.isPortrait ? min : max;
        final int newH = this.isPortrait ? max : min;
        // Avoid ANR: only enter changeCaptureFormat() (synchronized) when the dimensions actually change.
        // Previously every frame took the lock, which widened the race window against stopCapture().
        if (newW != this.oldWidth || newH != this.oldHeight) {
            changeCaptureFormat(newW, newH, 15);
        }
"""
    serialized_block = """        // rotationCallbacksOwnCaptureDimensions:
        // Android 14+ uses MediaProjection.onCapturedContentResize; older Android
        // uses DisplayManager.DisplayListener. Do not also infer orientation on
        // every frame: display metrics can lag the resize callback and overwrite
        // the new dimensions with the previous orientation.
        if (!rotationCallbacksInstalled) {
            this.isPortrait = isDeviceOrientationPortrait();
            final int max = Math.max(this.height, this.width);
            final int min = Math.min(this.height, this.width);
            final int newW = this.isPortrait ? min : max;
            final int newH = this.isPortrait ? max : min;
            if (newW != this.oldWidth || newH != this.oldHeight) {
                changeCaptureFormat(newW, newH, 15);
            }
        }
"""
    if orientation_block not in text:
        raise SystemExit("Could not find the expected frame-by-frame orientation block")
    text = text.replace(orientation_block, serialized_block, 1)

    source.write_text(text, encoding="utf-8")
    print(f"Applied authoritative rotation-dimension patch to {source}")


if __name__ == "__main__":
    main()
