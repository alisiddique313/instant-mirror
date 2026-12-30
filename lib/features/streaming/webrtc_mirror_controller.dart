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
  final RTCVideoRenderer _renderer = RTCVideoRenderer();
  RTCVideoRenderer get renderer => _renderer;
  final ValueNotifier<int> rendererRevision = ValueNotifier<int>(0);
  RTCPeerConnection? _peer;
  MediaStream? _captureStream;
  MediaStream? _playbackAudioStream;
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
  double? _videoViewWidth;
  double? _videoViewHeight;
  Future<void>? _screenShareStartFuture;
  Timer? _videoWatchdog;
  Timer? _captureLogTimer;
  MediaStreamTrack? _remoteVideoTrack;
  MediaStreamTrack? _remoteAudioTrack;
  bool _videoWatchdogCheckInFlight = false;
  int? _lastDecodedVideoFrames;
  int? _lastEncodedVideoFrames;
  int? _lastPipelineFrameWidth;
  int? _lastPipelineFrameHeight;
  DateTime? _lastDecodedFrameAt;
  DateTime? _lastEncodedFrameAt;
  DateTime? _lastRendererEventAt;
  File? _diagnosticFile;
  File? _audioDiagnosticFile;
  final List<String> _audioDiagnosticEntries = [];
  int _forwardedDiagnosticCount = 0;
  bool _windowsAudioPrimed = false;
  int _audioStatusLogCount = 0;
  static const MethodChannel _captureLogChannel = MethodChannel(
    'instant_mirror/capture_logs',
  );
  static const MethodChannel _playbackAudioChannel = MethodChannel(
    'instant_mirror/playback_audio',
  );

  String get diagnosticLog => _diagnosticEntries.join('\n');
  String? get diagnosticFilePath => _diagnosticFile?.path;

  void noteVideoViewSize(double width, double height) {
    if (_videoViewWidth == width && _videoViewHeight == height) {
      return;
    }
    _videoViewWidth = width;
    _videoViewHeight = height;
    _logDiagnostic(
      'Video widget size ${width.toStringAsFixed(1)}x${height.toStringAsFixed(1)}; renderer=${renderer.videoWidth}x${renderer.videoHeight}; rotation=${renderer.value.rotation}; texture=${renderer.textureId}; renderVideo=${renderer.renderVideo}',
    );
  }

  void _logDiagnostic(String event, {bool forwardToPeer = true}) {
    final elapsed = _diagnosticClock?.elapsedMilliseconds;
    final prefix = elapsed == null ? '' : '+${elapsed}ms ';
    final message = '${DateTime.now().toIso8601String()} $prefix$event';
    _diagnosticEntries.add(message);
    if (_diagnosticEntries.length > 1200) {
      _diagnosticEntries.removeRange(0, _diagnosticEntries.length - 1200);
    }
    developer.log(message, name: 'InstantMirror.Diagnostics');
    unawaited(_persistDiagnostics());
    if (event.toLowerCase().contains('audio') ||
        event.toLowerCase().contains('playout')) {
      _audioDiagnosticEntries.add(message);
      if (_audioDiagnosticEntries.length > 200) {
        _audioDiagnosticEntries.removeRange(
          0,
          _audioDiagnosticEntries.length - 200,
        );
      }
      unawaited(_persistAudioDiagnostics());
    }
    if (forwardToPeer && Platform.isAndroid) {
      _forwardedDiagnosticCount++;
      if (_forwardedDiagnosticCount <= 80 ||
          event.startsWith('Video pipeline:') ||
          event.startsWith('Video watchdog:') ||
          event.contains('rotation') ||
          event.contains('resize') ||
          event.contains('frame') ||
          event.toLowerCase().contains('audio')) {
        _connection.send({
          'type': 'diagnostics',
          'source': 'android',
          'event': message,
        });
      }
    }
  }

  Future<void> _persistDiagnostics() async {
    final file = _diagnosticFile;
    if (file == null) {
      return;
    }
    try {
      await file.writeAsString(diagnosticLog, flush: true);
    } on Object {
      // Diagnostics must never interrupt an active mirroring session.
    }
  }

  Future<void> _persistAudioDiagnostics() async {
    final file = _audioDiagnosticFile;
    if (file == null) {
      return;
    }
    try {
      await file.writeAsString(_audioDiagnosticEntries.join('\n'), flush: true);
    } on Object {
      // Audio diagnostics must never interrupt an active mirroring session.
    }
  }

  Future<void> _prepareDiagnosticFile() async {
    try {
      final Directory directory;
      if (Platform.isWindows) {
        final appData = Platform.environment['APPDATA'];
        if (appData == null || appData.isEmpty) {
          return;
        }
        directory = Directory('$appData\\com.alisiddique\\instant_mirror');
      } else {
        directory = Directory('${Directory.systemTemp.path}/instant_mirror');
      }
      await directory.create(recursive: true);
      _diagnosticFile = File(
        '${directory.path}${Platform.pathSeparator}mirror-diagnostics.log',
      );
      _audioDiagnosticFile = File(
        '${directory.path}${Platform.pathSeparator}mirror-audio-diagnostics.log',
      );
      _logDiagnostic(
        'Diagnostic log file: ${_diagnosticFile!.path}',
        forwardToPeer: false,
      );
    } on Object catch (error) {
      developer.log(
        'Could not prepare diagnostic log file: $error',
        name: 'InstantMirror.Diagnostics',
      );
    }
  }

  bool get isRunning => _started;

  Future<void> initialize() async {
    if (_initialized) {
      return;
    }
    await _renderer.initialize();
    _diagnosticClock ??= Stopwatch()..start();
    await _prepareDiagnosticFile();
    _configureRendererCallbacks(_renderer);
    _initialized = true;
    _logDiagnostic(
      'Renderer initialized; texture=${_renderer.textureId}; renderVideo=${_renderer.renderVideo}',
    );
    unawaited(_ensureWindowsAudioPlayout());
    _subscription ??= _connection.messages.listen(_handleMessage);
  }

  void _configureRendererCallbacks(RTCVideoRenderer target) {
    target.addListener(_onRendererValueChanged);
    target.onFirstFrameRendered = () {
      _lastRendererEventAt = DateTime.now();
      _logDiagnostic(
        'Renderer: native first-frame callback; texture=${target.textureId}; size=${target.videoWidth}x${target.videoHeight}',
      );
    };
    target.onResize = () {
      if (!identical(target, _renderer)) {
        return;
      }
      final width = target.videoWidth;
      final height = target.videoHeight;
      _lastRendererEventAt = DateTime.now();
      _logDiagnostic(
        'Renderer: texture notification/resize; video size $width x $height; rotation=${target.value.rotation}; texture=${target.textureId}; renderVideo=${target.renderVideo}',
      );
      if (width > 0 && height > 0) {
        if (width != _lastRendererWidth || height != _lastRendererHeight) {
          _lastRendererWidth = width;
          _lastRendererHeight = height;
        }
      }
      // Keep the existing native sink attached. flutter_webrtc's Windows
      // renderer continues to accept frames of a new size on the same track;
      // detaching the track is what blanks the texture.
    };
  }

  void _onRendererValueChanged() {
    rendererRevision.value++;
  }

  Future<void> _attachRemoteVideoTrack(MediaStreamTrack track) async {
    _remoteVideoTrack = track;
    try {
      // Keep one remote stream and one native renderer for the whole session.
      // A video-size change must not tear down the active receiver texture.
      var stream = _remoteStream;
      if (stream == null) {
        stream = await createLocalMediaStream('instant-mirror-remote');
        _remoteStream = stream;
      }
      final alreadyAttached = stream.getTracks().any(
            (existing) => existing.id == track.id,
          );
      if (!alreadyAttached) {
        await stream.addTrack(track);
      }
      // Windows needs the actual remote track ID when binding a synthetic
      // MediaStream. Without it, WebRTC can decode inbound frames while the
      // native Flutter texture remains black.
      await renderer.setSrcObject(stream: stream, trackId: track.id);
      _lastDecodedFrameAt ??= DateTime.now();
      _lastRendererEventAt = DateTime.now();
      _logDiagnostic(
        'Remote video track attached to renderer; track=${track.id}; enabled=${track.enabled}; muted=${track.muted}; stream=${stream.id}; texture=${renderer.textureId}; renderVideo=${renderer.renderVideo}',
      );
    } catch (error, stackTrace) {
      developer.log(
        'Could not attach remote video track: $error',
        name: 'InstantMirror.WebRTC',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  void _startVideoWatchdog() {
    _videoWatchdog?.cancel();
    _lastDecodedVideoFrames = null;
    _lastEncodedVideoFrames = null;
    _lastDecodedFrameAt = DateTime.now();
    _lastEncodedFrameAt = DateTime.now();
    _logDiagnostic(
      'Video watchdog started; checking capture/encode and inbound decode progress every 1 second',
    );
    _videoWatchdog = Timer.periodic(const Duration(seconds: 1), (_) {
      unawaited(_drainCaptureLogs());
      unawaited(_checkIncomingVideoProgress());
    });
  }

  void _startCaptureLogForwarding() {
    if (!Platform.isAndroid) {
      return;
    }
    _captureLogTimer?.cancel();
    _captureLogTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      unawaited(_drainCaptureLogs());
    });
    unawaited(_drainCaptureLogs());
  }

  Future<void> _drainCaptureLogs() async {
    if (!Platform.isAndroid) {
      return;
    }
    try {
      final logs = await _captureLogChannel.invokeMethod<List<dynamic>>(
        'drain',
      );
      if (logs == null || logs.isEmpty) {
        return;
      }
      for (final entry in logs) {
        _logDiagnostic('Capture: $entry');
      }
    } on Object {
      // Capture logs are diagnostic only and must not interrupt mirroring.
    }
  }

  Future<void> _checkIncomingVideoProgress() async {
    if (_videoWatchdogCheckInFlight || !_started || _peer == null) {
      return;
    }
    _videoWatchdogCheckInFlight = true;
    try {
      final reports = await _peer!.getStats();
      int? decodedFrames;
      int? receivedFrames;
      int? receivedBytes;
      int? encodedFrames;
      int? sentBytes;
      int? frameWidth;
      int? frameHeight;
      int? audioBytesSent;
      int? audioBytesReceived;
      int? audioPacketsSent;
      int? audioPacketsReceived;
      double? audioLevel;
      for (final report in reports) {
        final values = report.values;
        final mediaKind = values['kind'] ?? values['mediaType'];
        if (mediaKind == 'audio') {
          if (report.type == 'inbound-rtp' || report.type == 'outbound-rtp') {
            final bytesSent = values['bytesSent'];
            final bytesReceived = values['bytesReceived'];
            final packetsSent = values['packetsSent'];
            final packetsReceived = values['packetsReceived'];
            final level = values['audioLevel'];
            if (bytesSent is num) {
              audioBytesSent = (audioBytesSent ?? 0) + bytesSent.toInt();
            }
            if (bytesReceived is num) {
              audioBytesReceived =
                  (audioBytesReceived ?? 0) + bytesReceived.toInt();
            }
            if (packetsSent is num) {
              audioPacketsSent = (audioPacketsSent ?? 0) + packetsSent.toInt();
            }
            if (packetsReceived is num) {
              audioPacketsReceived =
                  (audioPacketsReceived ?? 0) + packetsReceived.toInt();
            }
            if (level is num) {
              audioLevel = level.toDouble();
            }
          }
          continue;
        }
        if (mediaKind != null && mediaKind != 'video') {
          continue;
        }
        if (report.type == 'inbound-rtp') {
          final decoded = values['framesDecoded'];
          final received = values['framesReceived'];
          final bytes = values['bytesReceived'];
          if (decoded is num) {
            decodedFrames = (decodedFrames ?? 0) + decoded.toInt();
          }
          if (received is num) {
            receivedFrames = (receivedFrames ?? 0) + received.toInt();
          }
          if (bytes is num) {
            receivedBytes = (receivedBytes ?? 0) + bytes.toInt();
          }
          final width = values['frameWidth'];
          final height = values['frameHeight'];
          if (width is num) {
            frameWidth = width.toInt();
          }
          if (height is num) {
            frameHeight = height.toInt();
          }
        } else if (report.type == 'outbound-rtp') {
          final encoded = values['framesEncoded'];
          final bytes = values['bytesSent'];
          if (encoded is num) {
            encodedFrames = (encodedFrames ?? 0) + encoded.toInt();
          }
          if (bytes is num) {
            sentBytes = (sentBytes ?? 0) + bytes.toInt();
          }
          final width = values['frameWidth'];
          final height = values['frameHeight'];
          if (width is num) {
            frameWidth = width.toInt();
          }
          if (height is num) {
            frameHeight = height.toInt();
          }
        }
      }

      final remoteTrack = _remoteVideoTrack;
      final captureTrack = _captureStream?.getVideoTracks().isNotEmpty == true
          ? _captureStream!.getVideoTracks().first
          : null;
      final lastRendererEvent = _lastRendererEventAt;
      final pipelineWidth = frameWidth ?? renderer.videoWidth;
      final pipelineHeight = frameHeight ?? renderer.videoHeight;
      if (_lastPipelineFrameWidth != null &&
          (pipelineWidth != _lastPipelineFrameWidth ||
              pipelineHeight != _lastPipelineFrameHeight)) {
        _logDiagnostic(
          'Video frame size changed: ${_lastPipelineFrameWidth}x$_lastPipelineFrameHeight -> ${pipelineWidth}x$pipelineHeight; renderer=${renderer.videoWidth}x${renderer.videoHeight}; rotation=${renderer.value.rotation}; widget=${_videoViewWidth ?? 0}x${_videoViewHeight ?? 0}',
        );
      }
      _lastPipelineFrameWidth = pipelineWidth;
      _lastPipelineFrameHeight = pipelineHeight;
      _logDiagnostic(
        'Video pipeline: encoded=${encodedFrames ?? 'n/a'}; decoded=${decodedFrames ?? 'n/a'}; received=${receivedFrames ?? 'n/a'}; bytesSent=${sentBytes ?? 'n/a'}; bytesReceived=${receivedBytes ?? 'n/a'}; frame=${pipelineWidth}x$pipelineHeight; renderer=${renderer.videoWidth}x${renderer.videoHeight}; rotation=${renderer.value.rotation}; widget=${_videoViewWidth ?? 0}x${_videoViewHeight ?? 0}; captureEnabled=${captureTrack?.enabled}; remoteEnabled=${remoteTrack?.enabled}; remoteMuted=${remoteTrack?.muted}; texture=${renderer.textureId}; renderVideo=${renderer.renderVideo}; lastRendererEvent=${lastRendererEvent?.toIso8601String() ?? 'none'}',
      );
      _logDiagnostic(
        'Audio pipeline: bytesSent=${audioBytesSent ?? 'n/a'}; bytesReceived=${audioBytesReceived ?? 'n/a'}; packetsSent=${audioPacketsSent ?? 'n/a'}; packetsReceived=${audioPacketsReceived ?? 'n/a'}; audioLevel=${audioLevel ?? 'n/a'}; remoteEnabled=${_remoteAudioTrack?.enabled}; remoteMuted=${_remoteAudioTrack?.muted}',
      );
      if (Platform.isAndroid) {
        _audioStatusLogCount++;
        if (_audioStatusLogCount == 1 || _audioStatusLogCount % 5 == 0) {
          unawaited(_logPlaybackAudioStatus(delay: Duration.zero));
        }
      }

      if (Platform.isAndroid) {
        if (encodedFrames == null) {
          _logDiagnostic(
            'Video watchdog: outbound encoded-frame counters unavailable; Android capture progress cannot be confirmed',
          );
          return;
        }
        final previousEncoded = _lastEncodedVideoFrames;
        if (previousEncoded == null || encodedFrames > previousEncoded) {
          _lastEncodedVideoFrames = encodedFrames;
          _lastEncodedFrameAt = DateTime.now();
          return;
        }
        final stalledFor = DateTime.now().difference(
          _lastEncodedFrameAt ?? DateTime.now(),
        );
        _logDiagnostic(
          'Video watchdog: Android encoded frames stalled at $encodedFrames for ${stalledFor.inSeconds}s; capture likely stopped producing frames after rotation',
        );
        return;
      }

      if (decodedFrames == null) {
        _logDiagnostic(
          'Video watchdog: inbound video frame counters unavailable; renderer health cannot be confirmed',
        );
        return;
      }
      final previousFrames = _lastDecodedVideoFrames;
      if (previousFrames == null || decodedFrames > previousFrames) {
        final delta = previousFrames == null
            ? decodedFrames
            : decodedFrames - previousFrames;
        _lastDecodedVideoFrames = decodedFrames;
        _lastDecodedFrameAt = DateTime.now();
        _logDiagnostic(
          'Video watchdog: decoded frames progressing; total=$decodedFrames; delta=$delta; framesReceived=${receivedFrames ?? 0}; bytesReceived=${receivedBytes ?? 0}',
        );
        return;
      }

      final lastProgress = _lastDecodedFrameAt ?? DateTime.now();
      final stalledFor = DateTime.now().difference(lastProgress);
      _logDiagnostic(
        'Video watchdog: decoded frame counter stalled at $decodedFrames for ${stalledFor.inSeconds}s; framesReceived=${receivedFrames ?? 0}; bytesReceived=${receivedBytes ?? 0}',
      );
      if (stalledFor >= const Duration(seconds: 8)) {
        _logDiagnostic(
          'Video watchdog: inbound video is not decoding; keeping the renderer and peer connection intact. Check Android capture/frame delivery before attempting receiver recovery',
        );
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
    if (existing != null) {
      return existing;
    }

    final peer = await createPeerConnection({
      'iceServers': <Map<String, dynamic>>[],
      'sdpSemantics': 'unified-plan',
    });
    peer.onIceCandidate = (candidate) {
      if (candidate.candidate == null) {
        return;
      }
      _connection.send({
        'type': 'ice_candidate',
        'candidate': candidate.candidate,
        'sdpMid': candidate.sdpMid,
        'sdpMLineIndex': candidate.sdpMLineIndex,
      });
    };
    peer.onTrack = (event) {
      if (event.track.kind == 'audio') {
        event.track.enabled = true;
        _remoteAudioTrack = event.track;
        _logDiagnostic(
          'Peer: remote audio track received; id=${event.track.id}; enabled=${event.track.enabled}; muted=${event.track.muted}',
        );
        unawaited(_primeWindowsAudioPlayout(track: event.track));
        return;
      }
      if (event.track.kind != 'video') {
        return;
      }
      _logDiagnostic(
        'Peer: remote video track received; id=${event.track.id}; enabled=${event.track.enabled}; muted=${event.track.muted}',
      );
      unawaited(_attachRemoteVideoTrack(event.track));
    };
    peer.onIceConnectionState = (state) {
      _logDiagnostic('ICE connection state: $state');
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
        _logDiagnostic(
          'Video watchdog stopped because peer is no longer connected',
        );
      }
    };
    _peer = peer;
    return peer;
  }

  Future<void> startScreenShare({String quality = 'low'}) {
    final inFlight = _screenShareStartFuture;
    if (inFlight != null) {
      _logDiagnostic(
        'Duplicate screen-share request ignored; startup is already in progress',
      );
      return inFlight;
    }
    final existingStream = _captureStream;
    if (existingStream != null && existingStream.getVideoTracks().isNotEmpty) {
      _logDiagnostic(
        'Duplicate screen-share request ignored; capture is already active',
      );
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
      _logDiagnostic(
        'MediaProjection permission completed in ${permissionClock.elapsedMilliseconds}ms',
      );
      final serviceClock = Stopwatch()..start();
      await const MethodChannel('instant_mirror/screen_capture')
          .invokeMethod<void>('start');
      _logDiagnostic(
        'Foreground capture service started in ${serviceClock.elapsedMilliseconds}ms',
      );
      _startCaptureLogForwarding();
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
    _logDiagnostic(
      'getDisplayMedia completed in ${captureClock.elapsedMilliseconds}ms; tracks=${_captureStream!.getTracks().length}',
    );
    for (final track in _captureStream!.getTracks()) {
      await peer.addTrack(track, _captureStream!);
    }
    _logDiagnostic('Capture tracks added to peer');
    await _tryStartPlaybackAudio(peer);
    await setQuality(quality);
    final offerClock = Stopwatch()..start();
    final offer = await peer.createOffer({
      'offerToReceiveAudio': true,
      'offerToReceiveVideo': false,
    });
    await peer.setLocalDescription(offer);
    _logDiagnostic(
      'Offer created and local description set in ${offerClock.elapsedMilliseconds}ms',
    );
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
    _logDiagnostic(
      'Applying stream quality: $quality; sender count=${senders.length}',
    );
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
    if (type == 'diagnostics') {
      final source = message['source'] ?? 'peer';
      final event = message['event'] ?? '';
      _logDiagnostic('Remote $source: $event', forwardToPeer: false);
      return;
    }
    _logDiagnostic('Signaling message received: $type');
    if (type == 'offer') {
      final peer = await _createPeer();
      unawaited(_primeWindowsAudioPlayout());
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
      if (peer == null) {
        return;
      }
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

  Future<void> _tryStartPlaybackAudio(RTCPeerConnection peer) async {
    if (!Platform.isAndroid) {
      return;
    }
    try {
      final supported =
          await _playbackAudioChannel.invokeMethod<bool>('start') ?? false;
      if (!supported) {
        _logDiagnostic(
          'Phone playback audio capture is unavailable on this Android version',
        );
        return;
      }
      _playbackAudioStream = await navigator.mediaDevices.getUserMedia({
        'audio': {
          'mandatory': <String, dynamic>{},
          'optional': <Map<String, dynamic>>[
            {'echoCancellation': false},
            {'noiseSuppression': false},
            {'autoGainControl': false},
            {'googEchoCancellation': false},
            {'googNoiseSuppression': false},
          ],
        },
        'video': false,
      });
      final audioTracks = _playbackAudioStream!.getAudioTracks();
      if (audioTracks.isEmpty) {
        _logDiagnostic('Playback audio stream did not include an audio track');
        await _stopPlaybackAudio();
        return;
      }
      for (final track in audioTracks) {
        await peer.addTrack(track, _playbackAudioStream!);
      }
      _logDiagnostic(
        'Phone playback audio track added; count=${audioTracks.length}',
      );
      unawaited(_logPlaybackAudioStatus());
    } catch (error) {
      _logDiagnostic(
        'Phone playback audio was not started; video mirroring continues: $error',
      );
      await _stopPlaybackAudio();
    }
  }

  Future<void> _primeWindowsAudioPlayout({MediaStreamTrack? track}) async {
    if (!Platform.isWindows) {
      return;
    }
    await _ensureWindowsAudioPlayout(track: track);
    if (_windowsAudioPrimed) {
      return;
    }
    try {
      // flutter_webrtc Windows can report zero audio devices until a local
      // audio session starts. Open and immediately release a silent local
      // capture so the speaker path is initialized for remote phone audio.
      final primeStream = await navigator.mediaDevices.getUserMedia({
        'audio': true,
        'video': false,
      });
      for (final localTrack in primeStream.getTracks()) {
        await localTrack.stop();
      }
      await primeStream.dispose();
      _windowsAudioPrimed = true;
      _logDiagnostic('Windows audio playout primed with a local audio session');
      await _ensureWindowsAudioPlayout(track: track ?? _remoteAudioTrack);
    } catch (error) {
      _logDiagnostic('Windows audio playout prime failed: $error');
    }
  }

  Future<void> _ensureWindowsAudioPlayout({MediaStreamTrack? track}) async {
    if (!Platform.isWindows) {
      return;
    }
    try {
      final devices = await navigator.mediaDevices.enumerateDevices();
      final outputs =
          devices.where((device) => device.kind == 'audiooutput').toList();
      if (outputs.isEmpty) {
        _logDiagnostic('Windows audio output devices were not found');
      } else {
        final selected = outputs.first;
        await Helper.selectAudioOutput(selected.deviceId);
        final label =
            selected.label.isEmpty ? selected.deviceId : selected.label;
        _logDiagnostic('Windows audio playout started on $label');
      }
      final audioTrack = track ?? _remoteAudioTrack;
      if (audioTrack != null) {
        audioTrack.enabled = true;
        await Helper.setVolume(1.0, audioTrack);
      }
    } catch (error) {
      _logDiagnostic('Windows audio playout could not start: $error');
    }
  }

  Future<void> _logPlaybackAudioStatus({
    Duration delay = const Duration(milliseconds: 600),
  }) async {
    if (!Platform.isAndroid) {
      return;
    }
    if (delay > Duration.zero) {
      await Future<void>.delayed(delay);
    }
    try {
      final status =
          await _playbackAudioChannel.invokeMethod<String>('status') ??
              'unknown';
      _logDiagnostic('Phone playback audio status: $status');
    } on PlatformException catch (error) {
      _logDiagnostic('Phone playback audio status unavailable: $error');
    }
  }

  Future<void> _stopPlaybackAudio() async {
    for (final track
        in _playbackAudioStream?.getTracks() ?? <MediaStreamTrack>[]) {
      await track.stop();
    }
    await _playbackAudioStream?.dispose();
    _playbackAudioStream = null;
    if (!Platform.isAndroid) {
      return;
    }
    try {
      await _playbackAudioChannel.invokeMethod<void>('stop');
    } on PlatformException {
      // Playback capture may already have stopped with the screen session.
    }
  }

  Future<void> stop() async {
    _logDiagnostic('Stopping mirror session');
    _started = false;
    _videoWatchdog?.cancel();
    _videoWatchdog = null;
    _captureLogTimer?.cancel();
    _captureLogTimer = null;
    unawaited(_drainCaptureLogs());
    _remoteVideoTrack = null;
    _remoteAudioTrack = null;
    _audioStatusLogCount = 0;
    await _stopPlaybackAudio();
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
    if (_initialized) {
      await renderer.setSrcObject(stream: null);
    }
    _lastDecodedVideoFrames = null;
    _lastEncodedVideoFrames = null;
    _lastDecodedFrameAt = null;
    _lastEncodedFrameAt = null;
    _logDiagnostic(
      'Mirror session stopped; renderer texture=${_initialized ? renderer.textureId : 'none'}',
    );
  }

  Future<void> dispose() async {
    _connection.send({'type': 'stop_stream'});
    await stop();
    await _subscription?.cancel();
    _subscription = null;
    if (_initialized) {
      _logDiagnostic('Renderer disposing; texture=${renderer.textureId}');
      renderer.removeListener(_onRendererValueChanged);
      await renderer.dispose();
    }
    _initialized = false;
    rendererRevision.dispose();
  }
}
