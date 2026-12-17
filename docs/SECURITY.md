# Security and privacy

## Implemented protections

- Screen capture starts only after the Android system MediaProjection consent flow.
- Windows explicitly approves first-time phone IDs and can revoke stored trust.
- Discovery packets are treated as discovery hints, not authorization.
- WebRTC media uses DTLS-SRTP encryption.
- Windows firewall guidance limits intended use to Private networks.

## Known limitations before public release

- Signaling currently uses unencrypted local WebSocket (`ws://`).
- Device identity is a persistent random app ID stored in shared preferences, not a hardware-backed key or signed challenge. A malicious device on the same LAN could attempt to spoof an ID.
- No cryptographic pairing challenge, replay protection, or encrypted signaling channel is implemented yet.
- UDP broadcast discovery may fail on networks with client isolation or broadcast filtering.
- Real-device validation is required for Android foreground capture behavior and hotspot compatibility.

Do not use Instant Mirror on an untrusted network. Before a public production release, replace ID-based trust with public-key device identity and authenticated pairing, encrypt signaling, add replay protection, and complete a security review.
