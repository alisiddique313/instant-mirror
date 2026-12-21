import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../network/connection_service.dart';

class WebRtcMirrorController {
  WebRtcMirrorController(this._connection);

  final ConnectionService _connection;
  RTCVideoRenderer _renderer = RTCVideoRenderer();
  RTCVideoRenderer get renderer => _renderer;
  final ValueNotifier<int> rendererRevision = ValueNotifier<int>(0);
  RTCPeerConnection? _peer;
  MediaStream? _captureStream;
  MediaStream? _remoteStream;
  StreamSubscription<Map<String, dynamic>>? _subscription;
  bool _remoteDescriptionSet = false;
  bool _started = false;
  bool _initialized = false;
  final List<RTCIceCandidate> _queuedCandidates = [];
  Stopwatch? _diagnosticClock;
  final List<String> _diagnosticEntries = [];
  int _lastRendererWidth = 0;
  int _lastRendererHeight = 0;
  bool _rendererRecoveryScheduled = false;
  Future<void>? _screenShareStartFuture;
  Timer? _videoWatchdog;
  bool _videoWatchdogCheckInFlight = false;
  int? _lastDecodedVideoFrames;
  DateTime? _lastDecodedFrameAt;
  DateTime? _lastNativeRendererRecoveryAt;
  int _nativeRendererRecoveryAttempts = 0;
  bool _nativeRendererRecoveryInProgress = false;

  String get diagnosticLog => _diagnosticEntries.join('\n');

  void _logDiagnostic(String event) {
    final elapsed = _diagnosticClock?.elapsedMilliseconds;
    final prefix = elapsed == null ? '' : '+${elapsed}ms ';
    final message = '${DateTime.now().toIso8601String()} $prefix$event';
    _diagnosticEntries.add(message);
    if (_diagnosticEntries.length > 120) {
      _diagnosticEntries.removeRange(0, _diagnosticEntries.length - 120);
    }
    developer.log(message, name: 'InstantMirror.Diagnostics');
  }

  bool get isRunning => _started;

  Future<void> initialize() async {
    if (_initialized) { return; }
    await _renderer.initialize();
    _diagnosticClock ??= Stopwatch()..start();
    _configureRendererCallbacks(_renderer);
    _initialized = true;
    _logDiagnostic('Renderer initialized');
    _subscription ??= _connection.messages.listen(_handleMessage);
  }

  void _configureRendererCallbacks(RTCVideoRenderer target) {
    target.addListener(_onRendererValueChanged);
    target.onFirstFrameRendered = () {
      _logDiagnostic('Renderer: native first-frame callback');
    };
    target.onResize = () {
      if (!identical(target, _renderer)) {
        return;
      }
      final width = target.videoWidth;
      final height = target.videoHeight;
      _logDiagnostic('Renderer: video size $width x $height');
      if (width <= 0 || height <= 0) {
        return;
      }
      if (width == _lastRendererWidth && height == _lastRendererHeight) {
        return;
      }
      final hadPreviousSize = _lastRendererWidth > 0 && _lastRendererHeight > 0;
      _lastRendererWidth = width;
      _lastRendererHeight = height;
      if (hadPreviousSize) {
        _logDiagnostic('Renderer: orientation/size changed; scheduling native renderer recreation');
        unawaited(_recoverRendererAfterResize(width, height));
      }
    };
  }

  void _onRendererValueChanged() {
    rendererRevision.value++;
  }

  Future<void> _attachRemoteVideoTrack(MediaStreamTrack track) async {
    try {
      // Preserve the same remote stream and WebRTC track for every renderer
      // recovery. Recreating a texture must never restart Android capture.
      var stream = _remoteStream;
      if (stream == null) {
        stream = await createLocalMediaStream('instant-mirror-remote');
        _remoteStream = stream;
      }
      final alreadyAttached =
          stream.getTracks().any((existing) => existing.id == track.id);
      if (!alreadyAttached) {
        await stream.addTrack(track);
      }
      // Windows needs the actual remote track ID when binding a synthetic
      // MediaStream. Without it, WebRTC can decode inbound frames while the
      // native Flutter texture remains black.
      await renderer.setSrcObject(stream: stream, trackId: track.id);
      _lastDecodedFrameAt ??= DateTime.now();
      _logDiagnostic('Remote video track attached to renderer; track=${track.id}; stream=${stream.id}; texture=${renderer.textureId}; renderVideo=${renderer.renderVideo}');
    } catch (error, stackTrace) {
      developer.log(
        'Could not attach remote video track: $error',
        name: 'InstantMirror.WebRTC',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _recoverRendererAfterResize(int expectedWidth, int expectedHeight) async {
    if (_rendererRecoveryScheduled || !_initialized) {
      return;
    }
    _rendererRecoveryScheduled = true;
    try {
      await Future<void>.delayed(const Duration(milliseconds: 180));
      if (!_initialized ||
          renderer.videoWidth != expectedWidth ||
          renderer.videoHeight != expectedHeight) {
        _logDiagnostic('Renderer recovery skipped; video dimensions changed again');
        return;
      }
      await _recreateNativeRenderer(
        reason: 'orientation changed to ${expectedWidth}x$expectedHeight',
      );
    } catch (error, stackTrace) {
      developer.log(
        'Renderer recovery after resize failed: $error',
        name: 'InstantMirror.WebRTC',
        error: error,
        stackTrace: stackTrace,
      );
      _logDiagnostic('Renderer recovery failed: $error');
    } finally {
      _rendererRecoveryScheduled = false;
    }
  }

  Future<void> _recreateNativeRenderer({required String reason}) async {
    if (!_initialized || _nativeRendererRecoveryInProgress) {
      if (_nativeRendererRecoveryInProgress) {
        _logDiagnostic('Native renderer recreation skipped; another recovery is already running');
      }
      return;
    }

    final stream = _remoteStream;
    if (stream == null || stream.getVideoTracks().isEmpty) {
      _logDiagnostic('Native renderer recreation skipped; remote video track is unavailable');
      return;
    }
    final now = DateTime.now();
    final lastRecovery = _lastNativeRendererRecoveryAt;
    if (lastRecovery != null &&
        now.difference(lastRecovery) < const Duration(seconds: 5)) {
      _logDiagnostic('Native renderer recreation throttled; reason=$reason');
      return;
    }

    _nativeRendererRecoveryInProgress = true;
    final previous = _renderer;
    final replacement = RTCVideoRenderer();
    var replacementIsActive = false;
    _logDiagnostic('Native renderer recreation started; reason=$reason; preserving stream=${stream.id}; tracks=${stream.getVideoTracks().length}');
    try {
      _configureRendererCallbacks(replacement);
      await replacement.initialize();
      if (!_initialized || !identical(_remoteStream, stream)) {
        replacement.removeListener(_onRendererValueChanged);
        await replacement.dispose();
        return;
      }

      // Attach the existing remote stream before publishing the replacement.
      // The peer connection, remote track, and Android capture are not touched.
      final videoTracks = stream.getVideoTracks();
      if (videoTracks.isEmpty) {
        replacement.removeListener(_onRendererValueChanged);
        await replacement.dispose();
        _logDiagnostic('Native renderer recreation aborted; remote video track disappeared');
        return;
      }
      await replacement.setSrcObject(
        stream: stream,
        trackId: videoTracks.first.id,
      );
      if (!_initialized || !identical(_remoteStream, stream)) {
        replacement.removeListener(_onRendererValueChanged);
        await replacement.dispose();
        return;
      }

      _renderer = replacement;
      replacementIsActive = true;
      _lastRendererWidth = replacement.videoWidth;
      _lastRendererHeight = replacement.videoHeight;
      _lastNativeRendererRecoveryAt = DateTime.now();
      _nativeRendererRecoveryAttempts++;
      rendererRevision.value++;
      _logDiagnostic('Native renderer published; size=${_lastRendererWidth}x$_lastRendererHeight; texture=${replacement.textureId}');

      // Give the Windows widget time to mount the new texture before releasing
      // the old one. Disposal failure must never invalidate the active renderer.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      previous.removeListener(_onRendererValueChanged);
      previous.srcObject = null;
      try {
        await previous.dispose();
      } catch (error) {
        _logDiagnostic('Previous native renderer disposal failed; replacement remains active: $error');
      }
      _logDiagnostic('Native renderer recreation complete; remote stream and peer preserved');
    } catch (error, stackTrace) {
      if (!replacementIsActive) {
        replacement.removeListener(_onRendererValueChanged);
        try {
          await replacement.dispose();
        } catch (_) {}
      }
      developer.log(
        'Native renderer recreation failed: $error',
        name: 'InstantMirror.WebRTC',
        error: error,
        stackTrace: stackTrace,
      );
      _logDiagnostic('Native renderer recreation failed: $error');
    } finally {
      _nativeRendererRecoveryInProgress = false;
    }
  }

  void _startVideoWatchdog() {
    if (!Platform.isWindows) {
      return;
    }
    _videoWatchdog?.cancel();
    _lastDecodedVideoFrames = null;
    _lastDecodedFrameAt = DateTime.now();
    _nativeRendererRecoveryAttempts = 0;
    _logDiagnostic('Video watchdog started; checking decoded inbound video frames every 3 seconds');
    _videoWatchdog = Timer.periodic(const Duration(seconds: 3), (_) {
      unawaited(_checkIncomingVideoProgress());
    });
  }

  Future<void> _checkIncomingVideoProgress() async {
    if (_videoWatchdogCheckInFlight || !_started || _peer == null) {
      return;
    }
    _videoWatchdogCheckInFlight = true;
    try {
      final reports = await _peer!.getStats();
      int? decodedFrames;
      int? receivedBytes;
      for (final report in reports) {
        if (report.type != 'inbound-rtp') {
          continue;
        }
        final values = report.values;
        final mediaKind = values['kind'] ?? values['mediaType'];
        if (mediaKind != null && mediaKind != 'video') {
          continue;
        }
        final frames = values['framesDecoded'];
        final bytes = values['bytesReceived'];
        if (frames is num) {
          decodedFrames = (decodedFrames ?? 0) + frames.toInt();
        }
        if (bytes is num) {
          receivedBytes = (receivedBytes ?? 0) + bytes.toInt();
        }
      }
      if (decodedFrames == null) {
        _logDiagnostic('Video watchdog: inbound video frame counters unavailable; renderer health cannot be confirmed');
        return;
      }
      final previousFrames = _lastDecodedVideoFrames;
      if (previousFrames == null || decodedFrames > previousFrames) {
        final delta = previousFrames == null ? decodedFrames : decodedFrames - previousFrames;
        _lastDecodedVideoFrames = decodedFrames;
        _lastDecodedFrameAt = DateTime.now();
        _nativeRendererRecoveryAttempts = 0;
        _logDiagnostic('Video watchdog: decoded frames progressing; total=$decodedFrames; delta=$delta; bytesReceived=${receivedBytes ?? 0}');
        return;
      }

      final lastProgress = _lastDecodedFrameAt ?? DateTime.now();
      final stalledFor = DateTime.now().difference(lastProgress);
      _logDiagnostic('Video watchdog: decoded frame counter stalled at $decodedFrames for ${stalledFor.inSeconds}s; bytesReceived=${receivedBytes ?? 0}');
      if (stalledFor >= const Duration(seconds: 8) &&
          _nativeRendererRecoveryAttempts < 3) {
        _lastDecodedFrameAt = DateTime.now();
        await _recreateNativeRenderer(
          reason: 'inbound decoded video frames stalled for ${stalledFor.inSeconds}s',
        );
      } else if (stalledFor >= const Duration(seconds: 8) &&
          _nativeRendererRecoveryAttempts >= 3) {
        _logDiagnostic('Video watchdog: automatic renderer recovery limit reached; peer connection and Android capture left untouched');
        _videoWatchdog?.cancel();
        _videoWatchdog = null;
      }
    } catch (error, stackTrace) {
      developer.log(
        'Video watchdog stats check failed: $error',
        name: 'InstantMirror.WebRTC',
        error: error,
        stackTrace: stackTrace,
      );
      _logDiagnostic('Video watchdog stats check failed: $error');
    } finally {
      _videoWatchdogCheckInFlight = false;
    }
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
      if (event.track.kind != 'video') {
        return;
      }
      _logDiagnostic('Peer: remote video track received');
      unawaited(_attachRemoteVideoTrack(event.track));
    };
    peer.onConnectionState = (state) {
      _logDiagnostic('Peer connection state: $state');
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _started = true;
        _startVideoWatchdog();
      } else if (state ==
              RTCPeerConnectionState.RTCPeerConnectionStateDisconnected ||
          state == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
          state == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
        _started = false;
        _videoWatchdog?.cancel();
        _videoWatchdog = null;
        _logDiagnostic('Video watchdog stopped because peer is no longer connected');
      }
    };
    _peer = peer;
    return peer;
  }

  Future<void> startScreenShare({String quality = 'low'}) {
    final inFlight = _screenShareStartFuture;
    if (inFlight != null) {
      _logDiagnostic('Duplicate screen-share request ignored; startup is already in progress');
      return inFlight;
    }
    final existingStream = _captureStream;
    if (existingStream != null && existingStream.getVideoTracks().isNotEmpty) {
      _logDiagnostic('Duplicate screen-share request ignored; capture is already active');
      return Future<void>.value();
    }

    final startFuture = _startScreenShareInternal(quality);
    _screenShareStartFuture = startFuture;
    return startFuture.whenComplete(() {
      if (identical(_screenShareStartFuture, startFuture)) {
        _screenShareStartFuture = null;
      }
    });
  }

  Future<void> _startScreenShareInternal(String quality) async {
    _diagnosticClock ??= Stopwatch()..start();
    _logDiagnostic('Screen-share startup requested; quality=$quality');
    if (Platform.isAndroid) {
      final permissionClock = Stopwatch()..start();
      final permissionGranted = await Helper.requestCapturePermission(
        fullScreenOnly: true,
      );
      if (permissionGranted != true) {
        throw StateError('Android screen-capture permission was not granted.');
      }
      _logDiagnostic('MediaProjection permission completed in ${permissionClock.elapsedMilliseconds}ms');
      final serviceClock = Stopwatch()..start();
      await const MethodChannel('instant_mirror/screen_capture')
          .invokeMethod<void>('start');
      _logDiagnostic('Foreground capture service started in ${serviceClock.elapsedMilliseconds}ms');
    }
    final peerClock = Stopwatch()..start();
    final peer = await _createPeer();
    _logDiagnostic('Peer created/reused in ${peerClock.elapsedMilliseconds}ms');
    // Let MediaProjection report the display's live dimensions. Fixed width /
    // height constraints can become stale when Android rotates into landscape,
    // leaving the Windows renderer with a blank or frozen frame. Resolution is
    // reduced at the sender below to keep decoding smooth on the Windows PC.
    final frameRate = quality == 'low' ? 24 : 30;
    final captureClock = Stopwatch()..start();
    _captureStream = await navigator.mediaDevices.getDisplayMedia({
      'video': {
        'frameRate': {'ideal': frameRate, 'max': frameRate},
      },
      'audio': false,
    });
    _logDiagnostic('getDisplayMedia completed in ${captureClock.elapsedMilliseconds}ms; tracks=${_captureStream!.getTracks().length}');
    for (final track in _captureStream!.getTracks()) {
      await peer.addTrack(track, _captureStream!);
    }
    _logDiagnostic('Capture tracks added to peer');
    await setQuality(quality);
    final offerClock = Stopwatch()..start();
    final offer = await peer.createOffer({
      'offerToReceiveAudio': false,
      'offerToReceiveVideo': false,
    });
    await peer.setLocalDescription(offer);
    _logDiagnostic('Offer created and local description set in ${offerClock.elapsedMilliseconds}ms');
    _connection.send({
      'type': 'offer',
      'sdp': offer.sdp,
      'sdpType': offer.type,
    });
    _logDiagnostic('Offer sent to paired device');
  }

  Future<void> setQuality(String quality) async {
    final peer = _peer;
    if (peer == null) {
      return;
    }

    final senders = await peer.getSenders();
    _logDiagnostic('Applying stream quality: $quality; sender count=${senders.length}');
    for (final sender in senders) {
      if (sender.track?.kind != 'video') {
        continue;
      }
      final parameters = sender.parameters;
      final encodings = parameters.encodings;
      if (encodings == null || encodings.isEmpty) {
        continue;
      }

      final encoding = encodings.first;
      switch (quality) {
        case 'low':
          encoding
            ..maxBitrate = 1200000
            ..maxFramerate = 24
            ..scaleResolutionDownBy = 1.8;
          break;
        case 'high':
          encoding
            ..maxBitrate = 5500000
            ..maxFramerate = 30
            ..scaleResolutionDownBy = 1.0;
          break;
        default:
          encoding
            ..maxBitrate = 2500000
            ..maxFramerate = 30
            ..scaleResolutionDownBy = 1.35;
          break;
      }
      parameters.encodings = encodings;
      await sender.setParameters(parameters);
    }
  }

  Future<void> _handleMessage(Map<String, dynamic> message) async {
    final type = message['type'];
    _logDiagnostic('Signaling message received: $type');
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
    final queuedCount = _queuedCandidates.length;
    for (final candidate in _queuedCandidates) {
      await peer.addCandidate(candidate);
    }
    _queuedCandidates.clear();
    _logDiagnostic('Flushed $queuedCount queued ICE candidates');
  }

  Future<void> stop() async {
    _logDiagnostic('Stopping mirror session');
    _started = false;
    _videoWatchdog?.cancel();
    _videoWatchdog = null;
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
    await _remoteStream?.dispose();
    _remoteStream = null;
    if (_initialized) { await renderer.setSrcObject(stream: null); }
    _lastDecodedVideoFrames = null;
    _lastDecodedFrameAt = null;
    _logDiagnostic('Mirror session stopped');
  }

  Future<void> dispose() async {
    _connection.send({'type': 'stop_stream'});
    await stop();
    await _subscription?.cancel();
    _subscription = null;
    if (_initialized) {
      renderer.removeListener(_onRendererValueChanged);
      await renderer.dispose();
    }
    _initialized = false;
    rendererRevision.dispose();
  }
}
