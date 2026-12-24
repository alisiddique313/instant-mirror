# Architecture

## Components

- Flutter UI: shared Android sender and Windows receiver interface.
- Discovery: UDP broadcast probe/reply on port 47831. The phone sends a probe; Windows replies with its device ID, hostname, and TCP signaling port. The reply's source address is the receiver's current LAN address.
- Pairing/signaling: WebSocket server on Windows at TCP port 47832. A first-time phone is placed in a Windows approval queue. Approved phone IDs are persisted using shared preferences.
- Automatic reconnect: Android persists the last receiver ID. When that receiver is rediscovered, the app reconnects; Windows accepts the request only if the phone ID remains trusted.
- Capture: Android's MediaProjection consent is requested through flutter_webrtc. A native foreground service is started after consent, then the capture stream is created. On rotation, the Surface is detached before the SurfaceTexture buffer size changes. The new frame size is published to SurfaceTextureHelper, and a fresh Surface is attached only after that size is visible. Android 13 and older release the VirtualDisplay and create a new one, because resizing the existing display can keep delivering blank frames. Android 14+ keeps the single allowed VirtualDisplay and resizes it before attaching the fresh Surface. MediaProjection `onCapturedContentResize` is authoritative on Android 14+; frame callbacks ignore lagging display metrics until those metrics match the platform size. The resize itself waits until SurfaceTextureHelper has released the in-flight texture frame, because resizing during `onFrame()` stops later frames. If a resize fails, the last working Surface is restored so capture does not stay detached. Android capture and pipeline diagnostics are forwarded to the Windows receiver so a rotation black screen can be matched to capture, transport, or renderer failure.
- Media: WebRTC offer/answer and ICE candidates are exchanged over the local WebSocket. Media uses WebRTC DTLS-SRTP encryption. No STUN/TURN relay is configured; peers must be reachable directly on the LAN. On Android 10+, Instant Mirror also captures phone playback/media audio through the active MediaProjection session and sends it as a separate WebRTC audio track. Microphone voice is not captured. If playback-audio capture is unavailable or denied, screen video still starts. The Windows receiver selects the default speaker, primes WebRTC playout, and plays the remote audio track without rebinding the video renderer. Android 10+ playback capture runs in a media-projection/microphone foreground service so phone media audio can be recorded while the screen is shared.
- Quality: Android presets adjust the outgoing WebRTC video sender's maximum bitrate, frame rate, and resolution down-scaling.
- Releases: every push to `staging` publishes a GitHub prerelease with the staging APK and Windows installer. Staging builds show `staging-1.2.3` in the app title. Official numbered releases are published only from `main`.

## Network behavior

No internet connection or cloud relay is required after both devices are connected to the same LAN. UDP broadcast is the current discovery method. Some hotspots, guest networks, VPNs, and Wi-Fi client-isolation configurations block broadcast or peer-to-peer traffic.

## Platform notes

- Android sender: Android's system MediaProjection consent dialog is mandatory. A foreground service displays an ongoing screen-sharing notification.
- Windows receiver: allow the app through Windows Defender Firewall on Private networks for UDP 47831, TCP 47832, and the app's dynamically allocated UDP media ports. Do not expose receiver ports on Public networks.
- Hotspot: the phone and PC must be clients on the same network and client isolation must be disabled.
- Current signaling uses plain WebSocket on the local network. Do not use it on untrusted networks until cryptographic device authentication and encrypted signaling are implemented.
