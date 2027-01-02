import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:imposter_offline/game/game_engine.dart';
import 'package:imposter_offline/main.dart';
import 'package:imposter_offline/models/game_config.dart';
import 'package:imposter_offline/models/player.dart';
import 'package:imposter_offline/network/room_invite.dart';
import 'package:imposter_offline/network/session_controller.dart';
import 'package:imposter_offline/network/transport.dart';
import 'package:imposter_offline/screens/discussion_screen.dart';
import 'package:imposter_offline/screens/home_screen.dart';
import 'package:imposter_offline/screens/host_screen.dart';
import 'package:imposter_offline/screens/results_screen.dart';
import 'package:imposter_offline/screens/role_screen.dart';
import 'package:imposter_offline/screens/voting_screen.dart';
import 'package:imposter_offline/services/app_settings.dart';

void _setPhoneViewport(WidgetTester tester, {double width = 390, double height = 844}) {
  tester.view.physicalSize = Size(width * 2, height * 2);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

Future<({
  SessionController host,
  SessionController guest1,
  SessionController guest2,
  List<LoopbackTransport> transports,
})> _createConnectedMultiplayerSessions({
  GameConfig config = const GameConfig(maxPlayers: 6, imposters: 1, discussionSeconds: 120),
}) async {
  final hub = LoopbackHub();
  final secret = RoomInvite.newSecret();
  final roomCode = RoomInvite.newCode();
  final hostTransport = hub.createNode('host', 'Asha', isHost: true);
  final g1Transport = hub.createNode('g1', 'Rohan');
  final g2Transport = hub.createNode('g2', 'Meera');

  final host = SessionController(
    transport: hostTransport,
    localPlayer: Player(id: 'host', name: 'Asha', avatar: '🦁', isHost: true),
    roomCode: roomCode,
    roomSecret: secret,
    isHost: true,
    config: config,
  );
  final guest1 = SessionController(
    transport: g1Transport,
    localPlayer: Player(id: 'g1', name: 'Rohan', avatar: '🐼'),
    roomCode: roomCode,
    roomSecret: secret,
    isHost: false,
    config: config,
  );
  final guest2 = SessionController(
    transport: g2Transport,
    localPlayer: Player(id: 'g2', name: 'Meera', avatar: '🦊'),
    roomCode: roomCode,
    roomSecret: secret,
    isHost: false,
    config: config,
  );

  await host.startHosting();
  await guest1.joinHost('host');
  await guest2.joinHost('host');
  return (
    host: host,
    guest1: guest1,
    guest2: guest2,
    transports: [hostTransport, g1Transport, g2Transport],
  );
}

void main() {
  setUp(() {
    AppSettings.instance.resetScores();
  });

  testWidgets('HomeScreen displays mascot icon, badge editor updates player name & avatar', (tester) async {
    _setPhoneViewport(tester);
    await tester.pumpWidget(const ImposterApp());
    await tester.pumpAndSettle();

    expect(find.byType(HomeScreen), findsOneWidget);
    expect(find.bySemanticsLabel('Imposter detective mascot icon'), findsOneWidget);
    expect(find.bySemanticsLabel('HOST A GAME'), findsOneWidget);
    expect(find.text('IMPOSTER'), findsOneWidget);

    // Open profile badge editor bottom sheet via edit icon
    await tester.tap(find.byIcon(Icons.edit_rounded));
    await tester.pumpAndSettle();
    expect(find.text('YOUR PLAYER BADGE'), findsOneWidget);
    expect(find.byIcon(Icons.casino_rounded), findsOneWidget);

    await tester.tap(find.byIcon(Icons.casino_rounded));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'Detective Raj');
    await tester.tap(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.text('🐼'),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('SAVE BADGE'));
    await tester.pumpAndSettle();

    expect(find.text('Detective Raj'), findsOneWidget);
    expect(find.text('🐼'), findsOneWidget);
  });

  testWidgets('HomeScreen fits without overflow on compact 320x568, 360x640, landscape, and 1.5x font scale', (tester) async {
    for (final spec in const [
      (w: 360.0, h: 640.0, scale: 1.0),
      (w: 320.0, h: 568.0, scale: 1.3),
      (w: 640.0, h: 360.0, scale: 1.0),
      (w: 360.0, h: 640.0, scale: 1.5),
    ]) {
      _setPhoneViewport(tester, width: spec.w, height: spec.h);
      await tester.pumpWidget(
        MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(spec.scale)),
          child: const ImposterApp(),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'Failed for $spec');
      expect(find.text('HOST A GAME'), findsOneWidget);
    }
  });

  testWidgets('HostScreen renders imposter.app settings, multi-categories, custom words validation, and QR invite', (tester) async {
    _setPhoneViewport(tester, width: 412, height: 915);
    await tester.pumpWidget(const ImposterApp());
    await tester.pumpAndSettle();

    await tester.tap(find.text('HOST A GAME'));
    await tester.pumpAndSettle();

    expect(find.byType(HostScreen), findsOneWidget);
    expect(find.text('Random imposter mode'), findsOneWidget);
    expect(find.text('Hints for imposter'), findsOneWidget);
    expect(find.text('Time limit'), findsOneWidget);
    expect(find.text('SELECT ALL'), findsOneWidget);

    // Toggle Random imposter mode
    final randomToggle = find.text('Random imposter mode');
    await tester.ensureVisible(randomToggle);
    await tester.pumpAndSettle();
    await tester.tap(randomToggle);
    await tester.pumpAndSettle();
    expect(find.text('RANDOM'), findsOneWidget);

    // Toggle Select All categories
    final selectAll = find.text('SELECT ALL');
    await tester.ensureVisible(selectAll);
    await tester.pumpAndSettle();
    await tester.tap(selectAll);
    await tester.pumpAndSettle();
    expect(find.text('RESET'), findsOneWidget);

    // Open Custom Words dialog, check min-3 warning & duplicate rejection
    final customWords = find.text('Custom Words');
    await tester.ensureVisible(customWords);
    await tester.pumpAndSettle();
    await tester.tap(customWords);
    await tester.pumpAndSettle();
    expect(find.text('Add at least 3 words to mix your own category into the game.'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'Sitar');
    await tester.tap(find.byIcon(Icons.add_rounded));
    await tester.pumpAndSettle();
    expect(find.text('Add 2 more words to include custom words.'), findsOneWidget);

    // Duplicate (case-insensitive)
    await tester.enterText(find.byType(TextField), 'sitar');
    await tester.tap(find.byIcon(Icons.add_rounded));
    await tester.pumpAndSettle();
    expect(find.text('"sitar" is already added.'), findsOneWidget);

    for (final word in ['Rickshaw', 'Chai']) {
      await tester.enterText(find.byType(TextField), word);
      await tester.tap(find.byIcon(Icons.add_rounded));
      await tester.pumpAndSettle();
    }
    await tester.tap(find.text('DONE'));
    await tester.pumpAndSettle();
    expect(find.text('Custom (3)'), findsOneWidget);

    // Scroll to Instant QR Hotspot section
    await tester.ensureVisible(find.text('INSTANT QR HOTSPOT'));
    await tester.pumpAndSettle();
    expect(find.text('INSTANT QR HOTSPOT'), findsOneWidget);
    expect(find.textContaining('ROOM  '), findsOneWidget);
    expect(find.textContaining('KEY '), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Full Pass & Play UI flow from Lobby through Role Reveal, Clue Round, Voting, Results, and back Home', (tester) async {
    _setPhoneViewport(tester, width: 412, height: 915);
    await tester.pumpWidget(const ImposterApp());
    await tester.pumpAndSettle();

    // Enter Pass & Play lobby
    await tester.tap(find.text('PASS & PLAY (1 PHONE)'));
    await tester.pumpAndSettle();

    expect(find.text('3/20 PLAYERS'), findsOneWidget);

    // Add a 4th player and remove it, then re-add Priya
    await tester.tap(find.text('ADD PLAYER'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Temp');
    await tester.tap(find.text('ADD'));
    await tester.pumpAndSettle();
    expect(find.text('4/20 PLAYERS'), findsOneWidget);
    await tester.tap(find.byTooltip('Remove Temp'));
    await tester.pumpAndSettle();
    expect(find.text('3/20 PLAYERS'), findsOneWidget);

    await tester.tap(find.text('ADD PLAYER'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Priya');
    await tester.tap(find.text('ADD'));
    await tester.pumpAndSettle();
    expect(find.text('4/20 PLAYERS'), findsOneWidget);
    expect(find.text('Priya'), findsOneWidget);

    // Start game -> RoleScreen
    await tester.tap(find.text('START GAME'));
    await tester.pumpAndSettle();
    expect(find.byType(RoleScreen), findsOneWidget);

    // Reveal and pass through all 4 players
    for (var i = 0; i < 4; i++) {
      expect(find.text('PLAYER ${i + 1} OF 4'), findsOneWidget);
      expect(find.text('TAP TO REVEAL'), findsOneWidget);
      await tester.tap(find.text('TAP TO REVEAL'));
      await tester.pumpAndSettle();

      final isImposter = find.text('IMPOSTER').evaluate().isNotEmpty;
      final isCrew = find.text('CREW').evaluate().isNotEmpty;
      expect(isImposter || isCrew, isTrue);

      if (i < 3) {
        await tester.tap(find.text('HIDE & PASS DEVICE'));
      } else {
        await tester.tap(find.text('START DISCUSSION'));
      }
      await tester.pumpAndSettle();
    }

    // DiscussionScreen
    expect(find.byType(DiscussionScreen), findsOneWidget);
    expect(find.text('GIVE 1-WORD CLUES!'), findsOneWidget);
    expect(find.textContaining('STARTS FIRST:'), findsOneWidget);
    expect(find.text('TIME REMAINING'), findsOneWidget);

    await tester.tap(find.text('VOTE NOW'));
    await tester.pumpAndSettle();

    // VotingScreen: all 4 players vote for Priya
    expect(find.byType(VotingScreen), findsOneWidget);
    for (var i = 0; i < 4; i++) {
      expect(find.text('WHO IS THE IMPOSTER?'), findsOneWidget);
      await tester.tap(find.text('Priya'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('SUBMIT SECRET VOTE'));
      await tester.pumpAndSettle();
    }

    // ResultsScreen
    expect(find.byType(ResultsScreen), findsOneWidget);
    final crewWins = find.text('CREW WINS!').evaluate().isNotEmpty;
    final imposterWins = find.text('IMPOSTERS WIN!').evaluate().isNotEmpty;
    expect(crewWins || imposterWins, isTrue);
    expect(find.text('SECRET WORD'), findsOneWidget);
    expect(find.text('VOTE BREAKDOWN'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('SCOREBOARD'), 250);
    expect(find.text('SCOREBOARD'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('PLAY NEXT ROUND'), 250);
    expect(find.text('PLAY NEXT ROUND'), findsOneWidget);

    // Return home
    await tester.scrollUntilVisible(find.text('BACK TO HOME'), 250);
    await tester.tap(find.text('BACK TO HOME'));
    await tester.pumpAndSettle();
    expect(find.byType(HomeScreen), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('RoleScreen revealed and DiscussionScreen no-time-limit render without overflow on 320x568 with 1.3x scale', (tester) async {
    _setPhoneViewport(tester, width: 320, height: 568);
    final players = [
      Player(id: 'p1', name: 'Alice', avatar: '🦁'),
      Player(id: 'p2', name: 'Bob', avatar: '🐼'),
      Player(id: 'p3', name: 'Cara', avatar: '🦊'),
    ];
    const roles = {
      'p1': RoleCard(
        isImposter: true,
        word: '',
        category: 'Everyday',
        hint: 'Kitchen',
        clue: 'Blend in! Listen carefully and say one clever related word.',
      ),
    };

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(textScaler: TextScaler.linear(1.3)),
        child: MaterialApp(
          home: RoleScreen(
            players: players,
            config: const GameConfig(timeLimitEnabled: false),
            passAndPlayRoles: roles,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('TAP TO REVEAL'));
    await tester.pumpAndSettle();
    expect(find.text('NO SECRET WORD'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(textScaler: TextScaler.linear(1.3)),
        child: MaterialApp(
          home: DiscussionScreen(
            players: players,
            config: const GameConfig(timeLimitEnabled: false),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('NO TIME LIMIT'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('DiscussionScreen syncs startingPlayerId and VotingScreen supports host forceEndVoting with pendingVoterIds', (tester) async {
    _setPhoneViewport(tester, width: 390, height: 844);
    final sessions = await _createConnectedMultiplayerSessions();
    addTearDown(() async {
      sessions.host.dispose();
      sessions.guest1.dispose();
      sessions.guest2.dispose();
      for (final t in sessions.transports) {
        await t.dispose();
      }
    });

    while (sessions.host.players.length < 3) {
      await tester.pump();
    }
    await sessions.host.startGame(seed: 7);
    await sessions.host.beginDiscussion();
    await tester.pump(const Duration(milliseconds: 50));

    final expectedId = sessions.host.startingPlayerId;
    expect(expectedId, isNotNull);
    final expectedName = sessions.host.players
        .firstWhere((p) => p.id == expectedId)
        .name
        .toUpperCase();

    await tester.pumpWidget(
      MaterialApp(
        home: DiscussionScreen(
          players: sessions.guest1.players,
          config: sessions.guest1.config,
          session: sessions.guest1,
          hostPeerId: 'host',
        ),
      ),
    );
    await tester.pump();
    expect(find.textContaining(expectedName), findsOneWidget);

    await sessions.host.beginVoting();
    await tester.pump(const Duration(milliseconds: 50));

    await tester.pumpWidget(
      MaterialApp(
        key: const ValueKey('host-voting'),
        home: VotingScreen(
          players: sessions.host.players,
          config: sessions.host.config,
          session: sessions.host,
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.text('Rohan'));
    await tester.pump();
    await tester.tap(find.text('SUBMIT SECRET VOTE'));
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('VOTE LOCKED IN!'), findsOneWidget);
    expect(find.text('END VOTING NOW'), findsOneWidget);
    expect(sessions.host.pendingVoterIds.contains('g1'), isTrue);

    await tester.tap(find.text('END VOTING NOW'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('END VOTING'));
    await tester.pumpAndSettle();

    expect(find.byType(ResultsScreen), findsOneWidget);
  });

  testWidgets('ResultsScreen handles tie, 0 imposters, and pops guest automatically on host returnToLobby', (tester) async {
    _setPhoneViewport(tester, width: 390, height: 844);
    final players = [
      Player(id: 'p1', name: 'Asha', avatar: '🦁'),
      Player(id: 'p2', name: 'Rohan', avatar: '🐼'),
    ];
    const tieOutcome = VoteOutcome(
      eliminatedId: null,
      skipped: false,
      isTie: true,
      winner: Winner.imposters,
      imposterIds: {},
      secretWord: 'Pizza',
      tally: {'p1': 1, 'p2': 1},
    );

    await tester.pumpWidget(
      MaterialApp(
        home: ResultsScreen(players: players, outcome: tieOutcome),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('The vote was tied — no one was eliminated.'), findsOneWidget);
    expect(find.text('NONE (0 IMPOSTERS)'), findsOneWidget);

    final sessions = await _createConnectedMultiplayerSessions();
    addTearDown(() async {
      sessions.host.dispose();
      sessions.guest1.dispose();
      sessions.guest2.dispose();
      for (final t in sessions.transports) {
        await t.dispose();
      }
    });
    while (sessions.host.players.length < 3) {
      await tester.pump();
    }
    await sessions.host.startGame(seed: 1);
    await sessions.host.beginVoting();
    await sessions.host.forceEndVoting();
    await tester.pump(const Duration(milliseconds: 50));

    final navKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navKey,
        home: const Scaffold(body: Text('LOBBY_ROOT')),
      ),
    );
    navKey.currentState!.push(
      MaterialPageRoute(
        builder: (_) => ResultsScreen(
          players: sessions.guest1.players,
          outcome: sessions.guest1.lastOutcome ?? tieOutcome,
          session: sessions.guest1,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Waiting for host to start the next round...'), findsOneWidget);

    await sessions.host.returnToLobby();
    await tester.pumpAndSettle();
    expect(find.text('LOBBY_ROOT'), findsOneWidget);
  });

  testWidgets('Settings gear opens SettingsScreen with Sound toggle, reset confirmation, and Akash Jangra credit', (tester) async {
    _setPhoneViewport(tester, width: 412, height: 915);
    AppSettings.instance.recordRound(
      players: [
        Player(id: 'p1', name: 'Asha', avatar: '🦁'),
        Player(id: 'p2', name: 'Rohan', avatar: '🐼'),
      ],
      outcome: const VoteOutcome(
        eliminatedId: 'p2',
        skipped: false,
        isTie: false,
        winner: Winner.crew,
        imposterIds: {'p2'},
        secretWord: 'Mango',
        tally: {'p2': 2},
      ),
    );

    await tester.pumpWidget(const ImposterApp());
    await tester.pumpAndSettle();

    await tester.tap(find.bySemanticsLabel('Settings'));
    await tester.pumpAndSettle();

    expect(find.text('Settings'), findsOneWidget);
    expect(find.text('Sound & Haptics'), findsOneWidget);
    expect(find.text('Auto-Hide Nav Bar'), findsNothing);
    expect(find.text('Anonymous Device Stats'), findsNothing);
    await tester.tap(find.text('Sound & Haptics'));
    await tester.pumpAndSettle();

    // Reset scores asks for confirmation
    await tester.scrollUntilVisible(find.text('RESET SCORES'), 200);
    await tester.tap(find.text('RESET SCORES'));
    await tester.pumpAndSettle();
    expect(find.text('Reset Scores?'), findsOneWidget);
    await tester.tap(find.text('CANCEL'));
    await tester.pumpAndSettle();
    expect(AppSettings.instance.roundsPlayed, 1);

    await tester.tap(find.text('RESET SCORES'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('RESET'));
    await tester.pumpAndSettle();
    expect(AppSettings.instance.roundsPlayed, 0);
    expect(find.text('Scoreboard cleared!'), findsOneWidget);

    await tester.scrollUntilVisible(find.text('ABOUT THE DEVELOPER'), 300);
    await tester.pumpAndSettle();
    expect(find.text('Akash Jangra'), findsOneWidget);
    expect(find.text('VERSION 1.1.3'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
