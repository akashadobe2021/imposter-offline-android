import 'dart:async';

import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import '../models/game_config.dart';
import '../models/player.dart';
import '../network/native_transport_channel.dart';
import '../network/room_invite.dart';
import '../network/security.dart';
import '../network/transport.dart';
import '../services/app_settings.dart';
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

class _JoinScreenState extends State<JoinScreen> with WidgetsBindingObserver {
  final TextEditingController _codeController = TextEditingController();
  late final MobileScannerController _scannerController;

  NativeTransportChannel? _transport;
  StreamSubscription<List<PeerInfo>>? _peersSub;

  RoomInvite? _invite;
  List<PeerInfo> _peers = const [];
  TransportKind _activeTransport = TransportKind.wifiDirect;
  DeviceCapabilities _caps = DeviceCapabilities.unknown;
  String? _statusMessage;
  bool _isScanningQr = true;
  bool _isDiscovering = false;
  bool _cameraPermissionGranted = false;
  bool _checkingCameraPermission = true;
  bool _torchOn = false;
  bool _showOtherDevices = false;
  bool _showManualOptions = false;
  bool _autoJoined = false;
  bool _handlingInvite = false;
  bool _joiningPeer = false;
  bool _pendingDiscoveryOnResume = false;
  String? _cameraErrorText;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scannerController = MobileScannerController(
      autoStart: false,
      facing: CameraFacing.back,
      detectionSpeed: DetectionSpeed.noDuplicates,
    );
    unawaited(_initCamera());
    unawaited(_refreshCaps());
  }

  Future<void> _stopScannerSafely() async {
    try {
      await _scannerController.stop();
    } catch (_) {
      // Ignore if scanner was not started or already disposed.
    }
    if (mounted && _torchOn) {
      setState(() => _torchOn = false);
    } else {
      _torchOn = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_refreshCaps());
      if (_pendingDiscoveryOnResume && _invite != null && !_autoJoined) {
        _pendingDiscoveryOnResume = false;
        unawaited(_handleInvite(_invite!));
        return;
      }
      if (_isScanningQr && _cameraPermissionGranted) {
        unawaited(_startScannerSafely());
      }
      return;
    }

    if (!_isScanningQr || !_cameraPermissionGranted) return;
    switch (state) {
      case AppLifecycleState.inactive:
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        unawaited(_stopScannerSafely());
        break;
      case AppLifecycleState.resumed:
        break;
    }
  }

  Future<void> _initCamera({bool promptIfNeeded = true}) async {
    if (mounted) {
      setState(() {
        _checkingCameraPermission = true;
        _cameraErrorText = null;
      });
    }
    final alreadyGranted = await NativeTransportChannel.hasCameraPermission();
    final granted = alreadyGranted ||
        (promptIfNeeded && await NativeTransportChannel.requestCameraPermission());
    if (!mounted) return;
    setState(() {
      _cameraPermissionGranted = granted;
      _checkingCameraPermission = false;
    });
    if (granted && _isScanningQr) {
      await _startScannerSafely();
    }
  }

  Future<void> _startScannerSafely() async {
    try {
      await _scannerController.start();
      if (mounted) setState(() => _cameraErrorText = null);
    } on MobileScannerException catch (e) {
      if (!mounted) return;
      final detail = e.errorDetails?.message;
      setState(() {
        _cameraErrorText = detail?.isNotEmpty == true
            ? '${e.errorCode.name}: $detail'
            : e.errorCode.name;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _cameraErrorText = e.toString());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _codeController.dispose();
    _scannerController.dispose();
    _peersSub?.cancel();
    _transport?.stop();
    _transport?.dispose();
    super.dispose();
  }

  Future<void> _handleInvite(RoomInvite invite) async {
    if (_handlingInvite) return;
    _handlingInvite = true;
    _isScanningQr = false;
    _torchOn = false;
    try {
      await _stopScannerSafely();
      if (!mounted) return;
      setState(() {
        _invite = invite;
        _isScanningQr = false;
        _autoJoined = false;
        _codeController.text = invite.roomCode;
        _statusMessage = 'Room ${invite.roomCode} found! Connecting to ${invite.hostName}...';
      });

      await NativeTransportChannel.requestAllPermissions();
      final caps = await NativeTransportChannel.queryCapabilities();
      if (!mounted) return;
      setState(() => _caps = caps);

      // Fast path: QR includes direct Wi-Fi Direct group credentials (Android 10+).
      if (invite.hasDirectWifi && caps.sdkInt >= 29) {
        if (!caps.wifiEnabled) {
          _pendingDiscoveryOnResume = true;
          setState(() {
            _statusMessage = 'Turn on Wi-Fi to auto-connect to ${invite.hostName} (${invite.roomCode}).';
          });
          await NativeTransportChannel.openWifiPanel();
          return;
        }
        _autoJoined = true;
        _joiningPeer = true;
        final player = Player(
          id: 'p-${MessageSigner.randomToken(byteLength: 4)}',
          name: widget.playerName,
          avatar: widget.playerAvatar,
        );
        if (!mounted) return;
        await Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => LobbyScreen(
              config: const GameConfig(),
              invite: invite,
              localPlayer: player,
              isHost: false,
              directConnect: true,
            ),
          ),
        );
        if (mounted) {
          setState(() {
            _autoJoined = false;
            _joiningPeer = false;
          });
        }
        return;
      }

      // Fallback path: scan & auto-join the matching Imposter host over Wi-Fi Direct or Bluetooth.
      if (mounted) {
        setState(() => _showManualOptions = true);
      }
      final preferred = invite.transport == 'bluetooth'
          ? TransportKind.bluetooth
          : TransportKind.wifiDirect;
      await _startDiscovery(preferred: preferred);
    } finally {
      _handlingInvite = false;
    }
  }

  Future<void> _refreshCaps() async {
    final caps = await NativeTransportChannel.queryCapabilities();
    if (mounted) setState(() => _caps = caps);
  }

  bool _matchesInvite(PeerInfo peer, RoomInvite invite) {
    final code = invite.roomCode.toUpperCase();
    if (peer.roomCode.isNotEmpty && peer.roomCode.toUpperCase() == code) return true;
    final peerNameLower = peer.name.toLowerCase();
    if (peer.isImposterHost) {
      if (peerNameLower.contains(code.toLowerCase())) return true;
      if (invite.hostName.isNotEmpty && peerNameLower.contains(invite.hostName.toLowerCase())) {
        return true;
      }
    }
    if (peer.transport == TransportKind.bluetooth) {
      if (invite.btName.isNotEmpty && peerNameLower == invite.btName.toLowerCase()) {
        return true;
      }
      if (invite.hostName.isNotEmpty && peerNameLower.contains(invite.hostName.toLowerCase())) {
        return true;
      }
    }
    return false;
  }

  Future<void> _startDiscovery({TransportKind preferred = TransportKind.wifiDirect}) async {
    if (!mounted) return;
    setState(() {
      _isDiscovering = true;
      _statusMessage = 'Requesting nearby permissions & checking radios...';
    });

    await NativeTransportChannel.requestAllPermissions();
    final caps = await NativeTransportChannel.queryCapabilities();
    if (!mounted) return;
    setState(() => _caps = caps);

    if (preferred == TransportKind.wifiDirect && !caps.wifiEnabled && caps.wifiDirectAvailable) {
      _pendingDiscoveryOnResume = _invite != null;
      setState(() => _statusMessage = 'Turn on Wi-Fi to find nearby hosts...');
      await NativeTransportChannel.openWifiPanel();
      if (mounted) setState(() => _isDiscovering = false);
      return;
    } else if (preferred == TransportKind.bluetooth && !caps.bluetoothEnabled && caps.bluetoothAvailable) {
      _pendingDiscoveryOnResume = _invite != null;
      setState(() => _statusMessage = 'Turn on Bluetooth to find nearby hosts...');
      await NativeTransportChannel.ensureBluetoothEnabled(discoverable: false);
      if (mounted) setState(() => _isDiscovering = false);
      return;
    }

    if (caps.sdkInt > 0 && caps.sdkInt <= 32 && !caps.locationEnabled) {
      setState(() => _statusMessage = 'Turn on Location for nearby device scanning...');
      await NativeTransportChannel.openLocationSettings();
      if (!mounted) return;
    }

    await _peersSub?.cancel();
    _peersSub = null;
    await _transport?.stop();
    await _transport?.dispose();
    _transport = null;
    if (!mounted) return;

    final transport = NativeTransportChannel(preferredKind: preferred);
    _transport = transport;
    _peersSub = transport.discoveredPeers.listen((peers) {
      if (!mounted) return;
      setState(() => _peers = peers);

      // Auto-connect immediately once the scanned QR host is spotted!
      final invite = _invite;
      if (invite != null && !_autoJoined) {
        final match = peers.where((p) => _matchesInvite(p, invite)).firstOrNull;
        if (match != null) {
          _autoJoined = true;
          _joinPeer(match);
        }
      }
    });

    try {
      await NativeTransportChannel.requestPermissions(preferred);
      final chosen = await transport.startDiscoveryWithFallback();
      if (!mounted) return;
      setState(() {
        _activeTransport = chosen;
        _isDiscovering = false;
        _statusMessage = _invite != null
            ? 'Looking for ${_invite!.hostName} (${_invite!.roomCode}) via ${chosen == TransportKind.wifiDirect ? 'Wi-Fi Direct' : 'Bluetooth'}...'
            : (chosen == TransportKind.wifiDirect
                ? 'Scanning via Wi-Fi Direct... (host must open Lobby)'
                : 'Scanning via Bluetooth... (host must open Lobby)');
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isDiscovering = false;
        _statusMessage = e.toString().replaceFirst('StateError: ', '');
      });
    }
  }

  void _joinPeer(PeerInfo peer) {
    if (_joiningPeer) return;
    _joiningPeer = true;
    unawaited(_peersSub?.cancel());
    _peersSub = null;

    final invite = _invite ??
        RoomInvite(
          roomCode: _codeController.text.trim().toUpperCase().isEmpty
              ? (peer.roomCode.isNotEmpty ? peer.roomCode : 'LOCAL1')
              : _codeController.text.trim().toUpperCase(),
          hostName: peer.name,
          transport: peer.transport == TransportKind.bluetooth ? 'bluetooth' : 'wifi_direct',
        );

    final player = Player(
      id: 'p-${MessageSigner.randomToken(byteLength: 4)}',
      name: widget.playerName,
      avatar: widget.playerAvatar,
    );

    final transportForLobby = _transport;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => LobbyScreen(
          config: const GameConfig(),
          invite: invite,
          localPlayer: player,
          isHost: false,
          hostPeerId: peer.id,
          existingTransport: transportForLobby,
        ),
      ),
    ).then((_) {
      unawaited(transportForLobby?.stop());
      unawaited(transportForLobby?.dispose());
      if (identical(_transport, transportForLobby)) {
        _transport = null;
      }
      if (mounted) {
        setState(() {
          _autoJoined = false;
          _joiningPeer = false;
        });
      }
    });
  }

  Widget _buildScannerBox() {
    if (_checkingCameraPermission) {
      return const Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            CircularProgressIndicator(color: CartoonTheme.purple),
            SizedBox(height: 12),
            Text('Starting camera...', style: TextStyle(fontWeight: FontWeight.w800)),
          ],
        ),
      );
    }

    if (!_cameraPermissionGranted) {
      return Container(
        color: CartoonTheme.ink,
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.no_photography_rounded, color: CartoonTheme.yellow, size: 42),
            const SizedBox(height: 10),
            const Text(
              'Camera permission needed to scan QR codes.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                FilledButton.icon(
                  onPressed: () => unawaited(_initCamera(promptIfNeeded: true)),
                  icon: const Icon(Icons.camera_alt_rounded, size: 18),
                  label: const Text('ALLOW CAMERA'),
                ),
                OutlinedButton(
                  style: OutlinedButton.styleFrom(foregroundColor: Colors.white),
                  onPressed: () => unawaited(NativeTransportChannel.openAppSettings()),
                  child: const Text('OPEN SETTINGS'),
                ),
              ],
            ),
          ],
        ),
      );
    }

    if (_cameraErrorText != null) {
      return _buildCameraErrorFallback(_cameraErrorText!);
    }

    return Stack(
      fit: StackFit.expand,
      children: [
        MobileScanner(
          controller: _scannerController,
          onDetect: (capture) {
            if (!_isScanningQr || _handlingInvite || !mounted) return;
            final raw = capture.barcodes.firstOrNull?.rawValue;
            if (raw == null) return;
            try {
              final invite = RoomInvite.decode(raw);
              AppSettings.instance.playScan();
              unawaited(_handleInvite(invite));
            } catch (_) {
              AppSettings.instance.playError();
              if (!mounted) return;
              setState(
                () => _statusMessage =
                    'Not an Imposter Party QR code. Ask the host to show the Lobby QR.',
              );
            }
          },
          errorBuilder: (context, error, child) {
            final detail = error.errorDetails?.message;
            final msg = detail?.isNotEmpty == true
                ? '${error.errorCode.name}: $detail'
                : error.errorCode.name;
            return _buildCameraErrorFallback(msg);
          },
        ),
        Positioned(
          top: 10,
          right: 10,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _scannerIconButton(
                icon: _torchOn ? Icons.flash_on_rounded : Icons.flash_off_rounded,
                tooltip: 'Toggle flash',
                onTap: () async {
                  AppSettings.instance.playToggle();
                  try {
                    await _scannerController.toggleTorch();
                    if (mounted) setState(() => _torchOn = !_torchOn);
                  } catch (_) {
                    if (mounted) {
                      setState(() {
                        _torchOn = false;
                        _statusMessage = 'Flash is unavailable on this camera.';
                      });
                    }
                  }
                },
              ),
              const SizedBox(width: 8),
              _scannerIconButton(
                icon: Icons.cameraswitch_rounded,
                tooltip: 'Switch camera',
                onTap: () async {
                  AppSettings.instance.playTap();
                  try {
                    await _scannerController.switchCamera();
                    if (mounted && _torchOn) setState(() => _torchOn = false);
                  } catch (_) {
                    if (mounted) {
                      setState(() => _statusMessage = 'Could not switch camera.');
                    }
                  }
                },
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _scannerIconButton({
    required IconData icon,
    required String tooltip,
    required VoidCallback onTap,
  }) =>
      Material(
        color: CartoonTheme.ink.withValues(alpha: 0.65),
        shape: const CircleBorder(),
        child: IconButton(
          icon: Icon(icon, color: Colors.white, size: 20),
          tooltip: tooltip,
          onPressed: onTap,
        ),
      );

  Widget _buildCameraErrorFallback(String message) => Container(
        color: CartoonTheme.ink,
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.error_outline_rounded, color: CartoonTheme.yellow, size: 40),
            const SizedBox(height: 8),
            const Text(
              'Camera could not start',
              style: TextStyle(color: Colors.white, fontWeight: FontWeight.w900, fontSize: 16),
            ),
            const SizedBox(height: 6),
            Text(
              message,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white70, fontSize: 12),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                FilledButton.icon(
                  onPressed: () => unawaited(_initCamera(promptIfNeeded: true)),
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: const Text('RETRY'),
                ),
                OutlinedButton(
                  style: OutlinedButton.styleFrom(foregroundColor: Colors.white),
                  onPressed: () => unawaited(NativeTransportChannel.openAppSettings()),
                  child: const Text('SETTINGS'),
                ),
              ],
            ),
          ],
        ),
      );

  @override
  Widget build(BuildContext context) {
    final gamePeers = _peers
        .where((p) => p.transport == TransportKind.bluetooth || p.isImposterHost)
        .toList();
    final otherPeers = _peers
        .where((p) => p.transport == TransportKind.wifiDirect && !p.isImposterHost)
        .toList();
    final visiblePeers = _showOtherDevices ? _peers : gamePeers;

    return Scaffold(
      appBar: AppBar(title: const Text('Join a Game')),
      body: SafeArea(
        top: false,
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            if (_isScanningQr) ...[
              const Text(
                'Scan the host’s Lobby QR code to auto-connect & join!',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 12),
              SizedBox(
                height: 320,
                child: CartoonCard(
                  padding: EdgeInsets.zero,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(19),
                    child: _buildScannerBox(),
                  ),
                ),
              ),
              const SizedBox(height: 14),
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
                            'Host: ${_invite!.hostName} • ${_invite!.hasDirectWifi ? 'Instant Wi-Fi' : (_activeTransport == TransportKind.bluetooth ? 'Bluetooth' : 'Wi-Fi Direct')}',
                            style: const TextStyle(fontWeight: FontWeight.w700),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: 'Scan a different QR code',
                      icon: const Icon(Icons.refresh_rounded),
                      onPressed: () {
                        AppSettings.instance.playTap();
                        unawaited(_peersSub?.cancel());
                        _peersSub = null;
                        final oldTransport = _transport;
                        _transport = null;
                        unawaited(oldTransport?.stop());
                        unawaited(oldTransport?.dispose());
                        setState(() {
                          _isScanningQr = true;
                          _invite = null;
                          _autoJoined = false;
                          _joiningPeer = false;
                          _pendingDiscoveryOnResume = false;
                          _isDiscovering = false;
                          _statusMessage = null;
                          _peers = const [];
                          _torchOn = false;
                        });
                        unawaited(_initCamera(promptIfNeeded: true));
                      },
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
            ],
            if (_statusMessage != null) ...[
              CartoonCard(
                color: CartoonTheme.yellowSoft,
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      _statusMessage!,
                      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w800),
                    ),
                    if (!_caps.wifiEnabled && _invite?.hasDirectWifi == true) ...[
                      const SizedBox(height: 10),
                      GameButton(
                        label: 'TURN ON WI-FI & JOIN',
                        icon: Icons.wifi_rounded,
                        color: CartoonTheme.ink,
                        height: 48,
                        onTap: () async {
                          _pendingDiscoveryOnResume = true;
                          await NativeTransportChannel.openWifiPanel();
                        },
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 12),
            ],
            TextButton.icon(
              onPressed: () {
                AppSettings.instance.playToggle();
                setState(() => _showManualOptions = !_showManualOptions);
              },
              icon: Icon(
                _showManualOptions ? Icons.expand_less_rounded : Icons.tune_rounded,
                color: CartoonTheme.mutedInk,
              ),
              label: Text(
                _showManualOptions ? 'Hide Manual / Bluetooth Options' : 'Manual / Bluetooth Fallback',
                style: const TextStyle(fontWeight: FontWeight.w800, color: CartoonTheme.mutedInk),
              ),
            ),
            if (_showManualOptions) ...[
              const SizedBox(height: 6),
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
                    const SizedBox(height: 10),
                    GameButton(
                      label: 'SCAN VIA BLUETOOTH',
                      icon: Icons.bluetooth_searching_rounded,
                      color: CartoonTheme.purpleSoft,
                      textColor: CartoonTheme.ink,
                      height: 48,
                      onTap: _isDiscovering
                          ? null
                          : () => _startDiscovery(preferred: TransportKind.bluetooth),
                    ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        _radioPillButton(
                          label: _caps.wifiEnabled ? 'WI-FI ON' : 'TAP: WI-FI',
                          color: _caps.wifiEnabled ? CartoonTheme.mintSoft : CartoonTheme.yellowSoft,
                          icon: Icons.wifi_rounded,
                          onTap: () async {
                            AppSettings.instance.playTap();
                            await NativeTransportChannel.openWifiPanel();
                            await Future<void>.delayed(const Duration(seconds: 1));
                            unawaited(_refreshCaps());
                          },
                        ),
                        _radioPillButton(
                          label: _caps.bluetoothEnabled ? 'BT ON' : 'TAP: BLUETOOTH',
                          color: _caps.bluetoothEnabled ? CartoonTheme.skySoft : CartoonTheme.yellowSoft,
                          icon: Icons.bluetooth_rounded,
                          onTap: () async {
                            AppSettings.instance.playTap();
                            await NativeTransportChannel.ensureBluetoothEnabled(discoverable: false);
                            await Future<void>.delayed(const Duration(seconds: 1));
                            unawaited(_refreshCaps());
                          },
                        ),
                        if (_caps.sdkInt > 0 && _caps.sdkInt <= 32 && !_caps.locationEnabled)
                          _radioPillButton(
                            label: 'TAP: LOCATION',
                            color: CartoonTheme.orangeSoft,
                            icon: Icons.location_on_rounded,
                            onTap: () async {
                              AppSettings.instance.playTap();
                              await NativeTransportChannel.openLocationSettings();
                              await Future<void>.delayed(const Duration(seconds: 1));
                              unawaited(_refreshCaps());
                            },
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Flexible(
                    child: Text(
                      'NEARBY GAME HOSTS',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w900, letterSpacing: 1.0, color: CartoonTheme.mutedInk),
                    ),
                  ),
                  if (otherPeers.isNotEmpty)
                    TextButton(
                      onPressed: () {
                        AppSettings.instance.playToggle();
                        setState(() => _showOtherDevices = !_showOtherDevices);
                      },
                      child: Text(
                        _showOtherDevices
                            ? 'HIDE OTHER (${otherPeers.length})'
                            : 'SHOW ALL (+${otherPeers.length})',
                        style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w900),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              if (visiblePeers.isEmpty)
                CartoonCard(
                  color: CartoonTheme.surface,
                  child: Text(
                    otherPeers.isNotEmpty
                        ? 'No Imposter Party host found yet (${otherPeers.length} unrelated Wi-Fi devices hidden). Make sure the host opened the Lobby.'
                        : 'No nearby hosts found yet. Make sure the host has opened the Lobby.',
                    textAlign: TextAlign.center,
                  ),
                )
              else
                ...visiblePeers.map(
                  (peer) => Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: CartoonCard(
                      color: peer.isImposterHost ? CartoonTheme.mintSoft : CartoonTheme.surface,
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      child: ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(
                          peer.transport == TransportKind.bluetooth
                              ? Icons.bluetooth_connected_rounded
                              : Icons.wifi_tethering_rounded,
                          color: peer.isImposterHost ? CartoonTheme.mintInk : CartoonTheme.purpleInk,
                          size: 30,
                        ),
                        title: Text(peer.name, style: const TextStyle(fontWeight: FontWeight.w900)),
                        subtitle: Text(
                          peer.isImposterHost ? 'Imposter Party Host' : peer.id,
                          style: const TextStyle(fontSize: 12),
                        ),
                        trailing: FilledButton(
                          onPressed: _joiningPeer
                              ? null
                              : () {
                                  AppSettings.instance.playTap();
                                  _joinPeer(peer);
                                },
                          child: const Text('JOIN'),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _radioPillButton({
    required String label,
    required Color color,
    required IconData icon,
    required VoidCallback onTap,
  }) =>
      Semantics(
        button: true,
        label: label,
        excludeSemantics: true,
        child: InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Center(
              widthFactor: 1.0,
              child: BadgePill(
                label: label,
                color: color,
                icon: icon,
              ),
            ),
          ),
        ),
      );
}
