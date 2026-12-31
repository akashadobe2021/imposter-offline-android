import 'dart:async';

import 'package:flutter/material.dart';
import '../game/game_engine.dart';
import '../models/game_config.dart';
import '../models/player.dart';
import '../network/native_transport_channel.dart';
import '../network/room_invite.dart';
import '../services/app_settings.dart';
import '../theme/cartoon_theme.dart';
import '../widgets/cartoon_card.dart';
import '../widgets/game_button.dart';
import 'host_screen.dart';
import 'join_screen.dart';
import 'lobby_screen.dart';
import 'settings_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  late String _playerName;
  late String _avatar;

  @override
  void initState() {
    super.initState();
    final identity = GameEngine.randomPlayerIdentity();
    _playerName = identity.name;
    _avatar = identity.avatar;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_requestStartupPermissions());
    });
  }

  Future<void> _requestStartupPermissions() async {
    await NativeTransportChannel.requestAllPermissions();
  }

  void _editProfile() {
    AppSettings.instance.playTap();
    final controller = TextEditingController(text: _playerName);
    String pickedAvatar = _avatar;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: CartoonTheme.cream,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
        side: BorderSide(color: CartoonTheme.ink, width: 3),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) => Padding(
          padding: EdgeInsets.fromLTRB(
            24,
            20,
            24,
            MediaQuery.of(ctx).viewInsets.bottom + 24,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Flexible(
                    child: Text(
                      'YOUR PLAYER BADGE',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900),
                    ),
                  ),
                  const SizedBox(width: 6),
                  IconButton(
                    tooltip: 'Randomize name & icon',
                    onPressed: () {
                      AppSettings.instance.playTap();
                      final next = GameEngine.randomPlayerIdentity();
                      setModalState(() {
                        controller.text = next.name;
                        pickedAvatar = next.avatar;
                      });
                    },
                    icon: const Icon(Icons.casino_rounded, color: CartoonTheme.purple),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              TextField(
                controller: controller,
                maxLength: 20,
                decoration: const InputDecoration(
                  labelText: 'Display name',
                  counterText: '',
                ),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: GameEngine.avatars.take(12).map((emoji) {
                  final selected = emoji == pickedAvatar;
                  return GestureDetector(
                    onTap: () {
                      AppSettings.instance.playTick();
                      setModalState(() => pickedAvatar = emoji);
                    },
                    child: Container(
                      width: 46,
                      height: 46,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: selected ? CartoonTheme.yellow : CartoonTheme.surface,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: CartoonTheme.ink,
                          width: selected ? 3 : 2,
                        ),
                      ),
                      child: Text(emoji, style: const TextStyle(fontSize: 24)),
                    ),
                  );
                }).toList(),
              ),
              const SizedBox(height: 20),
              GameButton(
                label: 'SAVE BADGE',
                icon: Icons.check_rounded,
                color: CartoonTheme.mint,
                textColor: CartoonTheme.ink,
                onTap: () {
                  final trimmed = controller.text.trim();
                  setState(() {
                    _playerName = trimmed.isEmpty ? 'Player' : trimmed;
                    _avatar = pickedAvatar;
                  });
                  Navigator.pop(ctx);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _openQuickPassAndPlay() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => LobbyScreen(
          config: const GameConfig(maxPlayers: 20, imposters: 1),
          invite: RoomInvite(
            roomCode: RoomInvite.newCode(),
            hostName: _playerName,
            transport: 'local',
            secret: RoomInvite.newSecret(),
          ),
          localPlayer: Player(
            id: 'host-local',
            name: _playerName,
            avatar: _avatar,
            isHost: true,
          ),
          isHost: true,
          passAndPlay: true,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  GestureDetector(
                    onTap: () {
                      AppSettings.instance.playTap();
                      Navigator.push(
                        context,
                        MaterialPageRoute(builder: (_) => const SettingsScreen()),
                      );
                    },
                    child: const CartoonCard(
                      padding: EdgeInsets.all(10),
                      borderRadius: 999,
                      shadowOffset: 3,
                      color: CartoonTheme.surface,
                      child: Icon(
                        Icons.settings_rounded,
                        size: 22,
                        color: CartoonTheme.ink,
                        semanticLabel: 'Settings',
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Flexible(
                    child: GestureDetector(
                      onTap: _editProfile,
                      child: CartoonCard(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        borderRadius: 999,
                        shadowOffset: 3,
                        color: CartoonTheme.surface,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(_avatar, style: const TextStyle(fontSize: 20)),
                            const SizedBox(width: 8),
                            Flexible(
                              child: Text(
                                _playerName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w900,
                                  color: CartoonTheme.ink,
                                ),
                              ),
                            ),
                            const SizedBox(width: 4),
                            const Icon(Icons.edit_rounded, size: 15, color: CartoonTheme.mutedInk),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const Spacer(),
              Center(
                child: Container(
                  width: 124,
                  height: 124,
                  decoration: BoxDecoration(
                    color: CartoonTheme.yellow,
                    borderRadius: BorderRadius.circular(36),
                    border: Border.all(color: CartoonTheme.ink, width: 3.5),
                    boxShadow: const [
                      BoxShadow(color: CartoonTheme.ink, offset: Offset(0, 7)),
                    ],
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(32),
                    child: Image.asset(
                      'assets/icon/app_icon.png',
                      fit: BoxFit.cover,
                      semanticLabel: 'Imposter detective mascot icon',
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 22),
              const Text(
                'IMPOSTER',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 42,
                  fontWeight: FontWeight.w900,
                  letterSpacing: 2.2,
                  color: CartoonTheme.ink,
                  height: 1.0,
                ),
              ),
              const SizedBox(height: 8),
              const Center(
                child: BadgePill(
                  label: 'NO INTERNET • OFFLINE PARTY GAME',
                  color: CartoonTheme.purpleSoft,
                  icon: Icons.wifi_off_rounded,
                ),
              ),
              const SizedBox(height: 40),
              GameButton(
                label: 'HOST A GAME',
                icon: Icons.rocket_launch_rounded,
                color: CartoonTheme.purple,
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => HostScreen(
                      hostName: _playerName,
                      hostAvatar: _avatar,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              GameButton(
                label: 'JOIN VIA QR / NEARBY',
                icon: Icons.qr_code_scanner_rounded,
                color: CartoonTheme.orange,
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => JoinScreen(
                      playerName: _playerName,
                      playerAvatar: _avatar,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              GameButton(
                label: 'PASS & PLAY (1 PHONE)',
                icon: Icons.phone_android_rounded,
                color: CartoonTheme.mint,
                textColor: CartoonTheme.ink,
                onTap: _openQuickPassAndPlay,
              ),
              const Spacer(),
              const Text(
                '3–20 PLAYERS  •  WI-FI DIRECT & BLUETOOTH',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w900,
                  letterSpacing: 0.8,
                  color: CartoonTheme.mutedInk,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
