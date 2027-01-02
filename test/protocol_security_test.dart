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

  test('FrameDecoder handles multi-frame chunks, invalid length, and malformed JSON safely', () {
    final decoder = FrameDecoder();
    final f1 = FrameCodec.encode({'type': 'ping', 'n': 1});
    final f2 = FrameCodec.encode({'type': 'ping', 'n': 2});
    final combined = [...f1, ...f2];
    final parsed = decoder.addChunk(combined);
    expect(parsed.map((e) => e['n']), [1, 2]);

    // Bad length throws by default.
    expect(() => decoder.addChunk([0, 0, 0, 0]), throwsFormatException);
    expect(() => decoder.addChunk([0xFF, 0xFF, 0xFF, 0xFF]), throwsFormatException);

    // Malformed frame 2 with onFrameError still yields valid frame 1 and frame 3.
    final badPayload = utf8.encode('{not-json');
    final badFrame = [
      (badPayload.length >> 24) & 0xFF,
      (badPayload.length >> 16) & 0xFF,
      (badPayload.length >> 8) & 0xFF,
      badPayload.length & 0xFF,
      ...badPayload,
    ];
    final f3 = FrameCodec.encode({'type': 'ping', 'n': 3});
    final errors = <Object>[];
    final recovered = decoder.addChunk(
      [...f1, ...badFrame, ...f3],
      onFrameError: errors.add,
    );
    expect(recovered.map((e) => e['n']), [1, 3]);
    expect(errors.length, 1);
  });

  test('RoomInvite.decode rejects invalid ports, transports, and wrong field types', () {
    expect(() => RoomInvite.decode('not json'), throwsFormatException);
    expect(
      () => RoomInvite.decode(jsonEncode({
        'v': 2,
        'app': 'imposter-offline',
        'room': 'AB12CD',
        'host': 'Host',
        'transport': 'wifi_direct',
        'port': 70000,
      })),
      throwsFormatException,
    );
    expect(
      () => RoomInvite.decode(jsonEncode({
        'v': 2,
        'app': 'imposter-offline',
        'room': 'AB12CD',
        'host': 'Host',
        'transport': 'wifi_direct',
        'secret': 12345,
      })),
      throwsFormatException,
    );
    expect(
      () => RoomInvite.decode(jsonEncode({
        'v': 2,
        'app': 'imposter-offline',
        'room': 'AB12CD',
        'host': 'Host',
        'transport': 'carrier_pigeon',
      })),
      throwsFormatException,
    );
  });

  test('MessageSigner enforces non-empty secret opt-out and rejects seq<=0/ts<=0', () {
    expect(
      () => MessageSigner(roomSecret: '', allowLegacyEmptySecret: false),
      throwsArgumentError,
    );
    final signer = MessageSigner(roomSecret: 'key-123');
    final env = signer.sign(senderId: 'alice', payload: {'type': 'ping'});
    final badSeq = Map<String, dynamic>.from(env)..['seq'] = 0;
    expect(() => signer.verify(badSeq), throwsA(isA<SecurityException>()));
    final badTs = Map<String, dynamic>.from(env)..['ts'] = 0;
    expect(() => signer.verify(badTs), throwsA(isA<SecurityException>()));
  });
}
