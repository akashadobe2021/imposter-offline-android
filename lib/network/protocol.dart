import 'dart:convert';
import 'dart:typed_data';

class MessageType {
  static const hello = 'hello';
  static const welcome = 'welcome';
  static const reconnect = 'reconnect';
  static const lobbyState = 'lobby_state';
  static const readyToggle = 'ready_toggle';
  static const startGame = 'start_game';
  static const privateRole = 'private_role';
  static const phaseSync = 'phase_sync';
  static const voteSubmit = 'vote_submit';
  static const voteProgress = 'vote_progress';
  static const voteResults = 'vote_results';
  static const ping = 'ping';
  static const pong = 'pong';
  static const error = 'error';
  static const returnToLobby = 'return_to_lobby';
}

enum GamePhase {
  lobby,
  roleReveal,
  discussion,
  voting,
  results,
}

/// 4-byte big-endian length-prefixed UTF-8 JSON frame codec matching the
/// Android Kotlin Wi-Fi Direct and Bluetooth RFCOMM socket framing.
class FrameCodec {
  static const int maxFrameBytes = 1024 * 1024; // 1 MiB safety limit

  static Uint8List encode(Map<String, dynamic> envelope) {
    final jsonBytes = utf8.encode(jsonEncode(envelope));
    if (jsonBytes.length > maxFrameBytes) {
      throw ArgumentError('Frame exceeds maximum allowed size.');
    }
    final frame = Uint8List(4 + jsonBytes.length);
    final header = ByteData.sublistView(frame, 0, 4);
    header.setUint32(0, jsonBytes.length, Endian.big);
    frame.setRange(4, frame.length, jsonBytes);
    return frame;
  }

  static String encodeBase64(Map<String, dynamic> envelope) =>
      base64Encode(encode(envelope));
}

/// Stateful decoder that reassembles arbitrarily chunked TCP/RFCOMM byte streams
/// into complete JSON message envelopes.
class FrameDecoder {
  final BytesBuilder _buffer = BytesBuilder(copy: false);

  List<Map<String, dynamic>> addChunk(List<int> chunk) {
    _buffer.add(chunk);
    final results = <Map<String, dynamic>>[];

    while (true) {
      final bytes = _buffer.toBytes();
      if (bytes.length < 4) break;
      final length = ByteData.sublistView(bytes, 0, 4).getUint32(0, Endian.big);
      if (length <= 0 || length > FrameCodec.maxFrameBytes) {
        _buffer.clear();
        throw FormatException('Invalid frame length: $length');
      }
      if (bytes.length < 4 + length) break;

      final payloadBytes = bytes.sublist(4, 4 + length);
      final remaining = bytes.sublist(4 + length);
      _buffer.clear();
      if (remaining.isNotEmpty) {
        _buffer.add(remaining);
      }
      final decoded = jsonDecode(utf8.decode(payloadBytes));
      if (decoded is Map<String, dynamic>) {
        results.add(decoded);
      }
    }
    return results;
  }
}
