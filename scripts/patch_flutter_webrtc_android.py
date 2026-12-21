from pathlib import Path
import os
import re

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
                    OrientationAwareScreenCapturer.this.width = newWidth;
                    OrientationAwareScreenCapturer.this.height = newHeight;
                    OrientationAwareScreenCapturer.this.oldWidth = newWidth;
                    OrientationAwareScreenCapturer.this.oldHeight = newHeight;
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
DISPLAY_LISTENER_OLD = "        mediaProjection.registerCallback(registeredMediaProjectionCallback, surfaceTextureHelper.getHandler());"
DISPLAY_LISTENER_NEW = """        mediaProjection.registerCallback(registeredMediaProjectionCallback, surfaceTextureHelper.getHandler());
        // Older Android versions do not expose captured-content resize callbacks.
        // Listen for display changes so rotation recovery does not depend on a
        // new video frame arriving first.
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE && displayManager != null) {
            displayListener = new DisplayManager.DisplayListener() {
                @Override public void onDisplayAdded(int displayId) {}
                @Override public void onDisplayRemoved(int displayId) {}
                @Override public void onDisplayChanged(int displayId) {
                    if (displayId == Display.DEFAULT_DISPLAY) {
                        updateCaptureDimensionsFromDisplay();
                    }
                }
            };
            // Serialize display-change resizing with onFrame() and MediaProjection callbacks.\n            // Running this listener on the main thread can deadlock: it holds the capturer\n            // monitor while waiting for the capture thread, whose onFrame() needs that monitor.\n            displayManager.registerDisplayListener(displayListener, surfaceTextureHelper.getHandler());
        }"""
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


CHANGE_FORMAT_OLD = """            ThreadUtils.invokeAtFrontUninterruptibly(surfaceTextureHelper.getHandler(), new Runnable() {
                @Override
                public void run() {
                    if (surfaceTextureHelper == null || mediaProjection == null) {
                        return;
                    }

                    if (virtualDisplay != null) {
                        resizeVirtualDisplay();
                    } else {
                        createVirtualDisplay();
                    }
                }
            });"""
CHANGE_FORMAT_NEW = """            // onFrame() is already called on the SurfaceTextureHelper thread.
            // Posting synchronously to that same Handler can block the capture
            // thread exactly when rotation changes the dimensions, stopping all
            // subsequent frames and leaving the receiver black.
            Runnable rotationResizeRunsOnCaptureThread = new Runnable() {
                @Override
                public void run() {
                    if (surfaceTextureHelper == null || mediaProjection == null) {
                        return;
                    }

                    if (virtualDisplay != null) {
                        resizeVirtualDisplay();
                    } else {
                        createVirtualDisplay();
                    }
                }
            };
            if (Looper.myLooper() == surfaceTextureHelper.getHandler().getLooper()) {
                rotationResizeRunsOnCaptureThread.run();
            } else {
                ThreadUtils.invokeAtFrontUninterruptibly(
                        surfaceTextureHelper.getHandler(),
                        rotationResizeRunsOnCaptureThread);
            }"""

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
    marker = "rotationResizeRunsOnCaptureThread"
    if marker in text:
        print("flutter_webrtc Android rotation patch already applied")
        return

    required = [REGISTER_OLD, UNREGISTER_OLD, CREATE_OLD, CHANGE_FORMAT_OLD]
    if any(snippet not in text for snippet in required):
        raise SystemExit(
            "flutter_webrtc Android capturer source did not match the expected 1.8.0 layout; "
            "refusing to apply a partial patch."
        )

    import_anchor = "import android.content.Intent;\n"
    if import_anchor not in text:
        raise SystemExit("Could not locate Android imports in flutter_webrtc capturer")
    text = text.replace(
        import_anchor,
        import_anchor + "import android.os.Build;\nimport android.os.Looper;\n",
        1,
    )

    field_anchor = "    private MediaProjection mediaProjection;\n"
    if field_anchor not in text:
        raise SystemExit("Could not locate MediaProjection field in flutter_webrtc capturer")
    text = text.replace(
        field_anchor,
        field_anchor + "    private MediaProjection.Callback registeredMediaProjectionCallback;\n",
        1,
    )

    manager_anchor = "    private MediaProjectionManager mediaProjectionManager;\n"
    if manager_anchor not in text:
        raise SystemExit("Could not locate MediaProjectionManager field in flutter_webrtc capturer")
    text = text.replace(
        manager_anchor,
        manager_anchor + "    private DisplayManager displayManager;\n    private DisplayManager.DisplayListener displayListener;\n",
        1,
    )

    initialize_anchor = """        this.mediaProjectionManager = (MediaProjectionManager) applicationContext.getSystemService(
                Context.MEDIA_PROJECTION_SERVICE);
"""
    if initialize_anchor not in text:
        raise SystemExit("Could not locate capturer initialization block")
    text = text.replace(
        initialize_anchor,
        initialize_anchor + """        this.displayManager = (DisplayManager) applicationContext.getSystemService(
                Context.DISPLAY_SERVICE);
""",
        1,
    )

    text = text.replace(REGISTER_OLD, REGISTER_NEW, 1)
    text = text.replace(DISPLAY_LISTENER_OLD, DISPLAY_LISTENER_NEW, 1)
    text = text.replace(UNREGISTER_OLD, UNREGISTER_NEW, 1)
    text = text.replace(CREATE_OLD, CREATE_NEW, 1)
    text = text.replace(CHANGE_FORMAT_OLD, CHANGE_FORMAT_NEW, 1)

    stop_anchor = "        isStopped = true;\n"
    if stop_anchor not in text:
        raise SystemExit("Could not locate capturer stop block")
    text = text.replace(
        stop_anchor,
        stop_anchor + """        if (displayManager != null && displayListener != null) {
            displayManager.unregisterDisplayListener(displayListener);
            displayListener = null;
        }
""",
        1,
    )

    orientation_anchor = "    private boolean isDeviceOrientationPortrait() {\n"
    if orientation_anchor not in text:
        raise SystemExit("Could not locate orientation helper")
    text = text.replace(
        orientation_anchor,
        """    private void updateCaptureDimensionsFromDisplay() {
        if (isDisposed || isStopped || windowManager == null) return;
        final Display display = windowManager.getDefaultDisplay();
        final DisplayMetrics metrics = new DisplayMetrics();
        display.getRealMetrics(metrics);
        if (metrics.widthPixels > 0 && metrics.heightPixels > 0) {
            changeCaptureFormat(metrics.widthPixels, metrics.heightPixels, 15);
        }
    }

""" + orientation_anchor,
        1,
    )

    source.write_text(text, encoding="utf-8")
    print(f"Applied Android rotation resize patch to {source}")

if __name__ == "__main__":
    main()
