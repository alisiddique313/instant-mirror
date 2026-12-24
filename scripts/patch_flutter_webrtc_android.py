from pathlib import Path
import os
import re

PACKAGE_VERSION = "1.8.0"
RELATIVE_SOURCE = Path(
    "android/src/main/java/com/cloudwebrtc/webrtc/OrientationAwareScreenCapturer.java"
)
PATCH_MARKER = "instantMirrorDeferredRotationResize"
RECREATE_MARKER = "instantMirrorRecreateRotatedCapture"
DIAGNOSTICS_MARKER = "instantMirrorRotationDiagnostics"
PREVIOUS_STABLE_PATCH_MARKER = "instantMirrorStableRotationResize"
PREVIOUS_SAFE_PATCH_MARKER = "instantMirrorSafeVirtualDisplayResize"
PREVIOUS_PATCH_MARKER = "rotationResizeRunsOnCaptureThread"
COALESCING_MARKER = "rotationCallbacksOwnCaptureDimensions"
REGISTER_OLD = "        mediaProjection.registerCallback(mediaProjectionCallback, surfaceTextureHelper.getHandler());"
REGISTER_NEW = """        // Android 14+ reports the exact captured-content size on rotation.
        // Run on the SurfaceTextureHelper thread so VirtualDisplay and its
        // Surface are resized together without blocking the frame callback.
        registeredMediaProjectionCallback = new MediaProjection.Callback() {
            @Override
            public void onStop() {
                super.onStop();
                android.util.Log.i("InstantMirror.Capture",
                        timestamp() + " MediaProjection stopped; capturer will halt");
                mediaProjectionCallback.onStop();
            }

            @Override
            public void onCapturedContentResize(int newWidth, int newHeight) {
                android.util.Log.i("InstantMirror.Capture",
                        timestamp() + " MediaProjection resize callback: "
                                + width + "x" + height + " -> " + newWidth + "x" + newHeight
                                + "; frames=" + numCapturedFrames);
                if (newWidth <= 0 || newHeight <= 0) return;
                platformCaptureWidth = newWidth;
                platformCaptureHeight = newHeight;
                if (newWidth == width && newHeight == height) return;
                // SurfaceTextureHelper allows only one frame in flight. Resizing
                // VirtualDisplay during onFrame(), or while that frame is still
                // retained, abandons the buffer and the Windows view goes black.
                scheduleRotationResize(newWidth, newHeight);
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
                        android.util.Log.i("InstantMirror.Capture",
                                timestamp() + " Display rotation/size change; current capture "
                                        + width + "x" + height + "; frames=" + numCapturedFrames);
                        updateCaptureDimensionsFromDisplay();
                    }
                }
            };
            // Serialize display-change resizing with onFrame() and MediaProjection callbacks.
            // Running this listener on the main thread can deadlock: it holds the capturer
            // monitor while waiting for the capture thread, whose onFrame() needs that monitor.
            displayManager.registerDisplayListener(displayListener, surfaceTextureHelper.getHandler());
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
        lastGoodCaptureWidth = width;
        lastGoodCaptureHeight = height;
        android.util.Log.i("InstantMirror.Capture",
                timestamp() + " Capturer started at " + width + "x" + height);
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
CHANGE_FORMAT_NEW = """            // Do not resize inline. onFrame() runs while SurfaceTextureHelper
            // still holds the current texture frame, and an immediate resize
            // stops later frames after the phone or a video rotates.
            scheduleRotationResize(width, height);"""
ONFRAME_OLD = """        if (isDisposed || isStopped) return;
        this.isPortrait = isDeviceOrientationPortrait();
        final int max = Math.max(this.height, this.width);
        final int min = Math.min(this.height, this.width);
        final int newW = this.isPortrait ? min : max;
        final int newH = this.isPortrait ? max : min;
        // Avoid ANR: only enter changeCaptureFormat() (synchronized) when the dimensions actually change.
        // Previously every frame took the lock, which widened the race window against stopCapture().
        if (newW != this.oldWidth || newH != this.oldHeight) {
            changeCaptureFormat(newW, newH, 15);
        }
        capturerObserver.onFrameCaptured(frame);"""
ONFRAME_V1 = """        if (isDisposed || isStopped) return;
        numCapturedFrames++;
        this.isPortrait = isDeviceOrientationPortrait();
        final int max = Math.max(this.height, this.width);
        final int min = Math.min(this.height, this.width);
        final int newW = this.isPortrait ? min : max;
        final int newH = this.isPortrait ? max : min;
        // Avoid ANR: only enter changeCaptureFormat() (synchronized) when the dimensions actually change.
        // Previously every frame took the lock, which widened the race window against stopCapture().
        if (newW != this.oldWidth || newH != this.oldHeight) {
            android.util.Log.i("InstantMirror.Capture",
                    timestamp() + " Rotation detected from frame/display metrics: "
                            + oldWidth + "x" + oldHeight + " -> " + newW + "x" + newH
                            + "; frame=" + frame.getBuffer().getWidth() + "x"
                            + frame.getBuffer().getHeight()
                            + "; frames=" + numCapturedFrames);
            changeCaptureFormat(newW, newH, 15);
        } else if (numCapturedFrames == 1 || numCapturedFrames % 120 == 0) {
            android.util.Log.i("InstantMirror.Capture",
                    timestamp() + " Captured frame #" + numCapturedFrames + " "
                            + frame.getBuffer().getWidth() + "x"
                            + frame.getBuffer().getHeight()
                            + "; capture format " + width + "x" + height);
        }
        capturerObserver.onFrameCaptured(frame);"""
ONFRAME_NEW = """        if (isDisposed || isStopped) return;
        numCapturedFrames++;
        this.isPortrait = isDeviceOrientationPortrait();
        // Display metrics can lag MediaProjection.onCapturedContentResize().
        // If a frame immediately resizes back to the stale portrait/landscape
        // metrics, VirtualDisplay is torn down again and the Windows view goes black.
        if (platformCaptureWidth > 0 && platformCaptureHeight > 0) {
            final boolean platformPortrait = platformCaptureHeight > platformCaptureWidth;
            if (this.isPortrait != platformPortrait) {
                if (numCapturedFrames == 1 || numCapturedFrames % 30 == 0) {
                    android.util.Log.i("InstantMirror.Capture",
                            timestamp() + " Ignoring stale display metrics after platform resize; metrics portrait="
                                    + this.isPortrait + "; platform capture "
                                    + platformCaptureWidth + "x" + platformCaptureHeight
                                    + "; frame=" + frame.getRotatedWidth() + "x"
                                    + frame.getRotatedHeight()
                                    + "; frames=" + numCapturedFrames);
                }
                capturerObserver.onFrameCaptured(frame);
                return;
            }
        }
        final int max = Math.max(this.height, this.width);
        final int min = Math.min(this.height, this.width);
        final int newW = this.isPortrait ? min : max;
        final int newH = this.isPortrait ? max : min;
        // Avoid ANR: only enter changeCaptureFormat() (synchronized) when the dimensions actually change.
        // Previously every frame took the lock, which widened the race window against stopCapture().
        if (newW != this.oldWidth || newH != this.oldHeight) {
            android.util.Log.i("InstantMirror.Capture",
                    timestamp() + " Rotation detected from frame/display metrics: "
                            + oldWidth + "x" + oldHeight + " -> " + newW + "x" + newH
                            + "; frame=" + frame.getBuffer().getWidth() + "x"
                            + frame.getBuffer().getHeight()
                            + "; frames=" + numCapturedFrames);
            rotationDiagnosticFramesRemaining = 45;
            // Deliver this frame before resizing. The helper cannot accept the
            // next frame until this one is released.
            capturerObserver.onFrameCaptured(frame);
            scheduleRotationResize(newW, newH);
            return;
        } else if (rotationDiagnosticFramesRemaining > 0
                || numCapturedFrames == 1
                || numCapturedFrames % 30 == 0) {
            if (rotationDiagnosticFramesRemaining > 0) {
                rotationDiagnosticFramesRemaining--;
            }
            android.util.Log.i("InstantMirror.Capture",
                    timestamp() + " Captured frame #" + numCapturedFrames + " "
                            + frame.getBuffer().getWidth() + "x"
                            + frame.getBuffer().getHeight()
                            + "; rotated=" + frame.getRotatedWidth() + "x"
                            + frame.getRotatedHeight()
                            + "; capture format " + width + "x" + height
                            + "; pending=" + pendingCaptureWidth + "x" + pendingCaptureHeight
                            + "; textureInUse=" + (surfaceTextureHelper != null
                                    && surfaceTextureHelper.isTextureInUse())
                            + "; remainingDiag=" + rotationDiagnosticFramesRemaining);
        }
        capturerObserver.onFrameCaptured(frame);"""
RESIZE_OLD = """    private void resizeVirtualDisplay() {
        updateSurfaceTextureSize();
        virtualDisplay.resize(width, height, VIRTUAL_DISPLAY_DPI);
        final Surface oldSurface = virtualDisplaySurface;
        virtualDisplaySurface = new Surface(surfaceTextureHelper.getSurfaceTexture());
        virtualDisplay.setSurface(virtualDisplaySurface);
        if (oldSurface != null) {
            oldSurface.release();
        }
    }"""
RESIZE_V1 = """    private void resizeVirtualDisplay() {
        // instantMirrorSafeVirtualDisplayResize:
        // Android 14+ can abandon the SurfaceTexture BufferQueue if the output
        // buffer size changes while the old Surface is still attached. Detach
        // first, then resize both the SurfaceTexture and VirtualDisplay, then
        // attach a fresh Surface. Skipping the detach is what stops frames
        // after portrait/landscape rotation.
        android.util.Log.i("InstantMirror.Capture",
                timestamp() + " Resizing VirtualDisplay to " + width + "x" + height
                        + "; frames=" + numCapturedFrames);
        try {
            if (virtualDisplay != null) {
                virtualDisplay.setSurface(null);
            }
            releaseVirtualDisplaySurface();
            updateSurfaceTextureSize();
            if (virtualDisplay != null) {
                virtualDisplay.resize(width, height, VIRTUAL_DISPLAY_DPI);
                virtualDisplaySurface = new Surface(surfaceTextureHelper.getSurfaceTexture());
                virtualDisplay.setSurface(virtualDisplaySurface);
            }
            android.util.Log.i("InstantMirror.Capture",
                    timestamp() + " VirtualDisplay resize complete at " + width + "x" + height);
        } catch (RuntimeException error) {
            android.util.Log.e("InstantMirror.Capture",
                    timestamp() + " VirtualDisplay resize failed", error);
        }
    }"""
RESIZE_V29 = """    private void resizeVirtualDisplay() {
        // instantMirrorDeferredRotationResize:
        // Android 14+ allows only one VirtualDisplay per MediaProjection, so
        // rotation must resize the existing display. Detach the old Surface
        // before changing the SurfaceTexture buffer size, then attach a fresh
        // Surface. If that resize fails, restore the last working Surface so
        // capture does not stay detached and paint a black Windows frame.
        android.util.Log.i("InstantMirror.Capture",
                timestamp() + " Resizing VirtualDisplay to " + width + "x" + height
                        + "; frames=" + numCapturedFrames);
        try {
            if (virtualDisplay != null) {
                virtualDisplay.setSurface(null);
            }
            releaseVirtualDisplaySurface();
            updateSurfaceTextureSize();
            if (virtualDisplay != null) {
                virtualDisplay.resize(width, height, VIRTUAL_DISPLAY_DPI);
                virtualDisplaySurface = new Surface(surfaceTextureHelper.getSurfaceTexture());
                virtualDisplay.setSurface(virtualDisplaySurface);
            }
            lastGoodCaptureWidth = width;
            lastGoodCaptureHeight = height;
            android.util.Log.i("InstantMirror.Capture",
                    timestamp() + " VirtualDisplay resize complete at " + width + "x" + height);
        } catch (RuntimeException error) {
            android.util.Log.e("InstantMirror.Capture",
                    timestamp() + " VirtualDisplay resize failed", error);
            try {
                if (virtualDisplay != null && lastGoodCaptureWidth > 0 && lastGoodCaptureHeight > 0) {
                    width = lastGoodCaptureWidth;
                    height = lastGoodCaptureHeight;
                    oldWidth = lastGoodCaptureWidth;
                    oldHeight = lastGoodCaptureHeight;
                    updateSurfaceTextureSize();
                    virtualDisplay.resize(width, height, VIRTUAL_DISPLAY_DPI);
                    virtualDisplaySurface = new Surface(surfaceTextureHelper.getSurfaceTexture());
                    virtualDisplay.setSurface(virtualDisplaySurface);
                    android.util.Log.i("InstantMirror.Capture",
                            timestamp() + " Restored VirtualDisplay Surface at "
                                    + width + "x" + height);
                }
            } catch (RuntimeException restoreError) {
                android.util.Log.e("InstantMirror.Capture",
                        timestamp() + " VirtualDisplay Surface restore failed", restoreError);
            }
        }
    }"""
RESIZE_NEW = """    private void resizeVirtualDisplay() {
        // instantMirrorDeferredRotationResize:
        // instantMirrorRecreateRotatedCapture:
        // v1.0.29 kept delivering frames after rotation, but those frames were
        // blank: the Windows picture went black and encoded bytes per frame
        // collapsed. SurfaceTextureHelper.setTextureSize() publishes the new
        // frame dimensions on a later handler turn, so attaching a Surface in
        // the same turn still produces a frame with the old size. Detach first,
        // publish the new buffer size, and attach only after that dimension
        // update. On Android 13 and older, VirtualDisplay.resize() can keep
        // producing black buffers, so release that display and create a new one.
        // Android 14+ allows only one VirtualDisplay, so that path resizes the
        // existing display and then attaches the fresh Surface.
        final int captureWidth = width;
        final int captureHeight = height;
        android.util.Log.i("InstantMirror.Capture",
                timestamp() + " Resizing VirtualDisplay to " + captureWidth + "x" + captureHeight
                        + "; frames=" + numCapturedFrames);
        try {
            if (surfaceTextureHelper != null) {
                surfaceTextureHelper.getHandler().removeCallbacks(attachRotatedCaptureSurface);
            }
            if (virtualDisplay != null) {
                virtualDisplay.setSurface(null);
            }
            releaseVirtualDisplaySurface();
            if (virtualDisplay != null
                    && Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                virtualDisplay.release();
                virtualDisplay = null;
                android.util.Log.i("InstantMirror.Capture",
                        timestamp() + " Released VirtualDisplay before rotated capture at "
                                + captureWidth + "x" + captureHeight);
            }
            surfaceTextureHelper.setTextureSize(captureWidth, captureHeight);
            rotatedCaptureGeneration++;
            surfaceTextureHelper.getHandler().post(attachRotatedCaptureSurface);
        } catch (RuntimeException error) {
            android.util.Log.e("InstantMirror.Capture",
                    timestamp() + " VirtualDisplay resize failed", error);
            restoreLastGoodCaptureSurface();
        }
    }

    private final Runnable attachRotatedCaptureSurface = new Runnable() {
        @Override
        public void run() {
            attachRotatedCaptureSurface();
        }
    };

    private void attachRotatedCaptureSurface() {
        if (isDisposed || isStopped || surfaceTextureHelper == null || mediaProjection == null) {
            return;
        }
        final int generation = rotatedCaptureGeneration;
        try {
            if (virtualDisplay == null) {
                createVirtualDisplay();
            } else {
                virtualDisplay.resize(width, height, VIRTUAL_DISPLAY_DPI);
                virtualDisplaySurface = new Surface(surfaceTextureHelper.getSurfaceTexture());
                virtualDisplay.setSurface(virtualDisplaySurface);
            }
            if (generation != rotatedCaptureGeneration) {
                return;
            }
            lastGoodCaptureWidth = width;
            lastGoodCaptureHeight = height;
            android.util.Log.i("InstantMirror.Capture",
                    timestamp() + " VirtualDisplay resize complete at " + width + "x" + height
                            + "; texture size published");
        } catch (RuntimeException error) {
            android.util.Log.e("InstantMirror.Capture",
                    timestamp() + " VirtualDisplay resize failed", error);
            restoreLastGoodCaptureSurface();
        }
    }

    private void restoreLastGoodCaptureSurface() {
        try {
            if (lastGoodCaptureWidth > 0 && lastGoodCaptureHeight > 0 && mediaProjection != null
                    && surfaceTextureHelper != null) {
                width = lastGoodCaptureWidth;
                height = lastGoodCaptureHeight;
                oldWidth = lastGoodCaptureWidth;
                oldHeight = lastGoodCaptureHeight;
                if (virtualDisplay != null) {
                    virtualDisplay.setSurface(null);
                }
                releaseVirtualDisplaySurface();
                if (virtualDisplay != null
                        && Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                    virtualDisplay.release();
                    virtualDisplay = null;
                }
                surfaceTextureHelper.setTextureSize(width, height);
                if (virtualDisplay == null) {
                    createVirtualDisplay();
                } else {
                    virtualDisplay.resize(width, height, VIRTUAL_DISPLAY_DPI);
                    virtualDisplaySurface = new Surface(surfaceTextureHelper.getSurfaceTexture());
                    virtualDisplay.setSurface(virtualDisplaySurface);
                }
                lastGoodCaptureWidth = width;
                lastGoodCaptureHeight = height;
                android.util.Log.i("InstantMirror.Capture",
                        timestamp() + " Restored VirtualDisplay Surface at "
                                + width + "x" + height);
            }
        } catch (RuntimeException restoreError) {
            android.util.Log.e("InstantMirror.Capture",
                    timestamp() + " VirtualDisplay Surface restore failed", restoreError);
        }
    }"""
STOP_OLD = "        isStopped = true;\n"
STOP_NEW = """        isStopped = true;
        android.util.Log.i("InstantMirror.Capture",
                timestamp() + " Capturer stopped after " + numCapturedFrames + " frames");
"""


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

def ensure_helpers(text):
    if "private String timestamp()" in text:
        return text
    helper = """
    private String timestamp() {
        return new java.text.SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSSZ", java.util.Locale.US)
                .format(new java.util.Date());
    }

"""
    anchor = "    private boolean isDeviceOrientationPortrait() {\n"
    if anchor not in text:
        raise SystemExit("Could not locate orientation helper for capture diagnostics")
    return text.replace(anchor, helper + anchor, 1)


COALESCED_ONFRAME = """        if (isDisposed || isStopped) return;
        // rotationCallbacksOwnCaptureDimensions:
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
        capturerObserver.onFrameCaptured(frame);"""


def upgrade_previous_patch(text):
    """Upgrade a Pub cache that already contains the 1.0.26 capturer patch.

    GitHub Actions restores cached pub packages after earlier CI runs mutated
    them. Those sources no longer contain the original 1.8.0 snippets, so the
    clean-source patch path cannot run again.
    """
    if RESIZE_OLD not in text:
        raise SystemExit(
            "Cached flutter_webrtc capturer already has an older Instant Mirror patch, "
            "but resizeVirtualDisplay() did not match the expected layout."
        )
    text = text.replace(RESIZE_OLD, RESIZE_NEW, 1)

    if ONFRAME_OLD in text:
        text = text.replace(ONFRAME_OLD, ONFRAME_NEW, 1)
    elif COALESCED_ONFRAME in text:
        text = text.replace(COALESCED_ONFRAME, ONFRAME_NEW, 1)
    elif "numCapturedFrames++" not in text:
        raise SystemExit(
            "Cached flutter_webrtc capturer onFrame() did not match the previous patch layout."
        )

    previous_on_stop = """            public void onStop() {
                super.onStop();
                mediaProjectionCallback.onStop();
            }"""
    logged_on_stop = """            public void onStop() {
                super.onStop();
                android.util.Log.i("InstantMirror.Capture",
                        timestamp() + " MediaProjection stopped; capturer will halt");
                mediaProjectionCallback.onStop();
            }"""
    if previous_on_stop in text:
        text = text.replace(previous_on_stop, logged_on_stop, 1)

    previous_resize_cb = """            public void onCapturedContentResize(int newWidth, int newHeight) {
                if (newWidth <= 0 || newHeight <= 0) return;"""
    logged_resize_cb = """            public void onCapturedContentResize(int newWidth, int newHeight) {
                android.util.Log.i("InstantMirror.Capture",
                        timestamp() + " MediaProjection resize callback: "
                                + width + "x" + height + " -> " + newWidth + "x" + newHeight
                                + "; frames=" + numCapturedFrames);
                if (newWidth <= 0 || newHeight <= 0) return;
                platformCaptureWidth = newWidth;
                platformCaptureHeight = newHeight;"""
    if previous_resize_cb in text:
        text = text.replace(previous_resize_cb, logged_resize_cb, 1)

    previous_display_change = """                    if (displayId == Display.DEFAULT_DISPLAY) {
                        updateCaptureDimensionsFromDisplay();
                    }"""
    logged_display_change = """                    if (displayId == Display.DEFAULT_DISPLAY) {
                        android.util.Log.i("InstantMirror.Capture",
                                timestamp() + " Display rotation/size change; current capture "
                                        + width + "x" + height + "; frames=" + numCapturedFrames);
                        updateCaptureDimensionsFromDisplay();
                    }"""
    if previous_display_change in text:
        text = text.replace(previous_display_change, logged_display_change, 1)

    previous_started = """        capturerObserver.onCapturerStarted(true);"""
    logged_started = """        lastGoodCaptureWidth = width;
        lastGoodCaptureHeight = height;
        android.util.Log.i("InstantMirror.Capture",
                timestamp() + " Capturer started at " + width + "x" + height);
        capturerObserver.onCapturerStarted(true);"""
    if previous_started in text and "Capturer started at" not in text:
        text = text.replace(previous_started, logged_started, 1)

    if STOP_OLD in text and "Capturer stopped after" not in text:
        text = text.replace(STOP_OLD, STOP_NEW, 1)

    previous_display_metrics = """        display.getRealMetrics(metrics);
        if (metrics.widthPixels > 0 && metrics.heightPixels > 0) {
            changeCaptureFormat(metrics.widthPixels, metrics.heightPixels, 15);
        }"""
    logged_display_metrics = """        display.getRealMetrics(metrics);
        android.util.Log.i("InstantMirror.Capture",
                timestamp() + " Display metrics " + metrics.widthPixels + "x" + metrics.heightPixels
                        + "; capture was " + width + "x" + height);
        if (metrics.widthPixels > 0 && metrics.heightPixels > 0) {
            changeCaptureFormat(metrics.widthPixels, metrics.heightPixels, 15);
        }"""
    if previous_display_metrics in text:
        text = text.replace(previous_display_metrics, logged_display_metrics, 1)

    return ensure_rotation_fields(ensure_helpers(text))


def ensure_rotation_fields(text):
    additions = []
    if "private MediaProjection.Callback registeredMediaProjectionCallback;" not in text:
        raise SystemExit("Could not locate registered MediaProjection callback field")
    if "private int lastGoodCaptureWidth;" not in text:
        additions.append("    private int lastGoodCaptureWidth;")
        additions.append("    private int lastGoodCaptureHeight;")
    if "private volatile int platformCaptureWidth;" not in text:
        additions.append("    private volatile int platformCaptureWidth;")
        additions.append("    private volatile int platformCaptureHeight;")
    if "private int pendingCaptureWidth;" not in text:
        additions.append("    private int pendingCaptureWidth;")
        additions.append("    private int pendingCaptureHeight;")
        additions.append("    private int rotationResizeAttempts;")
    if "private int rotationDiagnosticFramesRemaining;" not in text:
        additions.append("    private int rotationDiagnosticFramesRemaining;")
    if "private int rotatedCaptureGeneration;" not in text:
        additions.append("    private int rotatedCaptureGeneration;")
    if additions:
        anchor = "    private MediaProjection.Callback registeredMediaProjectionCallback;\n"
        text = text.replace(anchor, anchor + "\n".join(additions) + "\n", 1)
    if "platformCaptureWidth = newWidth;" not in text:
        old = """                if (newWidth <= 0 || newHeight <= 0) return;
                if (newWidth == width && newHeight == height) return;"""
        new = """                if (newWidth <= 0 || newHeight <= 0) return;
                platformCaptureWidth = newWidth;
                platformCaptureHeight = newHeight;
                if (newWidth == width && newHeight == height) return;"""
        if old not in text:
            raise SystemExit("Could not record MediaProjection captured-content size")
        text = text.replace(old, new, 1)
    started_variants = [
        (
            """        android.util.Log.i("InstantMirror.Capture",
                timestamp() + " Capturer started at " + width + "x" + height);""",
            """        lastGoodCaptureWidth = width;
        lastGoodCaptureHeight = height;
        android.util.Log.i("InstantMirror.Capture",
                timestamp() + " Capturer started at " + width + "x" + height);""",
        ),
        (
            """        instantMirrorCaptureLog(
                timestamp() + " Capturer started at " + width + "x" + height);""",
            """        lastGoodCaptureWidth = width;
        lastGoodCaptureHeight = height;
        instantMirrorCaptureLog(
                timestamp() + " Capturer started at " + width + "x" + height);""",
        ),
    ]
    if "lastGoodCaptureWidth = width;" in text and "Capturer started at" in text:
        return text
    for started, started_with_size in started_variants:
        if started in text and started_with_size not in text:
            return text.replace(started, started_with_size, 1)
    if "Capturer started at" in text and "lastGoodCaptureWidth = width;" not in text:
        raise SystemExit("Could not record the initial capture size")
    return text


def upgrade_v1_safe_resize_patch(text):
    """Upgrade the 1.0.26/1.0.27 cache that already detaches the Surface."""
    if RESIZE_V1 not in text:
        raise SystemExit(
            "Cached flutter_webrtc capturer has the previous safe-resize patch, "
            "but resizeVirtualDisplay() did not match that layout."
        )
    text = text.replace(RESIZE_V1, RESIZE_NEW, 1)
    if ONFRAME_V1 not in text:
        raise SystemExit(
            "Cached flutter_webrtc capturer has the previous safe-resize patch, "
            "but onFrame() did not match that layout."
        )
    text = text.replace(ONFRAME_V1, ONFRAME_NEW, 1)
    return ensure_rotation_fields(text)


DEFERRED_RESIZE_HELPERS = """    private void scheduleRotationResize(int newWidth, int newHeight) {
        // instantMirrorRotationDiagnostics:
        if (newWidth <= 0 || newHeight <= 0 || surfaceTextureHelper == null) return;
        final int previousAttempts = rotationResizeAttempts;
        final int previousPendingWidth = pendingCaptureWidth;
        final int previousPendingHeight = pendingCaptureHeight;
        pendingCaptureWidth = newWidth;
        pendingCaptureHeight = newHeight;
        rotationResizeAttempts = 0;
        rotationDiagnosticFramesRemaining = 45;
        android.util.Log.i("InstantMirror.Capture",
                timestamp() + " Deferred rotation resize until the in-flight texture frame is released: "
                        + width + "x" + height + " -> " + newWidth + "x" + newHeight
                        + "; frames=" + numCapturedFrames
                        + "; textureInUse=" + surfaceTextureHelper.isTextureInUse()
                        + "; previousPending=" + previousPendingWidth + "x" + previousPendingHeight
                        + "; rotationResizeAttempts reset from " + previousAttempts + " to 0");
        surfaceTextureHelper.getHandler().removeCallbacks(applyPendingRotationResize);
        surfaceTextureHelper.getHandler().removeCallbacks(attachRotatedCaptureSurface);
        surfaceTextureHelper.getHandler().post(applyPendingRotationResize);
    }

    private final Runnable applyPendingRotationResize = new Runnable() {
        @Override
        public void run() {
            applyPendingRotationResize();
        }
    };

    private void applyPendingRotationResize() {
        // instantMirrorDeferredRotationResize:
        // SurfaceTextureHelper delivers one texture frame at a time. onFrame()
        // runs while that frame is still in use, and the MediaProjection resize
        // callback can also arrive before the frame is released. Changing the
        // VirtualDisplay Surface or buffer size in either window stops later
        // frames, which paints the Windows receiver black after rotation.
        if (isDisposed || isStopped || surfaceTextureHelper == null || mediaProjection == null) {
            return;
        }
        final int newWidth = pendingCaptureWidth;
        final int newHeight = pendingCaptureHeight;
        if (newWidth <= 0 || newHeight <= 0) return;
        if (surfaceTextureHelper.isTextureInUse() && rotationResizeAttempts < 40) {
            rotationResizeAttempts++;
            if (rotationResizeAttempts == 1 || rotationResizeAttempts % 10 == 0) {
                android.util.Log.i("InstantMirror.Capture",
                        timestamp() + " Waiting to resize capture until the current texture frame is released; attempt="
                                + rotationResizeAttempts + "; frames=" + numCapturedFrames
                                + "; pending=" + newWidth + "x" + newHeight
                                + "; textureInUse=true");
            }
            surfaceTextureHelper.getHandler().postDelayed(applyPendingRotationResize, 16);
            return;
        }
        if (surfaceTextureHelper.isTextureInUse()) {
            android.util.Log.w("InstantMirror.Capture",
                    timestamp() + " Texture frame stayed in use; applying rotation resize anyway"
                            + "; attempts=" + rotationResizeAttempts
                            + "; pending=" + newWidth + "x" + newHeight);
        }
        android.util.Log.i("InstantMirror.Capture",
                timestamp() + " Applying deferred rotation resize: "
                        + width + "x" + height + " -> " + newWidth + "x" + newHeight
                        + "; lastGood=" + lastGoodCaptureWidth + "x" + lastGoodCaptureHeight
                        + "; textureInUse=" + surfaceTextureHelper.isTextureInUse()
                        + "; attempts=" + rotationResizeAttempts
                        + "; frames=" + numCapturedFrames);
        synchronized (OrientationAwareScreenCapturer.this) {
            if (isDisposed || isStopped || surfaceTextureHelper == null || mediaProjection == null) {
                return;
            }
            width = newWidth;
            height = newHeight;
            oldWidth = newWidth;
            oldHeight = newHeight;
            if (virtualDisplay == null) {
                createVirtualDisplay();
            } else if (newWidth != lastGoodCaptureWidth || newHeight != lastGoodCaptureHeight) {
                resizeVirtualDisplay();
            } else {
                android.util.Log.i("InstantMirror.Capture",
                        timestamp() + " Skipped VirtualDisplay resize because capture is already "
                                + lastGoodCaptureWidth + "x" + lastGoodCaptureHeight);
            }
        }
    }

"""

STABLE_CALLBACK_RESIZE = """                if (newWidth == width && newHeight == height) return;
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
                }"""

STABLE_CALLBACK_SCHEDULE = """                if (newWidth == width && newHeight == height) return;
                // SurfaceTextureHelper allows only one frame in flight. Resizing
                // VirtualDisplay during onFrame(), or while that frame is still
                // retained, abandons the buffer and the Windows view goes black.
                scheduleRotationResize(newWidth, newHeight);"""

STABLE_CHANGE_FORMAT = """            // Keep VirtualDisplay and SurfaceTexture changes on the capture thread.
            // Run inline when already on that thread; otherwise dispatch synchronously.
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

STABLE_ONFRAME_RESIZE = """            changeCaptureFormat(newW, newH, 15);
        } else if (numCapturedFrames == 1 || numCapturedFrames % 120 == 0) {
            android.util.Log.i("InstantMirror.Capture",
                    timestamp() + " Captured frame #" + numCapturedFrames + " "
                            + frame.getBuffer().getWidth() + "x"
                            + frame.getBuffer().getHeight()
                            + "; capture format " + width + "x" + height);
        }
        capturerObserver.onFrameCaptured(frame);"""

DEFERRED_ONFRAME_RESIZE = """            // Deliver this frame before resizing. The helper cannot accept the
            // next frame until this one is released.
            capturerObserver.onFrameCaptured(frame);
            scheduleRotationResize(newW, newH);
            return;
        } else if (numCapturedFrames == 1 || numCapturedFrames % 120 == 0) {
            android.util.Log.i("InstantMirror.Capture",
                    timestamp() + " Captured frame #" + numCapturedFrames + " "
                            + frame.getBuffer().getWidth() + "x"
                            + frame.getBuffer().getHeight()
                            + "; capture format " + width + "x" + height);
        }
        capturerObserver.onFrameCaptured(frame);"""

CURRENT_SCHEDULE_RESIZE = """    private void scheduleRotationResize(int newWidth, int newHeight) {
        if (newWidth <= 0 || newHeight <= 0 || surfaceTextureHelper == null) return;
        pendingCaptureWidth = newWidth;
        pendingCaptureHeight = newHeight;
        rotationResizeAttempts = 0;
        android.util.Log.i("InstantMirror.Capture",
                timestamp() + " Deferred rotation resize until the in-flight texture frame is released: "
                        + width + "x" + height + " -> " + newWidth + "x" + newHeight
                        + "; frames=" + numCapturedFrames);
        surfaceTextureHelper.getHandler().removeCallbacks(applyPendingRotationResize);
        surfaceTextureHelper.getHandler().removeCallbacks(attachRotatedCaptureSurface);
        surfaceTextureHelper.getHandler().post(applyPendingRotationResize);
    }"""

DIAGNOSTIC_SCHEDULE_RESIZE = """    private void scheduleRotationResize(int newWidth, int newHeight) {
        // instantMirrorRotationDiagnostics:
        if (newWidth <= 0 || newHeight <= 0 || surfaceTextureHelper == null) return;
        final int previousAttempts = rotationResizeAttempts;
        final int previousPendingWidth = pendingCaptureWidth;
        final int previousPendingHeight = pendingCaptureHeight;
        pendingCaptureWidth = newWidth;
        pendingCaptureHeight = newHeight;
        rotationResizeAttempts = 0;
        rotationDiagnosticFramesRemaining = 45;
        android.util.Log.i("InstantMirror.Capture",
                timestamp() + " Deferred rotation resize until the in-flight texture frame is released: "
                        + width + "x" + height + " -> " + newWidth + "x" + newHeight
                        + "; frames=" + numCapturedFrames
                        + "; textureInUse=" + surfaceTextureHelper.isTextureInUse()
                        + "; previousPending=" + previousPendingWidth + "x" + previousPendingHeight
                        + "; rotationResizeAttempts reset from " + previousAttempts + " to 0");
        surfaceTextureHelper.getHandler().removeCallbacks(applyPendingRotationResize);
        surfaceTextureHelper.getHandler().removeCallbacks(attachRotatedCaptureSurface);
        surfaceTextureHelper.getHandler().post(applyPendingRotationResize);
    }"""

CURRENT_APPLY_WAIT = """            if (rotationResizeAttempts == 1 || rotationResizeAttempts % 10 == 0) {
                android.util.Log.i("InstantMirror.Capture",
                        timestamp() + " Waiting to resize capture until the current texture frame is released; attempt="
                                + rotationResizeAttempts + "; frames=" + numCapturedFrames);
            }
            surfaceTextureHelper.getHandler().postDelayed(applyPendingRotationResize, 16);
            return;
        }
        if (surfaceTextureHelper.isTextureInUse()) {
            android.util.Log.w("InstantMirror.Capture",
                    timestamp() + " Texture frame stayed in use; applying rotation resize anyway");
        }
        synchronized (OrientationAwareScreenCapturer.this) {"""

DIAGNOSTIC_APPLY_WAIT = """            if (rotationResizeAttempts == 1 || rotationResizeAttempts % 10 == 0) {
                android.util.Log.i("InstantMirror.Capture",
                        timestamp() + " Waiting to resize capture until the current texture frame is released; attempt="
                                + rotationResizeAttempts + "; frames=" + numCapturedFrames
                                + "; pending=" + newWidth + "x" + newHeight
                                + "; textureInUse=true");
            }
            surfaceTextureHelper.getHandler().postDelayed(applyPendingRotationResize, 16);
            return;
        }
        if (surfaceTextureHelper.isTextureInUse()) {
            android.util.Log.w("InstantMirror.Capture",
                    timestamp() + " Texture frame stayed in use; applying rotation resize anyway"
                            + "; attempts=" + rotationResizeAttempts
                            + "; pending=" + newWidth + "x" + newHeight);
        }
        android.util.Log.i("InstantMirror.Capture",
                timestamp() + " Applying deferred rotation resize: "
                        + width + "x" + height + " -> " + newWidth + "x" + newHeight
                        + "; lastGood=" + lastGoodCaptureWidth + "x" + lastGoodCaptureHeight
                        + "; textureInUse=" + surfaceTextureHelper.isTextureInUse()
                        + "; attempts=" + rotationResizeAttempts
                        + "; frames=" + numCapturedFrames);
        synchronized (OrientationAwareScreenCapturer.this) {"""

CURRENT_APPLY_SKIP = """            if (virtualDisplay == null) {
                createVirtualDisplay();
            } else if (newWidth != lastGoodCaptureWidth || newHeight != lastGoodCaptureHeight) {
                resizeVirtualDisplay();
            }
        }
    }"""

DIAGNOSTIC_APPLY_SKIP = """            if (virtualDisplay == null) {
                createVirtualDisplay();
            } else if (newWidth != lastGoodCaptureWidth || newHeight != lastGoodCaptureHeight) {
                resizeVirtualDisplay();
            } else {
                android.util.Log.i("InstantMirror.Capture",
                        timestamp() + " Skipped VirtualDisplay resize because capture is already "
                                + lastGoodCaptureWidth + "x" + lastGoodCaptureHeight);
            }
        }
    }"""

CURRENT_ONFRAME_ROTATION = """            scheduleRotationResize(newW, newH);
            return;
        } else if (numCapturedFrames == 1 || numCapturedFrames % 120 == 0) {
            android.util.Log.i("InstantMirror.Capture",
                    timestamp() + " Captured frame #" + numCapturedFrames + " "
                            + frame.getBuffer().getWidth() + "x"
                            + frame.getBuffer().getHeight()
                            + "; capture format " + width + "x" + height);
        }"""

DIAGNOSTIC_ONFRAME_ROTATION = """            rotationDiagnosticFramesRemaining = 45;
            scheduleRotationResize(newW, newH);
            return;
        } else if (rotationDiagnosticFramesRemaining > 0
                || numCapturedFrames == 1
                || numCapturedFrames % 30 == 0) {
            if (rotationDiagnosticFramesRemaining > 0) {
                rotationDiagnosticFramesRemaining--;
            }
            android.util.Log.i("InstantMirror.Capture",
                    timestamp() + " Captured frame #" + numCapturedFrames + " "
                            + frame.getBuffer().getWidth() + "x"
                            + frame.getBuffer().getHeight()
                            + "; rotated=" + frame.getRotatedWidth() + "x"
                            + frame.getRotatedHeight()
                            + "; capture format " + width + "x" + height
                            + "; pending=" + pendingCaptureWidth + "x" + pendingCaptureHeight
                            + "; textureInUse=" + (surfaceTextureHelper != null
                                    && surfaceTextureHelper.isTextureInUse())
                            + "; remainingDiag=" + rotationDiagnosticFramesRemaining);
        }"""


CAPTURE_LOG_HELPERS = """    private static final java.util.ArrayList<String> INSTANT_MIRROR_CAPTURE_LOGS =
            new java.util.ArrayList<String>();

    public static java.util.ArrayList<String> drainInstantMirrorCaptureLogs() {
        synchronized (INSTANT_MIRROR_CAPTURE_LOGS) {
            java.util.ArrayList<String> copy =
                    new java.util.ArrayList<String>(INSTANT_MIRROR_CAPTURE_LOGS);
            INSTANT_MIRROR_CAPTURE_LOGS.clear();
            return copy;
        }
    }

    private static void rememberCaptureLog(String message) {
        synchronized (INSTANT_MIRROR_CAPTURE_LOGS) {
            INSTANT_MIRROR_CAPTURE_LOGS.add(message);
            while (INSTANT_MIRROR_CAPTURE_LOGS.size() > 300) {
                INSTANT_MIRROR_CAPTURE_LOGS.remove(0);
            }
        }
    }

    private void instantMirrorCaptureLog(String message) {
        android.util.Log.i("InstantMirror.Capture", message);
        rememberCaptureLog(message);
    }

    private void instantMirrorCaptureWarn(String message) {
        android.util.Log.w("InstantMirror.Capture", message);
        rememberCaptureLog(message);
    }

    private void instantMirrorCaptureError(String message, Throwable error) {
        android.util.Log.e("InstantMirror.Capture", message, error);
        rememberCaptureLog(message + "; error=" + error);
    }

"""


def ensure_rotation_diagnostics(text):
    text = ensure_rotation_fields(text)
    if CURRENT_SCHEDULE_RESIZE in text:
        text = text.replace(CURRENT_SCHEDULE_RESIZE, DIAGNOSTIC_SCHEDULE_RESIZE, 1)
    if CURRENT_APPLY_WAIT in text:
        text = text.replace(CURRENT_APPLY_WAIT, DIAGNOSTIC_APPLY_WAIT, 1)
    if CURRENT_APPLY_SKIP in text:
        text = text.replace(CURRENT_APPLY_SKIP, DIAGNOSTIC_APPLY_SKIP, 1)
    if CURRENT_ONFRAME_ROTATION in text:
        text = text.replace(CURRENT_ONFRAME_ROTATION, DIAGNOSTIC_ONFRAME_ROTATION, 1)
    if "drainInstantMirrorCaptureLogs" not in text:
        text = text.replace(
            'android.util.Log.i("InstantMirror.Capture",',
            "instantMirrorCaptureLog(",
        )
        text = text.replace(
            'android.util.Log.w("InstantMirror.Capture",',
            "instantMirrorCaptureWarn(",
        )
        text = text.replace(
            'android.util.Log.e("InstantMirror.Capture",',
            "instantMirrorCaptureError(",
        )
        anchor = "    private boolean isDeviceOrientationPortrait() {\n"
        if anchor not in text:
            raise SystemExit("Could not locate orientation helper for capture log bridge")
        text = text.replace(anchor, CAPTURE_LOG_HELPERS + anchor, 1)
    if DIAGNOSTICS_MARKER not in text:
        raise SystemExit("Could not add Android rotation pipeline diagnostics")
    if "drainInstantMirrorCaptureLogs" not in text:
        raise SystemExit("Could not add Android capture log bridge")
    return text


def ensure_deferred_resize(text):
    text = ensure_rotation_fields(text)
    if "private void scheduleRotationResize(" not in text:
        anchor = "    private boolean isDeviceOrientationPortrait() {\n"
        if anchor not in text:
            raise SystemExit("Could not locate orientation helper for deferred rotation resize")
        text = text.replace(anchor, DEFERRED_RESIZE_HELPERS + anchor, 1)
    if STABLE_CALLBACK_RESIZE in text:
        text = text.replace(STABLE_CALLBACK_RESIZE, STABLE_CALLBACK_SCHEDULE, 1)
    if STABLE_CHANGE_FORMAT in text:
        text = text.replace(STABLE_CHANGE_FORMAT, CHANGE_FORMAT_NEW, 1)
    if STABLE_ONFRAME_RESIZE in text:
        text = text.replace(STABLE_ONFRAME_RESIZE, DEFERRED_ONFRAME_RESIZE, 1)
    stop_anchors = [
        """        android.util.Log.i("InstantMirror.Capture",
                timestamp() + " Capturer stopped after " + numCapturedFrames + " frames");
""",
        """        instantMirrorCaptureLog(
                timestamp() + " Capturer stopped after " + numCapturedFrames + " frames");
""",
    ]
    cancel_pending_blocks = [
        """        android.util.Log.i("InstantMirror.Capture",
                timestamp() + " Capturer stopped after " + numCapturedFrames + " frames");
        if (surfaceTextureHelper != null) {
            surfaceTextureHelper.getHandler().removeCallbacks(applyPendingRotationResize);
            surfaceTextureHelper.getHandler().removeCallbacks(attachRotatedCaptureSurface);
        }
""",
        """        instantMirrorCaptureLog(
                timestamp() + " Capturer stopped after " + numCapturedFrames + " frames");
        if (surfaceTextureHelper != null) {
            surfaceTextureHelper.getHandler().removeCallbacks(applyPendingRotationResize);
            surfaceTextureHelper.getHandler().removeCallbacks(attachRotatedCaptureSurface);
        }
""",
    ]
    if "Capturer stopped after" in text and not any(
            block in text for block in cancel_pending_blocks):
        replaced = False
        for stop_anchor, cancel_pending in zip(stop_anchors, cancel_pending_blocks):
            if stop_anchor in text:
                text = text.replace(stop_anchor, cancel_pending, 1)
                replaced = True
                break
        if not replaced:
            raise SystemExit("Could not locate capturer stop log for deferred resize cleanup")
    if PREVIOUS_STABLE_PATCH_MARKER in text:
        text = text.replace(PREVIOUS_STABLE_PATCH_MARKER, PATCH_MARKER)
    text = ensure_recreated_rotated_capture(text)
    return text


def ensure_recreated_rotated_capture(text):
    """Replace the v1.0.29 resize path that kept frame callbacks but sent blank frames."""
    text = ensure_rotation_fields(text)
    if RECREATE_MARKER not in text:
        start = text.find("    private void resizeVirtualDisplay() {")
        end = text.find("    private void updateSurfaceTextureSize() {")
        if start < 0 or end < 0 or end <= start:
            raise SystemExit("Could not locate VirtualDisplay resize block for rotated capture recreate")
        replacement = RESIZE_NEW
        if "instantMirrorCaptureLog(" in text:
            replacement = replacement.replace(
                'android.util.Log.i("InstantMirror.Capture",',
                "instantMirrorCaptureLog(",
            ).replace(
                'android.util.Log.e("InstantMirror.Capture",',
                "instantMirrorCaptureError(",
            )
        text = text[:start] + replacement + "\n\n" + text[end:]
    old_cancel = """        surfaceTextureHelper.getHandler().removeCallbacks(applyPendingRotationResize);
        surfaceTextureHelper.getHandler().post(applyPendingRotationResize);"""
    new_cancel = """        surfaceTextureHelper.getHandler().removeCallbacks(applyPendingRotationResize);
        surfaceTextureHelper.getHandler().removeCallbacks(attachRotatedCaptureSurface);
        surfaceTextureHelper.getHandler().post(applyPendingRotationResize);"""
    if old_cancel in text:
        text = text.replace(old_cancel, new_cancel)
    stop_old = """            surfaceTextureHelper.getHandler().removeCallbacks(applyPendingRotationResize);
        }"""
    stop_new = """            surfaceTextureHelper.getHandler().removeCallbacks(applyPendingRotationResize);
            surfaceTextureHelper.getHandler().removeCallbacks(attachRotatedCaptureSurface);
        }"""
    if "removeCallbacks(attachRotatedCaptureSurface)" not in text.split("Capturer stopped after", 1)[-1][:500]:
        if stop_old not in text:
            raise SystemExit("Could not cancel rotated capture attach when the capturer stops")
        text = text.replace(stop_old, stop_new, 1)
    if RECREATE_MARKER not in text or "private int rotatedCaptureGeneration;" not in text:
        raise SystemExit("Could not recreate capture surfaces after rotation")
    return text


def upgrade_stable_rotation_patch(text):
    """Upgrade the 1.0.27 cache that still resizes while a frame is in flight."""
    if "scheduleRotationResize" in text and PATCH_MARKER in text:
        return text
    return ensure_deferred_resize(ensure_helpers(text))


def assert_patched(text):
    required = [
        PATCH_MARKER,
        "private String timestamp()",
        "numCapturedFrames++",
        "virtualDisplay.setSurface(null)",
        "InstantMirror.Capture",
        "platformCaptureWidth",
        "Ignoring stale display metrics after platform resize",
        "Restored VirtualDisplay Surface at",
        "scheduleRotationResize",
        "isTextureInUse",
        "Deferred rotation resize until the in-flight texture frame is released",
        "lastGoodCaptureWidth = width;",
        "removeCallbacks(applyPendingRotationResize)",
        DIAGNOSTICS_MARKER,
        "rotationResizeAttempts reset from",
        "Applying deferred rotation resize",
        "rotationDiagnosticFramesRemaining",
        "drainInstantMirrorCaptureLogs",
        RECREATE_MARKER,
        "private int rotatedCaptureGeneration;",
        "attachRotatedCaptureSurface",
        "Released VirtualDisplay before rotated capture",
        "texture size published",
    ]
    missing = [item for item in required if item not in text]
    if missing:
        raise SystemExit(
            "Android capturer patch was incomplete; missing: " + ", ".join(missing)
        )
    if COALESCING_MARKER in text:
        raise SystemExit(
            "Android capturer patch left the previous coalescing onFrame() block in place."
        )


AUDIO_PROJECTION_MARKER = "instantMirrorPlaybackAudioProjection"
AUDIO_BUFFER_MARKER = "instantMirrorPlaybackAudioBuffer"
HANDLER_SOURCE = Path(
    "android/src/main/java/com/cloudwebrtc/webrtc/MethodCallHandlerImpl.java"
)
PLAYBACK_AUDIO_SOURCE = Path(
    "android/src/main/java/com/cloudwebrtc/webrtc/InstantMirrorPlaybackAudio.java"
)


def apply_playback_audio_patch(package):
    helper_src = Path(__file__).resolve().parent.parent / "platform" / "android" / "InstantMirrorPlaybackAudio.java"
    if not helper_src.exists():
        raise SystemExit(f"Missing playback audio helper: {helper_src}")
    helper_dst = package / PLAYBACK_AUDIO_SOURCE
    helper_dst.write_text(helper_src.read_text(encoding="utf-8"), encoding="utf-8")

    capturer = package / RELATIVE_SOURCE
    capturer_text = capturer.read_text(encoding="utf-8")
    if AUDIO_PROJECTION_MARKER not in capturer_text:
        field_anchor = "    private MediaProjection mediaProjection;\n"
        if field_anchor not in capturer_text:
            raise SystemExit("Could not locate MediaProjection field for playback audio")
        capturer_text = capturer_text.replace(
            field_anchor,
            field_anchor
            + "    private static volatile MediaProjection instantMirrorActiveMediaProjection; // "
            + AUDIO_PROJECTION_MARKER
            + "\n",
            1,
        )
        projection_anchor = """        mediaProjection = mediaProjectionManager.getMediaProjection(
                Activity.RESULT_OK, mediaProjectionPermissionResultData);
"""
        if projection_anchor not in capturer_text:
            raise SystemExit("Could not locate MediaProjection creation for playback audio")
        capturer_text = capturer_text.replace(
            projection_anchor,
            projection_anchor + "        instantMirrorActiveMediaProjection = mediaProjection;\n",
            1,
        )
        stop_anchor = """                    mediaProjection.stop();
                    mediaProjection = null;
"""
        if stop_anchor not in capturer_text:
            raise SystemExit("Could not locate MediaProjection stop for playback audio")
        capturer_text = capturer_text.replace(
            stop_anchor,
            stop_anchor + "                    instantMirrorActiveMediaProjection = null;\n",
            1,
        )
        getter_anchor = "    private boolean isDeviceOrientationPortrait() {\n"
        if getter_anchor not in capturer_text:
            raise SystemExit("Could not locate capturer helper for playback audio getter")
        capturer_text = capturer_text.replace(
            getter_anchor,
            """    public static MediaProjection instantMirrorMediaProjection() {
        return instantMirrorActiveMediaProjection;
    }

"""
            + getter_anchor,
            1,
        )
        capturer.write_text(capturer_text, encoding="utf-8")

    handler = package / HANDLER_SOURCE
    handler_text = handler.read_text(encoding="utf-8")
    if AUDIO_BUFFER_MARKER not in handler_text:
        callback_anchor = "    audioDeviceModuleBuilder.setSamplesReadyCallback(recordSamplesReadyCallbackAdapter);\n"
        if callback_anchor not in handler_text:
            raise SystemExit("Could not locate flutter_webrtc audio device builder")
        handler_text = handler_text.replace(
            callback_anchor,
            """    // instantMirrorPlaybackAudioBuffer: replace microphone samples with phone
    // playback audio and disable speech processing that would damage media sound.
    audioDeviceModuleBuilder
            .setUseHardwareAcousticEchoCanceler(false)
            .setUseHardwareNoiseSuppressor(false)
            .setAudioBufferCallback(InstantMirrorPlaybackAudio.audioBufferCallback());
"""
            + callback_anchor,
            1,
        )
        handler.write_text(handler_text, encoding="utf-8")

    capturer_text = capturer.read_text(encoding="utf-8")
    handler_text = handler.read_text(encoding="utf-8")
    missing = []
    if AUDIO_PROJECTION_MARKER not in capturer_text or "instantMirrorMediaProjection()" not in capturer_text:
        missing.append("capturer MediaProjection accessor")
    if AUDIO_BUFFER_MARKER not in handler_text:
        missing.append("audio buffer callback")
    if not helper_dst.exists():
        missing.append("InstantMirrorPlaybackAudio.java")
    if missing:
        raise SystemExit("Playback audio patch was incomplete; missing: " + ", ".join(missing))
    print(f"Applied Android playback audio patch in {package}")


def main():
    package = locate_package()
    source = package / RELATIVE_SOURCE
    text = source.read_text(encoding="utf-8")
    if PATCH_MARKER in text:
        repaired = ensure_rotation_diagnostics(ensure_deferred_resize(text))
        if repaired != text:
            assert_patched(repaired)
            source.write_text(repaired, encoding="utf-8")
            print(f"Repaired cached Android rotation patch in {source}")
        else:
            print("flutter_webrtc Android rotation patch already applied")
        apply_playback_audio_patch(package)
        return

    if PREVIOUS_STABLE_PATCH_MARKER in text:
        text = ensure_rotation_diagnostics(upgrade_stable_rotation_patch(text))
        assert_patched(text)
        source.write_text(text, encoding="utf-8")
        print(f"Upgraded cached Android rotation patch in {source}")
        apply_playback_audio_patch(package)
        return

    if PREVIOUS_SAFE_PATCH_MARKER in text:
        text = ensure_rotation_diagnostics(
            ensure_deferred_resize(upgrade_v1_safe_resize_patch(text))
        )
        assert_patched(text)
        source.write_text(text, encoding="utf-8")
        print(f"Upgraded cached Android rotation patch in {source}")
        apply_playback_audio_patch(package)
        return

    if PREVIOUS_PATCH_MARKER in text:
        text = ensure_rotation_diagnostics(ensure_deferred_resize(upgrade_previous_patch(text)))
        assert_patched(text)
        source.write_text(text, encoding="utf-8")
        print(f"Upgraded cached Android rotation patch in {source}")
        apply_playback_audio_patch(package)
        return


    required = {
        "REGISTER_OLD": REGISTER_OLD,
        "UNREGISTER_OLD": UNREGISTER_OLD,
        "CREATE_OLD": CREATE_OLD,
        "CHANGE_FORMAT_OLD": CHANGE_FORMAT_OLD,
        "ONFRAME_OLD": ONFRAME_OLD,
        "RESIZE_OLD": RESIZE_OLD,
        "STOP_OLD": STOP_OLD,
    }
    missing = [name for name, snippet in required.items() if snippet not in text]
    if missing:
        raise SystemExit(
            "flutter_webrtc Android capturer source did not match the expected 1.8.0 layout; "
            "refusing to apply a partial patch. Missing snippets: " + ", ".join(missing)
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
        field_anchor
        + "    private MediaProjection.Callback registeredMediaProjectionCallback;\n"
        + "    private int lastGoodCaptureWidth;\n"
        + "    private int lastGoodCaptureHeight;\n"
        + "    private volatile int platformCaptureWidth;\n"
        + "    private volatile int platformCaptureHeight;\n"
        + "    private int pendingCaptureWidth;\n"
        + "    private int pendingCaptureHeight;\n"
        + "    private int rotationResizeAttempts;\n"
        + "    private int rotationDiagnosticFramesRemaining;\n",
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
    text = text.replace(ONFRAME_OLD, ONFRAME_NEW, 1)
    text = text.replace(RESIZE_OLD, RESIZE_NEW, 1)
    text = text.replace(STOP_OLD, STOP_NEW, 1)

    stop_anchor = "        isStopped = true;\n"
    # Display listener cleanup still belongs in stopCapture; logging was inserted above.
    listener_cleanup_anchor = """        isStopped = true;
        android.util.Log.i("InstantMirror.Capture",
                timestamp() + " Capturer stopped after " + numCapturedFrames + " frames");
"""
    if listener_cleanup_anchor not in text:
        raise SystemExit("Could not locate capturer stop block")
    text = text.replace(
        listener_cleanup_anchor,
        listener_cleanup_anchor + """        if (displayManager != null && displayListener != null) {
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
        android.util.Log.i("InstantMirror.Capture",
                timestamp() + " Display metrics " + metrics.widthPixels + "x" + metrics.heightPixels
                        + "; capture was " + width + "x" + height);
        if (metrics.widthPixels > 0 && metrics.heightPixels > 0) {
            changeCaptureFormat(metrics.widthPixels, metrics.heightPixels, 15);
        }
    }

""" + orientation_anchor,
        1,
    )
    text = ensure_rotation_diagnostics(ensure_deferred_resize(ensure_helpers(text)))
    assert_patched(text)

    source.write_text(text, encoding="utf-8")
    print(f"Applied Android rotation resize patch to {source}")
    apply_playback_audio_patch(package)

if __name__ == "__main__":
    main()
