import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:window_manager/window_manager.dart';

import '../../app_version.dart';
import '../network/connection_service.dart';
import '../streaming/webrtc_mirror_controller.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  ConnectionService? _connection;
  WebRtcMirrorController? _mirror;
  StreamSubscription<Map<String, dynamic>>? _events;
  bool _running = false;
  bool _booting = true;
  bool _connecting = false;
  bool _rendererReady = false;
  String _quality = 'low';
  String _status = 'Preparing local connection…';
  List<MirrorDevice> _devices = const [];
  List<MirrorDevice> _pending = const [];
  List<String> _trusted = const [];

  bool _windowMaximized = false;

  bool get _isWindows => Platform.isWindows;
  bool get _isAndroid => Platform.isAndroid;

  @override
  void initState() {
    super.initState();
    _initialize();
  }

  Future<void> _initialize() async {
    try {
      final connection = await ConnectionService.create();
      final mirror = WebRtcMirrorController(connection);
      mirror.rendererRevision.addListener(_onRendererChanged);
      connection.devices.addListener(_refresh);
      connection.pendingDevices.addListener(_refresh);
      connection.trustedDeviceIds.addListener(_refresh);
      connection.status.addListener(_refresh);
      _events = connection.messages.listen(_onMessage);
      if (!mounted) {
        return;
      }
      setState(() {
        _connection = connection;
        _mirror = mirror;
        _booting = false;
        _status = 'Ready. Start the receiver or search for a PC.';
      });
    } catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _booting = false;
        _status = 'Initialization failed: $error';
      });
    }
  }

  void _onRendererChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _copyDiagnostics() async {
    final log = _mirror?.diagnosticLog ?? '';
    await Clipboard.setData(ClipboardData(text: log));
    if (mounted) {
      final path = _mirror?.diagnosticFilePath;
      setState(() => _status = log.isEmpty
          ? 'No mirror diagnostics have been recorded yet.'
          : path == null
              ? 'Diagnostics copied. Paste them into ChatGPT for review.'
              : 'Diagnostics copied. Saved to $path');
    }
  }

  void _refresh() {
    final connection = _connection;
    if (!mounted || connection == null) {
      return;
    }
    setState(() {
      _devices = connection.devices.value;
      _pending = connection.pendingDevices.value;
      _trusted = connection.trustedDeviceIds.value;
      _status = connection.status.value;
    });
  }

  void _onMessage(Map<String, dynamic> message) {
    if (message['type'] == 'pair_accepted' && _isAndroid) {
      if (mounted) {
        setState(() => _connecting = false);
      }
      _beginScreenShare();
    }
    if (message['type'] == 'pair_rejected' && mounted) {
      setState(() => _connecting = false);
    }
  }

  Future<void> _beginScreenShare() async {
    final mirror = _mirror;
    if (mirror == null || !mounted) {
      return;
    }
    setState(() =>
        _status = 'Android screen permission is required to begin sharing.');
    try {
      await mirror.initialize();
      if (!mounted) {
        return;
      }
      setState(() => _rendererReady = true);
      await mirror.startScreenShare(quality: _quality);
      if (mounted) {
        setState(() => _status = 'Screen sharing. Keep Instant Mirror open.');
      }
    } catch (error) {
      if (mounted) {
        setState(() => _status = 'Screen sharing was not started: $error');
      }
    }
  }

  Future<void> _changeQuality(String? value) async {
    if (value == null) {
      return;
    }
    setState(() => _quality = value);
    try {
      await _mirror?.setQuality(value);
    } catch (error) {
      if (mounted) {
        setState(() => _status = 'Could not update stream quality: $error');
      }
    }
  }

  Future<void> _toggle() async {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    if (_running) {
      await _mirror?.stop();
      await connection.stop();
      if (mounted) {
        setState(() => _running = false);
      }
      return;
    }
    try {
      if (_isWindows) {
        await _mirror?.initialize();
        if (mounted) {
          setState(() => _rendererReady = true);
        }
      }
      await connection.start(receiver: _isWindows);
      if (mounted) {
        setState(() => _running = true);
      }
    } catch (error) {
      if (mounted) {
        setState(() => _status = 'Could not start local service: $error');
      }
    }
  }

  Future<void> _connect(MirrorDevice device) async {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    setState(() => _connecting = true);
    try {
      await connection.connectTo(device);
    } catch (_) {
      if (mounted) {
        setState(() => _connecting = false);
      }
    }
  }

  Future<void> _approve(String id) async {
    await _connection?.approveDevice(id);
  }

  Future<void> _reject(String id) async {
    _connection?.rejectDevice(id);
  }

  Future<void> _revoke(String id) async {
    await _connection?.revokeDevice(id);
  }

  @override
  void dispose() {
    _events?.cancel();
    final connection = _connection;
    if (connection != null) {
      connection.devices.removeListener(_refresh);
      connection.pendingDevices.removeListener(_refresh);
      connection.trustedDeviceIds.removeListener(_refresh);
      connection.status.removeListener(_refresh);
      _mirror?.rendererRevision.removeListener(_onRendererChanged);
      unawaited(_mirror?.dispose());
      unawaited(connection.dispose());
    }
    super.dispose();
  }

  Widget _windowButton(IconData icon, String tooltip, VoidCallback onPressed,
      {bool close = false}) {
    return Tooltip(
      message: tooltip,
      child: SizedBox(
        width: 44,
        height: 44,
        child: IconButton(
          padding: EdgeInsets.zero,
          iconSize: 16,
          onPressed: onPressed,
          style: IconButton.styleFrom(
            shape:
                const RoundedRectangleBorder(borderRadius: BorderRadius.zero),
            foregroundColor: close ? Colors.white : Colors.white70,
          ),
          icon: Icon(icon),
        ),
      ),
    );
  }

  Widget _buildWindowsMirrorSurface() {
    return Stack(
      fit: StackFit.expand,
      children: [
        Container(
          color: Colors.black,
          alignment: Alignment.center,
          child: _mirror != null && _rendererReady
              ? LayoutBuilder(
                  builder: (context, constraints) {
                    _mirror!.noteVideoViewSize(
                      constraints.maxWidth,
                      constraints.maxHeight,
                    );
                    return RTCVideoView(
                      _mirror!.renderer,
                      objectFit:
                          RTCVideoViewObjectFit.RTCVideoViewObjectFitContain,
                    );
                  },
                )
              : const Text(
                  'Waiting for your phone to connect…',
                  style: TextStyle(color: Colors.white38, fontSize: 16),
                ),
        ),
        Positioned(
          top: 16,
          left: 16,
          child: SizedBox(
            width: 340,
            child: Card(
              color: const Color(0xE8171A26),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('New connection requests (${_pending.length})',
                        style: const TextStyle(fontWeight: FontWeight.bold)),
                    if (_pending.isEmpty)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 8),
                        child: Text('New phones will appear here for approval.',
                            style:
                                TextStyle(color: Colors.white54, fontSize: 12)),
                      ),
                    ..._pending.map((device) => ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: const Icon(Icons.phone_android),
                          title: Text(device.name),
                          trailing: Wrap(
                            spacing: 0,
                            children: [
                              IconButton(
                                tooltip: 'Approve device',
                                onPressed: () => _approve(device.id),
                                icon: const Icon(Icons.check_circle,
                                    color: Colors.greenAccent),
                              ),
                              IconButton(
                                tooltip: 'Reject device',
                                onPressed: () => _reject(device.id),
                                icon: const Icon(Icons.cancel,
                                    color: Colors.redAccent),
                              ),
                            ],
                          ),
                        )),
                    const Divider(height: 16),
                    Text('Trusted devices (${_trusted.length})',
                        style: const TextStyle(fontWeight: FontWeight.bold)),
                    ..._trusted.map((id) => ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: const Icon(Icons.verified_user_outlined),
                          title: Text(
                              'Device ${id.substring(0, id.length > 8 ? 8 : id.length)}'),
                          trailing: IconButton(
                            tooltip: 'Revoke trust',
                            onPressed: () => _revoke(id),
                            icon: const Icon(Icons.delete_outline),
                          ),
                        )),
                  ],
                ),
              ),
            ),
          ),
        ),
        Positioned(
          left: 16,
          right: 16,
          bottom: 16,
          child: Row(
            children: [
              Expanded(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: const Color(0xCC171A26),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 12),
                    child: Text(_booting ? 'Initializing…' : _status,
                        style: const TextStyle(color: Colors.white70)),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              FilledButton.icon(
                onPressed: _booting ? null : _toggle,
                icon: Icon(_running ? Icons.stop : Icons.play_arrow),
                label: Text(_running ? 'Stop receiver' : 'Start receiver'),
              ),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final role = _isWindows
        ? 'Windows receiver'
        : _isAndroid
            ? 'Android sender'
            : 'Unsupported platform';
    return Scaffold(
      appBar: _isWindows
          ? PreferredSize(
              preferredSize: const Size.fromHeight(44),
              child: GestureDetector(
                onPanStart: (_) => windowManager.startDragging(),
                child: Container(
                  height: 44,
                  color: const Color(0xFF11131B),
                  padding: const EdgeInsets.only(left: 16),
                  child: Row(
                    children: [
                      const Icon(Icons.screen_share_rounded,
                          size: 18, color: Color(0xFF9B8CFF)),
                      const SizedBox(width: 9),
                      const Text('Instant Mirror',
                          style: TextStyle(
                              fontWeight: FontWeight.w700, fontSize: 13)),
                      const SizedBox(width: 8),
                      Text(AppVersionLabel.text,
                          style: const TextStyle(
                              color: Colors.white54, fontSize: 12)),
                      const Spacer(),
                      Icon(
                          _running
                              ? Icons.wifi_tethering
                              : Icons.wifi_tethering_off,
                          size: 17,
                          color:
                              _running ? Colors.greenAccent : Colors.white54),
                      const SizedBox(width: 12),
                      _windowButton(Icons.copy_all, 'Copy diagnostics',
                          () => unawaited(_copyDiagnostics())),
                      _windowButton(Icons.minimize, 'Minimize',
                          () => windowManager.minimize()),
                      _windowButton(
                          _windowMaximized
                              ? Icons.filter_none
                              : Icons.crop_square,
                          _windowMaximized ? 'Restore' : 'Maximize', () async {
                        final maximized = await windowManager.isMaximized();
                        if (maximized) {
                          await windowManager.unmaximize();
                        } else {
                          await windowManager.maximize();
                        }
                        if (mounted) {
                          setState(() => _windowMaximized = !maximized);
                        }
                      }),
                      _windowButton(
                          Icons.close, 'Close', () => windowManager.close(),
                          close: true),
                    ],
                  ),
                ),
              ),
            )
          : AppBar(
              title: Row(
                children: [
                  const Text('Instant Mirror',
                      style: TextStyle(fontWeight: FontWeight.w700)),
                  const SizedBox(width: 8),
                  Text(AppVersionLabel.text,
                      style: const TextStyle(
                          color: Colors.white54,
                          fontSize: 13,
                          fontWeight: FontWeight.w500)),
                ],
              ),
              actions: [
                IconButton(
                  tooltip: 'Copy diagnostics',
                  onPressed: _copyDiagnostics,
                  icon: const Icon(Icons.copy_all),
                ),
                Padding(
                  padding: const EdgeInsets.only(right: 16),
                  child: Icon(
                      _running
                          ? Icons.wifi_tethering
                          : Icons.wifi_tethering_off,
                      color: _running ? Colors.greenAccent : Colors.white54),
                ),
              ],
            ),
      body: _isWindows
          ? _buildWindowsMirrorSurface()
          : Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 760),
                child: ListView(
                  padding: const EdgeInsets.all(24),
                  children: [
                    const SizedBox(height: 8),
                    const Icon(Icons.screen_share_rounded,
                        size: 64, color: Color(0xFF9B8CFF)),
                    const SizedBox(height: 12),
                    Text(role,
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.headlineSmall),
                    const SizedBox(height: 8),
                    Text(
                      _isWindows
                          ? 'Keep this receiver open. Your phone can find it on the same Wi-Fi or hotspot.'
                          : 'Find your Windows PC on the same Wi-Fi or phone hotspot. No internet is needed.',
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.white60),
                    ),
                    const SizedBox(height: 20),
                    Card(
                      color: const Color(0xFF171A26),
                      child: Padding(
                        padding: const EdgeInsets.all(18),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text('Connection status',
                                style: TextStyle(fontWeight: FontWeight.bold)),
                            const SizedBox(height: 10),
                            Text(_booting ? 'Initializing…' : _status,
                                style: const TextStyle(color: Colors.white70)),
                            const SizedBox(height: 16),
                            SizedBox(
                              width: double.infinity,
                              child: FilledButton.icon(
                                onPressed:
                                    _booting || (!_isWindows && !_isAndroid)
                                        ? null
                                        : _toggle,
                                icon: Icon(
                                    _running ? Icons.stop : Icons.play_arrow),
                                label: Text(_running
                                    ? 'Stop ${_isWindows ? 'receiver' : 'discovery'}'
                                    : 'Start ${_isWindows ? 'receiver' : 'search'}'),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (_isWindows) ...[
                      const SizedBox(height: 20),
                      Text('New connection requests (${_pending.length})',
                          style: Theme.of(context).textTheme.titleMedium),
                      if (_pending.isEmpty)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 10),
                          child: Text(
                              'New phones will appear here for your approval.',
                              style: TextStyle(color: Colors.white54)),
                        ),
                      ..._pending.map((device) => Card(
                            child: ListTile(
                              leading: const Icon(Icons.phone_android),
                              title: Text(device.name),
                              subtitle: const Text('Not trusted yet'),
                              trailing: Wrap(
                                spacing: 4,
                                children: [
                                  IconButton(
                                    tooltip: 'Approve device',
                                    onPressed: () => _approve(device.id),
                                    icon: const Icon(Icons.check_circle,
                                        color: Colors.greenAccent),
                                  ),
                                  IconButton(
                                    tooltip: 'Reject device',
                                    onPressed: () => _reject(device.id),
                                    icon: const Icon(Icons.cancel,
                                        color: Colors.redAccent),
                                  ),
                                ],
                              ),
                            ),
                          )),
                      const SizedBox(height: 14),
                      Text('Trusted devices (${_trusted.length})',
                          style: Theme.of(context).textTheme.titleMedium),
                      ..._trusted.map((id) => ListTile(
                            leading: const Icon(Icons.verified_user_outlined),
                            title: Text(
                                'Device ${id.substring(0, id.length > 8 ? 8 : id.length)}'),
                            trailing: IconButton(
                              tooltip: 'Revoke trust',
                              onPressed: () => _revoke(id),
                              icon: const Icon(Icons.delete_outline),
                            ),
                          )),
                      if (_mirror != null && _rendererReady)
                        Container(
                          width: double.infinity,
                          height: MediaQuery.sizeOf(context).height - 220,
                          margin: const EdgeInsets.only(top: 16),
                          decoration: BoxDecoration(
                            color: Colors.black,
                            borderRadius: BorderRadius.circular(16),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: RTCVideoView(
                            _mirror!.renderer,
                            objectFit: RTCVideoViewObjectFit
                                .RTCVideoViewObjectFitContain,
                          ),
                        ),
                    ],
                    if (_isAndroid) ...[
                      const SizedBox(height: 18),
                      Card(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 16, vertical: 8),
                          child: Row(
                            children: [
                              const Expanded(child: Text('Stream quality')),
                              DropdownButton<String>(
                                value: _quality,
                                items: const [
                                  DropdownMenuItem(
                                      value: 'low', child: Text('Low data')),
                                  DropdownMenuItem(
                                      value: 'balanced',
                                      child: Text('Balanced')),
                                  DropdownMenuItem(
                                      value: 'high',
                                      child: Text('High quality')),
                                ],
                                onChanged: _changeQuality,
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 20),
                      Text('Available PCs (${_devices.length})',
                          style: Theme.of(context).textTheme.titleMedium),
                      const SizedBox(height: 8),
                      if (_devices.isEmpty)
                        const Text(
                            'No receiver found yet. Start the receiver on Windows and keep both devices on the same network.',
                            style: TextStyle(color: Colors.white54))
                      else
                        ..._devices.map((device) => Card(
                              child: ListTile(
                                leading: const Icon(Icons.desktop_windows),
                                title: Text(device.name),
                                subtitle:
                                    Text('${device.address}:${device.port}'),
                                trailing: _connecting
                                    ? const SizedBox(
                                        width: 20,
                                        height: 20,
                                        child: CircularProgressIndicator(
                                            strokeWidth: 2),
                                      )
                                    : const Icon(Icons.chevron_right),
                                onTap:
                                    _connecting ? null : () => _connect(device),
                              ),
                            )),
                      if (_mirror != null && _rendererReady)
                        Container(
                          height: 240,
                          margin: const EdgeInsets.only(top: 16),
                          decoration: BoxDecoration(
                            color: Colors.black,
                            borderRadius: BorderRadius.circular(16),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: RTCVideoView(_mirror!.renderer),
                        ),
                    ],
                    const SizedBox(height: 20),
                    const Text(
                      'Android displays a system screen-capture permission prompt before sharing. Some phone hotspots block device-to-device traffic; those networks may not work until client isolation is disabled.',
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
