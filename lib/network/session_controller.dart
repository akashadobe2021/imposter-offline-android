import 'dart:async';
import 'dart:math';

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
///   - Secret ballots are never broadcast mid-round; only aggregate counts and
///     pending voter IDs are.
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

  static const int _maxSeenReconnectMacs = 128;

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
  bool _disposed = false;

  // Shared visible state
  final List<Player> _players = [];
  GamePhase _phase = GamePhase.lobby;
  int _roundNumber = 0;
  int _remainingSeconds = 0;
  int _votesReceived = 0;
  int _totalVoters = 0;
  final Set<String> _pendingVoterIds = {};
  String? _startingPlayerId;
  bool _hasSubmittedVote = false;
  String? _mySubmittedVote;
  RoleCard? _myRole;
  VoteOutcome? _lastOutcome;
  String? _lastError;
  String? _reconnectToken;
  int _rejectedSecurityEvents = 0;
  bool _welcomed = false;
  bool _awaitingHello = false;
  String? _helloSentForPeer;
  String? _activeHostPeerId;
  String _connectionStatus = 'Initializing...';

  // Host-only authoritative secrets (never serialized to broadcast)
  final Map<String, RoleCard> _hostRoles = {};
  String _hostSecretWord = '';
  final Map<String, String> _hostVotes = {};
  final Map<String, String> _peerToPlayerId = {};
  final Map<String, String> _playerToPeerId = {};
  final Map<String, String> _playerReconnectTokens = {};
  final Set<String> _seenReconnectMacs = {};

  // Getters
  List<Player> get players => List.unmodifiable(_players);
  GamePhase get phase => _phase;
  int get roundNumber => _roundNumber;
  int get remainingSeconds => _remainingSeconds;
  int get votesReceived => _votesReceived;
  int get totalVoters => _totalVoters;
  String? get startingPlayerId => _startingPlayerId;
  Set<String> get pendingVoterIds {
    if (isHost) {
      if (_phase != GamePhase.voting) return const {};
      return Set.unmodifiable(
        _players.where((p) => !_hostVotes.containsKey(p.id)).map((p) => p.id),
      );
    }
    if (_phase != GamePhase.voting) return const {};
    if (_pendingVoterIds.isNotEmpty) {
      return Set.unmodifiable(_pendingVoterIds);
    }
    return Set.unmodifiable(
      _players.where((p) => !p.hasVoted).map((p) => p.id),
    );
  }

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

  String get _normalizedRoomCode => roomCode.trim().toUpperCase();

  void clearError() {
    if (_lastError == null) return;
    _lastError = null;
    _safeNotify();
  }

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  Future<void> startHosting({int port = 45678}) async {
    _connectionStatus = 'Starting host lobby...';
    _safeNotify();
    await transport.host(roomCode: roomCode, hostName: localPlayer.name, port: port);
    _connectionStatus = 'Hosting room $roomCode — waiting for players';
    _safeNotify();
  }

  void setConnectionStatus(String message) {
    _connectionStatus = message;
    _safeNotify();
  }

  Future<void> joinHost(String hostPeerId) async {
    _activeHostPeerId = hostPeerId;
    _awaitingHello = true;
    _welcomed = false;
    _helloSentForPeer = null;
    _lastError = null;
    _connectionStatus = 'Connecting to host...';
    _safeNotify();
    await transport.connect(hostPeerId);
    // Queue/send hello right away if not already sent by a synchronous connected event.
    if (_awaitingHello && !_welcomed && _helloSentForPeer != hostPeerId) {
      _helloSentForPeer = hostPeerId;
      try {
        await _sendSignedTo(hostPeerId, {
          'type': MessageType.hello,
          'player': localPlayer.toJson(),
          'roomCode': roomCode,
        });
      } catch (_) {
        _helloSentForPeer = null;
        rethrow;
      }
    }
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
    _helloSentForPeer = null;
    _lastError = null;
    _connectionStatus = 'Connecting to host Wi-Fi ($ssid)...';
    _safeNotify();
    await connectAction();
    if (_awaitingHello && !_welcomed && _helloSentForPeer != 'host') {
      _helloSentForPeer = 'host';
      try {
        await _sendSignedTo('host', {
          'type': MessageType.hello,
          'player': localPlayer.toJson(),
          'roomCode': roomCode,
        });
      } catch (_) {
        _helloSentForPeer = null;
        rethrow;
      }
    }
  }

  Future<void> reconnectToHost(String hostPeerId) async {
    final token = _reconnectToken;
    if (token == null || token.isEmpty) {
      return joinHost(hostPeerId);
    }
    _activeHostPeerId = hostPeerId;
    _awaitingHello = false;
    _helloSentForPeer = null;
    _lastError = null;
    _connectionStatus = 'Reconnecting to host...';
    _safeNotify();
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
        _safeNotify();
      }
      return;
    }
    await _sendSignedTo(hostPeerId, {
      'type': MessageType.readyToggle,
      'playerId': localPlayer.id,
      'ready': ready,
    });
  }

  /// Host removes a player from the lobby/session (e.g., stuck or disconnected).
  Future<void> kickPlayer(String playerId) async {
    if (!isHost || playerId == localPlayer.id) return;
    final idx = _players.indexWhere((p) => p.id == playerId);
    if (idx == -1) return;

    _players.removeAt(idx);
    final peerId = _playerToPeerId.remove(playerId);
    if (peerId != null) {
      _peerToPlayerId.remove(peerId);
      _decoders.remove(peerId);
    }
    _playerReconnectTokens.remove(playerId);
    _hostVotes.remove(playerId);
    _signer.resetSender(playerId);
    if (_startingPlayerId == playerId) {
      _startingPlayerId = _players.isNotEmpty ? _players.first.id : null;
    }
    _votesReceived = _hostVotes.length;
    _totalVoters = _players.length;
    _syncPendingVoterIdsFromPlayers();

    await _broadcastLobbyState();
    if (_phase == GamePhase.voting) {
      await _broadcastVoteProgress();
      if (_players.isNotEmpty && _hostVotes.length >= _players.length) {
        await _finalizeVoting();
      }
    }
    _safeNotify();
  }

  /// Host deals roles and sends each player ONLY their own RoleCard via unicast.
  Future<void> startGame({int? seed}) async {
    if (!isHost) {
      throw StateError('Only the host can start the game.');
    }
    if (_players.length < 3 || _players.length > config.maxPlayers || _players.length > 20) {
      throw StateError('At least 3 players (and up to ${min(config.maxPlayers, 20)}) are required to start.');
    }
    if (!config.randomImposters &&
        (config.imposters < 1 || config.imposters >= _players.length)) {
      throw ArgumentError('Imposter count must be at least 1 and fewer than players.');
    }

    final dealt = _engine.dealWithSecret(
      _players,
      config,
      random: seed != null ? Random(seed) : null,
    );

    _roundNumber++;
    _hostVotes.clear();
    _votesReceived = 0;
    _totalVoters = _players.length;
    _startingPlayerId = null;
    _hasSubmittedVote = false;
    _mySubmittedVote = null;
    _lastOutcome = null;
    _lastError = null;
    for (final p in _players) {
      p.hasVoted = false;
    }
    _syncPendingVoterIdsFromPlayers();

    _hostSecretWord = dealt.secretWord;
    _hostRoles
      ..clear()
      ..addAll(dealt.roles);

    _myRole = _hostRoles[localPlayer.id];
    _phase = GamePhase.roleReveal;
    _remainingSeconds = config.discussionSeconds;

    // Unicast each client's private role strictly to their own peer socket.
    // Isolate per-peer failures so one dead socket never stalls the round.
    var sendFailures = 0;
    for (final player in _players) {
      if (player.id == localPlayer.id) continue;
      final peerId = _playerToPeerId[player.id];
      final role = _hostRoles[player.id];
      if (peerId != null && role != null) {
        try {
          await _sendSignedTo(peerId, {
            'type': MessageType.privateRole,
            'round': _roundNumber,
            'role': role.toJson(),
            'config': config.toJson(),
          });
        } catch (e) {
          sendFailures++;
          _lastError = 'Could not send role to ${player.name}: $e';
        }
      }
    }
    if (sendFailures > 1) {
      _lastError = 'Could not deliver roles to $sendFailures player(s).';
    }

    try {
      await _broadcastPhaseSync(GamePhase.roleReveal);
    } catch (e) {
      _lastError = 'Could not sync round phase: $e';
    }
    _safeNotify();
  }

  Future<void> beginDiscussion({Random? random}) async {
    if (!isHost) return;
    if (_phase != GamePhase.roleReveal && _phase != GamePhase.lobby) return;
    _phase = GamePhase.discussion;
    _remainingSeconds = config.discussionSeconds;
    final candidates = _players.where((p) => p.connected).toList();
    final pool = candidates.isNotEmpty ? candidates : _players;
    if (pool.isNotEmpty) {
      final rng = random ?? Random.secure();
      _startingPlayerId = pool[rng.nextInt(pool.length)].id;
    } else {
      _startingPlayerId = null;
    }
    if (config.timeLimitEnabled && _remainingSeconds > 0) {
      _startDiscussionTimer();
    } else {
      _discussionTimer?.cancel();
    }
    await _broadcastPhaseSync(GamePhase.discussion);
    _safeNotify();
  }

  Future<void> beginVoting() async {
    if (!isHost) return;
    if (_phase != GamePhase.discussion && _phase != GamePhase.roleReveal) return;
    _discussionTimer?.cancel();
    _phase = GamePhase.voting;
    _votesReceived = _hostVotes.length;
    _totalVoters = _players.length;
    _syncPendingVoterIdsFromPlayers();
    await _broadcastPhaseSync(GamePhase.voting);
    await _broadcastVoteProgress();
    _safeNotify();
  }

  /// Host-only override to immediately tally all received votes and move to
  /// results (prevents deadlocks when a player disconnects mid-vote).
  Future<void> forceEndVoting() async {
    if (!isHost) return;
    if (_phase != GamePhase.voting) return;
    _discussionTimer?.cancel();
    await _finalizeVoting();
    _safeNotify();
  }

  Future<void> submitVote(String targetPlayerId, {String? hostPeerId}) async {
    if (_phase != GamePhase.voting) return;
    if (_hasSubmittedVote) return;

    if (isHost) {
      final recorded = _recordVote(localPlayer.id, targetPlayerId);
      if (recorded) {
        _hasSubmittedVote = true;
        _mySubmittedVote = targetPlayerId;
        _safeNotify();
      }
      return;
    }

    if (hostPeerId == null) {
      throw StateError('hostPeerId is required for client vote submission.');
    }
    _hasSubmittedVote = true;
    _mySubmittedVote = targetPlayerId;
    _safeNotify();
    try {
      await _sendSignedTo(hostPeerId, {
        'type': MessageType.voteSubmit,
        'round': _roundNumber,
        'voterId': localPlayer.id,
        'targetId': targetPlayerId,
      });
    } catch (e) {
      _hasSubmittedVote = false;
      _mySubmittedVote = null;
      _lastError = 'Failed to send vote: $e';
      _safeNotify();
      rethrow;
    }
  }

  Future<void> returnToLobby() async {
    if (!isHost) return;
    _discussionTimer?.cancel();
    _phase = GamePhase.lobby;
    _hostVotes.clear();
    _hostRoles.clear();
    _hostSecretWord = '';
    _startingPlayerId = null;
    _myRole = null;
    _lastOutcome = null;
    _hasSubmittedVote = false;
    _mySubmittedVote = null;
    _votesReceived = 0;
    _totalVoters = 0;
    _pendingVoterIds.clear();
    for (final p in _players) {
      p.hasVoted = false;
      p.ready = p.isHost;
    }
    await _broadcastLobbyState();
    await _broadcastPhaseSync(GamePhase.lobby);
    _safeNotify();
  }

  Future<void> sendHeartbeat(String peerId) async {
    await _sendSignedTo(peerId, {
      'type': MessageType.ping,
      'ts': DateTime.now().millisecondsSinceEpoch,
    });
  }

  void _syncPendingVoterIdsFromPlayers() {
    _pendingVoterIds
      ..clear()
      ..addAll(
        isHost
            ? _players.where((p) => !_hostVotes.containsKey(p.id)).map((p) => p.id)
            : _players.where((p) => !p.hasVoted).map((p) => p.id),
      );
  }

  void _startDiscussionTimer() {
    _discussionTimer?.cancel();
    if (!config.timeLimitEnabled || _remainingSeconds <= 0) return;
    _discussionTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (_disposed) {
        timer.cancel();
        return;
      }
      if (_remainingSeconds <= 1) {
        timer.cancel();
        _remainingSeconds = 0;
        if (isHost && _phase == GamePhase.discussion) {
          unawaited(beginVoting().catchError((Object e) {
            _lastError = 'Could not start voting: $e';
            _safeNotify();
          }));
        } else {
          _safeNotify();
        }
      } else {
        _remainingSeconds--;
        _safeNotify();
      }
    });
  }

  Future<void> _finalizeVoting() async {
    if (_phase != GamePhase.voting) return;
    final outcome = _engine.evaluateRound(
      votes: _hostVotes,
      roles: _hostRoles,
      secretWord: _hostSecretWord,
    );
    _lastOutcome = outcome;
    _phase = GamePhase.results;
    _pendingVoterIds.clear();
    await _broadcastSignedSafe({
      'type': MessageType.voteResults,
      'round': _roundNumber,
      'outcome': outcome.toJson(),
    });
  }

  bool _recordVote(String voterId, String targetId) {
    if (_phase != GamePhase.voting) return false;
    if (_hostVotes.containsKey(voterId)) return false; // Prevent duplicate votes
    final validTarget = targetId == GameEngine.skipVoteId ||
        _players.any((p) => p.id == targetId);
    if (!validTarget) return false;

    _hostVotes[voterId] = targetId;
    final voter = _players.where((p) => p.id == voterId).firstOrNull;
    if (voter != null) {
      voter.hasVoted = true;
    }
    _votesReceived = _hostVotes.length;
    _totalVoters = _players.length;
    _syncPendingVoterIdsFromPlayers();
    unawaited(_broadcastVoteProgressSafe());

    if (_hostVotes.length >= _players.length) {
      unawaited(_finalizeVoting().then((_) => _safeNotify()));
    } else {
      _safeNotify();
    }
    return true;
  }

  void _onConnectionEvent(TransportStateEvent event) {
    if (_disposed) return;
    if (isHost) {
      if (event.state == 'peer_connected') {
        _connectionStatus = 'Player device connected — syncing...';
        _safeNotify();
      } else if (event.state == 'peer_disconnected' && event.peerId != null) {
        final peerId = event.peerId!;
        _decoders.remove(peerId);
        final playerId = _peerToPlayerId.remove(peerId);
        if (playerId != null && _playerToPeerId[playerId] == peerId) {
          _playerToPeerId.remove(playerId);
          final idx = _players.indexWhere((p) => p.id == playerId);
          if (idx != -1) {
            _players[idx].connected = false;
            unawaited(_broadcastLobbyStateSafe());
            _safeNotify();
          }
        }
      } else if (event.state == 'hosting' ||
          event.state == 'server_ready' ||
          event.state == 'hosting_warning') {
        _connectionStatus = event.detail.isNotEmpty
            ? event.detail
            : 'Hosting room $roomCode — waiting for players';
        _safeNotify();
      } else if (event.state == 'error') {
        _lastError = event.detail;
        _connectionStatus = event.detail.isNotEmpty ? event.detail : 'Connection error';
        _safeNotify();
      }
      return;
    }

    // Client-side connection lifecycle
    if (event.state == 'connecting') {
      _connectionStatus = event.detail.isNotEmpty ? event.detail : 'Connecting to host...';
      _safeNotify();
    } else if (event.state == 'connected') {
      if (event.peerId != null && event.peerId!.isNotEmpty) {
        _activeHostPeerId = event.peerId;
      }
      _connectionStatus = 'Connected — joining lobby...';
      if (_awaitingHello && !_welcomed) {
        final target = _activeHostPeerId ?? 'host';
        if (_helloSentForPeer != target) {
          _helloSentForPeer = target;
          unawaited(_sendSignedTo(target, {
            'type': MessageType.hello,
            'player': localPlayer.toJson(),
            'roomCode': roomCode,
          }).catchError((Object e) {
            _helloSentForPeer = null;
            _lastError = 'Failed to join lobby: $e';
            _safeNotify();
          }));
        }
      }
      _safeNotify();
    } else if (event.state == 'disconnected') {
      _welcomed = false;
      _helloSentForPeer = null;
      _connectionStatus = 'Disconnected from host';
      _safeNotify();
    } else if (event.state == 'direct_connect_failed' || event.state == 'error') {
      _lastError = event.detail;
      _connectionStatus = event.detail.isNotEmpty ? event.detail : 'Could not connect to host';
      _safeNotify();
    }
  }

  void _onIncomingPacket(IncomingPacket packet) {
    if (_disposed) return;
    final decoder = _decoders.putIfAbsent(packet.peerId, FrameDecoder.new);
    final envelopes = decoder.addChunk(
      packet.bytes,
      onFrameError: (e) {
        _lastError = 'Malformed packet dropped: $e';
        _safeNotify();
      },
    );

    for (final envelope in envelopes) {
      Map<String, dynamic> payload;
      try {
        if (isHost) {
          payload = _verifyHostEnvelopeSafely(packet.peerId, envelope);
        } else {
          payload = _signer.verify(envelope);
        }
      } on SecurityException catch (e) {
        final recovered = _tryAcceptFreshSignerReconnect(envelope);
        if (recovered != null) {
          payload = recovered;
        } else {
          _rejectedSecurityEvents++;
          _lastError = e.message;
          _safeNotify();
          continue;
        }
      }
      final senderId = envelope['from'] as String;
      unawaited(
        _handleMessage(packet.peerId, senderId, payload).catchError((Object err) {
          _lastError = 'Message error: $err';
          _safeNotify();
        }),
      );
    }
  }

  /// Verifies an incoming host-side envelope without allowing a spoofed or
  /// unbound socket to poison another player's replay sequence counter.
  Map<String, dynamic> _verifyHostEnvelopeSafely(
    String peerId,
    Map<String, dynamic> envelope,
  ) {
    final payload = _signer.verifySignatureOnly(envelope);
    final senderId = envelope['from'] as String;
    final boundPlayerId = _peerToPlayerId[peerId];

    if (boundPlayerId != null) {
      if (boundPlayerId != senderId) {
        throw SecurityException('Sender $senderId does not match bound peer identity.');
      }
      final verified = _signer.verify(envelope);
      if (verified['type'] == MessageType.reconnect) {
        _rememberReconnectMac(envelope['mac'] as String);
      }
      return verified;
    }

    // Unbound socket: only allow hello / reconnect, and reject attempts to
    // claim an already-connected player's senderId before advancing seq state.
    final type = payload['type'] as String? ?? '';
    if (type != MessageType.hello && type != MessageType.reconnect) {
      throw SecurityException('Unauthenticated peer sent $type before joining.');
    }
    final existingPeer = _playerToPeerId[senderId];
    if (type == MessageType.hello && existingPeer != null && existingPeer != peerId) {
      final existingIdx = _players.indexWhere((p) => p.id == senderId);
      if (existingIdx != -1 && _players[existingIdx].connected) {
        throw SecurityException('Cannot claim active player identity $senderId via hello.');
      }
    }
    if (type == MessageType.reconnect) {
      final token = payload['reconnectToken'];
      final expectedToken = _playerReconnectTokens[senderId];
      if (token is! String ||
          expectedToken == null ||
          !MessageSigner.constantTimeEquals(expectedToken, token)) {
        throw const SecurityException('Invalid reconnection token.');
      }
      _rememberReconnectMac(envelope['mac'] as String);
    }
    return _signer.verify(envelope);
  }

  /// Safely permits a restarted client (whose fresh [MessageSigner] starts at
  /// seq=1) to authenticate via `reconnect` using its secret reconnect token
  /// and a previously unseen HMAC tag.
  Map<String, dynamic>? _tryAcceptFreshSignerReconnect(Map<String, dynamic> envelope) {
    if (!isHost) return null;
    final Map<String, dynamic> payload;
    try {
      payload = _signer.verifySignatureOnly(envelope);
    } on SecurityException {
      return null;
    }
    if (payload['type'] != MessageType.reconnect) return null;
    final senderId = envelope['from'] as String;
    final playerId = payload['playerId'];
    final token = payload['reconnectToken'];
    final incomingRoom = payload['roomCode'];
    final mac = envelope['mac'] as String;
    final seq = envelope['seq'] as int;

    if (playerId is! String ||
        token is! String ||
        incomingRoom is! String ||
        playerId != senderId ||
        incomingRoom.trim().toUpperCase() != _normalizedRoomCode) {
      return null;
    }
    final expectedToken = _playerReconnectTokens[playerId];
    if (expectedToken == null || !MessageSigner.constantTimeEquals(expectedToken, token)) {
      return null;
    }
    if (_seenReconnectMacs.contains(mac)) {
      return null; // Reject exact packet replay
    }
    _rememberReconnectMac(mac);
    _signer.acceptReconnectSequence(playerId, seq);
    return payload;
  }

  void _rememberReconnectMac(String mac) {
    if (_seenReconnectMacs.length >= _maxSeenReconnectMacs) {
      _seenReconnectMacs.remove(_seenReconnectMacs.first);
    }
    _seenReconnectMacs.add(mac);
  }

  Future<void> _handleMessage(
    String peerId,
    String senderId,
    Map<String, dynamic> msg,
  ) async {
    if (_disposed) return;
    final type = msg['type'] as String? ?? '';
    switch (type) {
      case MessageType.hello:
        if (!isHost) return;
        final incomingRoom = (msg['roomCode'] as String? ?? '').trim().toUpperCase();
        if (incomingRoom != _normalizedRoomCode) {
          await _sendSignedTo(peerId, {
            'type': MessageType.error,
            'message': 'Room code mismatch.',
          });
          return;
        }
        final rawPlayer = msg['player'];
        if (rawPlayer is! Map<String, dynamic>) {
          _rejectedSecurityEvents++;
          return;
        }
        final player = Player.fromJson(rawPlayer);
        if (player.id != senderId || player.id == localPlayer.id) {
          _rejectedSecurityEvents++;
          await _sendSignedTo(peerId, {
            'type': MessageType.error,
            'message': 'Invalid player identity.',
          });
          return;
        }
        if (_phase != GamePhase.lobby) {
          await _sendSignedTo(peerId, {
            'type': MessageType.error,
            'message': 'Game already in progress — wait for the next round.',
          });
          return;
        }
        final existingIdx = _players.indexWhere((p) => p.id == player.id);
        if (existingIdx != -1) {
          final existingPeer = _playerToPeerId[player.id];
          if (_players[existingIdx].connected &&
              existingPeer != null &&
              existingPeer != peerId) {
            _rejectedSecurityEvents++;
            await _sendSignedTo(peerId, {
              'type': MessageType.error,
              'message': 'Player ID is already connected. Use reconnect.',
            });
            return;
          }
          // Issue a fresh token on unauthenticated rejoin of a disconnected lobby slot
          // so the previous token can never be stolen via hello.
          _players[existingIdx] = _players[existingIdx].copyWith(
            connected: true,
            name: player.name,
            avatar: player.avatar,
            isHost: false,
          );
          _playerReconnectTokens[player.id] = MessageSigner.randomToken();
        } else {
          if (_players.length >= config.maxPlayers) {
            await _sendSignedTo(peerId, {
              'type': MessageType.error,
              'message': 'Room is full.',
            });
            return;
          }
          _players.add(player.copyWith(connected: true, isHost: false));
          _playerReconnectTokens[player.id] = MessageSigner.randomToken();
        }
        final previousPeer = _playerToPeerId[player.id];
        if (previousPeer != null && previousPeer != peerId) {
          _peerToPlayerId.remove(previousPeer);
        }
        _peerToPlayerId[peerId] = player.id;
        _playerToPeerId[player.id] = peerId;
        final token = _playerReconnectTokens[player.id]!;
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
        _safeNotify();
        break;

      case MessageType.reconnect:
        if (!isHost) return;
        final incomingRoom = (msg['roomCode'] as String? ?? '').trim().toUpperCase();
        if (incomingRoom != _normalizedRoomCode) {
          _rejectedSecurityEvents++;
          await _sendSignedTo(peerId, {
            'type': MessageType.error,
            'message': 'Room code mismatch.',
          });
          return;
        }
        final playerId = msg['playerId'] as String? ?? '';
        final token = msg['reconnectToken'] as String? ?? '';
        final expectedToken = _playerReconnectTokens[playerId];
        if (playerId.isEmpty ||
            playerId != senderId ||
            expectedToken == null ||
            !MessageSigner.constantTimeEquals(expectedToken, token)) {
          _rejectedSecurityEvents++;
          await _sendSignedTo(peerId, {
            'type': MessageType.error,
            'message': 'Invalid reconnection token.',
          });
          return;
        }
        final previousPeer = _playerToPeerId[playerId];
        if (previousPeer != null && previousPeer != peerId) {
          _peerToPlayerId.remove(previousPeer);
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
          'votesReceived': _votesReceived,
          'totalVoters': _totalVoters,
          'pendingVoterIds': pendingVoterIds.toList(),
          if (_startingPlayerId != null) 'startingPlayerId': _startingPlayerId,
          if (_phase == GamePhase.results && _lastOutcome != null)
            'outcome': _lastOutcome!.toJson(),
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
        _safeNotify();
        break;

      case MessageType.readyToggle:
        if (!isHost) return;
        final playerId = msg['playerId'] as String? ?? '';
        final boundPlayerId = _peerToPlayerId[peerId];
        if (boundPlayerId == null ||
            boundPlayerId != playerId ||
            senderId != playerId) {
          _rejectedSecurityEvents++;
          return;
        }
        final ready = msg['ready'] == true;
        final idx = _players.indexWhere((p) => p.id == playerId);
        if (idx != -1) {
          _players[idx].ready = ready;
          await _broadcastLobbyState();
          _safeNotify();
        }
        break;

      case MessageType.voteSubmit:
        if (!isHost) return;
        final round = (msg['round'] as num?)?.toInt() ?? 0;
        if (round != _roundNumber) return;
        final voterId = msg['voterId'] as String? ?? '';
        final targetId = msg['targetId'] as String? ?? '';
        // Require strict socket binding and matching senderId to prevent ballot spoofing.
        final boundPlayerId = _peerToPlayerId[peerId];
        if (boundPlayerId == null ||
            boundPlayerId != voterId ||
            senderId != voterId) {
          _rejectedSecurityEvents++;
          return;
        }
        _recordVote(voterId, targetId);
        break;

      case MessageType.welcome:
        if (isHost) return;
        final welcomedId = msg['playerId'];
        if (welcomedId is String && welcomedId.isNotEmpty && welcomedId != localPlayer.id) {
          _rejectedSecurityEvents++;
          return;
        }
        final rawConfig = msg['config'];
        final rawPlayers = msg['players'];
        if (rawConfig is! Map<String, dynamic> || rawPlayers is! List) {
          _lastError = 'Invalid welcome payload from host.';
          _safeNotify();
          return;
        }
        _welcomed = true;
        _awaitingHello = false;
        _helloSentForPeer = null;
        _connectionStatus = 'Joined room $roomCode!';
        _reconnectToken = msg['reconnectToken'] is String
            ? msg['reconnectToken'] as String
            : _reconnectToken;
        config = GameConfig.fromJson(rawConfig);
        _replacePlayers(rawPlayers);
        _roundNumber = (msg['round'] as num?)?.toInt() ?? _roundNumber;
        _remainingSeconds = (msg['remainingSeconds'] as num?)?.toInt() ?? _remainingSeconds;
        _hasSubmittedVote = msg['hasVoted'] is bool
            ? msg['hasVoted'] as bool
            : _hasSubmittedVote;
        _votesReceived = (msg['votesReceived'] as num?)?.toInt() ?? _votesReceived;
        _totalVoters = (msg['totalVoters'] as num?)?.toInt() ?? _totalVoters;
        if (msg['startingPlayerId'] is String) {
          _startingPlayerId = msg['startingPlayerId'] as String;
        }
        final rawPending = msg['pendingVoterIds'];
        if (rawPending is List) {
          _pendingVoterIds
            ..clear()
            ..addAll(rawPending.whereType<String>());
        } else {
          _syncPendingVoterIdsFromPlayers();
        }
        final rawOutcome = msg['outcome'];
        if (rawOutcome is Map<String, dynamic>) {
          _lastOutcome = VoteOutcome.fromJson(rawOutcome);
        }
        _phase = GamePhase.values.firstWhere(
          (p) => p.name == msg['phase'],
          orElse: () => GamePhase.lobby,
        );
        if (_phase == GamePhase.discussion &&
            config.timeLimitEnabled &&
            _remainingSeconds > 0) {
          _startDiscussionTimer();
        } else {
          _discussionTimer?.cancel();
        }
        _safeNotify();
        break;

      case MessageType.lobbyState:
        if (isHost) return;
        final rawPlayers = msg['players'];
        if (rawPlayers is! List) return;
        _replacePlayers(rawPlayers);
        _safeNotify();
        break;

      case MessageType.privateRole:
        if (isHost) return;
        final rawRole = msg['role'];
        final rawConfig = msg['config'];
        if (rawRole is! Map<String, dynamic> || rawConfig is! Map<String, dynamic>) {
          return;
        }
        final incomingRound = (msg['round'] as num?)?.toInt() ?? _roundNumber;
        if (incomingRound < _roundNumber) return;
        final isNewRound = incomingRound != _roundNumber;
        _roundNumber = incomingRound;
        _myRole = RoleCard.fromJson(rawRole);
        config = GameConfig.fromJson(rawConfig);
        if (isNewRound) {
          _hasSubmittedVote = false;
          _mySubmittedVote = null;
          _lastOutcome = null;
          _startingPlayerId = null;
        }
        _safeNotify();
        break;

      case MessageType.phaseSync:
        if (isHost) return;
        final incomingRound = (msg['round'] as num?)?.toInt() ?? _roundNumber;
        if (incomingRound < _roundNumber) return;
        final nextPhase = GamePhase.values.firstWhere(
          (p) => p.name == msg['phase'],
          orElse: () => _phase,
        );
        _phase = nextPhase;
        _roundNumber = incomingRound;
        _remainingSeconds = (msg['remainingSeconds'] as num?)?.toInt() ?? _remainingSeconds;
        if (msg.containsKey('startingPlayerId')) {
          _startingPlayerId = msg['startingPlayerId'] as String?;
        }
        if (nextPhase == GamePhase.discussion &&
            config.timeLimitEnabled &&
            _remainingSeconds > 0) {
          _startDiscussionTimer();
        } else {
          _discussionTimer?.cancel();
        }
        if (nextPhase == GamePhase.lobby) {
          _myRole = null;
          _lastOutcome = null;
          _hasSubmittedVote = false;
          _mySubmittedVote = null;
          _startingPlayerId = null;
          _votesReceived = 0;
          _totalVoters = 0;
          _pendingVoterIds.clear();
        }
        _safeNotify();
        break;

      case MessageType.voteProgress:
        if (isHost) return;
        _votesReceived = (msg['received'] as num?)?.toInt() ?? 0;
        _totalVoters = (msg['total'] as num?)?.toInt() ?? _players.length;
        final rawPending = msg['pendingVoterIds'];
        if (rawPending is List) {
          _pendingVoterIds
            ..clear()
            ..addAll(rawPending.whereType<String>());
        }
        _safeNotify();
        break;

      case MessageType.voteResults:
        if (isHost) return;
        final incomingRound = (msg['round'] as num?)?.toInt();
        if (incomingRound != null && incomingRound != _roundNumber) return;
        final rawOutcome = msg['outcome'];
        if (rawOutcome is! Map<String, dynamic>) return;
        _discussionTimer?.cancel();
        _lastOutcome = VoteOutcome.fromJson(rawOutcome);
        _pendingVoterIds.clear();
        _phase = GamePhase.results;
        _safeNotify();
        break;

      case MessageType.ping:
        await _sendSignedTo(peerId, {
          'type': MessageType.pong,
          'ts': msg['ts'],
        });
        break;

      case MessageType.error:
        _lastError = msg['message'] as String? ?? 'Unknown session error.';
        _safeNotify();
        break;
    }
  }

  void _replacePlayers(List<dynamic> rawPlayers) {
    final parsed = <Player>[];
    for (final item in rawPlayers) {
      if (item is Map<String, dynamic>) {
        try {
          parsed.add(Player.fromJson(item));
        } on FormatException {
          // Skip malformed player entry safely.
        }
      }
    }
    _players
      ..clear()
      ..addAll(parsed);
  }

  Future<void> _broadcastLobbyState() => _broadcastSigned({
        'type': MessageType.lobbyState,
        'players': _players.map((p) => p.toJson()).toList(),
      });

  Future<void> _broadcastLobbyStateSafe() => _broadcastSignedSafe({
        'type': MessageType.lobbyState,
        'players': _players.map((p) => p.toJson()).toList(),
      });

  Future<void> _broadcastPhaseSync(GamePhase next) => _broadcastSigned({
        'type': MessageType.phaseSync,
        'phase': next.name,
        'round': _roundNumber,
        'remainingSeconds': _remainingSeconds,
        if (_startingPlayerId != null) 'startingPlayerId': _startingPlayerId,
      });

  Future<void> _broadcastVoteProgress() => _broadcastSigned({
        'type': MessageType.voteProgress,
        'received': _votesReceived,
        'total': _totalVoters,
        'pendingVoterIds': pendingVoterIds.toList(),
      });

  Future<void> _broadcastVoteProgressSafe() => _broadcastSignedSafe({
        'type': MessageType.voteProgress,
        'received': _votesReceived,
        'total': _totalVoters,
        'pendingVoterIds': pendingVoterIds.toList(),
      });

  Future<void> _sendSignedTo(String peerId, Map<String, dynamic> payload) async {
    final env = _signer.sign(senderId: localPlayer.id, payload: payload);
    await transport.sendTo(peerId, FrameCodec.encode(env));
  }

  Future<void> _broadcastSigned(Map<String, dynamic> payload) async {
    final env = _signer.sign(senderId: localPlayer.id, payload: payload);
    await transport.broadcast(FrameCodec.encode(env));
  }

  Future<void> _broadcastSignedSafe(Map<String, dynamic> payload) async {
    try {
      await _broadcastSigned(payload);
    } catch (e) {
      _lastError = 'Broadcast failed: $e';
      _safeNotify();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _discussionTimer?.cancel();
    _packetSub?.cancel();
    _eventSub?.cancel();
    _decoders.clear();
    super.dispose();
  }
}
