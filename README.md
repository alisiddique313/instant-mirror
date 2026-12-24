# Instant Mirror

Instant Mirror is a standalone Flutter application for mirroring an Android phone to a Windows PC over a local Wi-Fi network or phone hotspot. It is designed to work without internet once both devices are connected to the same reachable local network.

## Implemented connection path

- Flutter Android sender and Windows receiver UI.
- UDP broadcast discovery on port 47831.
- Local WebSocket signaling on TCP port 47832.
- Windows approval queue for first-time phones.
- Persistent trusted-device list and revocation on Windows.
- Android remembers the last Windows receiver and attempts to reconnect when it is rediscovered.
- WebRTC offer/answer and ICE candidate exchange.
- Android MediaProjection consent flow and foreground capture notification.
- WebRTC video rendering on Windows, with phone media audio played on the PC speakers.
- Android stream quality presets: Low data, Balanced, and High quality.

## Connection steps

1. Build and start the Windows receiver.
2. Connect the Android phone and Windows PC to the same Wi-Fi or phone hotspot.
3. Start search on Android.
4. Select the discovered Windows PC.
5. Approve the phone on Windows the first time.
6. Accept Android's system screen-capture prompt. The stream then starts.
7. Choose Low data, Balanced, or High quality on Android.
8. Later, Android attempts to reconnect to the last receiver when it is rediscovered. Windows still needs to be running and reachable.

## Build

The repository does not require Android SDK on a low-storage development laptop. GitHub Actions creates the platform folders and builds the Android APK on a cloud runner.

For a local Windows build, install Flutter stable and Visual Studio's C++ desktop workload, then run:

```powershell
flutter create --platforms=android,windows --org com.alisiddique .
flutter pub get
python scripts/patch_flutter_webrtc_windows.py
flutter analyze
flutter test
flutter build windows --release
```

The Android cloud build additionally runs `python scripts/prepare_android.py` to configure the MediaProjection service and local-network permissions.

## Network and security limitations

- No internet relay or cloud server is used. Both devices must be on the same reachable LAN.
- UDP broadcast may be blocked by some phone hotspots, guest Wi-Fi networks, VPNs, or client-isolation settings.
- Windows Defender Firewall must allow Instant Mirror on Private networks for UDP 47831, TCP 47832, and the app's dynamically allocated WebRTC UDP media ports.
- The local WebSocket signaling channel currently uses plain `ws://`; do not use this on an untrusted network. WebRTC encrypts media with DTLS-SRTP, but signaling identity is currently a persistent app-generated device ID rather than a cryptographic identity.
- Android always requires explicit system consent for screen capture. The foreground notification remains visible while sharing.

## Project docs

- [Architecture](docs/ARCHITECTURE.md)
- [Connection protocol](docs/CONNECTION_PROTOCOL.md)
- [Security](docs/SECURITY.md)
- [Implementation status](docs/IMPLEMENTATION_STATUS.md)

## Validation

CI runs Flutter analysis, widget/unit tests, Android APK compilation, and Windows release compilation. A successful cloud build does not replace final real-device testing on the specific Android phone and Windows PC, especially for hotspot discovery and MediaProjection behavior.
