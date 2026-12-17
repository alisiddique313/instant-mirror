# Instant Mirror

Android-to-Windows screen mirroring over a local Wi-Fi network or phone hotspot. Internet access is not required after both devices are on the same reachable LAN.

## Project status

This repository is being initialized. The first implementation milestone establishes the Flutter multi-platform app, local-network discovery/pairing foundation, automated checks, and architecture documentation. A successful CI build is not a substitute for testing on a real Android phone and Windows PC.

## Planned connection flow

1. Start the Windows receiver.
2. Connect the phone and PC to the same Wi-Fi network or phone hotspot.
3. The phone discovers the PC automatically on the local network.
4. The PC asks the user to approve a new phone.
5. The phone becomes a trusted device and can reconnect on later sessions.
6. The user explicitly grants Android's system screen-capture permission before sharing.

## Build

- Windows: install Flutter stable and Visual Studio C++ desktop workload, then run `flutter pub get`, `flutter analyze`, `flutter test`, and `flutter build windows --release`.
- Android: build on GitHub Actions (or a machine with Android SDK) using `flutter build apk --release`. This avoids requiring Android SDK on a low-storage development laptop.

## Important platform limits

Android requires a visible, user-approved MediaProjection prompt for every screen-capture session. The app cannot silently start capturing. Some hotspot implementations block multicast/broadcast or client-to-client traffic; discovery includes a UDP broadcast path, but actual hotspot compatibility must be verified on target devices. The operating system may require the user to enable the hotspot and join it manually.

See [Architecture](docs/ARCHITECTURE.md), [Connection protocol](docs/CONNECTION_PROTOCOL.md), and [Security](docs/SECURITY.md).
