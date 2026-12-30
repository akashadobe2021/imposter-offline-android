import 'dart:async';

import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import '../models/game_config.dart';
import '../models/player.dart';
import '../network/native_transport_channel.dart';
import '../network/room_invite.dart';
import '../network/security.dart';
import '../network/transport.dart';
import '../theme/cartoon_theme.dart';
import '../widgets/cartoon_card.dart';
import '../widgets/game_button.dart';
import 'lobby_screen.dart';

class JoinScreen extends StatefulWidget {
  const JoinScreen({
    super.key,
    required this.playerName,
    required this.playerAvatar,
  });

  final String playerName;
  final String playerAvatar;

  @override
  State<JoinScreen> createState() => _JoinScreenState();
}

class _JoinScreenState extends State<JoinScreen> {
  final TextEditingController _codeController = TextEditingController();
  NativeTransportChannel? _transport;
  StreamSubscription<List<PeerInfo>>? _peersSub;

  RoomInvite? _invite;
  List<PeerInfo> _peers = const [];
  TransportKind _activeTransport = TransportKind.wifiDirect;
  String? _statusMessage;
  bool _isScanningQr = true;
  bool _isDiscovering = false;

  @override
  void dispose() {
    _codeController.dispose();
    _peersSub?.cancel();
    _transport?.stop();
    _transport?.dispose();
    super.dispose();
  }

  Future<void> _handleInvite(RoomInvite invite) async {
    setState(() {
      _invite = invite;
      _isScanningQr = false;
      _codeController.text = invite.roomCode;
      _statusMessage = 'Room ${invite.roomCode} detected! Looking for ${invite.hostName} nearby...';
    });
    await _startDiscovery(preferred: invite.transport == 'bluetooth' ? TransportKind.bluetooth : TransportKind.wifiDirect);
  }

  Future<void> _startDiscovery({TransportKind preferred = TransportKind.wifiDirect}) async {
    setState(() {
      _isDiscovering = true;
      _statusMessage = 'Requesting nearby permissions & scanning...';
    });

    await _peersSub?.cancel();
    await _transport?.dispose();

    final transport = NativeTransportChannel(preferredKind: preferred);
    _transport = transport;
    _peersSub = transport.discoveredPeers.listen((peers) {
      if (mounted) setState(() => _peers = peers);
    });

    try {
      await NativeTransportChannel.requestPermissions(preferred);
      final chosen = await transport.startDiscoveryWithFallback();
      if (!mounted) return;
      setState(() {
        _activeTransport = chosen;
        _isDiscovering = false;
        _statusMessage = chosen == TransportKind.wifiDirect
            ? 'Scanning via Wi-Fi Direct...'
            : 'Wi-Fi Direct unavailable — scanning via Bluetooth...';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isDiscovering = false;
        _statusMessage = 'Discovery error: $e';
      });
    }
  }

  void _joinPeer(PeerInfo peer) {
    final invite = _invite ??
        RoomInvite(
          roomCode: _codeController.text.trim().toUpperCase().isEmpty
              ? 'LOCAL1'
              : _codeController.text.trim().toUpperCase(),
          hostName: peer.name,
          transport: peer.transport == TransportKind.bluetooth ? 'bluetooth' : 'wifi_direct',
        );

    final player = Player(
      id: 'p-${MessageSigner.randomToken(byteLength: 4)}',
      name: widget.playerName,
      avatar: widget.playerAvatar,
    );

    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => LobbyScreen(
          config: const GameConfig(),
          invite: invite,
          localPlayer: player,
          isHost: false,
          hostPeerId: peer.id,
          existingTransport: _transport,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Join a Game')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          if (_isScanningQr) ...[
            const Text(
              'Point your camera at the host’s QR code.',
              textAlign: TextAlign.center,
              style: TextStyle(fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 12),
            SizedBox(
              height: 260,
              child: CartoonCard(
                padding: EdgeInsets.zero,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(19),
                  child: MobileScanner(
                    onDetect: (capture) {
                      if (!_isScanningQr) return;
                      final raw = capture.barcodes.firstOrNull?.rawValue;
                      if (raw == null) return;
                      try {
                        final invite = RoomInvite.decode(raw);
                        unawaited(_handleInvite(invite));
                      } catch (e) {
                        setState(() => _statusMessage = 'Invalid QR: $e');
                      }
                    },
                  ),
                ),
              ),
            ),
            const SizedBox(height: 16),
          ] else if (_invite != null) ...[
            CartoonCard(
              color: CartoonTheme.mintSoft,
              child: Row(
                children: [
                  const Icon(Icons.qr_code_2_rounded, size: 36, color: CartoonTheme.ink),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'ROOM ${_invite!.roomCode}',
                          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w900),
                        ),
                        Text(
                          'Host: ${_invite!.hostName} • ${_activeTransport == TransportKind.bluetooth ? 'Bluetooth' : 'Wi-Fi Direct'}',
                          style: const TextStyle(fontWeight: FontWeight.w700),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.refresh_rounded),
                    onPressed: () => setState(() {
                      _isScanningQr = true;
                      _invite = null;
                    }),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
          ],
          CartoonCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text('OR ENTER ROOM CODE', style: TextStyle(fontWeight: FontWeight.w900)),
                const SizedBox(height: 8),
                TextField(
                  controller: _codeController,
                  textCapitalization: TextCapitalization.characters,
                  maxLength: 6,
                  decoration: const InputDecoration(
                    hintText: 'e.g. A7K9P2',
                    counterText: '',
                  ),
                ),
                const SizedBox(height: 12),
                GameButton(
                  label: _isDiscovering ? 'SCANNING...' : 'FIND NEARBY HOSTS',
                  icon: Icons.radar_rounded,
                  color: CartoonTheme.sky,
                  textColor: CartoonTheme.ink,
                  onTap: _isDiscovering ? null : () => _startDiscovery(),
                ),
              ],
            ),
          ),
          if (_statusMessage != null) ...[
            const SizedBox(height: 12),
            BadgePill(
              label: _statusMessage!,
              color: CartoonTheme.yellowSoft,
              icon: Icons.info_outline_rounded,
            ),
          ],
          const SizedBox(height: 16),
          const Text(
            'NEARBY DEVICES',
            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w900, letterSpacing: 1.0, color: CartoonTheme.mutedInk),
          ),
          const SizedBox(height: 8),
          if (_peers.isEmpty)
            const CartoonCard(
              color: CartoonTheme.surface,
              child: Text(
                'No nearby hosts found yet. Make sure the host has opened the lobby and Wi-Fi / Bluetooth is enabled.',
                textAlign: TextAlign.center,
              ),
            )
          else
            ..._peers.map(
              (peer) => Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: CartoonCard(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      peer.transport == TransportKind.bluetooth
                          ? Icons.bluetooth_connected_rounded
                          : Icons.wifi_tethering_rounded,
                      color: CartoonTheme.purple,
                      size: 30,
                    ),
                    title: Text(peer.name, style: const TextStyle(fontWeight: FontWeight.w900)),
                    subtitle: Text(peer.id, style: const TextStyle(fontSize: 12)),
                    trailing: FilledButton(
                      onPressed: () => _joinPeer(peer),
                      child: const Text('JOIN'),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
