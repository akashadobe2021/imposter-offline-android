import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:imposter_offline/network/protocol.dart';
import 'package:imposter_offline/network/room_invite.dart';
import 'package:imposter_offline/network/security.dart';

void main() {
  test('RoomInvite v2 round-trips and remains backward compatible with v1', () {
    final secret = RoomInvite.newSecret();
    final v2 = RoomInvite(
      roomCode: 'AB12CD',
      hostName: 'Host',
      transport: 'wifi_direct',
      secret: secret,
      peerHint: 'PixelHost',
      port: 45678,
    );
    final decoded = RoomInvite.decode(v2.encode());
    expect(decoded.roomCode, 'AB12CD');
    expect(decoded.secret, secret);
    expect(decoded.peerHint, 'PixelHost');
    expect(decoded.port, 45678);

    final v1Raw = jsonEncode({
      'v': 1,
      'app': 'imposter-offline',
      'room': 'ZZ99XX',
      'host': 'OldHost',
      'transport': 'Bluetooth',
    });
    final v1 = RoomInvite.decode(v1Raw);
    expect(v1.roomCode, 'ZZ99XX');
    expect(v1.secret, '');
    expect(v1.hasDirectWifi, isFalse);

    final direct = v2.copyWith(
      version: 3,
      ssid: 'DIRECT-AB-Imposter',
      psk: 'secretpass99',
      hostIp: '192.168.49.1',
      btName: 'Akash Phone',
    );
    expect(direct.hasDirectWifi, isTrue);
    final directDecoded = RoomInvite.decode(direct.encode());
    expect(directDecoded.ssid, 'DIRECT-AB-Imposter');
    expect(directDecoded.psk, 'secretpass99');
    expect(directDecoded.hostIp, '192.168.49.1');
    expect(directDecoded.btName, 'Akash Phone');
    expect(directDecoded.hasDirectWifi, isTrue);
  });

  test('MessageSigner authenticates valid envelopes and rejects tampering/replays', () {
    final sender = MessageSigner(roomSecret: 'super-secret-room-key');
    final receiver = MessageSigner(roomSecret: 'super-secret-room-key');

    final env = sender.sign(senderId: 'alice', payload: {'type': 'vote_submit', 'target': 'bob'});
    final verified = receiver.verify(env);
    expect(verified['target'], 'bob');

    // Replay must fail.
    expect(() => receiver.verify(env), throwsA(isA<SecurityException>()));

    // Tampered payload must fail.
    final env2 = sender.sign(senderId: 'alice', payload: {'type': 'vote_submit', 'target': 'bob'});
    final tampered = Map<String, dynamic>.from(env2);
    tampered['payload'] = {'type': 'vote_submit', 'target': 'charlie'};
    expect(() => receiver.verify(tampered), throwsA(isA<SecurityException>()));

    // Wrong room secret must fail.
    final wrongKey = MessageSigner(roomSecret: 'wrong-key');
    expect(() => wrongKey.verify(env2), throwsA(isA<SecurityException>()));
  });

  test('FrameDecoder reassembles arbitrarily chunked byte streams', () {
    final bytes = FrameCodec.encode({'type': 'ping', 'value': 'hello'});
    final decoder = FrameDecoder();
    final collected = <Map<String, dynamic>>[];

    for (var i = 0; i < bytes.length; i += 3) {
      final end = (i + 3).clamp(0, bytes.length);
      collected.addAll(decoder.addChunk(bytes.sublist(i, end)));
    }
    expect(collected.length, 1);
    expect(collected.first['type'], 'ping');
    expect(collected.first['value'], 'hello');
  });
}
