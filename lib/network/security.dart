import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

class SecurityException implements Exception {
  const SecurityException(this.message);
  final String message;
  @override
  String toString() => 'SecurityException: $message';
}

/// Provides HMAC-SHA256 message authentication and replay protection using the
/// shared room secret exchanged out-of-band via the host's QR code.
class MessageSigner {
  MessageSigner({required String roomSecret})
      : _keyBytes = utf8.encode(roomSecret.isEmpty ? 'imposter-local-session' : roomSecret);

  final List<int> _keyBytes;
  int _outgoingSeq = 0;
  final Map<String, int> _highestSeqBySender = {};

  static String randomToken({int byteLength = 16}) {
    final rng = Random.secure();
    return List.generate(
      byteLength,
      (_) => rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  static String fingerprint(String roomSecret) {
    final digest = sha256.convert(utf8.encode(roomSecret)).toString();
    return digest.substring(0, 8).toUpperCase();
  }

  Map<String, dynamic> sign({
    required String senderId,
    required Map<String, dynamic> payload,
  }) {
    final seq = ++_outgoingSeq;
    final ts = DateTime.now().millisecondsSinceEpoch;
    final canonical = _canonicalize(senderId, seq, ts, payload);
    final mac = Hmac(sha256, _keyBytes).convert(utf8.encode(canonical)).toString();
    return {
      'from': senderId,
      'seq': seq,
      'ts': ts,
      'payload': payload,
      'mac': mac,
    };
  }

  Map<String, dynamic> verify(Map<String, dynamic> envelope) {
    final senderId = envelope['from'];
    final seq = envelope['seq'];
    final ts = envelope['ts'];
    final payload = envelope['payload'];
    final mac = envelope['mac'];

    if (senderId is! String ||
        seq is! int ||
        ts is! int ||
        payload is! Map<String, dynamic> ||
        mac is! String) {
      throw const SecurityException('Malformed signed envelope.');
    }

    final canonical = _canonicalize(senderId, seq, ts, payload);
    final expected = Hmac(sha256, _keyBytes).convert(utf8.encode(canonical)).toString();
    if (!_constantTimeEquals(mac, expected)) {
      throw const SecurityException('Invalid HMAC signature.');
    }

    final lastSeq = _highestSeqBySender[senderId] ?? 0;
    if (seq <= lastSeq) {
      throw SecurityException('Replayed or out-of-order message (seq=$seq <= $lastSeq).');
    }
    _highestSeqBySender[senderId] = seq;
    return payload;
  }

  void resetSender(String senderId) {
    _highestSeqBySender.remove(senderId);
  }

  String _canonicalize(
    String senderId,
    int seq,
    int ts,
    Map<String, dynamic> payload,
  ) =>
      '$senderId|$seq|$ts|${jsonEncode(payload)}';

  bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }
}
