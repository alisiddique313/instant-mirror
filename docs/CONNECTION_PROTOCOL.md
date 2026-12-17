# Connection protocol

## Discovery

UTF-8 JSON packets over UDP broadcast:

- Port: UDP 47831
- Protocol marker: `instant-mirror/1`
- Probe: `{protocol, type: discover, deviceId}`
- Reply: `{protocol, type: receiver, deviceId, name, port}`

The Android client uses the source address of the reply as the current Windows LAN address.

## Pairing and signaling

- Windows accepts WebSocket connections at `ws://<windows-lan-ip>:47832/ws`.
- Phone sends `pair_request` with its persistent app device ID and display name.
- An untrusted ID is queued for explicit Windows approval.
- Windows persists approved IDs and replies with `pair_accepted`; rejected devices receive `pair_rejected`.
- Once paired, signaling messages are `offer`, `answer`, `ice_candidate`, and `stop_stream`.
- Media is carried by a peer-to-peer WebRTC connection, not by the WebSocket.

Discovery is not authorization. However, the current persistent device ID is not a cryptographic credential and the WebSocket signaling transport is not encrypted. Treat pairing as a basic trusted-LAN gate, not protection against an active attacker on the same network.
