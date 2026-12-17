# Security and privacy

- Screen capture must be opt-in and use Android's system MediaProjection consent UI.
- Discovery packets are unauthenticated hints only; they must never grant access.
- Windows must show a clear approval prompt for every new device.
- Persist trusted device identities locally and provide a way to revoke trust.
- WebRTC media uses DTLS-SRTP encryption. Signaling must authenticate the paired device and bind the handshake to the expected identity.
- Bind receiver services only to private/local interfaces where possible. Document Windows Defender Firewall rules and avoid opening ports on Public networks.
- Do not log screen contents, media frames, pairing secrets, or private device keys.

Production release requires implementation and security review of the signaling handshake, key storage, replay protection, revocation, and permission lifecycle.
