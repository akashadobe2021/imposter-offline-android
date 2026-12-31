import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import '../game/game_engine.dart';
import '../models/game_config.dart';
import '../models/player.dart';
import '../network/native_transport_channel.dart';
import '../network/protocol.dart';
import '../network/room_invite.dart';
import '../network/session_controller.dart';
import '../network/transport.dart';
import '../services/app_settings.dart';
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
    this.directConnect = false,
    this.existingTransport,
  });

  final GameConfig config;
  final RoomInvite invite;
  final Player localPlayer;
  final bool isHost;
  final bool passAndPlay;
  final String? hostPeerId;
  final bool directConnect;
  final LocalTransport? existingTransport;

  @override
  State<LobbyScreen> createState() => _LobbyScreenState();
}

class _LobbyScreenState extends State<LobbyScreen> with WidgetsBindingObserver {
  final List<Player> _localPlayers = [];
  SessionController? _session;
  LocalTransport? _transport;
  StreamSubscription<HostInfoEvent>? _hostInfoSub;
  late RoomInvite _liveInvite;
  DeviceCapabilities _caps = DeviceCapabilities.unknown;

  bool _navigatedToGame = false;
  bool _wifiHostReady = false;
  bool _btHostReady = false;
  bool _hostAttemptInFlight = false;
  bool _pendingRetryOnResume = false;
  bool _hasError = false;
  bool _hotspotReadyHapticPlayed = false;
  int _lastPlayerCount = 0;
  String? _statusNote;

  @override
  void initState() {
    super.initState();
    _liveInvite = widget.invite;
    WidgetsBinding.instance.addObserver(this);
    if (widget.passAndPlay) {
      _localPlayers.addAll([
        widget.localPlayer.copyWith(isHost: true, ready: true),
        Player(id: 'p2', name: 'Player 2', avatar: '🐸', ready: true),
        Player(id: 'p3', name: 'Player 3', avatar: '🐼', ready: true),
      ]);
      _lastPlayerCount = _localPlayers.length;
    } else {
      _lastPlayerCount = widget.isHost ? 1 : 0;
      unawaited(_initNetworkSession());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (widget.passAndPlay || state != AppLifecycleState.resumed) return;
    if (_pendingRetryOnResume || (widget.isHost && (!_wifiHostReady && !_btHostReady))) {
      _pendingRetryOnResume = false;
      unawaited(_retryNetworkAction());
    } else {
      unawaited(_refreshCaps());
    }
  }

  Future<void> _refreshCaps() async {
    final caps = await NativeTransportChannel.queryCapabilities();
    if (!mounted) return;
    setState(() {
      _caps = caps;
      if (widget.isHost && caps.btName.isNotEmpty && _liveInvite.btName != caps.btName) {
        _liveInvite = _liveInvite.copyWith(btName: caps.btName);
      }
    });
  }

  String _friendlyError(Object e) {
    if (e is PlatformException) {
      return e.message?.isNotEmpty == true ? e.message! : (e.code);
    }
    return e.toString().replaceFirst('Exception: ', '').replaceFirst('StateError: ', '');
  }

  Future<void> _initNetworkSession() async {
    final isDual = widget.isHost && widget.invite.transport == 'auto';
    final preferred = widget.invite.transport == 'bluetooth'
        ? TransportKind.bluetooth
        : TransportKind.wifiDirect;
    final transport = widget.existingTransport ??
        NativeTransportChannel(preferredKind: preferred, dualStack: isDual);
    _transport = transport;

    if (transport is NativeTransportChannel) {
      _hostInfoSub = transport.hostInfoEvents.listen((info) {
        if (!mounted) return;
        final becameReady = !_hotspotReadyHapticPlayed &&
            !_liveInvite.hasDirectWifi &&
            info.ssid.isNotEmpty &&
            info.psk.isNotEmpty;
        setState(() {
          _liveInvite = _liveInvite.copyWith(
            ssid: info.ssid.isNotEmpty ? info.ssid : _liveInvite.ssid,
            psk: info.psk.isNotEmpty ? info.psk : _liveInvite.psk,
            hostIp: info.hostIp.isNotEmpty ? info.hostIp : _liveInvite.hostIp,
            port: info.port > 0 ? info.port : _liveInvite.port,
            btName: info.btName.isNotEmpty ? info.btName : _liveInvite.btName,
          );
        });
        if (becameReady) {
          _hotspotReadyHapticPlayed = true;
          AppSettings.instance.playSuccess();
        }
      });
    }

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

    await _startOrJoinSession();
  }

  Future<void> _startOrJoinSession() async {
    if (_hostAttemptInFlight) return;
    _hostAttemptInFlight = true;
    try {
      await NativeTransportChannel.requestAllPermissions();
      final caps = await NativeTransportChannel.queryCapabilities();
      if (mounted) {
        setState(() {
          _caps = caps;
          _hasError = false;
          if (widget.isHost && caps.btName.isNotEmpty && _liveInvite.btName.isEmpty) {
            _liveInvite = _liveInvite.copyWith(btName: caps.btName);
          }
        });
      }

      if (widget.isHost) {
        await _startHostWithCaps(caps);
      } else {
        await _startGuestJoin(caps);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _hasError = true;
          _statusNote = _friendlyError(e);
        });
      }
    } finally {
      _hostAttemptInFlight = false;
    }
  }

  Future<void> _startHostWithCaps(DeviceCapabilities caps) async {
    final session = _session;
    final transport = _transport;
    if (session == null || transport == null) return;

    final mode = widget.invite.transport;
    if (mode == 'auto' && transport is NativeTransportChannel) {
      setState(() {
        _hasError = false;
        _statusNote = 'Starting instant Wi-Fi hotspot for guests...';
      });
      final res = await transport.hostDual(
        roomCode: widget.invite.roomCode,
        hostName: widget.localPlayer.name,
        port: widget.invite.port,
      );
      if (!mounted) return;
      setState(() {
        _wifiHostReady = res.wifiDirect;
        _btHostReady = res.bluetooth;
        if (res.btName.isNotEmpty) {
          _liveInvite = _liveInvite.copyWith(btName: res.btName);
        }
        _hasError = !res.anyReady;
        if (res.wifiDirect) {
          _statusNote = 'Hotspot ready! Guests just scan the QR below to join.';
        } else if (res.bluetooth) {
          _statusNote = 'Hosting on Bluetooth. Tap Turn on Wi-Fi for instant QR hotspot.';
        } else {
          _pendingRetryOnResume = true;
          _statusNote = res.wifiError ?? res.btError ?? 'Tap Turn on Wi-Fi to start instant QR hotspot.';
        }
      });
      session.setConnectionStatus(_statusNote ?? 'Hosting');
      return;
    }

    if (mode == 'bluetooth') {
      if (!caps.bluetoothEnabled && caps.bluetoothAvailable) {
        _pendingRetryOnResume = true;
        setState(() {
          _hasError = true;
          _statusNote = 'Bluetooth is off. Tap "Turn on BT" below to start hosting.';
        });
        await NativeTransportChannel.ensureBluetoothEnabled(discoverable: true);
        return;
      }
    } else if (!caps.wifiEnabled && caps.wifiDirectAvailable) {
      _pendingRetryOnResume = true;
      setState(() {
        _hasError = true;
        _statusNote = 'Wi-Fi is turned off. Tap "Turn on Wi-Fi" below — lobby will auto-start when you return.';
      });
      return;
    }

    await session.startHosting();
    if (!mounted) return;
    setState(() {
      if (mode == 'bluetooth') {
        _btHostReady = true;
      } else {
        _wifiHostReady = true;
      }
      _hasError = false;
      _statusNote = 'Ready! Ask friends to scan the QR code below.';
    });
  }

  Future<void> _startGuestJoin(DeviceCapabilities caps) async {
    final session = _session;
    final transport = _transport;
    if (session == null || transport == null) return;

    if (widget.directConnect && widget.invite.hasDirectWifi && transport is NativeTransportChannel) {
      if (!caps.wifiEnabled) {
        _pendingRetryOnResume = true;
        setState(() {
          _hasError = true;
          _statusNote = 'Turn on Wi-Fi so we can auto-join ${widget.invite.hostName}\'s lobby.';
        });
        return;
      }
      setState(() {
        _hasError = false;
        _statusNote = 'Tap "Connect" on the Wi-Fi popup to join ${widget.invite.hostName}...';
      });
      await session.joinHostDirect(
        ssid: widget.invite.ssid,
        psk: widget.invite.psk,
        hostIp: widget.invite.hostIp.isNotEmpty ? widget.invite.hostIp : '192.168.49.1',
        port: widget.invite.port,
        connectAction: () => transport.connectDirect(
          ssid: widget.invite.ssid,
          psk: widget.invite.psk,
          hostIp: widget.invite.hostIp.isNotEmpty ? widget.invite.hostIp : '192.168.49.1',
          port: widget.invite.port,
        ),
      );
      return;
    }

    if (widget.hostPeerId != null) {
      setState(() {
        _hasError = false;
        _statusNote = 'Connecting to ${widget.invite.hostName}...';
      });
      await session.joinHost(widget.hostPeerId!);
    }
  }

  Future<void> _retryNetworkAction() async {
    await _startOrJoinSession();
  }

  void _onSessionChanged() {
    if (!mounted) return;
    final session = _session;
    if (session == null) return;
    final newCount = session.players.length;
    if (newCount > _lastPlayerCount) {
      AppSettings.instance.playJoin();
    } else if (newCount < _lastPlayerCount) {
      AppSettings.instance.playError();
    }
    _lastPlayerCount = newCount;

    if (session.phase == GamePhase.roleReveal && !_navigatedToGame) {
      _navigatedToGame = true;
      AppSettings.instance.playSuccess();
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => RoleScreen(
            players: session.players,
            config: session.config,
            session: session,
            hostPeerId: widget.directConnect ? 'host' : widget.hostPeerId,
          ),
        ),
      ).then((_) {
        _navigatedToGame = false;
      });
    }
    setState(() {
      if (session.isConnectedToHost && !widget.isHost) {
        _hasError = false;
      }
      _statusNote = session.connectionStatus;
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _hostInfoSub?.cancel();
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
    AppSettings.instance.playTap();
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
          TextButton(
            onPressed: () {
              AppSettings.instance.playTap();
              Navigator.pop(ctx);
            },
            child: const Text('CANCEL'),
          ),
          FilledButton(
            onPressed: () {
              final name = controller.text.trim();
              AppSettings.instance.playJoin();
              setState(() {
                _localPlayers.add(Player(
                  id: 'p$nextIdx-${DateTime.now().millisecondsSinceEpoch}',
                  name: name.isEmpty ? 'Player $nextIdx' : name,
                  avatar: GameEngine.avatars[(nextIdx - 1) % GameEngine.avatars.length],
                  ready: true,
                ));
                _lastPlayerCount = _localPlayers.length;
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
    AppSettings.instance.playTap();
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
              const Text('SCAN TO INSTANT-JOIN', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900)),
              const SizedBox(height: 12),
              QrImageView(data: _liveInvite.encode(), size: 220),
              const SizedBox(height: 8),
              Text(
                _liveInvite.roomCode,
                style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w900, letterSpacing: 4),
              ),
              const SizedBox(height: 6),
              BadgePill(
                label: _liveInvite.hasDirectWifi
                    ? 'INSTANT HOTSPOT QR READY'
                    : (_btHostReady ? 'BLUETOOTH HOST READY' : 'STARTING HOTSPOT...'),
                color: _liveInvite.hasDirectWifi
                    ? CartoonTheme.mintSoft
                    : (_btHostReady ? CartoonTheme.skySoft : CartoonTheme.yellowSoft),
              ),
              if (_liveInvite.hasDirectWifi) ...[
                const SizedBox(height: 8),
                Text(
                  'Wi-Fi: ${_liveInvite.ssid}\nPass: ${_liveInvite.psk}',
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 11.5, color: CartoonTheme.mutedInk, fontWeight: FontWeight.w700),
                ),
              ],
              const SizedBox(height: 12),
              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('CLOSE')),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildStatusCard() {
    final showWifiBtn = !_caps.wifiEnabled &&
        widget.invite.transport != 'bluetooth' &&
        !_wifiHostReady &&
        !(_session?.isConnectedToHost == true && !widget.isHost);
    final showBtBtn = !_caps.bluetoothEnabled &&
        (widget.invite.transport == 'bluetooth' || widget.invite.transport == 'auto') &&
        !_btHostReady &&
        !(_session?.isConnectedToHost == true && !widget.isHost);
    final showRetry = _hasError ||
        (widget.isHost && !_wifiHostReady && !_btHostReady) ||
        (!widget.isHost && _session?.isConnectedToHost == false && _hasError);

    final bg = _hasError
        ? CartoonTheme.orangeSoft
        : ((_wifiHostReady || _btHostReady || (_session?.isConnectedToHost == true && !widget.isHost))
            ? CartoonTheme.mintSoft
            : CartoonTheme.yellowSoft);

    return CartoonCard(
      color: bg,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                _hasError ? Icons.wifi_off_rounded : Icons.wifi_tethering_rounded,
                size: 18,
                color: CartoonTheme.ink,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _statusNote!,
                  style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800),
                ),
              ),
            ],
          ),
          if (showWifiBtn || showBtBtn || showRetry) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                if (showWifiBtn)
                  FilledButton.icon(
                    onPressed: () async {
                      _pendingRetryOnResume = true;
                      await NativeTransportChannel.openWifiPanel();
                    },
                    icon: const Icon(Icons.wifi_rounded, size: 16),
                    label: const Text('TURN ON WI-FI', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900)),
                    style: FilledButton.styleFrom(
                      backgroundColor: CartoonTheme.ink,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      minimumSize: Size.zero,
                    ),
                  ),
                if (showBtBtn)
                  FilledButton.icon(
                    onPressed: () async {
                      _pendingRetryOnResume = true;
                      await NativeTransportChannel.ensureBluetoothEnabled(discoverable: widget.isHost);
                    },
                    icon: const Icon(Icons.bluetooth_rounded, size: 16),
                    label: const Text('TURN ON BT', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900)),
                    style: FilledButton.styleFrom(
                      backgroundColor: CartoonTheme.purple,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      minimumSize: Size.zero,
                    ),
                  ),
                if (showRetry)
                  OutlinedButton.icon(
                    onPressed: () => unawaited(_retryNetworkAction()),
                    icon: const Icon(Icons.refresh_rounded, size: 16),
                    label: const Text('RETRY', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900)),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: CartoonTheme.ink,
                      side: const BorderSide(color: CartoonTheme.ink, width: 1.5),
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      minimumSize: Size.zero,
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildHostQrCard() {
    return GestureDetector(
      onTap: _showQrModal,
      child: CartoonCard(
        padding: const EdgeInsets.all(12),
        color: CartoonTheme.surface,
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(5),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: CartoonTheme.ink, width: 1.8),
              ),
              child: QrImageView(
                data: _liveInvite.encode(),
                size: 112,
                padding: EdgeInsets.zero,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'ROOM ${_liveInvite.roomCode}',
                    style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w900, letterSpacing: 1.2),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    _liveInvite.hasDirectWifi
                        ? 'Scan once from any guest phone to auto-connect & join!'
                        : 'Preparing instant Wi-Fi hotspot QR... (tap to enlarge)',
                    style: const TextStyle(fontSize: 12, color: CartoonTheme.mutedInk, fontWeight: FontWeight.w700),
                  ),
                  if (_liveInvite.hasDirectWifi) ...[
                    const SizedBox(height: 4),
                    Text(
                      '${_liveInvite.ssid} · ${_liveInvite.psk}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 11, color: CartoonTheme.mutedInk, fontWeight: FontWeight.w600),
                    ),
                  ],
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      if (_wifiHostReady)
                        BadgePill(
                          label: _liveInvite.hasDirectWifi ? 'INSTANT JOIN READY' : 'HOTSPOT READY',
                          color: CartoonTheme.mintSoft,
                          icon: Icons.wifi_tethering_rounded,
                        ),
                      if (_btHostReady)
                        const BadgePill(
                          label: 'BT READY',
                          color: CartoonTheme.skySoft,
                          icon: Icons.bluetooth_rounded,
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _transportPillLabel() {
    if (widget.passAndPlay) return 'PASS & PLAY';
    if (widget.invite.transport == 'auto') {
      if (_wifiHostReady && _btHostReady) return 'WI-FI + BT';
      if (_wifiHostReady) return 'WI-FI DIRECT';
      if (_btHostReady) return 'BLUETOOTH';
      return 'AUTO';
    }
    return widget.invite.transport == 'bluetooth' ? 'BLUETOOTH' : 'WI-FI DIRECT';
  }

  @override
  Widget build(BuildContext context) {
    final players = widget.passAndPlay ? _localPlayers : (_session?.players ?? []);
    final canStart = widget.isHost && players.length >= 3;

    return Scaffold(
      appBar: AppBar(
        title: Text('Lobby • ${widget.invite.roomCode}'),
        actions: [
          if (!widget.passAndPlay && widget.isHost)
            IconButton(
              icon: const Icon(Icons.qr_code_2_rounded),
              tooltip: 'Enlarge room QR',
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
                    label: _transportPillLabel(),
                    color: widget.passAndPlay ? CartoonTheme.mintSoft : CartoonTheme.purpleSoft,
                  ),
                ],
              ),
              if (!widget.passAndPlay && _statusNote != null) ...[
                const SizedBox(height: 8),
                _buildStatusCard(),
              ],
              if (!widget.passAndPlay && widget.isHost && players.length < 3) ...[
                const SizedBox(height: 10),
                _buildHostQrCard(),
              ],
              const SizedBox(height: 12),
              Expanded(
                child: players.isEmpty && !widget.isHost
                    ? const Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            CircularProgressIndicator(color: CartoonTheme.purple),
                            SizedBox(height: 12),
                            Text(
                              'Joining host lobby...',
                              style: TextStyle(fontWeight: FontWeight.w800),
                            ),
                          ],
                        ),
                      )
                    : ListView.builder(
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
                                      onPressed: () {
                                        AppSettings.instance.playTick();
                                        setState(() {
                                          _localPlayers.removeAt(idx);
                                          _lastPlayerCount = _localPlayers.length;
                                        });
                                      },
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
