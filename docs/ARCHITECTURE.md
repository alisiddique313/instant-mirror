# Architecture

## Components

- Flutter UI: shared Android sender and Windows receiver shell.
- Discovery: UDP broadcast probe/reply on port 47831. Android sends a probe; Windows replies with its local address (the datagram source) and reserved signaling port 47832.
- Signaling: reserved TCP/WebSocket port 47832; not implemented in this bootstrap.
- Capture: Android MediaProjection, initiated only after the user accepts the operating-system capture prompt.
- Media: WebRTC peer connection (DTLS-SRTP media encryption) for low-latency audio/video; integration remains to be implemented.
- Trust: persistent device identity and receiver-side approval state; pairing remains to be implemented.

## Network behavior

No cloud relay or internet service is required for same-LAN operation. mDNS may be added as an additional discovery mechanism; UDP broadcast is the initial discovery path and may be filtered by some hotspot implementations.

## Platform notes

- Android sender: MediaProjection permission and foreground capture service are required by Android.
- Windows receiver: allow the app through Windows Defender Firewall on Private networks. Do not expose receiver ports to Public networks.
- Hotspot: phone and PC must be clients on the same network and client isolation must be disabled.
