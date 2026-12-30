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
  });

  final String roomCode;
  final String hostName;
  final String transport;
  final String secret;
  final String peerHint;
  final int port;
  final int version;

  String encode() => jsonEncode({
        'v': version,
        'app': 'imposter-offline',
        'room': roomCode,
        'host': hostName,
        'transport': transport,
        if (secret.isNotEmpty) 'secret': secret,
        if (peerHint.isNotEmpty) 'peer': peerHint,
        'port': port,
      });

  static RoomInvite decode(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('QR payload must be a JSON object.');
    }
    final v = (decoded['v'] as num?)?.toInt();
    if (decoded['app'] != 'imposter-offline' || (v != 1 && v != 2)) {
      throw const FormatException('This QR code is not a supported Imposter room.');
    }
    final room = decoded['room'];
    final host = decoded['host'];
    final transport = decoded['transport'];
    if (room is! String || room.trim().isEmpty || host is! String || transport is! String) {
      throw const FormatException('QR room invitation is missing required fields.');
    }
    return RoomInvite(
      roomCode: room.trim().toUpperCase(),
      hostName: host.trim(),
      transport: transport.trim(),
      secret: decoded['secret'] as String? ?? '',
      peerHint: decoded['peer'] as String? ?? '',
      port: (decoded['port'] as num?)?.toInt() ?? 45678,
      version: v ?? 2,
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
