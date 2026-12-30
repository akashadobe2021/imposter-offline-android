import 'package:flutter_test/flutter_test.dart';
import 'package:imposter_offline/models/game_config.dart';
import 'package:imposter_offline/models/player.dart';
import 'package:imposter_offline/network/protocol.dart';
import 'package:imposter_offline/network/room_invite.dart';
import 'package:imposter_offline/network/security.dart';
import 'package:imposter_offline/network/session_controller.dart';
import 'package:imposter_offline/network/transport.dart';

Future<void> _pumpEventLoop() => Future<void>.delayed(const Duration(milliseconds: 20));

void main() {
  test('6-player multiplayer round enforces private role isolation, synchronized voting, and reconnect', () async {
    final hub = LoopbackHub();
    final secret = RoomInvite.newSecret();
    const roomCode = 'ROOM42';
    const config = GameConfig(maxPlayers: 20, imposters: 1, category: 'Everyday');

    final hostNode = hub.createNode('host', 'Host', isHost: true);
    final hostSession = SessionController(
      transport: hostNode,
      localPlayer: Player(id: 'host', name: 'Host', isHost: true),
      roomCode: roomCode,
      roomSecret: secret,
      isHost: true,
      config: config,
    );
    await hostSession.startHosting();

    final clients = <SessionController>[];
    for (var i = 1; i <= 5; i++) {
      final id = 'p$i';
      final node = hub.createNode(id, 'Player $i');
      final session = SessionController(
        transport: node,
        localPlayer: Player(id: id, name: 'Player $i'),
        roomCode: roomCode,
        roomSecret: secret,
        isHost: false,
        config: config,
      );
      clients.add(session);
      await session.joinHost('host');
    }
    await _pumpEventLoop();

    expect(hostSession.players.length, 6);
    for (final client in clients) {
      expect(client.players.length, 6);
      expect(client.reconnectToken, isNotNull);
    }

    // Start game: host unicasts ONLY each player's own RoleCard.
    await hostSession.startGame();
    await _pumpEventLoop();

    final allSessions = [hostSession, ...clients];
    final imposterCount = allSessions.where((s) => s.myRole?.isImposter == true).length;
    expect(imposterCount, 1);
    for (final s in allSessions) {
      expect(s.myRole, isNotNull);
      if (s.myRole!.isImposter) {
        expect(s.myRole!.word, isEmpty);
      } else {
        expect(s.myRole!.word, isNotEmpty);
      }
    }

    // Simulate client p3 disconnecting mid-game and reconnecting with its token.
    final p3 = clients[2];
    final p3OriginalRole = p3.myRole!;
    hub.disconnectNode('p3');
    await _pumpEventLoop();
    expect(hostSession.players.firstWhere((p) => p.id == 'p3').connected, isFalse);

    hub.reconnectNode('p3');
    await p3.reconnectToHost('host');
    await _pumpEventLoop();
    expect(hostSession.players.firstWhere((p) => p.id == 'p3').connected, isTrue);
    expect(p3.myRole!.isImposter, p3OriginalRole.isImposter);
    expect(p3.myRole!.word, p3OriginalRole.word);

    // Move to discussion then synchronized voting.
    await hostSession.beginDiscussion();
    await _pumpEventLoop();
    await hostSession.beginVoting();
    await _pumpEventLoop();

    // Inject a forged packet from an attacker without the room secret.
    final attackerNode = hub.createNode('evil', 'Evil');
    await attackerNode.connect('host');
    final fakeSigner = MessageSigner(roomSecret: 'attacker-wrong-secret');
    final forgedEnv = fakeSigner.sign(senderId: 'p1', payload: {
      'type': MessageType.voteSubmit,
      'round': hostSession.roundNumber,
      'voterId': 'p1',
      'targetId': 'host',
    });
    await attackerNode.sendTo('host', FrameCodec.encode(forgedEnv));
    await _pumpEventLoop();
    expect(hostSession.rejectedSecurityEvents, greaterThan(0));

    // All 6 real players vote for the actual imposter -> crew wins!
    final imposterId = allSessions.firstWhere((s) => s.myRole!.isImposter).localPlayer.id;
    await hostSession.submitVote(imposterId);
    for (final client in clients) {
      await client.submitVote(imposterId, hostPeerId: 'host');
    }
    await _pumpEventLoop();

    for (final s in allSessions) {
      expect(s.phase, GamePhase.results);
      expect(s.lastOutcome, isNotNull);
      expect(s.lastOutcome!.winner.name, 'crew');
      expect(s.lastOutcome!.eliminatedId, imposterId);
    }

    hostSession.dispose();
    for (final c in clients) {
      c.dispose();
    }
  });
}
