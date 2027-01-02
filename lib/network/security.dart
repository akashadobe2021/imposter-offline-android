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
  MessageSigner({
    required String roomSecret,
    bool allowLegacyEmptySecret = true,
  })  : _usingDefaultSecret = roomSecret.isEmpty,
        _keyBytes = _resolveKeyBytes(roomSecret, allowLegacyEmptySecret);

  static const int _maxTrackedSenders = 64;

  final bool _usingDefaultSecret;
  final List<int> _keyBytes;
  int _outgoingSeq = 0;
  final Map<String, int> _highestSeqBySender = {};

  bool get isUsingDefaultSecret => _usingDefaultSecret;

  static List<int> _resolveKeyBytes(String roomSecret, bool allowLegacyEmptySecret) {
    if (roomSecret.isNotEmpty) return utf8.encode(roomSecret);
    if (!allowLegacyEmptySecret) {
      throw ArgumentError('A non-empty roomSecret is required.');
    }
    return utf8.encode('imposter-local-session');
  }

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

  static bool constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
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

  /// Verifies envelope shape and HMAC-SHA256 without updating sequence state.
  Map<String, dynamic> verifySignatureOnly(Map<String, dynamic> envelope) {
    final senderId = envelope['from'];
    final seq = envelope['seq'];
    final ts = envelope['ts'];
    final payload = envelope['payload'];
    final mac = envelope['mac'];

    if (senderId is! String ||
        senderId.isEmpty ||
        seq is! int ||
        seq <= 0 ||
        ts is! int ||
        ts <= 0 ||
        payload is! Map<String, dynamic> ||
        mac is! String) {
      throw const SecurityException('Malformed signed envelope.');
    }

    final canonical = _canonicalize(senderId, seq, ts, payload);
    final expected = Hmac(sha256, _keyBytes).convert(utf8.encode(canonical)).toString();
    if (!constantTimeEquals(mac, expected)) {
      throw const SecurityException('Invalid HMAC signature.');
    }
    return payload;
  }

  Map<String, dynamic> verify(Map<String, dynamic> envelope) {
    final payload = verifySignatureOnly(envelope);
    final senderId = envelope['from'] as String;
    final seq = envelope['seq'] as int;

    final lastSeq = _highestSeqBySender[senderId] ?? 0;
    if (seq <= lastSeq) {
      throw SecurityException('Replayed or out-of-order message (seq=$seq <= $lastSeq).');
    }
    _recordSenderSeq(senderId, seq);
    return payload;
  }

  /// Resets the tracked sequence counter for [senderId] after an authenticated
  /// token-verified reconnect and advances it to [newSeq].
  void acceptReconnectSequence(String senderId, int newSeq) {
    _recordSenderSeq(senderId, newSeq);
  }

  void resetSender(String senderId) {
    _highestSeqBySender.remove(senderId);
  }

  void _recordSenderSeq(String senderId, int seq) {
    if (!_highestSeqBySender.containsKey(senderId) &&
        _highestSeqBySender.length >= _maxTrackedSenders) {
      _highestSeqBySender.remove(_highestSeqBySender.keys.first);
    }
    _highestSeqBySender[senderId] = seq;
  }

  String _canonicalize(
    String senderId,
    int seq,
    int ts,
    Map<String, dynamic> payload,
  ) =>
      '$senderId|$seq|$ts|${jsonEncode(payload)}';
}
