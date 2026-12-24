package com.alisiddique.instant_mirror

import android.content.Intent
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "instant_mirror/screen_capture"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    try {
                        val intent = Intent(this, ScreenCaptureService::class.java)
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            startForegroundService(intent)
                        } else {
                            startService(intent)
                        }
                        result.success(true)
                    } catch (error: Exception) {
                        result.error("SCREEN_CAPTURE_SERVICE", error.message, null)
                    }
                }
                "stop" -> {
                    stopService(Intent(this, ScreenCaptureService::class.java))
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "instant_mirror/playback_audio"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    try {
                        val audioClass = Class.forName(
                            "com.cloudwebrtc.webrtc.InstantMirrorPlaybackAudio"
                        )
                        val supported = audioClass
                            .getMethod("isSupported")
                            .invoke(null) as Boolean
                        audioClass
                            .getMethod("setEnabled", Boolean::class.javaPrimitiveType)
                            .invoke(null, supported)
                        result.success(supported)
                    } catch (error: Exception) {
                        result.success(false)
                    }
                }
                "stop" -> {
                    try {
                        val audioClass = Class.forName(
                            "com.cloudwebrtc.webrtc.InstantMirrorPlaybackAudio"
                        )
                        audioClass
                            .getMethod("setEnabled", Boolean::class.javaPrimitiveType)
                            .invoke(null, false)
                    } catch (_: Exception) {
                    }
                    result.success(true)
                }
                "status" -> {
                    try {
                        val audioClass = Class.forName(
                            "com.cloudwebrtc.webrtc.InstantMirrorPlaybackAudio"
                        )
                        val status = audioClass
                            .getMethod("lastStatus")
                            .invoke(null) as String
                        result.success(status)
                    } catch (_: Exception) {
                        result.success("unavailable")
                    }
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "instant_mirror/capture_logs"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "drain" -> {
                    try {
                        val capturer = Class.forName(
                            "com.cloudwebrtc.webrtc.OrientationAwareScreenCapturer"
                        )
                        val logs = capturer
                            .getMethod("drainInstantMirrorCaptureLogs")
                            .invoke(null)
                        result.success(logs)
                    } catch (error: Exception) {
                        result.success(emptyList<String>())
                    }
                }
                else -> result.notImplemented()
            }
        }
    }
}
