import 'dart:convert';
import 'dart:math';

class RoomInvite {
  const RoomInvite({
    required this.roomCode,
    required this.hostName,
    required this.transport,
    this.secret = '',
    this.peerHint = '',
    this.port = 45678,
    this.version = 2,
    this.ssid = '',
    this.psk = '',
    this.hostIp = '',
    this.btName = '',
  });

  final String roomCode;
  final String hostName;
  final String transport;
  final String secret;
  final String peerHint;
  final int port;
  final int version;
  final String ssid;
  final String psk;
  final String hostIp;
  final String btName;

  /// True when the QR code contains direct Wi-Fi group credentials for
  /// one-tap Android 10+ auto-connection without waiting on P2P discovery.
  bool get hasDirectWifi =>
      ssid.isNotEmpty && psk.isNotEmpty && port >= 1 && port <= 65535;

  RoomInvite copyWith({
    String? roomCode,
    String? hostName,
    String? transport,
    String? secret,
    String? peerHint,
    int? port,
    int? version,
    String? ssid,
    String? psk,
    String? hostIp,
    String? btName,
  }) =>
      RoomInvite(
        roomCode: roomCode ?? this.roomCode,
        hostName: hostName ?? this.hostName,
        transport: transport ?? this.transport,
        secret: secret ?? this.secret,
        peerHint: peerHint ?? this.peerHint,
        port: port ?? this.port,
        version: version ?? this.version,
        ssid: ssid ?? this.ssid,
        psk: psk ?? this.psk,
        hostIp: hostIp ?? this.hostIp,
        btName: btName ?? this.btName,
      );

  String encode() => jsonEncode({
        'v': version,
        'app': 'imposter-offline',
        'room': roomCode,
        'host': hostName,
        'transport': transport,
        if (secret.isNotEmpty) 'secret': secret,
        if (peerHint.isNotEmpty) 'peer': peerHint,
        if (ssid.isNotEmpty) 'ssid': ssid,
        if (psk.isNotEmpty) 'psk': psk,
        if (hostIp.isNotEmpty) 'ip': hostIp,
        if (btName.isNotEmpty) 'bt': btName,
        'port': port,
      });

  static String _optionalString(Map<String, dynamic> map, String key) {
    final value = map[key];
    if (value == null) return '';
    if (value is! String) {
      throw FormatException('QR field "$key" must be a string.');
    }
    return value;
  }

  static RoomInvite decode(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('QR payload must be a JSON object.');
    }
    final rawVersion = decoded['v'];
    final v = rawVersion is num ? rawVersion.toInt() : null;
    if (decoded['app'] != 'imposter-offline' || (v != 1 && v != 2 && v != 3)) {
      throw const FormatException('This QR code is not a supported Imposter room.');
    }
    final room = decoded['room'];
    final host = decoded['host'];
    final transport = decoded['transport'];
    if (room is! String ||
        room.trim().isEmpty ||
        host is! String ||
        host.trim().isEmpty ||
        transport is! String ||
        transport.trim().isEmpty) {
      throw const FormatException('QR room invitation is missing required fields.');
    }
    final rawPort = decoded['port'];
    int port = 45678;
    if (rawPort != null) {
      if (rawPort is! num || !rawPort.isFinite) {
        throw const FormatException('QR room invitation has an invalid port.');
      }
      port = rawPort.toInt();
      if (port < 1 || port > 65535) {
        throw const FormatException('QR room invitation port must be between 1 and 65535.');
      }
    }
    final normalizedTransport = transport.trim();
    const allowedTransports = {'wifi_direct', 'bluetooth', 'auto', 'wifi', 'local_only'};
    if (!allowedTransports.contains(normalizedTransport.toLowerCase())) {
      throw const FormatException('QR room invitation uses an unsupported transport.');
    }
    final int version = v!;
    return RoomInvite(
      roomCode: room.trim().toUpperCase(),
      hostName: host.trim(),
      transport: normalizedTransport,
      secret: _optionalString(decoded, 'secret'),
      peerHint: _optionalString(decoded, 'peer'),
      port: port,
      version: version,
      ssid: _optionalString(decoded, 'ssid'),
      psk: _optionalString(decoded, 'psk'),
      hostIp: _optionalString(decoded, 'ip'),
      btName: _optionalString(decoded, 'bt'),
    );
  }

  static String newCode() {
    const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    final rng = Random.secure();
    return List.generate(6, (_) => chars[rng.nextInt(chars.length)]).join();
  }

  static String newSecret({int bytes = 16}) {
    final rng = Random.secure();
    return List.generate(
      bytes,
      (_) => rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }
}
