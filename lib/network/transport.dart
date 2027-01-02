import 'dart:async';

enum TransportKind { wifiDirect, bluetooth, loopback, localOnly }

class PeerInfo {
  const PeerInfo(
    this.id,
    this.name, {
    this.transport = TransportKind.wifiDirect,
    this.connected = false,
    this.isImposterHost = false,
    this.roomCode = '',
  });

  final String id;
  final String name;
  final TransportKind transport;
  final bool connected;
  final bool isImposterHost;
  final String roomCode;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'transport': transport.name,
        'connected': connected,
        'isImposterHost': isImposterHost,
        'roomCode': roomCode,
      };
}

class IncomingPacket {
  const IncomingPacket({required this.peerId, required this.bytes});
  final String peerId;
  final List<int> bytes;
}

class TransportStateEvent {
  const TransportStateEvent({
    required this.state,
    this.detail = '',
    this.peerId,
    this.transport,
  });

  final String state;
  final String detail;
  final String? peerId;
  final TransportKind? transport;
}

abstract interface class LocalTransport {
  TransportKind get kind;
  Stream<List<PeerInfo>> get discoveredPeers;
  Stream<IncomingPacket> get incomingPackets;
  Stream<TransportStateEvent> get connectionEvents;
  Future<void> startDiscovery();
  Future<void> connect(String peerId);
  Future<void> host({String roomCode, String hostName, int port});
  Future<void> sendTo(String peerId, List<int> bytes);
  Future<void> broadcast(List<int> bytes);
  Future<void> stop();
}

/// In-memory hub used for deterministic multiplayer integration tests without
/// requiring physical radios. Supports simulated disconnects and reconnects.
class LoopbackHub {
  final Map<String, LoopbackTransport> _nodes = {};
  LoopbackTransport? _host;

  LoopbackTransport createNode(String id, String name, {bool isHost = false}) {
    final node = LoopbackTransport._(this, id, name, isHost: isHost);
    _nodes[id] = node;
    if (isHost) _host = node;
    return node;
  }

  void _broadcastPeerList() {
    final peers = _nodes.values
        .map((n) => PeerInfo(n.nodeId, n.nodeName, transport: TransportKind.loopback, connected: n._connected))
        .toList();
    for (final node in _nodes.values) {
      node._emitPeers(peers);
    }
  }

  void _unregister(LoopbackTransport node) {
    if (_nodes[node.nodeId] == node) {
      _nodes.remove(node.nodeId);
    }
    if (_host == node) {
      _host = null;
    }
  }

  void disconnectNode(String nodeId) {
    final node = _nodes[nodeId];
    if (node == null) return;
    node._connected = false;
    node._emitEvent(TransportStateEvent(state: 'disconnected', peerId: nodeId));
    _host?._emitEvent(TransportStateEvent(state: 'peer_disconnected', peerId: nodeId));
    _broadcastPeerList();
  }

  void reconnectNode(String nodeId) {
    final node = _nodes[nodeId];
    if (node == null) return;
    node._connected = true;
    node._emitEvent(TransportStateEvent(state: 'connected', peerId: _host?.nodeId ?? 'host'));
    _host?._emitEvent(TransportStateEvent(state: 'peer_connected', peerId: nodeId));
    _broadcastPeerList();
  }
}

class LoopbackTransport implements LocalTransport {
  LoopbackTransport._(this._hub, this.nodeId, this.nodeName, {this.isHost = false});

  final LoopbackHub _hub;
  final String nodeId;
  final String nodeName;
  final bool isHost;
  bool _connected = false;

  final _peerController = StreamController<List<PeerInfo>>.broadcast();
  final _packetController = StreamController<IncomingPacket>.broadcast();
  final _eventController = StreamController<TransportStateEvent>.broadcast();

  void _emitPeers(List<PeerInfo> peers) {
    if (!_peerController.isClosed) _peerController.add(peers);
  }

  void _emitPacket(IncomingPacket packet) {
    if (!_packetController.isClosed) _packetController.add(packet);
  }

  void _emitEvent(TransportStateEvent event) {
    if (!_eventController.isClosed) _eventController.add(event);
  }

  @override
  TransportKind get kind => TransportKind.loopback;

  @override
  Stream<List<PeerInfo>> get discoveredPeers => _peerController.stream;

  @override
  Stream<IncomingPacket> get incomingPackets => _packetController.stream;

  @override
  Stream<TransportStateEvent> get connectionEvents => _eventController.stream;

  @override
  Future<void> host({String roomCode = '', String hostName = '', int port = 45678}) async {
    _connected = true;
    _emitEvent(const TransportStateEvent(state: 'hosting', transport: TransportKind.loopback));
    _hub._broadcastPeerList();
  }

  @override
  Future<void> startDiscovery() async {
    _hub._broadcastPeerList();
  }

  @override
  Future<void> connect(String peerId) async {
    final target = _hub._nodes[peerId];
    if (target == null) {
      throw StateError('Peer $peerId not found on loopback hub.');
    }
    _connected = true;
    _emitEvent(TransportStateEvent(state: 'connected', peerId: peerId, transport: TransportKind.loopback));
    target._emitEvent(TransportStateEvent(state: 'peer_connected', peerId: nodeId, transport: TransportKind.loopback));
    _hub._broadcastPeerList();
  }

  @override
  Future<void> sendTo(String peerId, List<int> bytes) async {
    if (!_connected) {
      throw StateError('Node $nodeId is disconnected.');
    }
    final target = _hub._nodes[peerId];
    if (target == null || !target._connected) {
      throw StateError('Target $peerId is unreachable.');
    }
    target._emitPacket(IncomingPacket(peerId: nodeId, bytes: bytes));
  }

  @override
  Future<void> broadcast(List<int> bytes) async {
    if (!_connected) {
      throw StateError('Node $nodeId is disconnected.');
    }
    for (final entry in _hub._nodes.entries) {
      if (entry.key == nodeId || !entry.value._connected) continue;
      entry.value._emitPacket(IncomingPacket(peerId: nodeId, bytes: bytes));
    }
  }

  @override
  Future<void> stop() async {
    _connected = false;
    _emitEvent(TransportStateEvent(state: 'stopped', peerId: nodeId));
    _hub._broadcastPeerList();
  }

  Future<void> dispose() async {
    _connected = false;
    _hub._unregister(this);
    await _peerController.close();
    await _packetController.close();
    await _eventController.close();
  }
}
