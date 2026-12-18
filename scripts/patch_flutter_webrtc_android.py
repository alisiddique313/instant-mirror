from pathlib import Path
import os
import re
import sys

PACKAGE_VERSION = "1.8.0"
RELATIVE_SOURCE = Path(
    "android/src/main/java/com/cloudwebrtc/webrtc/OrientationAwareScreenCapturer.java"
)
REGISTER_OLD = "        mediaProjection.registerCallback(mediaProjectionCallback, surfaceTextureHelper.getHandler());"
REGISTER_NEW = """        // Android 14+ reports the exact captured-content size on rotation.
        // Run on the SurfaceTextureHelper thread so VirtualDisplay and its
        // Surface are resized together without blocking the frame callback.
        registeredMediaProjectionCallback = new MediaProjection.Callback() {
            @Override
            public void onStop() {
                super.onStop();
                mediaProjectionCallback.onStop();
            }

            @Override
            public void onCapturedContentResize(int newWidth, int newHeight) {
                if (newWidth <= 0 || newHeight <= 0) return;
                if (newWidth == width && newHeight == height) return;
                synchronized (OrientationAwareScreenCapturer.this) {
                    if (isDisposed || isStopped) return;
                    width = newWidth;
                    height = newHeight;
                    oldWidth = newWidth;
                    oldHeight = newHeight;
                    if (surfaceTextureHelper == null || mediaProjection == null) return;
                    if (virtualDisplay == null) {
                        createVirtualDisplay();
                    } else {
                        resizeVirtualDisplay();
                    }
                }
            }
        };
        mediaProjection.registerCallback(registeredMediaProjectionCallback, surfaceTextureHelper.getHandler());"""
UNREGISTER_OLD = "                    mediaProjection.unregisterCallback(mediaProjectionCallback);"
UNREGISTER_NEW = """                    if (registeredMediaProjectionCallback != null) {
                        mediaProjection.unregisterCallback(registeredMediaProjectionCallback);
                        registeredMediaProjectionCallback = null;
                    }"""
CREATE_OLD = "        createVirtualDisplay();\n        capturerObserver.onCapturerStarted(true);"
CREATE_NEW = """        if (virtualDisplay == null) {
            createVirtualDisplay();
        } else {
            resizeVirtualDisplay();
        }
        capturerObserver.onCapturerStarted(true);"""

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
            version = re.search(r"^version:\s*([^\s]+)", manifest.read_text(encoding="utf-8"), re.M)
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
    marker = "registeredMediaProjectionCallback = new MediaProjection.Callback()"
    if marker in text:
        print("flutter_webrtc Android rotation callback patch already applied")
        return
    if REGISTER_OLD not in text or UNREGISTER_OLD not in text or CREATE_OLD not in text:
        raise SystemExit(
            "flutter_webrtc Android capturer source did not match the expected 1.8.0 layout; "
            "refusing to apply a partial patch."
        )
    field_anchor = "    private MediaProjection mediaProjection;\n"
    if field_anchor not in text:
        raise SystemExit("Could not locate MediaProjection field in flutter_webrtc capturer")
    text = text.replace(
        field_anchor,
        field_anchor + "    private MediaProjection.Callback registeredMediaProjectionCallback;\n",
        1,
    )
    text = text.replace(REGISTER_OLD, REGISTER_NEW, 1)
    text = text.replace(UNREGISTER_OLD, UNREGISTER_NEW, 1)
    text = text.replace(CREATE_OLD, CREATE_NEW, 1)
    source.write_text(text, encoding="utf-8")
    print(f"Applied Android 14+ rotation resize patch to {source}")

if __name__ == "__main__":
    main()
