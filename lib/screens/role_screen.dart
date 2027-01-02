import 'dart:async';

import 'package:flutter/material.dart';
import '../game/game_engine.dart';
import '../models/game_config.dart';
import '../models/player.dart';
import '../network/protocol.dart';
import '../network/session_controller.dart';
import '../services/app_settings.dart';
import '../theme/cartoon_theme.dart';
import '../widgets/cartoon_card.dart';
import '../widgets/game_button.dart';
import 'discussion_screen.dart';

class RoleScreen extends StatefulWidget {
  const RoleScreen({
    super.key,
    required this.players,
    required this.config,
    this.passAndPlayRoles,
    this.session,
    this.hostPeerId,
  });

  final List<Player> players;
  final GameConfig config;
  final Map<String, RoleCard>? passAndPlayRoles;
  final SessionController? session;
  final String? hostPeerId;

  @override
  State<RoleScreen> createState() => _RoleScreenState();
}

class _RoleScreenState extends State<RoleScreen> {
  int _index = 0;
  bool _revealed = false;
  bool _navigated = false;

  @override
  void initState() {
    super.initState();
    widget.session?.addListener(_onSessionChanged);
  }

  @override
  void dispose() {
    widget.session?.removeListener(_onSessionChanged);
    super.dispose();
  }

  void _onSessionChanged() {
    if (!mounted) return;
    final session = widget.session;
    if (session == null) return;
    if (session.phase == GamePhase.discussion && !_navigated) {
      _navigated = true;
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(
          builder: (_) => DiscussionScreen(
            players: session.players,
            config: session.config,
            session: session,
            hostPeerId: widget.hostPeerId,
          ),
        ),
      );
      return;
    }
    setState(() {});
  }

  Future<bool> _confirmLeave() async {
    final leave = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: CartoonTheme.cream,
        title: const Text('Leave Round?', style: TextStyle(fontWeight: FontWeight.w900)),
        content: Text(
          widget.session != null
              ? 'This round is still in progress. Return to the lobby?'
              : 'Exit this round and return to the lobby?',
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('STAY'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: CartoonTheme.coralButton),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('LEAVE'),
          ),
        ],
      ),
    );
    return leave == true;
  }

  @override
  Widget build(BuildContext context) {
    final isMultiplayer = widget.session != null;
    final safeIndex = widget.players.isEmpty
        ? 0
        : _index.clamp(0, widget.players.length - 1);
    final player = isMultiplayer
        ? widget.session!.localPlayer
        : (widget.players.isEmpty
            ? Player(id: 'local', name: 'Player', avatar: '😎')
            : widget.players[safeIndex]);
    final role = isMultiplayer
        ? widget.session!.myRole
        : widget.passAndPlayRoles?[player.id];

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        final navigator = Navigator.of(context);
        final leave = await _confirmLeave();
        if (leave && mounted) {
          navigator.pop();
        }
      },
      child: Scaffold(
        appBar: AppBar(title: const Text('Private Role Reveal')),
        body: SafeArea(
          top: false,
          child: LayoutBuilder(
            builder: (context, constraints) => SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  minHeight: (constraints.maxHeight - 48).clamp(0.0, double.infinity),
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      '${player.avatar}  ${player.name}',
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w900),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      isMultiplayer
                          ? 'PRIVATE TO YOUR DEVICE ONLY'
                          : 'PLAYER ${safeIndex + 1} OF ${widget.players.length}',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 1.0,
                        color: CartoonTheme.mutedInk,
                      ),
                    ),
                    const SizedBox(height: 24),
                    Semantics(
                      button: role != null,
                      label: role == null
                          ? 'Waiting for secret role'
                          : (_revealed
                              ? 'Hide your secret role'
                              : 'Tap to reveal your secret role'),
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          borderRadius: BorderRadius.circular(28),
                          onTap: role == null
                              ? null
                              : () {
                                  AppSettings.instance.playReveal();
                                  setState(() => _revealed = !_revealed);
                                },
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 180),
                            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
                            decoration: BoxDecoration(
                              color: !_revealed
                                  ? CartoonTheme.yellowSoft
                                  : (role?.isImposter == true
                                      ? CartoonTheme.coralSoft
                                      : CartoonTheme.purpleSoft),
                              borderRadius: BorderRadius.circular(28),
                              border: Border.all(color: CartoonTheme.ink, width: 3.2),
                              boxShadow: const [
                                BoxShadow(color: CartoonTheme.ink, offset: Offset(0, 6)),
                              ],
                            ),
                            child: Column(
                              children: [
                                Text(
                                  role == null
                                      ? '📡'
                                      : (_revealed
                                          ? (role.isImposter ? '🕵️' : '🎉')
                                          : '🎁'),
                                  style: const TextStyle(fontSize: 58),
                                ),
                                const SizedBox(height: 12),
                                Text(
                                  role == null
                                      ? 'RECEIVING SECRET ROLE...'
                                      : (_revealed
                                          ? (role.isImposter ? 'IMPOSTER' : 'CREW')
                                          : 'TAP TO REVEAL'),
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w900),
                                ),
                                if (_revealed && role != null) ...[
                                  const SizedBox(height: 16),
                                  CartoonCard(
                                    color: CartoonTheme.surface,
                                    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
                                    child: Column(
                                      children: [
                                        Text(
                                          role.isImposter ? 'NO SECRET WORD' : role.word.toUpperCase(),
                                          textAlign: TextAlign.center,
                                          style: TextStyle(
                                            fontSize: 26,
                                            fontWeight: FontWeight.w900,
                                            color: role.isImposter
                                                ? CartoonTheme.coralInk
                                                : CartoonTheme.purpleInk,
                                          ),
                                        ),
                                        if (role.isImposter && role.hint.isNotEmpty) ...[
                                          const SizedBox(height: 10),
                                          BadgePill(
                                            label: 'HINT: ${role.hint.toUpperCase()}',
                                            color: CartoonTheme.yellowSoft,
                                            icon: Icons.lightbulb_rounded,
                                            maxLines: 2,
                                          ),
                                        ],
                                        const SizedBox(height: 6),
                                        Text(
                                          role.clue,
                                          textAlign: TextAlign.center,
                                          style: const TextStyle(fontWeight: FontWeight.w700),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(height: 10),
                                  const Text(
                                    'Tap card again to hide before putting phone down.',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(fontSize: 11, color: CartoonTheme.mutedInk),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 28),
                    if (isMultiplayer)
                      (widget.session!.isHost
                          ? GameButton(
                              label: 'START DISCUSSION',
                              icon: Icons.forum_rounded,
                              color: CartoonTheme.mint,
                              textColor: CartoonTheme.ink,
                              onTap: () => unawaited(widget.session!.beginDiscussion()),
                            )
                          : const Center(
                              child: BadgePill(
                                label: 'Waiting for host to start discussion...',
                                color: CartoonTheme.yellowSoft,
                                maxLines: 2,
                              ),
                            ))
                    else
                      GameButton(
                        label: safeIndex < widget.players.length - 1
                            ? 'HIDE & PASS DEVICE'
                            : 'START DISCUSSION',
                        icon: safeIndex < widget.players.length - 1
                            ? Icons.swap_horiz_rounded
                            : Icons.forum_rounded,
                        color: CartoonTheme.purple,
                        onTap: widget.players.isEmpty
                            ? null
                            : () {
                                if (safeIndex < widget.players.length - 1) {
                                  setState(() {
                                    _index = safeIndex + 1;
                                    _revealed = false;
                                  });
                                } else {
                                  Navigator.pushReplacement(
                                    context,
                                    MaterialPageRoute(
                                      builder: (_) => DiscussionScreen(
                                        players: widget.players,
                                        config: widget.config,
                                        passAndPlayRoles: widget.passAndPlayRoles,
                                      ),
                                    ),
                                  );
                                }
                              },
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
