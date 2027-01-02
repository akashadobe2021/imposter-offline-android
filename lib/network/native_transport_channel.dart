import 'dart:async';

import 'package:flutter/services.dart';

import 'transport.dart';

class DeviceCapabilities {
  const DeviceCapabilities({
    required this.wifiDirectAvailable,
    required this.bluetoothAvailable,
    required this.bluetoothEnabled,
    this.wifiEnabled = false,
    this.locationEnabled = false,
    this.sdkInt = 0,
    this.btName = '',
  });

  final bool wifiDirectAvailable;
  final bool wifiEnabled;
  final bool bluetoothAvailable;
  final bool bluetoothEnabled;
  final bool locationEnabled;
  final int sdkInt;
  final String btName;

  static const unknown = DeviceCapabilities(
    wifiDirectAvailable: false,
    bluetoothAvailable: false,
    bluetoothEnabled: false,
  );
}

class HostInfoEvent {
  const HostInfoEvent({
    this.ssid = '',
    this.psk = '',
    this.hostIp = '',
    this.port = 45678,
    this.btName = '',
  });

  final String ssid;
  final String psk;
  final String hostIp;
  final int port;
  final String btName;
}

class HostDualResult {
  const HostDualResult({
    required this.wifiDirect,
    required this.bluetooth,
    this.wifiError,
    this.btError,
    this.btName = '',
  });

  final bool wifiDirect;
  final bool bluetooth;
  final String? wifiError;
  final String? btError;
  final String btName;

  bool get anyReady => wifiDirect || bluetooth;
}

/// Bridges Dart to the native Android Wi-Fi Direct (plus WifiNetworkSpecifier
/// direct QR join) and Bluetooth Classic RFCOMM transport managers.
class NativeTransportChannel implements LocalTransport {
  NativeTransportChannel({
    TransportKind preferredKind = TransportKind.wifiDirect,
    this.dualStack = false,
  }) : _activeKind = preferredKind {
    _registerInstance(this);
  }

  static const MethodChannel _channel = MethodChannel('imposter/local_transport');
  static const EventChannel _eventChannel = EventChannel('imposter/local_transport/events');

  static final Set<NativeTransportChannel> _activeInstances = {};
  static StreamSubscription<dynamic>? _sharedEventSub;

  static void _registerInstance(NativeTransportChannel instance) {
    _activeInstances.add(instance);
    _sharedEventSub ??= _eventChannel.receiveBroadcastStream().listen(
      (dynamic event) {
        for (final target in List<NativeTransportChannel>.of(_activeInstances)) {
          target._handleNativeEvent(event);
        }
      },
      onError: (Object err) {
        for (final target in List<NativeTransportChannel>.of(_activeInstances)) {
          target._emitState(TransportStateEvent(
            state: 'error',
            detail: err.toString(),
            transport: target._activeKind,
          ));
        }
      },
    );
  }

  static Future<void> _unregisterInstance(NativeTransportChannel instance) async {
    _activeInstances.remove(instance);
    if (_activeInstances.isEmpty && _sharedEventSub != null) {
      final sub = _sharedEventSub;
      _sharedEventSub = null;
      await sub?.cancel();
    }
  }

  TransportKind _activeKind;
  bool dualStack;
  bool _disposed = false;
  HostInfoEvent? _lastHostInfo;

  final _peersController = StreamController<List<PeerInfo>>.broadcast();
  final _packetsController = StreamController<IncomingPacket>.broadcast();
  final _eventController = StreamController<TransportStateEvent>.broadcast();
  final _hostInfoController = StreamController<HostInfoEvent>.broadcast();

  void _emitState(TransportStateEvent event) {
    if (!_disposed && !_eventController.isClosed) {
      _eventController.add(event);
    }
  }

  @override
  TransportKind get kind => _activeKind;

  String get _wireTransportKey => dualStack ? 'auto' : _kindKey(_activeKind);

  @override
  Stream<List<PeerInfo>> get discoveredPeers => _peersController.stream;

  @override
  Stream<IncomingPacket> get incomingPackets => _packetsController.stream;

  @override
  Stream<TransportStateEvent> get connectionEvents => _eventController.stream;

  Stream<HostInfoEvent> get hostInfoEvents => _hostInfoController.stream;

  HostInfoEvent? get lastHostInfo => _lastHostInfo;

  static Future<DeviceCapabilities> queryCapabilities() async {
    try {
      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>('capabilities');
      if (raw == null) return DeviceCapabilities.unknown;
      return DeviceCapabilities(
        wifiDirectAvailable: raw['wifiDirectAvailable'] == true,
        wifiEnabled: raw['wifiEnabled'] == true,
        bluetoothAvailable: raw['bluetoothAvailable'] == true,
        bluetoothEnabled: raw['bluetoothEnabled'] == true,
        locationEnabled: raw['locationEnabled'] == true,
        sdkInt: (raw['sdkInt'] as num?)?.toInt() ?? 0,
        btName: raw['btName'] as String? ?? '',
      );
    } on MissingPluginException {
      return DeviceCapabilities.unknown;
    } on PlatformException {
      return DeviceCapabilities.unknown;
    }
  }

  static Future<bool> requestAllPermissions() async {
    try {
      return await _channel.invokeMethod<bool>('requestAllPermissions') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  static Future<bool> requestPermissions(TransportKind kind) async {
    try {
      return await _channel.invokeMethod<bool>('requestPermissions', {
            'transport': _kindKey(kind),
          }) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  static Future<void> ensureBluetoothEnabled({bool discoverable = false}) async {
    try {
      await _channel.invokeMethod('ensureBluetoothEnabled', {
        'discoverable': discoverable,
      });
    } on MissingPluginException {
      // Ignored in tests.
    } on PlatformException {
      // Ignored if OS blocks prompt.
    }
  }

  static Future<void> openWifiPanel() async {
    try {
      await _channel.invokeMethod('openWifiPanel');
    } on MissingPluginException {
      // Ignored in tests.
    } on PlatformException {
      // Ignored.
    }
  }

  static Future<void> openLocationSettings() async {
    try {
      await _channel.invokeMethod('openLocationSettings');
    } on MissingPluginException {
      // Ignored in tests.
    } on PlatformException {
      // Ignored.
    }
  }

  static Future<bool> hasCameraPermission() async {
    try {
      return await _channel.invokeMethod<bool>('hasCameraPermission') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  static Future<bool> requestCameraPermission() async {
    try {
      return await _channel.invokeMethod<bool>('requestCameraPermission') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  static Future<void> openAppSettings() async {
    try {
      await _channel.invokeMethod('openAppSettings');
    } on MissingPluginException {
      // Ignored in tests.
    } on PlatformException {
      // Ignored if settings screen cannot be launched.
    }
  }

  Future<void> switchTransport(TransportKind next) async {
    final wasDualStack = dualStack;
    dualStack = false;
    if (_activeKind == next && !wasDualStack) return;
    await stop();
    _activeKind = next;
  }

  @override
  Future<void> host({
    String roomCode = '',
    String hostName = 'Host',
    int port = 45678,
  }) async {
    dualStack = false;
    await _channel.invokeMethod('host', {
      'transport': _kindKey(_activeKind),
      'roomCode': roomCode,
      'hostName': hostName,
      'port': port,
    });
  }

  /// Starts both Wi-Fi Direct and Bluetooth host servers whenever enabled.
  Future<HostDualResult> hostDual({
    String roomCode = '',
    String hostName = 'Host',
    int port = 45678,
  }) async {
    dualStack = true;
    final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>('hostDual', {
      'roomCode': roomCode,
      'hostName': hostName,
      'port': port,
    });
    return HostDualResult(
      wifiDirect: raw?['wifiDirect'] == true,
      bluetooth: raw?['bluetooth'] == true,
      wifiError: raw?['wifiError'] as String?,
      btError: raw?['btError'] as String?,
      btName: raw?['btName'] as String? ?? '',
    );
  }

  @override
  Future<void> startDiscovery() async {
    await _channel.invokeMethod('startDiscovery', {
      'transport': _kindKey(_activeKind),
    });
  }

  /// Tries preferred transport first and falls back to the other if unavailable.
  Future<TransportKind> startDiscoveryWithFallback() async {
    final caps = await queryCapabilities();
    final order = _activeKind == TransportKind.bluetooth
        ? [TransportKind.bluetooth, TransportKind.wifiDirect]
        : [TransportKind.wifiDirect, TransportKind.bluetooth];

    for (final candidate in order) {
      final needsLocation = caps.sdkInt > 0 && caps.sdkInt <= 32;
      final supported = candidate == TransportKind.wifiDirect
          ? (caps.wifiDirectAvailable &&
              caps.wifiEnabled &&
              (!needsLocation || caps.locationEnabled))
          : (caps.bluetoothAvailable && caps.bluetoothEnabled);
      if (!supported) continue;
      try {
        await switchTransport(candidate);
        await startDiscovery();
        return candidate;
      } on PlatformException {
        continue;
      } on MissingPluginException {
        continue;
      }
    }
    throw StateError('Turn on Wi-Fi or Bluetooth to find nearby hosts.');
  }

  @override
  Future<void> connect(String peerId) async {
    dualStack = false;
    await _channel.invokeMethod('connect', {
      'transport': _kindKey(_activeKind),
      'peerId': peerId,
    });
  }

  /// Connects directly to a host's Wi-Fi Direct group using QR credentials.
  Future<void> connectDirect({
    required String ssid,
    required String psk,
    String hostIp = '192.168.49.1',
    int port = 45678,
  }) async {
    dualStack = false;
    _activeKind = TransportKind.wifiDirect;
    await _channel.invokeMethod('connectDirect', {
      'ssid': ssid,
      'psk': psk,
      'hostIp': hostIp,
      'port': port,
    });
  }

  @override
  Future<void> sendTo(String peerId, List<int> bytes) async {
    await _channel.invokeMethod('send', {
      'transport': _wireTransportKey,
      'peerId': peerId,
      'bytes': Uint8List.fromList(bytes),
    });
  }

  @override
  Future<void> broadcast(List<int> bytes) async {
    await _channel.invokeMethod('broadcast', {
      'transport': _wireTransportKey,
      'bytes': Uint8List.fromList(bytes),
    });
  }

  @override
  Future<void> stop() async {
    try {
      await _channel.invokeMethod('stop');
    } on MissingPluginException {
      // Ignored in non-Android test environments.
    } on PlatformException {
      // Best-effort cleanup.
    }
  }

  void _handleNativeEvent(dynamic event) {
    if (_disposed || event is! Map) return;
    final type = event['type'] as String? ?? '';
    final tKind = _parseKind(event['transport'] as String?);
    switch (type) {
      case 'peers':
        if (_peersController.isClosed) return;
        final rawList = (event['peers'] as List<dynamic>? ?? []);
        final peers = rawList
            .whereType<Map<dynamic, dynamic>>()
            .map((m) => PeerInfo(
                  m['id'] as String? ?? '',
                  m['name'] as String? ?? 'Unknown device',
                  transport: _parseKind(m['transport'] as String?),
                  connected: m['connected'] == true,
                  isImposterHost: m['isImposterHost'] == true,
                  roomCode: m['roomCode'] as String? ?? '',
                ))
            .where((p) => p.id.isNotEmpty)
            .toList();
        _peersController.add(peers);
        break;
      case 'host_info':
        final info = HostInfoEvent(
          ssid: event['ssid'] as String? ?? '',
          psk: event['psk'] as String? ?? '',
          hostIp: event['ip'] as String? ?? '',
          port: (event['port'] as num?)?.toInt() ?? 45678,
          btName: event['btName'] as String? ?? '',
        );
        _lastHostInfo = info;
        if (!_hostInfoController.isClosed) {
          _hostInfoController.add(info);
        }
        break;
      case 'data':
        if (_packetsController.isClosed) return;
        final peerId = event['peerId'] as String? ?? '';
        if (peerId.isEmpty) return;
        final rawBytes = event['bytes'];
        if (rawBytes is Uint8List) {
          _packetsController.add(IncomingPacket(peerId: peerId, bytes: rawBytes));
        } else if (rawBytes is List<int>) {
          _packetsController.add(IncomingPacket(peerId: peerId, bytes: rawBytes));
        }
        break;
      case 'state':
        _emitState(TransportStateEvent(
          state: event['state'] as String? ?? 'unknown',
          detail: event['detail'] as String? ?? '',
          peerId: event['peerId'] as String?,
          transport: tKind,
        ));
        break;
    }
  }

  static String _kindKey(TransportKind kind) =>
      kind == TransportKind.bluetooth ? 'bluetooth' : 'wifi_direct';

  static TransportKind _parseKind(String? value) {
    switch (value) {
      case 'bluetooth':
        return TransportKind.bluetooth;
      case 'wifi_direct':
      default:
        return TransportKind.wifiDirect;
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _unregisterInstance(this);
    await _peersController.close();
    await _packetsController.close();
    await _eventController.close();
    await _hostInfoController.close();
  }
}
