import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:flutter/services.dart';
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
  bool _initialized = false;
  final List<RTCIceCandidate> _queuedCandidates = [];

  bool get isRunning => _started;

  Future<void> initialize() async {
    if (_initialized) { return; }
    await renderer.initialize();
    _initialized = true;
    _subscription ??= _connection.messages.listen(_handleMessage);
  }

  Future<RTCPeerConnection> _createPeer() async {
    final existing = _peer;
    if (existing != null) { return existing; }

    final peer = await createPeerConnection({
      'iceServers': <Map<String, dynamic>>[],
      'sdpSemantics': 'unified-plan',
    });
    peer.onIceCandidate = (candidate) {
      if (candidate.candidate == null) { return; }
      _connection.send({
        'type': 'ice_candidate',
        'candidate': candidate.candidate,
        'sdpMid': candidate.sdpMid,
        'sdpMLineIndex': candidate.sdpMLineIndex,
      });
    };
    peer.onTrack = (event) {
      // Some native WebRTC builds deliver an onTrack event without the
      // associated MediaStream in event.streams. Ignoring that event leaves
      // the receiver's renderer permanently black even though ICE connects.
      if (event.track.kind != 'video') {
        return;
      }
      if (event.streams.isNotEmpty) {
        renderer.srcObject = event.streams.first;
        return;
      }

      // Unified-Plan permits streamless tracks. Wrap the track in a local
      // MediaStream so RTCVideoRenderer can render it on Windows.
      unawaited(() async {
        try {
          final remoteStream =
              await createLocalMediaStream('instant-mirror-remote');
          await remoteStream.addTrack(event.track);
          renderer.srcObject = remoteStream;
        } catch (error, stackTrace) {
          // Keep the receiver alive and surface the failure in debug logs.
          // A later onTrack event may still provide a stream association.
          developer.log(
            'Could not attach remote video track: $error',
            name: 'InstantMirror.WebRTC',
            error: error,
            stackTrace: stackTrace,
          );
        }
      }());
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

  Future<void> startScreenShare({
    String quality = 'balanced',
    int width = 1280,
    int height = 720,
  }) async {
    if (Platform.isAndroid) {
      final permissionGranted = await Helper.requestCapturePermission(
        fullScreenOnly: true,
      );
      if (permissionGranted != true) {
        throw StateError('Android screen-capture permission was not granted.');
      }
      await const MethodChannel('instant_mirror/screen_capture')
          .invokeMethod<void>('start');
    }
    final peer = await _createPeer();
    // Keep capture dimensions bounded instead of asking Android to encode the
    // phone's full native resolution (which can be very large on modern phones).
    // The caller swaps width/height for portrait displays. flutter_webrtc's
    // orientation-aware capturer then updates the output when the phone rotates.
    final frameRate = quality == 'low' ? 24 : 30;
    _captureStream = await navigator.mediaDevices.getDisplayMedia({
      'video': {
        'width': {'ideal': width},
        'height': {'ideal': height},
        'frameRate': {'ideal': frameRate, 'max': frameRate},
      },
      'audio': false,
    });
    for (final track in _captureStream!.getTracks()) {
      await peer.addTrack(track, _captureStream!);
    }
    await setQuality(quality);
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

  Future<void> setQuality(String quality) async {
    final peer = _peer;
    if (peer == null) return;

    final senders = await peer.getSenders();
    for (final sender in senders) {
      if (sender.track?.kind != 'video') continue;
      final parameters = sender.parameters;
      final encodings = parameters.encodings;
      if (encodings == null || encodings.isEmpty) continue;

      final encoding = encodings.first;
      switch (quality) {
        case 'low':
          encoding
            ..maxBitrate = 1500000
            ..maxFramerate = 24
            ..scaleResolutionDownBy = 1.0;
          break;
        case 'high':
          encoding
            ..maxBitrate = 8000000
            ..maxFramerate = 30
            ..scaleResolutionDownBy = 1.0;
          break;
        default:
          encoding
            ..maxBitrate = 3500000
            ..maxFramerate = 30
            ..scaleResolutionDownBy = 1.0;
          break;
      }
      parameters.encodings = encodings;
      await sender.setParameters(parameters);
    }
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
      await _flushCandidates(peer);
      final answer = await peer.createAnswer();
      await peer.setLocalDescription(answer);
      _connection.send({
        'type': 'answer',
        'sdp': answer.sdp,
        'sdpType': answer.type,
      });
    } else if (type == 'answer') {
      final peer = _peer;
      if (peer == null) { return; }
      await peer.setRemoteDescription(
        RTCSessionDescription(
          message['sdp'] as String?,
          message['sdpType'] as String? ?? 'answer',
        ),
      );
      _remoteDescriptionSet = true;
      await _flushCandidates(peer);
    } else if (type == 'ice_candidate') {
      final candidate = RTCIceCandidate(
        message['candidate'] as String?,
        message['sdpMid'] as String?,
        message['sdpMLineIndex'] as int?,
      );
      final peer = _peer;
      if (peer == null || !_remoteDescriptionSet) {
        _queuedCandidates.add(candidate);
      } else {
        await peer.addCandidate(candidate);
      }
    } else if (type == 'stop_stream') {
      await stop();
    }
  }

  Future<void> _flushCandidates(RTCPeerConnection peer) async {
    for (final candidate in _queuedCandidates) {
      await peer.addCandidate(candidate);
    }
    _queuedCandidates.clear();
  }

  Future<void> stop() async {
    _started = false;
    for (final track in _captureStream?.getTracks() ?? <MediaStreamTrack>[]) {
      await track.stop();
    }
    await _captureStream?.dispose();
    _captureStream = null;
    if (Platform.isAndroid) {
      try {
        await const MethodChannel('instant_mirror/screen_capture')
            .invokeMethod<void>('stop');
      } on PlatformException {
        // The capture service may already have stopped with the OS projection.
      }
    }
    await _peer?.close();
    _peer = null;
    _remoteDescriptionSet = false;
    _queuedCandidates.clear();
    if (_initialized) { renderer.srcObject = null; }
  }

  Future<void> dispose() async {
    _connection.send({'type': 'stop_stream'});
    await stop();
    await _subscription?.cancel();
    _subscription = null;
    if (_initialized) { await renderer.dispose(); }
    _initialized = false;
  }
}
