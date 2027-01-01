import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:imposter_offline/main.dart';
import 'package:imposter_offline/screens/home_screen.dart';
import 'package:imposter_offline/screens/host_screen.dart';
import 'package:imposter_offline/screens/results_screen.dart';
import 'package:imposter_offline/screens/role_screen.dart';
import 'package:imposter_offline/screens/discussion_screen.dart';
import 'package:imposter_offline/screens/voting_screen.dart';

void _setPhoneViewport(WidgetTester tester, {double width = 390, double height = 844}) {
  tester.view.physicalSize = Size(width * 2, height * 2);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

void main() {
  testWidgets('HomeScreen displays mascot icon, badge editor updates player name & avatar', (tester) async {
    _setPhoneViewport(tester);
    await tester.pumpWidget(const ImposterApp());
    await tester.pumpAndSettle();

    expect(find.byType(HomeScreen), findsOneWidget);
    expect(find.bySemanticsLabel('Imposter detective mascot icon'), findsOneWidget);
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

  testWidgets('HomeScreen fits without overflow on compact 360x640 Android screen', (tester) async {
    _setPhoneViewport(tester, width: 360, height: 640);
    await tester.pumpWidget(const ImposterApp());
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('HOST A GAME'), findsOneWidget);
    expect(find.text('JOIN VIA QR / NEARBY'), findsOneWidget);
    expect(find.text('PASS & PLAY (1 PHONE)'), findsOneWidget);
  });

  testWidgets('HostScreen renders imposter.app settings, multi-categories, custom words, and QR invite', (tester) async {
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

    // Open Custom Words dialog and add 3 words
    final customWords = find.text('Custom Words');
    await tester.ensureVisible(customWords);
    await tester.pumpAndSettle();
    await tester.tap(customWords);
    await tester.pumpAndSettle();
    expect(find.text('Add at least 3 words to mix your own category into the game.'), findsOneWidget);

    for (final word in ['Sitar', 'Rickshaw', 'Chai']) {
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

    // Add a 4th player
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

  testWidgets('Settings gear opens SettingsScreen with Sound toggle and Akash Jangra developer credit', (tester) async {
    _setPhoneViewport(tester, width: 412, height: 915);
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

    await tester.scrollUntilVisible(find.text('ABOUT THE DEVELOPER'), 300);
    await tester.pumpAndSettle();
    expect(find.text('Akash Jangra'), findsOneWidget);
    expect(find.text('VERSION 1.1.2'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
