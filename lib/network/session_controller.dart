import 'dart:async';

import 'package:flutter/foundation.dart';

import '../game/game_engine.dart';
import '../models/game_config.dart';
import '../models/player.dart';
import 'protocol.dart';
import 'security.dart';
import 'transport.dart';

/// Host-authoritative and client multiplayer session state machine.
///
/// Security invariant:
///   - Only the host ever holds the full `Map<String, RoleCard>`.
///   - Each client receives ONLY its own `RoleCard` via unicast `private_role`.
///   - Secret ballots are never broadcast mid-round; only aggregate counts are.
///   - Every packet is signed with HMAC-SHA256 using the QR room secret and
///     checked with monotonic sequence numbers to reject forgery/replays.
class SessionController extends ChangeNotifier {
  SessionController({
    required this.transport,
    required this.localPlayer,
    required this.roomCode,
    required this.roomSecret,
    required this.isHost,
    required this.config,
    GameEngine? engine,
  })  : _engine = engine ?? GameEngine(),
        _signer = MessageSigner(roomSecret: roomSecret) {
    if (isHost) {
      _players.add(localPlayer.copyWith(isHost: true, connected: true, ready: true));
    }
    _packetSub = transport.incomingPackets.listen(_onIncomingPacket);
    _eventSub = transport.connectionEvents.listen(_onConnectionEvent);
  }

  final LocalTransport transport;
  final Player localPlayer;
  final String roomCode;
  final String roomSecret;
  final bool isHost;
  GameConfig config;

  final GameEngine _engine;
  final MessageSigner _signer;
  final Map<String, FrameDecoder> _decoders = {};

  StreamSubscription<IncomingPacket>? _packetSub;
  StreamSubscription<TransportStateEvent>? _eventSub;
  Timer? _discussionTimer;

  // Shared visible state
  final List<Player> _players = [];
  GamePhase _phase = GamePhase.lobby;
  int _roundNumber = 0;
  int _remainingSeconds = 0;
  int _votesReceived = 0;
  int _totalVoters = 0;
  bool _hasSubmittedVote = false;
  String? _mySubmittedVote;
  RoleCard? _myRole;
  VoteOutcome? _lastOutcome;
  String? _lastError;
  String? _reconnectToken;
  int _rejectedSecurityEvents = 0;
  bool _welcomed = false;
  bool _awaitingHello = false;
  String? _activeHostPeerId;
  String _connectionStatus = 'Initializing...';

  // Host-only authoritative secrets (never serialized to broadcast)
  final Map<String, RoleCard> _hostRoles = {};
  final Map<String, String> _hostVotes = {};
  final Map<String, String> _peerToPlayerId = {};
  final Map<String, String> _playerToPeerId = {};
  final Map<String, String> _playerReconnectTokens = {};

  // Getters
  List<Player> get players => List.unmodifiable(_players);
  GamePhase get phase => _phase;
  int get roundNumber => _roundNumber;
  int get remainingSeconds => _remainingSeconds;
  int get votesReceived => _votesReceived;
  int get totalVoters => _totalVoters;
  bool get hasSubmittedVote => _hasSubmittedVote;
  String? get mySubmittedVote => _mySubmittedVote;
  RoleCard? get myRole => _myRole;
  VoteOutcome? get lastOutcome => _lastOutcome;
  String? get lastError => _lastError;
  String? get reconnectToken => _reconnectToken;
  int get rejectedSecurityEvents => _rejectedSecurityEvents;
  bool get isConnectedToHost => isHost || _welcomed;
  String get connectionStatus => _connectionStatus;

  /// Exposed strictly for host-local pass-and-play fallback or unit tests.
  @visibleForTesting
  Map<String, RoleCard> get debugHostRoles => Map.unmodifiable(_hostRoles);

  Future<void> startHosting() async {
    _connectionStatus = 'Starting host lobby...';
    notifyListeners();
    await transport.host(roomCode: roomCode, hostName: localPlayer.name);
    _connectionStatus = 'Hosting room $roomCode — waiting for players';
    notifyListeners();
  }

  void setConnectionStatus(String message) {
    _connectionStatus = message;
    notifyListeners();
  }

  Future<void> joinHost(String hostPeerId) async {
    _activeHostPeerId = hostPeerId;
    _awaitingHello = true;
    _welcomed = false;
    _connectionStatus = 'Connecting to host...';
    notifyListeners();
    await transport.connect(hostPeerId);
    // Queue/send hello right away; LoopbackTransport handles it immediately,
    // and native Wi-Fi Direct / BT transports buffer it until socket connects.
    await _sendSignedTo(hostPeerId, {
      'type': MessageType.hello,
      'player': localPlayer.toJson(),
      'roomCode': roomCode,
    });
  }

  /// Directly connects to a host's Wi-Fi Direct group using QR credentials
  /// (Android 10+ WifiNetworkSpecifier) and sends the signed hello handshake.
  Future<void> joinHostDirect({
    required String ssid,
    required String psk,
    required String hostIp,
    required int port,
    required Future<void> Function() connectAction,
  }) async {
    _activeHostPeerId = 'host';
    _awaitingHello = true;
    _welcomed = false;
    _connectionStatus = 'Connecting to host Wi-Fi ($ssid)...';
    notifyListeners();
    await connectAction();
    await _sendSignedTo('host', {
      'type': MessageType.hello,
      'player': localPlayer.toJson(),
      'roomCode': roomCode,
    });
  }

  Future<void> reconnectToHost(String hostPeerId) async {
    final token = _reconnectToken;
    if (token == null || token.isEmpty) {
      return joinHost(hostPeerId);
    }
    _activeHostPeerId = hostPeerId;
    _awaitingHello = false;
    _connectionStatus = 'Reconnecting to host...';
    notifyListeners();
    await transport.connect(hostPeerId);
    await _sendSignedTo(hostPeerId, {
      'type': MessageType.reconnect,
      'playerId': localPlayer.id,
      'reconnectToken': token,
      'roomCode': roomCode,
    });
  }

  Future<void> toggleReady(String hostPeerId, bool ready) async {
    if (isHost) {
      final idx = _players.indexWhere((p) => p.id == localPlayer.id);
      if (idx != -1) {
        _players[idx].ready = ready;
        await _broadcastLobbyState();
      }
      return;
    }
    await _sendSignedTo(hostPeerId, {
      'type': MessageType.readyToggle,
      'playerId': localPlayer.id,
      'ready': ready,
    });
  }

  /// Host deals roles and sends each player ONLY their own RoleCard via unicast.
  Future<void> startGame({int? seed}) async {
    if (!isHost) {
      throw StateError('Only the host can start the game.');
    }
    if (_players.length < 3) {
      throw StateError('At least 3 players are required to start.');
    }
    _roundNumber++;
    _hostVotes.clear();
    _votesReceived = 0;
    _totalVoters = _players.length;
    _hasSubmittedVote = false;
    _mySubmittedVote = null;
    _lastOutcome = null;
    for (final p in _players) {
      p.hasVoted = false;
    }

    final dealt = _engine.deal(_players, config);
    _hostRoles
      ..clear()
      ..addAll(dealt);

    _myRole = _hostRoles[localPlayer.id];
    _phase = GamePhase.roleReveal;
    _remainingSeconds = config.discussionSeconds;

    // Unicast each client's private role strictly to their own peer socket.
    for (final player in _players) {
      if (player.id == localPlayer.id) continue;
      final peerId = _playerToPeerId[player.id];
      final role = _hostRoles[player.id];
      if (peerId != null && role != null) {
        await _sendSignedTo(peerId, {
          'type': MessageType.privateRole,
          'round': _roundNumber,
          'role': role.toJson(),
          'config': config.toJson(),
        });
      }
    }

    await _broadcastPhaseSync(GamePhase.roleReveal);
    notifyListeners();
  }

  Future<void> beginDiscussion() async {
    if (!isHost) return;
    _phase = GamePhase.discussion;
    _remainingSeconds = config.discussionSeconds;
    _startDiscussionTimer();
    await _broadcastPhaseSync(GamePhase.discussion);
    notifyListeners();
  }

  Future<void> beginVoting() async {
    if (!isHost) return;
    _discussionTimer?.cancel();
    _phase = GamePhase.voting;
    _votesReceived = _hostVotes.length;
    _totalVoters = _players.length;
    await _broadcastPhaseSync(GamePhase.voting);
    await _broadcastVoteProgress();
    notifyListeners();
  }

  Future<void> submitVote(String targetPlayerId, {String? hostPeerId}) async {
    if (_phase != GamePhase.voting) return;
    if (_hasSubmittedVote) return;

    if (isHost) {
      _recordVote(localPlayer.id, targetPlayerId);
      _hasSubmittedVote = true;
      _mySubmittedVote = targetPlayerId;
      notifyListeners();
      return;
    }

    if (hostPeerId == null) {
      throw StateError('hostPeerId is required for client vote submission.');
    }
    _hasSubmittedVote = true;
    _mySubmittedVote = targetPlayerId;
    notifyListeners();
    await _sendSignedTo(hostPeerId, {
      'type': MessageType.voteSubmit,
      'round': _roundNumber,
      'voterId': localPlayer.id,
      'targetId': targetPlayerId,
    });
  }

  Future<void> returnToLobby() async {
    if (!isHost) return;
    _discussionTimer?.cancel();
    _phase = GamePhase.lobby;
    _hostVotes.clear();
    _hostRoles.clear();
    _myRole = null;
    _lastOutcome = null;
    _hasSubmittedVote = false;
    _mySubmittedVote = null;
    _votesReceived = 0;
    for (final p in _players) {
      p.hasVoted = false;
      p.ready = p.isHost;
    }
    await _broadcastLobbyState();
    await _broadcastPhaseSync(GamePhase.lobby);
    notifyListeners();
  }

  Future<void> sendHeartbeat(String peerId) async {
    await _sendSignedTo(peerId, {
      'type': MessageType.ping,
      'ts': DateTime.now().millisecondsSinceEpoch,
    });
  }

  void _startDiscussionTimer() {
    _discussionTimer?.cancel();
    _discussionTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (_remainingSeconds <= 1) {
        timer.cancel();
        _remainingSeconds = 0;
        if (isHost && _phase == GamePhase.discussion) {
          unawaited(beginVoting());
        }
      } else {
        _remainingSeconds--;
        notifyListeners();
      }
    });
  }

  void _recordVote(String voterId, String targetId) {
    if (_phase != GamePhase.voting) return;
    if (_hostVotes.containsKey(voterId)) return; // Prevent duplicate votes
    final validTarget = targetId == GameEngine.skipVoteId ||
        _players.any((p) => p.id == targetId);
    if (!validTarget) return;

    _hostVotes[voterId] = targetId;
    final voter = _players.where((p) => p.id == voterId).firstOrNull;
    if (voter != null) {
      voter.hasVoted = true;
    }
    _votesReceived = _hostVotes.length;
    _totalVoters = _players.length;
    unawaited(_broadcastVoteProgress());

    if (_hostVotes.length >= _players.length) {
      final outcome = _engine.evaluateRound(votes: _hostVotes, roles: _hostRoles);
      _lastOutcome = outcome;
      _phase = GamePhase.results;
      unawaited(_broadcastSigned({
        'type': MessageType.voteResults,
        'round': _roundNumber,
        'outcome': outcome.toJson(),
      }));
    }
    notifyListeners();
  }

  void _onConnectionEvent(TransportStateEvent event) {
    if (isHost) {
      if (event.state == 'peer_connected') {
        _connectionStatus = 'Player device connected — syncing...';
        notifyListeners();
      } else if (event.state == 'peer_disconnected' && event.peerId != null) {
        final playerId = _peerToPlayerId[event.peerId!];
        if (playerId != null) {
          final idx = _players.indexWhere((p) => p.id == playerId);
          if (idx != -1) {
            _players[idx].connected = false;
            unawaited(_broadcastLobbyState());
            notifyListeners();
          }
        }
      } else if (event.state == 'hosting' || event.state == 'server_ready' || event.state == 'hosting_warning') {
        _connectionStatus = event.detail.isNotEmpty
            ? event.detail
            : 'Hosting room $roomCode — waiting for players';
        notifyListeners();
      } else if (event.state == 'error') {
        _lastError = event.detail;
        _connectionStatus = event.detail.isNotEmpty ? event.detail : 'Connection error';
        notifyListeners();
      }
      return;
    }

    // Client-side connection lifecycle
    if (event.state == 'connecting') {
      _connectionStatus = event.detail.isNotEmpty ? event.detail : 'Connecting to host...';
      notifyListeners();
    } else if (event.state == 'connected') {
      if (event.peerId != null && event.peerId!.isNotEmpty) {
        _activeHostPeerId = event.peerId;
      }
      _connectionStatus = 'Connected — joining lobby...';
      if (_awaitingHello && !_welcomed) {
        final target = _activeHostPeerId ?? 'host';
        unawaited(_sendSignedTo(target, {
          'type': MessageType.hello,
          'player': localPlayer.toJson(),
          'roomCode': roomCode,
        }));
      }
      notifyListeners();
    } else if (event.state == 'disconnected') {
      _welcomed = false;
      _connectionStatus = 'Disconnected from host';
      notifyListeners();
    } else if (event.state == 'direct_connect_failed' || event.state == 'error') {
      _lastError = event.detail;
      _connectionStatus = event.detail.isNotEmpty ? event.detail : 'Could not connect to host';
      notifyListeners();
    }
  }

  void _onIncomingPacket(IncomingPacket packet) {
    final decoder = _decoders.putIfAbsent(packet.peerId, FrameDecoder.new);
    List<Map<String, dynamic>> envelopes;
    try {
      envelopes = decoder.addChunk(packet.bytes);
    } catch (e) {
      _lastError = 'Malformed packet dropped: $e';
      notifyListeners();
      return;
    }

    for (final envelope in envelopes) {
      Map<String, dynamic> payload;
      try {
        payload = _signer.verify(envelope);
      } on SecurityException catch (e) {
        _rejectedSecurityEvents++;
        _lastError = e.message;
        notifyListeners();
        continue;
      }
      final senderId = envelope['from'] as String;
      unawaited(_handleMessage(packet.peerId, senderId, payload));
    }
  }

  Future<void> _handleMessage(
    String peerId,
    String senderId,
    Map<String, dynamic> msg,
  ) async {
    final type = msg['type'] as String? ?? '';
    switch (type) {
      case MessageType.hello:
        if (!isHost) return;
        if (msg['roomCode'] != roomCode) {
          await _sendSignedTo(peerId, {
            'type': MessageType.error,
            'message': 'Room code mismatch.',
          });
          return;
        }
        final player = Player.fromJson(msg['player'] as Map<String, dynamic>);
        if (_players.length >= config.maxPlayers &&
            !_players.any((p) => p.id == player.id)) {
          await _sendSignedTo(peerId, {
            'type': MessageType.error,
            'message': 'Room is full.',
          });
          return;
        }
        _peerToPlayerId[peerId] = player.id;
        _playerToPeerId[player.id] = peerId;
        final token = _playerReconnectTokens.putIfAbsent(
          player.id,
          () => MessageSigner.randomToken(),
        );
        final existingIdx = _players.indexWhere((p) => p.id == player.id);
        if (existingIdx == -1) {
          _players.add(player.copyWith(connected: true, isHost: false));
        } else {
          _players[existingIdx] = _players[existingIdx].copyWith(
            connected: true,
            name: player.name,
            avatar: player.avatar,
          );
        }
        await _sendSignedTo(peerId, {
          'type': MessageType.welcome,
          'playerId': player.id,
          'reconnectToken': token,
          'config': config.toJson(),
          'players': _players.map((p) => p.toJson()).toList(),
          'phase': _phase.name,
          'round': _roundNumber,
        });
        await _broadcastLobbyState();
        notifyListeners();
        break;

      case MessageType.reconnect:
        if (!isHost) return;
        final playerId = msg['playerId'] as String? ?? '';
        final token = msg['reconnectToken'] as String? ?? '';
        final expectedToken = _playerReconnectTokens[playerId];
        if (expectedToken == null || expectedToken != token) {
          _rejectedSecurityEvents++;
          await _sendSignedTo(peerId, {
            'type': MessageType.error,
            'message': 'Invalid reconnection token.',
          });
          return;
        }
        _peerToPlayerId[peerId] = playerId;
        _playerToPeerId[playerId] = peerId;
        final idx = _players.indexWhere((p) => p.id == playerId);
        if (idx != -1) {
          _players[idx].connected = true;
        }
        await _sendSignedTo(peerId, {
          'type': MessageType.welcome,
          'playerId': playerId,
          'reconnectToken': token,
          'config': config.toJson(),
          'players': _players.map((p) => p.toJson()).toList(),
          'phase': _phase.name,
          'round': _roundNumber,
          'remainingSeconds': _remainingSeconds,
          'hasVoted': _hostVotes.containsKey(playerId),
        });
        // Re-deliver ONLY this player's private role card if round is active.
        final role = _hostRoles[playerId];
        if (role != null && _phase != GamePhase.lobby) {
          await _sendSignedTo(peerId, {
            'type': MessageType.privateRole,
            'round': _roundNumber,
            'role': role.toJson(),
            'config': config.toJson(),
          });
        }
        await _broadcastLobbyState();
        notifyListeners();
        break;

      case MessageType.readyToggle:
        if (!isHost) return;
        final playerId = msg['playerId'] as String? ?? '';
        final ready = msg['ready'] == true;
        final idx = _players.indexWhere((p) => p.id == playerId);
        if (idx != -1) {
          _players[idx].ready = ready;
          await _broadcastLobbyState();
          notifyListeners();
        }
        break;

      case MessageType.voteSubmit:
        if (!isHost) return;
        final round = (msg['round'] as num?)?.toInt() ?? 0;
        if (round != _roundNumber) return;
        final voterId = msg['voterId'] as String? ?? '';
        final targetId = msg['targetId'] as String? ?? '';
        // Ensure sender matches voterId to prevent ballot spoofing.
        final boundPlayerId = _peerToPlayerId[peerId];
        if (boundPlayerId != voterId && senderId != voterId) {
          _rejectedSecurityEvents++;
          return;
        }
        _recordVote(voterId, targetId);
        break;

      case MessageType.welcome:
        if (isHost) return;
        _welcomed = true;
        _awaitingHello = false;
        _connectionStatus = 'Joined room $roomCode!';
        _reconnectToken = msg['reconnectToken'] as String?;
        config = GameConfig.fromJson(msg['config'] as Map<String, dynamic>);
        _replacePlayers(msg['players'] as List<dynamic>);
        _roundNumber = (msg['round'] as num?)?.toInt() ?? _roundNumber;
        _remainingSeconds = (msg['remainingSeconds'] as num?)?.toInt() ?? _remainingSeconds;
        _hasSubmittedVote = msg['hasVoted'] as bool? ?? _hasSubmittedVote;
        _phase = GamePhase.values.firstWhere(
          (p) => p.name == msg['phase'],
          orElse: () => GamePhase.lobby,
        );
        notifyListeners();
        break;

      case MessageType.lobbyState:
        if (isHost) return;
        _replacePlayers(msg['players'] as List<dynamic>);
        notifyListeners();
        break;

      case MessageType.privateRole:
        if (isHost) return;
        _roundNumber = (msg['round'] as num?)?.toInt() ?? _roundNumber;
        _myRole = RoleCard.fromJson(msg['role'] as Map<String, dynamic>);
        config = GameConfig.fromJson(msg['config'] as Map<String, dynamic>);
        _hasSubmittedVote = false;
        _mySubmittedVote = null;
        _lastOutcome = null;
        notifyListeners();
        break;

      case MessageType.phaseSync:
        if (isHost) return;
        final nextPhase = GamePhase.values.firstWhere(
          (p) => p.name == msg['phase'],
          orElse: () => _phase,
        );
        _phase = nextPhase;
        _roundNumber = (msg['round'] as num?)?.toInt() ?? _roundNumber;
        _remainingSeconds = (msg['remainingSeconds'] as num?)?.toInt() ?? _remainingSeconds;
        if (nextPhase == GamePhase.discussion) {
          _startDiscussionTimer();
        } else {
          _discussionTimer?.cancel();
        }
        if (nextPhase == GamePhase.lobby) {
          _myRole = null;
          _lastOutcome = null;
          _hasSubmittedVote = false;
          _mySubmittedVote = null;
        }
        notifyListeners();
        break;

      case MessageType.voteProgress:
        if (isHost) return;
        _votesReceived = (msg['received'] as num?)?.toInt() ?? 0;
        _totalVoters = (msg['total'] as num?)?.toInt() ?? _players.length;
        notifyListeners();
        break;

      case MessageType.voteResults:
        if (isHost) return;
        _discussionTimer?.cancel();
        _lastOutcome = VoteOutcome.fromJson(msg['outcome'] as Map<String, dynamic>);
        _phase = GamePhase.results;
        notifyListeners();
        break;

      case MessageType.ping:
        await _sendSignedTo(peerId, {
          'type': MessageType.pong,
          'ts': msg['ts'],
        });
        break;

      case MessageType.error:
        _lastError = msg['message'] as String? ?? 'Unknown session error.';
        notifyListeners();
        break;
    }
  }

  void _replacePlayers(List<dynamic> rawPlayers) {
    _players
      ..clear()
      ..addAll(rawPlayers.whereType<Map<String, dynamic>>().map(Player.fromJson));
  }

  Future<void> _broadcastLobbyState() => _broadcastSigned({
        'type': MessageType.lobbyState,
        'players': _players.map((p) => p.toJson()).toList(),
      });

  Future<void> _broadcastPhaseSync(GamePhase next) => _broadcastSigned({
        'type': MessageType.phaseSync,
        'phase': next.name,
        'round': _roundNumber,
        'remainingSeconds': _remainingSeconds,
      });

  Future<void> _broadcastVoteProgress() => _broadcastSigned({
        'type': MessageType.voteProgress,
        'received': _votesReceived,
        'total': _totalVoters,
      });

  Future<void> _sendSignedTo(String peerId, Map<String, dynamic> payload) async {
    final env = _signer.sign(senderId: localPlayer.id, payload: payload);
    await transport.sendTo(peerId, FrameCodec.encode(env));
  }

  Future<void> _broadcastSigned(Map<String, dynamic> payload) async {
    final env = _signer.sign(senderId: localPlayer.id, payload: payload);
    await transport.broadcast(FrameCodec.encode(env));
  }

  @override
  void dispose() {
    _discussionTimer?.cancel();
    _packetSub?.cancel();
    _eventSub?.cancel();
    super.dispose();
  }
}
