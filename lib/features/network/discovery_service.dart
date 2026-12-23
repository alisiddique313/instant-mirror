import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

class MirrorDevice {
  const MirrorDevice(
      {required this.id,
      required this.name,
      required this.address,
      required this.port});
  final String id;
  final String name;
  final String address;
  final int port;
}

class DiscoveryService {
  static const int discoveryPort = 47831;
  static const int signalingPort = 47832;
  static const String protocol = 'instant-mirror/1';
  final ValueNotifier<List<MirrorDevice>> devices = ValueNotifier([]);
  final ValueNotifier<String> status =
      ValueNotifier('Ready to discover devices');
  final String deviceId = const Uuid().v4();
  RawDatagramSocket? _socket;
  Timer? _probeTimer;
  bool _receiver = false;

  Future<void> start({required bool receiver}) async {
    if (_socket != null) return;
    _receiver = receiver;
    _socket = await RawDatagramSocket.bind(
      InternetAddress.anyIPv4,
      discoveryPort,
      reuseAddress: true,
      reusePort: false,
    );
    _socket!.broadcastEnabled = true;
    _socket!.listen(_onDatagram, onError: (Object error) {
      status.value = 'Discovery socket error: $error';
    });
    if (receiver) {
      status.value = 'Receiver discovery is active on UDP $discoveryPort';
    } else {
      status.value = 'Searching local network for Windows receivers…';
      _probeTimer =
          Timer.periodic(const Duration(seconds: 2), (_) => _broadcastProbe());
      _broadcastProbe();
    }
  }

  void _broadcastProbe() {
    final message = jsonEncode({
      'protocol': protocol,
      'type': 'discover',
      'deviceId': deviceId,
    });
    _socket?.send(utf8.encode(message), InternetAddress('255.255.255.255'),
        discoveryPort);
  }

  void _onDatagram(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final datagram = _socket?.receive();
    if (datagram == null) return;
    try {
      final data =
          jsonDecode(utf8.decode(datagram.data)) as Map<String, dynamic>;
      if (data['protocol'] != protocol || data['deviceId'] == deviceId) return;
      if (_receiver && data['type'] == 'discover') {
        final response = jsonEncode({
          'protocol': protocol,
          'type': 'receiver',
          'deviceId': deviceId,
          'name': Platform.localHostname,
          'port': signalingPort,
        });
        _socket?.send(utf8.encode(response), datagram.address, datagram.port);
      } else if (!_receiver && data['type'] == 'receiver') {
        final device = MirrorDevice(
          id: data['deviceId'] as String? ?? 'unknown',
          name: data['name'] as String? ?? 'Windows PC',
          address: datagram.address.address,
          port: data['port'] as int? ?? signalingPort,
        );
        final current = [...devices.value];
        current.removeWhere((item) => item.id == device.id);
        current.add(device);
        devices.value = current;
        status.value = 'Found ${current.length} Windows receiver(s)';
      }
    } on FormatException {
      // Ignore unrelated LAN packets.
    } on TypeError {
      // Ignore packets that do not match this protocol.
    }
  }

  Future<void> stop() async {
    _probeTimer?.cancel();
    _probeTimer = null;
    _socket?.close();
    _socket = null;
    devices.value = [];
    status.value = 'Discovery stopped';
  }

  void dispose() {
    _probeTimer?.cancel();
    _socket?.close();
    devices.dispose();
    status.dispose();
  }
}
