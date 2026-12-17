# Connection protocol

Discovery packet format (UTF-8 JSON over UDP broadcast):

- Port: UDP 47831
- Protocol marker: `instant-mirror/1`
- Probe: `{protocol, type: discover, deviceId}`
- Reply: `{protocol, type: receiver, deviceId, name, port}`
- Signaling port reserved: TCP 47832

Discovery is not authorization. A discovered endpoint must remain untrusted until an explicit Windows approval and authenticated pairing handshake succeed.

The planned WebRTC signaling layer exchanges offer, answer, and ICE candidate messages over the local TCP/WebSocket channel. Media should use WebRTC DTLS-SRTP rather than raw unencrypted screen frames.
