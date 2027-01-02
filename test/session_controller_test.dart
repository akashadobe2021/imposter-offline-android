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

  test('blocks seat hijacking, ballot spoofing, readyToggle spoofing, and late joins', () async {
    final hub = LoopbackHub();
    final secret = RoomInvite.newSecret();
    const roomCode = 'SEC999';
    const config = GameConfig(maxPlayers: 4, imposters: 1, category: 'Everyday');

    final hostNode = hub.createNode('host', 'Host', isHost: true);
    final host = SessionController(
      transport: hostNode,
      localPlayer: Player(id: 'host', name: 'Host', isHost: true),
      roomCode: roomCode,
      roomSecret: secret,
      isHost: true,
      config: config,
    );
    await host.startHosting();

    final aliceNode = hub.createNode('alice', 'Alice');
    final alice = SessionController(
      transport: aliceNode,
      localPlayer: Player(id: 'alice', name: 'Alice'),
      roomCode: roomCode,
      roomSecret: secret,
      isHost: false,
      config: config,
    );
    await alice.joinHost('host');

    final bobNode = hub.createNode('bob', 'Bob');
    final bob = SessionController(
      transport: bobNode,
      localPlayer: Player(id: 'bob', name: 'Bob'),
      roomCode: roomCode,
      roomSecret: secret,
      isHost: false,
      config: config,
    );
    await bob.joinHost('host');
    await _pumpEventLoop();

    // Attacker with the shared room secret tries to hijack Alice's seat via hello.
    final malloryNode = hub.createNode('mallory', 'Mallory');
    await malloryNode.connect('host');
    final mallorySigner = MessageSigner(roomSecret: secret);
    await malloryNode.sendTo(
      'host',
      FrameCodec.encode(mallorySigner.sign(senderId: 'alice', payload: {
        'type': MessageType.hello,
        'roomCode': roomCode,
        'player': Player(id: 'alice', name: 'Hijacked').toJson(),
      })),
    );
    await _pumpEventLoop();
    expect(host.players.firstWhere((p) => p.id == 'alice').name, 'Alice');
    expect(host.rejectedSecurityEvents, greaterThan(0));

    // Bob tries to toggle Alice's ready state using Bob's socket.
    final bobSigner = MessageSigner(roomSecret: secret);
    await bobNode.sendTo(
      'host',
      FrameCodec.encode(bobSigner.sign(senderId: 'alice', payload: {
        'type': MessageType.readyToggle,
        'playerId': 'alice',
        'ready': true,
      })),
    );
    await _pumpEventLoop();
    expect(host.players.firstWhere((p) => p.id == 'alice').ready, isFalse);

    // Start game -> check late join is rejected.
    await host.startGame(seed: 12);
    await _pumpEventLoop();
    final charlieNode = hub.createNode('charlie', 'Charlie');
    final charlie = SessionController(
      transport: charlieNode,
      localPlayer: Player(id: 'charlie', name: 'Charlie'),
      roomCode: roomCode,
      roomSecret: secret,
      isHost: false,
      config: config,
    );
    await charlie.joinHost('host');
    await _pumpEventLoop();
    expect(host.players.length, 3);
    expect(charlie.lastError, contains('in progress'));

    // Move to discussion -> verify startingPlayerId is synced to all peers.
    await host.beginDiscussion();
    await _pumpEventLoop();
    expect(host.startingPlayerId, isNotNull);
    expect(alice.startingPlayerId, host.startingPlayerId);
    expect(bob.startingPlayerId, host.startingPlayerId);

    // Move to voting -> Bob tries to spoof Alice's ballot on Bob's socket.
    await host.beginVoting();
    await _pumpEventLoop();
    await bobNode.sendTo(
      'host',
      FrameCodec.encode(bobSigner.sign(senderId: 'alice', payload: {
        'type': MessageType.voteSubmit,
        'round': host.roundNumber,
        'voterId': 'alice',
        'targetId': 'host',
      })),
    );
    await _pumpEventLoop();
    expect(host.votesReceived, 0);
    expect(host.pendingVoterIds, {'host', 'alice', 'bob'});

    // Alice votes normally, Bob drops -> host uses forceEndVoting() to avoid deadlock.
    await alice.submitVote('host', hostPeerId: 'host');
    await _pumpEventLoop();
    expect(host.pendingVoterIds, {'host', 'bob'});
    expect(alice.pendingVoterIds, {'host', 'bob'});

    await host.forceEndVoting();
    await _pumpEventLoop();
    expect(host.phase, GamePhase.results);
    expect(alice.phase, GamePhase.results);
    expect(bob.phase, GamePhase.results);
    expect(host.lastOutcome, isNotNull);

    host.dispose();
    alice.dispose();
    bob.dispose();
    charlie.dispose();
  });

  test('supports fresh-signer reconnect after client restart and preserves hasVoted', () async {
    final hub = LoopbackHub();
    final secret = RoomInvite.newSecret();
    const roomCode = 'RECON1';
    const config = GameConfig(maxPlayers: 6, imposters: 1, timeLimitEnabled: false);

    final hostNode = hub.createNode('host', 'Host', isHost: true);
    final host = SessionController(
      transport: hostNode,
      localPlayer: Player(id: 'host', name: 'Host', isHost: true),
      roomCode: roomCode,
      roomSecret: secret,
      isHost: true,
      config: config,
    );
    await host.startHosting();

    final p1Node = hub.createNode('p1', 'P1');
    final p1 = SessionController(
      transport: p1Node,
      localPlayer: Player(id: 'p1', name: 'P1'),
      roomCode: roomCode,
      roomSecret: secret,
      isHost: false,
      config: config,
    );
    await p1.joinHost('host');

    final p2Node = hub.createNode('p2', 'P2');
    final p2 = SessionController(
      transport: p2Node,
      localPlayer: Player(id: 'p2', name: 'P2'),
      roomCode: roomCode,
      roomSecret: secret,
      isHost: false,
      config: config,
    );
    await p2.joinHost('host');
    await _pumpEventLoop();

    final savedToken = p1.reconnectToken!;
    await host.startGame(seed: 7);
    await _pumpEventLoop();
    final p1Role = p1.myRole!;
    await host.beginDiscussion();
    await _pumpEventLoop();
    await host.beginVoting();
    await _pumpEventLoop();
    await p1.submitVote('host', hostPeerId: 'host');
    await _pumpEventLoop();

    // Simulate full client app restart (new SessionController => fresh MessageSigner seq=1).
    p1.dispose();
    final restartedNode = hub.createNode('p1', 'P1');
    final restartedSigner = MessageSigner(roomSecret: secret);
    final restarted = SessionController(
      transport: restartedNode,
      localPlayer: Player(id: 'p1', name: 'P1'),
      roomCode: roomCode,
      roomSecret: secret,
      isHost: false,
      config: config,
    );
    await restartedNode.connect('host');
    await restartedNode.sendTo(
      'host',
      FrameCodec.encode(restartedSigner.sign(senderId: 'p1', payload: {
        'type': MessageType.reconnect,
        'playerId': 'p1',
        'reconnectToken': savedToken,
        'roomCode': roomCode,
      })),
    );
    await _pumpEventLoop();

    expect(restarted.phase, GamePhase.voting);
    expect(restarted.hasSubmittedVote, isTrue);
    expect(restarted.myRole?.isImposter, p1Role.isImposter);
    expect(restarted.myRole?.word, p1Role.word);
    expect(restarted.votesReceived, 1);
    expect(restarted.totalVoters, 3);

    host.dispose();
    p2.dispose();
    restarted.dispose();
  });

  test('kickPlayer removes disconnected voter and unblocks voting completion', () async {
    final hub = LoopbackHub();
    final secret = RoomInvite.newSecret();
    const roomCode = 'KICK01';
    const config = GameConfig(maxPlayers: 6, imposters: 1);

    final hostNode = hub.createNode('host', 'Host', isHost: true);
    final host = SessionController(
      transport: hostNode,
      localPlayer: Player(id: 'host', name: 'Host', isHost: true),
      roomCode: roomCode,
      roomSecret: secret,
      isHost: true,
      config: config,
    );
    await host.startHosting();

    final p1 = SessionController(
      transport: hub.createNode('p1', 'P1'),
      localPlayer: Player(id: 'p1', name: 'P1'),
      roomCode: roomCode,
      roomSecret: secret,
      isHost: false,
      config: config,
    );
    final p2 = SessionController(
      transport: hub.createNode('p2', 'P2'),
      localPlayer: Player(id: 'p2', name: 'P2'),
      roomCode: roomCode,
      roomSecret: secret,
      isHost: false,
      config: config,
    );
    await p1.joinHost('host');
    await p2.joinHost('host');
    await _pumpEventLoop();

    await host.startGame(seed: 3);
    await _pumpEventLoop();
    await host.beginDiscussion();
    await _pumpEventLoop();
    await host.beginVoting();
    await _pumpEventLoop();

    await host.submitVote('p1');
    await p1.submitVote('host', hostPeerId: 'host');
    await _pumpEventLoop();
    expect(host.phase, GamePhase.voting);

    // Kick disconnected p2 -> voting finishes automatically.
    await host.kickPlayer('p2');
    await _pumpEventLoop();
    expect(host.players.length, 2);
    expect(host.phase, GamePhase.results);

    host.dispose();
    p1.dispose();
    p2.dispose();
  });
}
