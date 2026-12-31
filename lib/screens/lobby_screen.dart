import 'dart:async';

import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';
import '../game/game_engine.dart';
import '../models/game_config.dart';
import '../models/player.dart';
import '../network/native_transport_channel.dart';
import '../network/protocol.dart';
import '../network/room_invite.dart';
import '../network/session_controller.dart';
import '../network/transport.dart';
import '../theme/cartoon_theme.dart';
import '../widgets/cartoon_card.dart';
import '../widgets/game_button.dart';
import 'role_screen.dart';

class LobbyScreen extends StatefulWidget {
  const LobbyScreen({
    super.key,
    required this.config,
    required this.invite,
    required this.localPlayer,
    required this.isHost,
    this.passAndPlay = false,
    this.hostPeerId,
    this.existingTransport,
  });

  final GameConfig config;
  final RoomInvite invite;
  final Player localPlayer;
  final bool isHost;
  final bool passAndPlay;
  final String? hostPeerId;
  final LocalTransport? existingTransport;

  @override
  State<LobbyScreen> createState() => _LobbyScreenState();
}

class _LobbyScreenState extends State<LobbyScreen> {
  final List<Player> _localPlayers = [];
  SessionController? _session;
  LocalTransport? _transport;
  bool _navigatedToGame = false;
  String? _statusNote;

  @override
  void initState() {
    super.initState();
    if (widget.passAndPlay) {
      _localPlayers.addAll([
        widget.localPlayer.copyWith(isHost: true, ready: true),
        Player(id: 'p2', name: 'Player 2', avatar: '🐸', ready: true),
        Player(id: 'p3', name: 'Player 3', avatar: '🐼', ready: true),
      ]);
    } else {
      unawaited(_initNetworkSession());
    }
  }

  Future<void> _initNetworkSession() async {
    final preferred = widget.invite.transport == 'bluetooth'
        ? TransportKind.bluetooth
        : TransportKind.wifiDirect;
    final transport = widget.existingTransport ??
        NativeTransportChannel(preferredKind: preferred);
    _transport = transport;

    final session = SessionController(
      transport: transport,
      localPlayer: widget.localPlayer,
      roomCode: widget.invite.roomCode,
      roomSecret: widget.invite.secret,
      isHost: widget.isHost,
      config: widget.config,
    );
    _session = session;
    session.addListener(_onSessionChanged);

    try {
      await NativeTransportChannel.requestAllPermissions();
      final caps = await NativeTransportChannel.queryCapabilities();
      if (preferred == TransportKind.bluetooth) {
        await NativeTransportChannel.ensureBluetoothEnabled(discoverable: widget.isHost);
      } else if (!caps.wifiEnabled && caps.wifiDirectAvailable) {
        if (mounted) setState(() => _statusNote = 'Please turn on Wi-Fi to connect nearby...');
        await NativeTransportChannel.openWifiPanel();
      }
      if (caps.sdkInt > 0 && caps.sdkInt <= 32 && !caps.locationEnabled) {
        await NativeTransportChannel.openLocationSettings();
      }

      if (widget.isHost) {
        await session.startHosting();
        if (mounted) {
          setState(() => _statusNote = session.connectionStatus);
        }
      } else if (widget.hostPeerId != null) {
        if (mounted) setState(() => _statusNote = 'Connecting to host...');
        await session.joinHost(widget.hostPeerId!);
      }
    } catch (e) {
      if (mounted) setState(() => _statusNote = 'Connection error: $e');
    }
  }

  void _onSessionChanged() {
    if (!mounted) return;
    final session = _session;
    if (session == null) return;
    if (session.phase == GamePhase.roleReveal && !_navigatedToGame) {
      _navigatedToGame = true;
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => RoleScreen(
            players: session.players,
            config: session.config,
            session: session,
            hostPeerId: widget.hostPeerId,
          ),
        ),
      ).then((_) {
        _navigatedToGame = false;
      });
    }
    setState(() {
      _statusNote = session.connectionStatus;
    });
  }

  @override
  void dispose() {
    _session?.removeListener(_onSessionChanged);
    _session?.dispose();
    if (widget.existingTransport == null && _transport is NativeTransportChannel) {
      (_transport as NativeTransportChannel).stop();
      (_transport as NativeTransportChannel).dispose();
    }
    super.dispose();
  }

  void _addPassAndPlayPlayer() {
    if (_localPlayers.length >= widget.config.maxPlayers) return;
    final nextIdx = _localPlayers.length + 1;
    final controller = TextEditingController(text: 'Player $nextIdx');
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: CartoonTheme.cream,
        title: const Text('Add Player', style: TextStyle(fontWeight: FontWeight.w900)),
        content: TextField(
          controller: controller,
          maxLength: 18,
          decoration: const InputDecoration(labelText: 'Player name', counterText: ''),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('CANCEL')),
          FilledButton(
            onPressed: () {
              final name = controller.text.trim();
              setState(() {
                _localPlayers.add(Player(
                  id: 'p$nextIdx-${DateTime.now().millisecondsSinceEpoch}',
                  name: name.isEmpty ? 'Player $nextIdx' : name,
                  avatar: GameEngine.avatars[(nextIdx - 1) % GameEngine.avatars.length],
                  ready: true,
                ));
              });
              Navigator.pop(ctx);
            },
            child: const Text('ADD'),
          ),
        ],
      ),
    );
  }

  void _showQrModal() {
    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: CartoonTheme.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(24),
          side: const BorderSide(color: CartoonTheme.ink, width: 3),
        ),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('SCAN TO JOIN', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900)),
              const SizedBox(height: 12),
              QrImageView(data: widget.invite.encode(), size: 200),
              const SizedBox(height: 8),
              Text(
                widget.invite.roomCode,
                style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w900, letterSpacing: 4),
              ),
              const SizedBox(height: 12),
              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('CLOSE')),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final players = widget.passAndPlay ? _localPlayers : (_session?.players ?? []);
    final canStart = widget.isHost && players.length >= 3;

    return Scaffold(
      appBar: AppBar(
        title: Text('Lobby • ${widget.invite.roomCode}'),
        actions: [
          if (!widget.passAndPlay)
            IconButton(
              icon: const Icon(Icons.qr_code_2_rounded),
              tooltip: 'Show room QR',
              onPressed: _showQrModal,
            ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Text(
                    '${players.length}/${widget.config.maxPlayers} PLAYERS',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w900),
                  ),
                ),
                const SizedBox(width: 8),
                BadgePill(
                  label: widget.passAndPlay
                      ? 'PASS & PLAY'
                      : (widget.invite.transport == 'bluetooth' ? 'BLUETOOTH' : 'WI-FI DIRECT'),
                  color: widget.passAndPlay ? CartoonTheme.mintSoft : CartoonTheme.purpleSoft,
                ),
              ],
            ),
            if (_statusNote != null) ...[
              const SizedBox(height: 8),
              BadgePill(label: _statusNote!, color: CartoonTheme.yellowSoft),
            ],
            const SizedBox(height: 12),
            Expanded(
              child: ListView.builder(
                itemCount: players.length,
                itemBuilder: (context, idx) {
                  final p = players[idx];
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: CartoonCard(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      child: Row(
                        children: [
                          Text(p.avatar, style: const TextStyle(fontSize: 30)),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(p.name, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w900)),
                                Text(
                                  p.connected ? 'Connected' : 'Reconnecting...',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700,
                                    color: p.connected ? CartoonTheme.mint : CartoonTheme.coral,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (p.isHost)
                            const BadgePill(label: 'HOST', color: CartoonTheme.yellowSoft)
                          else if (widget.passAndPlay && idx > 0)
                            IconButton(
                              icon: const Icon(Icons.close_rounded, color: CartoonTheme.coral),
                              onPressed: () => setState(() => _localPlayers.removeAt(idx)),
                            )
                          else
                            Icon(
                              p.connected ? Icons.check_circle_rounded : Icons.wifi_find_rounded,
                              color: p.connected ? CartoonTheme.mint : CartoonTheme.orange,
                            ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
            if (widget.passAndPlay && players.length < widget.config.maxPlayers) ...[
              GameButton(
                label: 'ADD PLAYER',
                icon: Icons.person_add_rounded,
                color: CartoonTheme.sky,
                textColor: CartoonTheme.ink,
                height: 52,
                onTap: _addPassAndPlayPlayer,
              ),
              const SizedBox(height: 12),
            ],
            if (widget.isHost)
              GameButton(
                label: players.length < 3 ? 'NEED AT LEAST 3 PLAYERS' : 'START GAME',
                icon: Icons.play_arrow_rounded,
                color: CartoonTheme.purple,
                onTap: canStart
                    ? () {
                        if (widget.passAndPlay) {
                          final roles = GameEngine().deal(_localPlayers, widget.config);
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => RoleScreen(
                                players: List.of(_localPlayers),
                                config: widget.config,
                                passAndPlayRoles: roles,
                              ),
                            ),
                          );
                        } else {
                          unawaited(_session?.startGame());
                        }
                      }
                    : null,
              )
            else
              const GameButton(
                label: 'WAITING FOR HOST TO START...',
                icon: Icons.hourglass_top_rounded,
                color: CartoonTheme.yellow,
                textColor: CartoonTheme.ink,
                onTap: null,
              ),
          ],
        ),
      ),
      ),
    );
  }
}
