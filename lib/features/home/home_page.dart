import 'dart:io';
import 'package:flutter/material.dart';
import '../network/discovery_service.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final DiscoveryService _discovery = DiscoveryService();
  bool _running = false;
  String _status = 'Ready to discover devices';
  List<MirrorDevice> _devices = const [];

  bool get _isWindows => Platform.isWindows;
  bool get _isAndroid => Platform.isAndroid;

  @override
  void initState() {
    super.initState();
    _discovery.devices.addListener(_refresh);
    _discovery.status.addListener(_refresh);
  }

  void _refresh() {
    if (!mounted) return;
    setState(() {
      _devices = _discovery.devices.value;
      _status = _discovery.status.value;
    });
  }

  Future<void> _toggle() async {
    if (_running) {
      await _discovery.stop();
      setState(() => _running = false);
      return;
    }
    try {
      await _discovery.start(receiver: _isWindows);
      setState(() => _running = true);
    } catch (error) {
      setState(() => _status = 'Could not start discovery: $error');
    }
  }

  @override
  void dispose() {
    _discovery.devices.removeListener(_refresh);
    _discovery.status.removeListener(_refresh);
    _discovery.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final role = _isWindows ? 'Windows receiver' : _isAndroid ? 'Android sender' : 'Supported device';
    return Scaffold(
      appBar: AppBar(
        title: const Text('Instant Mirror', style: TextStyle(fontWeight: FontWeight.w700)),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 16),
            child: Icon(_running ? Icons.wifi_tethering : Icons.wifi_tethering_off,
                color: _running ? Colors.greenAccent : Colors.white54),
          ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: ListView(
            padding: const EdgeInsets.all(24),
            children: [
              const SizedBox(height: 24),
              const Icon(Icons.screen_share_rounded, size: 72, color: Color(0xFF9B8CFF)),
              const SizedBox(height: 18),
              Text(role, textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.headlineSmall),
              const SizedBox(height: 8),
              Text(
                _isWindows
                    ? 'Make this PC discoverable so your phone can connect.'
                    : 'Find a Windows receiver on the same Wi-Fi or phone hotspot.',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white60),
              ),
              const SizedBox(height: 28),
              Card(
                color: const Color(0xFF171A26),
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('Connection status', style: TextStyle(fontWeight: FontWeight.bold)),
                      const SizedBox(height: 10),
                      Text(_status, style: const TextStyle(color: Colors.white70)),
                      const SizedBox(height: 18),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton.icon(
                          onPressed: _toggle,
                          icon: Icon(_running ? Icons.stop : Icons.play_arrow),
                          label: Text(_running
                              ? 'Stop ${_isWindows ? 'receiver' : 'discovery'}'
                              : 'Start ${_isWindows ? 'receiver' : 'discovery'}'),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (_isAndroid) ...[
                const SizedBox(height: 22),
                Text('Available PCs (${_devices.length})',
                    style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 8),
                if (_devices.isEmpty)
                  const Text('No receiver found yet. Keep both devices on the same local network.',
                      style: TextStyle(color: Colors.white54))
                else
                  ..._devices.map((device) => Card(
                        child: ListTile(
                          leading: const Icon(Icons.desktop_windows),
                          title: Text(device.name),
                          subtitle: Text('${device.address}:${device.port}'),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () => setState(() => _status =
                              'Receiver discovered. Pairing and streaming are not connected yet.'),
                        ),
                      )),
              ],
              const SizedBox(height: 24),
              const Text(
                'Both devices must be on the same reachable Wi-Fi/hotspot network. Android always asks for screen-capture permission before sharing.',
                style: TextStyle(color: Colors.white38, fontSize: 12),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
