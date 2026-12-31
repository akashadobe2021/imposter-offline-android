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
  late final Player _startingPlayer;
  bool _navigated = false;

  @override
  void initState() {
    super.initState();
    _localSeconds = widget.config.discussionSeconds;
    _startingPlayer = widget.players[Random().nextInt(widget.players.length)];
    if (widget.session != null) {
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
      _goToVoting();
      return;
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

  @override
  void dispose() {
    _localTimer?.cancel();
    widget.session?.removeListener(_onSessionChanged);
    super.dispose();
  }

  String _format(int secs) {
    final m = (secs ~/ 60).toString().padLeft(2, '0');
    final s = (secs % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final seconds = widget.session?.remainingSeconds ?? _localSeconds;
    final isHost = widget.session?.isHost ?? true;

    return Scaffold(
      appBar: AppBar(title: const Text('Give Clues')),
      body: SafeArea(
        top: false,
        child: Padding(
        padding: const EdgeInsets.all(24),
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
            const SizedBox(height: 10),
            Center(
              child: BadgePill(
                label: 'STARTS FIRST: ${_startingPlayer.avatar} ${_startingPlayer.name.toUpperCase()}',
                color: CartoonTheme.mintSoft,
              ),
            ),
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
                ),
              ),
          ],
        ),
      ),
      ),
    );
  }
}
