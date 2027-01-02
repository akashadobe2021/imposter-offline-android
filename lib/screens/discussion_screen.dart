import 'dart:async';
import 'dart:math';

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
import 'voting_screen.dart';

class DiscussionScreen extends StatefulWidget {
  const DiscussionScreen({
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
  State<DiscussionScreen> createState() => _DiscussionScreenState();
}

class _DiscussionScreenState extends State<DiscussionScreen> {
  Timer? _localTimer;
  late int _localSeconds;
  int? _lastRemoteSeconds;
  Player? _localStartingPlayer;
  bool _navigated = false;

  @override
  void initState() {
    super.initState();
    _localSeconds = widget.config.discussionSeconds;
    if (widget.players.isNotEmpty) {
      _localStartingPlayer = widget.players[Random().nextInt(widget.players.length)];
    }
    if (widget.session != null) {
      _lastRemoteSeconds = widget.session!.remainingSeconds;
      widget.session!.addListener(_onSessionChanged);
    } else if (widget.config.timeLimitEnabled) {
      _localTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (!mounted) return;
        if (_localSeconds <= 1) {
          timer.cancel();
          AppSettings.instance.playAlert();
          _goToVoting();
        } else {
          setState(() => _localSeconds--);
          if (_localSeconds <= 10) {
            AppSettings.instance.playTick();
          }
        }
      });
    }
  }

  void _onSessionChanged() {
    if (!mounted) return;
    final session = widget.session!;
    if (session.phase == GamePhase.voting && !_navigated) {
      AppSettings.instance.playAlert();
      _goToVoting();
      return;
    }
    if (widget.config.timeLimitEnabled) {
      final secs = session.remainingSeconds;
      if (_lastRemoteSeconds != null && secs != _lastRemoteSeconds && secs > 0 && secs <= 10) {
        AppSettings.instance.playTick();
      }
      _lastRemoteSeconds = secs;
    }
    setState(() {});
  }

  void _goToVoting() {
    if (_navigated) return;
    _navigated = true;
    _localTimer?.cancel();
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(
        builder: (_) => VotingScreen(
          players: widget.session?.players ?? widget.players,
          config: widget.config,
          passAndPlayRoles: widget.passAndPlayRoles,
          session: widget.session,
          hostPeerId: widget.hostPeerId,
        ),
      ),
    );
  }

  Future<bool> _confirmLeave() async {
    final leave = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: CartoonTheme.cream,
        title: const Text('Leave Round?', style: TextStyle(fontWeight: FontWeight.w900)),
        content: const Text(
          'Discussion is still in progress. Return to the lobby?',
          style: TextStyle(fontWeight: FontWeight.w600),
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
  void dispose() {
    _localTimer?.cancel();
    widget.session?.removeListener(_onSessionChanged);
    super.dispose();
  }

  String _format(int secs) {
    final safe = secs < 0 ? 0 : secs;
    final m = (safe ~/ 60).toString().padLeft(2, '0');
    final s = (safe % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  Player? _resolveStartingPlayer() {
    final session = widget.session;
    final list = session?.players ?? widget.players;
    final syncedId = session?.startingPlayerId;
    if (syncedId != null && syncedId.isNotEmpty) {
      final match = list.where((p) => p.id == syncedId).firstOrNull;
      if (match != null) return match;
    }
    return _localStartingPlayer ?? list.firstOrNull;
  }

  @override
  Widget build(BuildContext context) {
    final seconds = widget.session?.remainingSeconds ?? _localSeconds;
    final isHost = widget.session?.isHost ?? true;
    final startingPlayer = _resolveStartingPlayer();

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
        appBar: AppBar(title: const Text('Give Clues')),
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
                    const Text('🗣️', textAlign: TextAlign.center, style: TextStyle(fontSize: 72)),
                    const SizedBox(height: 8),
                    const Text(
                      'GIVE 1-WORD CLUES!',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 28, fontWeight: FontWeight.w900),
                    ),
                    if (startingPlayer != null) ...[
                      const SizedBox(height: 10),
                      Center(
                        child: BadgePill(
                          label: 'STARTS FIRST: ${startingPlayer.avatar} ${startingPlayer.name.toUpperCase()}',
                          color: CartoonTheme.mintSoft,
                          maxLines: 2,
                        ),
                      ),
                    ],
                    const SizedBox(height: 18),
                    if (widget.config.timeLimitEnabled)
                      CartoonCard(
                        color: seconds <= 15 ? CartoonTheme.coralSoft : CartoonTheme.yellowSoft,
                        child: Column(
                          children: [
                            const Text(
                              'TIME REMAINING',
                              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w900, letterSpacing: 1.0),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              _format(seconds),
                              style: const TextStyle(fontSize: 48, fontWeight: FontWeight.w900, letterSpacing: 2),
                            ),
                          ],
                        ),
                      )
                    else
                      const CartoonCard(
                        color: CartoonTheme.purpleSoft,
                        child: Column(
                          children: [
                            Text('NO TIME LIMIT', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900)),
                            SizedBox(height: 4),
                            Text('Vote whenever your group is ready!', textAlign: TextAlign.center),
                          ],
                        ),
                      ),
                    const SizedBox(height: 18),
                    const Text(
                      'Go around the circle: each player says ONE word related to the secret word. Listen for vague clues!',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: CartoonTheme.mutedInk),
                    ),
                    const SizedBox(height: 28),
                    if (isHost)
                      GameButton(
                        label: 'VOTE NOW',
                        icon: Icons.how_to_vote_rounded,
                        color: CartoonTheme.orange,
                        textColor: CartoonTheme.ink,
                        onTap: () {
                          if (widget.session != null) {
                            unawaited(widget.session!.beginVoting());
                          } else {
                            _goToVoting();
                          }
                        },
                      )
                    else
                      const Center(
                        child: BadgePill(
                          label: 'Host controls early jump to voting',
                          color: CartoonTheme.purpleSoft,
                          maxLines: 2,
                        ),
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
