import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

class MirrorDevice {
  const MirrorDevice({
    required this.id,
    required this.name,
    required this.address,
    required this.port,
  });

  final String id;
  final String name;
  final String address;
  final int port;
}

class ConnectionService {
  ConnectionService._(this._preferences, this.deviceId);

  static const int discoveryPort = 47831;
  static const int signalingPort = 47832;
  static const String protocol = 'instant-mirror/1';

  final SharedPreferences _preferences;
  final String deviceId;
  final ValueNotifier<List<MirrorDevice>> devices = ValueNotifier([]);
  final ValueNotifier<List<MirrorDevice>> pendingDevices = ValueNotifier([]);
  final ValueNotifier<List<String>> trustedDeviceIds = ValueNotifier([]);
  final ValueNotifier<String> status =
      ValueNotifier('Ready to discover devices');
  final StreamController<Map<String, dynamic>> _messages =
      StreamController<Map<String, dynamic>>.broadcast();

  Stream<Map<String, dynamic>> get messages => _messages.stream;

  RawDatagramSocket? _udp;
  HttpServer? _httpServer;
  WebSocket? _clientSocket;
  final Map<String, WebSocket> _pairedSockets = {};
  final Map<String, WebSocket> _pendingSockets = {};
  Timer? _probeTimer;
  bool _receiver = false;
  bool _disposed = false;
  bool _autoConnectAttempted = false;
  Future<void>? _connectFuture;
  String? _clientDeviceId;
  String get deviceName => Platform.localHostname;

  static Future<ConnectionService> create() async {
    final preferences = await SharedPreferences.getInstance();
    final id =
        preferences.getString('instant_mirror_device_id') ?? const Uuid().v4();
    await preferences.setString('instant_mirror_device_id', id);
    return ConnectionService._(preferences, id);
  }

  Future<void> start({required bool receiver}) async {
    if (_udp != null) {
      return;
    }
    _receiver = receiver;
    trustedDeviceIds.value =
        _preferences.getStringList('instant_mirror_trusted_devices') ?? [];
    _udp = await RawDatagramSocket.bind(
      InternetAddress.anyIPv4,
      discoveryPort,
      reuseAddress: true,
    );
    _udp!.broadcastEnabled = true;
    _udp!.listen(_onDatagram, onError: (Object error) {
      status.value = 'Discovery socket error: $error';
    });

    if (receiver) {
      _httpServer = await HttpServer.bind(
        InternetAddress.anyIPv4,
        signalingPort,
        shared: true,
      );
      _httpServer!.listen(_handleHttpRequest);
      status.value =
          'Receiver is discoverable. Waiting for a phone on your local network.';
    } else {
      status.value = 'Searching for Windows receivers on your local network…';
      _probeTimer =
          Timer.periodic(const Duration(seconds: 2), (_) => _broadcastProbe());
      _broadcastProbe();
    }
  }

  void _broadcastProbe() {
    final payload = jsonEncode({
      'protocol': protocol,
      'type': 'discover',
      'deviceId': deviceId,
    });
    _udp?.send(
      utf8.encode(payload),
      InternetAddress('255.255.255.255'),
      discoveryPort,
    );
  }

  void _onDatagram(RawSocketEvent event) {
    if (event != RawSocketEvent.read) {
      return;
    }
    final packet = _udp?.receive();
    if (packet == null) {
      return;
    }
    try {
      final data = jsonDecode(utf8.decode(packet.data)) as Map<String, dynamic>;
      if (data['protocol'] != protocol || data['deviceId'] == deviceId) {
        return;
      }
      if (_receiver && data['type'] == 'discover') {
        final reply = jsonEncode({
          'protocol': protocol,
          'type': 'receiver',
          'deviceId': deviceId,
          'name': deviceName,
          'port': signalingPort,
        });
        _udp?.send(utf8.encode(reply), packet.address, packet.port);
      } else if (!_receiver && data['type'] == 'receiver') {
        final device = MirrorDevice(
          id: data['deviceId'] as String? ?? 'unknown',
          name: data['name'] as String? ?? 'Windows PC',
          address: packet.address.address,
          port: data['port'] as int? ?? signalingPort,
        );
        final updated = [...devices.value]
          ..removeWhere((item) => item.id == device.id)
          ..add(device);
        devices.value = updated;
        status.value = 'Found ${updated.length} Windows receiver(s)';
        final lastReceiver =
            _preferences.getString('instant_mirror_last_receiver_id');
        if (lastReceiver == device.id &&
            !_autoConnectAttempted &&
            _clientSocket == null) {
          _autoConnectAttempted = true;
          unawaited(connectTo(device));
        }
      }
    } on FormatException {
      // Ignore unrelated LAN broadcast packets.
    } on TypeError {
      // Ignore packets that do not match the discovery protocol.
    }
  }

  Future<void> connectTo(MirrorDevice device) {
    final inFlight = _connectFuture;
    if (inFlight != null) {
      status.value =
          'Connection to ${device.name} is already being established.';
      return inFlight;
    }
    if (_clientSocket != null && _clientDeviceId == device.id) {
      status.value =
          'Already connected or awaiting approval from ${device.name}.';
      return Future<void>.value();
    }

    // Set the shared future before the first await so manual and discovery-based
    // auto-connect cannot open parallel WebSockets for the same phone.
    final future = _connectToInternal(device);
    _connectFuture = future;
    return future.whenComplete(() {
      if (identical(_connectFuture, future)) {
        _connectFuture = null;
      }
    });
  }

  Future<void> _connectToInternal(MirrorDevice device) async {
    await disconnectClient();
    status.value = 'Connecting to ${device.name}…';
    try {
      final socket = await WebSocket.connect(
        'ws://${device.address}:${device.port}/ws',
        compression: CompressionOptions.compressionOff,
      ).timeout(const Duration(seconds: 8));
      _clientSocket = socket;
      _clientDeviceId = device.id;
      socket.listen(
        _handleClientMessage,
        onDone: () {
          if (identical(_clientSocket, socket)) {
            _clientSocket = null;
            _clientDeviceId = null;
          }
          _autoConnectAttempted = false;
          status.value = 'Connection closed';
        },
        onError: (Object error) {
          if (identical(_clientSocket, socket)) {
            _clientSocket = null;
            _clientDeviceId = null;
          }
          _autoConnectAttempted = false;
          status.value = 'Connection error: $error';
        },
      );
      _send(socket, {
        'type': 'pair_request',
        'deviceId': deviceId,
        'name': deviceName,
      });
      await _preferences.setString(
          'instant_mirror_last_receiver_id', device.id);
      status.value = 'Waiting for approval on ${device.name}…';
    } catch (error) {
      _autoConnectAttempted = false;
      status.value = 'Could not connect to ${device.name}: $error';
      rethrow;
    }
  }

  void _handleClientMessage(dynamic raw) {
    final data = _decode(raw);
    if (data == null) {
      return;
    }
    if (data['type'] == 'pair_accepted') {
      status.value = 'Paired with Windows PC. Starting WebRTC session…';
      _messages.add(data);
    } else if (data['type'] == 'pair_rejected') {
      status.value = 'Connection request was declined on the PC.';
      _messages.add(data);
      disconnectClient();
    } else {
      _messages.add(data);
    }
  }

  Future<void> _handleHttpRequest(HttpRequest request) async {
    if (request.uri.path != '/ws' ||
        !WebSocketTransformer.isUpgradeRequest(request)) {
      request.response
        ..statusCode = HttpStatus.notFound
        ..close();
      return;
    }
    final remoteAddress =
        request.connectionInfo?.remoteAddress.address ?? 'Local network';
    final socket = await WebSocketTransformer.upgrade(request);
    socket.listen(
      (raw) => _handleReceiverMessage(socket, raw, remoteAddress),
      onDone: () => _removeSocket(socket),
      onError: (Object _) => _removeSocket(socket),
    );
  }

  void _handleReceiverMessage(
      WebSocket socket, dynamic raw, String remoteAddress) {
    final data = _decode(raw);
    if (data == null) {
      return;
    }
    if (data['type'] == 'pair_request') {
      final id = data['deviceId'] as String?;
      if (id == null || id.isEmpty) {
        socket.close(WebSocketStatus.protocolError, 'Missing device identity');
        return;
      }
      final device = MirrorDevice(
        id: id,
        name: data['name'] as String? ?? 'Android device',
        address: remoteAddress,
        port: signalingPort,
      );
      final activeSocket = _pairedSockets[id];
      if (activeSocket != null && activeSocket.readyState == WebSocket.open) {
        status.value =
            'Ignored duplicate connection request from ${device.name}.';
        if (!identical(activeSocket, socket)) {
          socket.close(
              WebSocketStatus.policyViolation, 'Device is already paired');
        }
        return;
      }
      final pendingSocket = _pendingSockets[id];
      if (pendingSocket != null && !identical(pendingSocket, socket)) {
        pendingSocket.close(WebSocketStatus.policyViolation,
            'Replaced by a newer pairing request');
      }
      if (trustedDeviceIds.value.contains(id)) {
        _acceptSocket(device, socket);
      } else {
        _pendingSockets[id] = socket;
        final updated = [...pendingDevices.value]
          ..removeWhere((item) => item.id == id)
          ..add(device);
        pendingDevices.value = updated;
        status.value = 'Approval required for ${device.name}';
      }
      return;
    }
    if (_pairedSockets.values.contains(socket)) {
      _messages.add(data);
    }
  }

  void _acceptSocket(MirrorDevice device, WebSocket socket) {
    _pendingSockets.remove(device.id);
    _pairedSockets[device.id] = socket;
    _send(socket, {'type': 'pair_accepted'});
    final pending = [...pendingDevices.value]
      ..removeWhere((item) => item.id == device.id);
    pendingDevices.value = pending;
    status.value = '${device.name} is connected';
  }

  Future<void> approveDevice(String id) async {
    final socket = _pendingSockets[id];
    final device = pendingDevices.value.where((item) => item.id == id);
    if (socket == null || device.isEmpty) {
      return;
    }
    final trusted = <String>{...trustedDeviceIds.value, id}.toList();
    trustedDeviceIds.value = trusted;
    await _preferences.setStringList('instant_mirror_trusted_devices', trusted);
    _acceptSocket(device.first, socket);
  }

  void rejectDevice(String id) {
    final socket = _pendingSockets.remove(id);
    if (socket != null) {
      _send(socket, {'type': 'pair_rejected'});
      socket.close(WebSocketStatus.policyViolation, 'Not approved');
    }
    pendingDevices.value =
        pendingDevices.value.where((item) => item.id != id).toList();
  }

  Future<void> revokeDevice(String id) async {
    trustedDeviceIds.value =
        trustedDeviceIds.value.where((item) => item != id).toList();
    await _preferences.setStringList(
      'instant_mirror_trusted_devices',
      trustedDeviceIds.value,
    );
    final socket = _pairedSockets.remove(id);
    await socket?.close(WebSocketStatus.policyViolation, 'Trust revoked');
  }

  void send(Map<String, dynamic> message) {
    if (_receiver) {
      for (final socket in _pairedSockets.values) {
        _send(socket, message);
      }
    } else {
      final socket = _clientSocket;
      if (socket != null) {
        _send(socket, message);
      }
    }
  }

  void _send(WebSocket socket, Map<String, dynamic> message) {
    socket.add(jsonEncode(message));
  }

  Map<String, dynamic>? _decode(dynamic raw) {
    try {
      return jsonDecode(raw as String) as Map<String, dynamic>;
    } on Object {
      return null;
    }
  }

  void _removeSocket(WebSocket socket) {
    _pairedSockets.removeWhere((_, value) => identical(value, socket));
    _pendingSockets.removeWhere((_, value) => identical(value, socket));
  }

  Future<void> disconnectClient() async {
    final socket = _clientSocket;
    _clientSocket = null;
    _clientDeviceId = null;
    await socket?.close();
  }

  Future<void> stop() async {
    _probeTimer?.cancel();
    _probeTimer = null;
    _udp?.close();
    _udp = null;
    await _httpServer?.close(force: true);
    _httpServer = null;
    for (final socket in _pairedSockets.values.toList()) {
      await socket.close();
    }
    for (final socket in _pendingSockets.values.toList()) {
      await socket.close();
    }
    _pairedSockets.clear();
    _pendingSockets.clear();
    await disconnectClient();
    devices.value = [];
    pendingDevices.value = [];
    _autoConnectAttempted = false;
    status.value = 'Stopped';
  }

  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    _disposed = true;
    await stop();
    await _messages.close();
    devices.dispose();
    pendingDevices.dispose();
    trustedDeviceIds.dispose();
    status.dispose();
  }
}
