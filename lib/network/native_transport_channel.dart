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
    _eventSub = _eventChannel.receiveBroadcastStream().listen(
      _handleNativeEvent,
      onError: (Object err) {
        _eventController.add(TransportStateEvent(
          state: 'error',
          detail: err.toString(),
          transport: _activeKind,
        ));
      },
    );
  }

  static const MethodChannel _channel = MethodChannel('imposter/local_transport');
  static const EventChannel _eventChannel = EventChannel('imposter/local_transport/events');

  TransportKind _activeKind;
  bool dualStack;
  StreamSubscription<dynamic>? _eventSub;

  final _peersController = StreamController<List<PeerInfo>>.broadcast();
  final _packetsController = StreamController<IncomingPacket>.broadcast();
  final _eventController = StreamController<TransportStateEvent>.broadcast();
  final _hostInfoController = StreamController<HostInfoEvent>.broadcast();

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
    dualStack = false;
    if (_activeKind == next) return;
    await stop();
    _activeKind = next;
  }

  @override
  Future<void> host({
    String roomCode = '',
    String hostName = 'Host',
    int port = 45678,
  }) async {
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
      final supported = candidate == TransportKind.wifiDirect
          ? (caps.wifiDirectAvailable && caps.wifiEnabled)
          : (caps.bluetoothAvailable && caps.bluetoothEnabled);
      if (!supported) continue;
      try {
        await switchTransport(candidate);
        await startDiscovery();
        return candidate;
      } on PlatformException {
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
    }
  }

  void _handleNativeEvent(dynamic event) {
    if (event is! Map) return;
    final type = event['type'] as String? ?? '';
    final tKind = _parseKind(event['transport'] as String?);
    switch (type) {
      case 'peers':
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
        _hostInfoController.add(HostInfoEvent(
          ssid: event['ssid'] as String? ?? '',
          psk: event['psk'] as String? ?? '',
          hostIp: event['ip'] as String? ?? '',
          port: (event['port'] as num?)?.toInt() ?? 45678,
          btName: event['btName'] as String? ?? '',
        ));
        break;
      case 'data':
        final peerId = event['peerId'] as String? ?? '';
        final rawBytes = event['bytes'];
        if (rawBytes is Uint8List) {
          _packetsController.add(IncomingPacket(peerId: peerId, bytes: rawBytes));
        } else if (rawBytes is List<int>) {
          _packetsController.add(IncomingPacket(peerId: peerId, bytes: rawBytes));
        }
        break;
      case 'state':
        _eventController.add(TransportStateEvent(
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
    await _eventSub?.cancel();
    await _peersController.close();
    await _packetsController.close();
    await _eventController.close();
    await _hostInfoController.close();
  }
}
