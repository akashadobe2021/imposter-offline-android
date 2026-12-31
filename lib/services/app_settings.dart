import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../game/game_engine.dart';
import '../models/player.dart';

/// Holds app-wide preferences (sound/haptics toggle) and cross-round scoreboard
/// stats for the active play session.
class AppSettings extends ChangeNotifier {
  AppSettings._();
  static final AppSettings instance = AppSettings._();

  static const MethodChannel _hapticsChannel = MethodChannel('imposter/haptics');

  bool _soundAndHaptics = true;
  int _roundsPlayed = 0;
  final Map<String, int> _scoresByPlayer = {};
  final Map<String, String> _avatarsByPlayer = {};

  bool get soundAndHaptics => _soundAndHaptics;
  int get roundsPlayed => _roundsPlayed;
  Map<String, int> get scoresByPlayer => Map.unmodifiable(_scoresByPlayer);
  Map<String, String> get avatarsByPlayer => Map.unmodifiable(_avatarsByPlayer);

  set soundAndHaptics(bool value) {
    if (_soundAndHaptics == value) return;
    _soundAndHaptics = value;
    notifyListeners();
    if (value) playToggle();
  }

  Future<void> _vibrate(String type, Future<void> Function() fallback) async {
    if (!_soundAndHaptics) return;
    try {
      final handled = await _hapticsChannel.invokeMethod<bool>('vibrate', {'type': type});
      if (handled == true) return;
    } on MissingPluginException {
      // Fallback to Flutter HapticFeedback (non-Android / tests).
    } on PlatformException {
      // Fallback below.
    }
    await fallback();
  }

  /// Subtle detent for slider steps, candidate picks, and emoji picks.
  void playTick() {
    if (!_soundAndHaptics) return;
    unawaited(_vibrate('tick', HapticFeedback.selectionClick));
  }

  /// Crisp click for switches, radio/chip toggles, and dropdowns.
  void playToggle() {
    if (!_soundAndHaptics) return;
    unawaited(_vibrate('click', HapticFeedback.lightImpact));
    unawaited(SystemSound.play(SystemSoundType.click));
  }

  /// Standard tactile click for buttons and navigation actions.
  void playTap() {
    if (!_soundAndHaptics) return;
    unawaited(_vibrate('click', HapticFeedback.lightImpact));
    unawaited(SystemSound.play(SystemSoundType.click));
  }

  /// Stronger tap for role reveals and key state transitions.
  void playReveal() {
    if (!_soundAndHaptics) return;
    unawaited(_vibrate('heavy', HapticFeedback.mediumImpact));
    unawaited(SystemSound.play(SystemSoundType.click));
  }

  /// Celebratory heavy pulse for game start, hotspot ready, and round results.
  void playSuccess() {
    if (!_soundAndHaptics) return;
    unawaited(_vibrate('heavy', HapticFeedback.heavyImpact));
    unawaited(SystemSound.play(SystemSoundType.click));
  }

  /// Crisp double-pulse when a QR code scans successfully.
  void playScan() {
    if (!_soundAndHaptics) return;
    unawaited(_vibrate('scan', HapticFeedback.mediumImpact));
    unawaited(SystemSound.play(SystemSoundType.click));
  }

  /// Friendly double-tap when a new player joins the lobby.
  void playJoin() {
    if (!_soundAndHaptics) return;
    unawaited(_vibrate('join', HapticFeedback.mediumImpact));
    unawaited(SystemSound.play(SystemSoundType.click));
  }

  /// Warning pattern for invalid QR codes, errors, or disconnects.
  void playError() {
    if (!_soundAndHaptics) return;
    unawaited(_vibrate('error', HapticFeedback.vibrate));
    unawaited(SystemSound.play(SystemSoundType.alert));
  }

  void playAlert() {
    if (!_soundAndHaptics) return;
    unawaited(_vibrate('error', HapticFeedback.vibrate));
    unawaited(SystemSound.play(SystemSoundType.alert));
  }

  /// Awards points after each round:
  ///   - Crew win: +1 point to every non-imposter
  ///   - Imposter win (wrong vote, tie, or skip): +2 points to every imposter
  void recordRound({
    required List<Player> players,
    required VoteOutcome outcome,
  }) {
    _roundsPlayed++;
    for (final player in players) {
      _avatarsByPlayer[player.name] = player.avatar;
      _scoresByPlayer.putIfAbsent(player.name, () => 0);
      final isImposter = outcome.imposterIds.contains(player.id);
      if (outcome.winner == Winner.crew && !isImposter) {
        _scoresByPlayer[player.name] = (_scoresByPlayer[player.name] ?? 0) + 1;
      } else if (outcome.winner == Winner.imposters && isImposter) {
        _scoresByPlayer[player.name] = (_scoresByPlayer[player.name] ?? 0) + 2;
      }
    }
    notifyListeners();
  }

  List<MapEntry<String, int>> sortedScoreboard() {
    final entries = _scoresByPlayer.entries.toList()
      ..sort((a, b) {
        final diff = b.value.compareTo(a.value);
        return diff != 0 ? diff : a.key.compareTo(b.key);
      });
    return entries;
  }

  void resetScores() {
    _roundsPlayed = 0;
    _scoresByPlayer.clear();
    _avatarsByPlayer.clear();
    notifyListeners();
  }
}
