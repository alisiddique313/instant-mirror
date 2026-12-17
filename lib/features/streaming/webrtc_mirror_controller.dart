import 'dart:async';

import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../network/connection_service.dart';

class WebRtcMirrorController {
  WebRtcMirrorController(this._connection);

  final ConnectionService _connection;
  final RTCVideoRenderer renderer = RTCVideoRenderer();
  RTCPeerConnection? _peer;
  MediaStream? _captureStream;
  StreamSubscription<Map<String, dynamic>>? _subscription;
  bool _remoteDescriptionSet = false;
  bool _started = false;

  bool get isRunning => _started;

  Future<void> initialize() async {
    await renderer.initialize();
    _subscription ??= _connection.messages.listen(_handleMessage);
  }

  Future<RTCPeerConnection> _createPeer() async {
    final existing = _peer;
    if (existing != null) return existing;

    final peer = await createPeerConnection({
      'iceServers': <Map<String, dynamic>>[],
      'sdpSemantics': 'unified-plan',
    });
    peer.onIceCandidate = (candidate) {
      if (candidate.candidate == null) return;
      _connection.send({
        'type': 'ice_candidate',
        'candidate': candidate.candidate,
        'sdpMid': candidate.sdpMid,
        'sdpMLineIndex': candidate.sdpMLineIndex,
      });
    };
    peer.onTrack = (event) {
      if (event.streams.isNotEmpty) {
        renderer.srcObject = event.streams.first;
      }
    };
    peer.onConnectionState = (state) {
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _started = true;
      } else if (state ==
              RTCPeerConnectionState.RTCPeerConnectionStateDisconnected ||
          state == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
          state == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
        _started = false;
      }
    };
    _peer = peer;
    return peer;
  }

  Future<void> startScreenShare() async {
    final peer = await _createPeer();
    _captureStream = await navigator.mediaDevices.getDisplayMedia({
      'video': true,
      'audio': false,
    });
    for (final track in _captureStream!.getTracks()) {
      await peer.addTrack(track, _captureStream!);
    }
    final offer = await peer.createOffer({
      'offerToReceiveAudio': false,
      'offerToReceiveVideo': false,
    });
    await peer.setLocalDescription(offer);
    _connection.send({
      'type': 'offer',
      'sdp': offer.sdp,
      'sdpType': offer.type,
    });
  }

  Future<void> _handleMessage(Map<String, dynamic> message) async {
    final type = message['type'];
    if (type == 'offer') {
      final peer = await _createPeer();
      await peer.setRemoteDescription(
        RTCSessionDescription(
          message['sdp'] as String?,
          message['sdpType'] as String? ?? 'offer',
        ),
      );
      _remoteDescriptionSet = true;
      final answer = await peer.createAnswer();
      await peer.setLocalDescription(answer);
      _connection.send({
        'type': 'answer',
        'sdp': answer.sdp,
        'sdpType': answer.type,
      });
    } else if (type == 'answer') {
      final peer = _peer;
      if (peer == null) return;
      await peer.setRemoteDescription(
        RTCSessionDescription(
          message['sdp'] as String?,
          message['sdpType'] as String? ?? 'answer',
        ),
      );
      _remoteDescriptionSet = true;
    } else if (type == 'ice_candidate' && _remoteDescriptionSet) {
      final peer = _peer;
      if (peer == null) return;
      await peer.addCandidate(
        RTCIceCandidate(
          message['candidate'] as String?,
          message['sdpMid'] as String?,
          message['sdpMLineIndex'] as int?,
        ),
      );
    } else if (type == 'stop_stream') {
      await stop();
    }
  }

  Future<void> stop() async {
    _started = false;
    for (final track in _captureStream?.getTracks() ?? <MediaStreamTrack>[]) {
      await track.stop();
    }
    await _captureStream?.dispose();
    _captureStream = null;
    await _peer?.close();
    _peer = null;
    _remoteDescriptionSet = false;
    renderer.srcObject = null;
  }

  Future<void> dispose() async {
    _connection.send({'type': 'stop_stream'});
    await stop();
    await _subscription?.cancel();
    _subscription = null;
    await renderer.dispose();
  }
}
