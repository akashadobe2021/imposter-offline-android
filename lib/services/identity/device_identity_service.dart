import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'device_identity_models.dart';

/// Abstraction over the native Android MethodChannel so unit tests can mock
/// App Set ID, DataStore persistence, and Play Integrity without a device.
abstract interface class DeviceIdentityPlatform {
  Future<DeviceIdentitySnapshot?> getSnapshot();
  Future<void> saveSyncSuccess({
    required String deviceRecordId,
    required String? appSetIdDigest,
    required String appVersion,
    required int syncedAtMs,
    required String status,
  });
  Future<void> markSyncPending({
    required String? appSetIdDigest,
    required int failedAttempts,
    required int nextRetryEpochMs,
    required String status,
  });
  Future<IntegritySignal> requestIntegrityToken({
    required String? nonce,
    required int cloudProjectNumber,
  });
}

class MethodChannelDeviceIdentityPlatform implements DeviceIdentityPlatform {
  const MethodChannelDeviceIdentityPlatform();

  static const MethodChannel _channel = MethodChannel('imposter/device_identity');

  @override
  Future<DeviceIdentitySnapshot?> getSnapshot() async {
    try {
      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>('getSnapshot');
      if (raw == null) return null;
      return DeviceIdentitySnapshot.fromMap(raw);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  @override
  Future<void> saveSyncSuccess({
    required String deviceRecordId,
    required String? appSetIdDigest,
    required String appVersion,
    required int syncedAtMs,
    required String status,
  }) async {
    try {
      await _channel.invokeMethod('saveSyncSuccess', {
        'deviceRecordId': deviceRecordId,
        'appSetIdDigest': appSetIdDigest,
        'appVersion': appVersion,
        'syncedAtMs': syncedAtMs,
        'status': status,
      });
    } on MissingPluginException {
      // Non-Android / widget tests.
    } on PlatformException {
      // Ignore persistence failures gracefully.
    }
  }

  @override
  Future<void> markSyncPending({
    required String? appSetIdDigest,
    required int failedAttempts,
    required int nextRetryEpochMs,
    required String status,
  }) async {
    try {
      await _channel.invokeMethod('markSyncPending', {
        'appSetIdDigest': appSetIdDigest,
        'failedAttempts': failedAttempts,
        'nextRetryEpochMs': nextRetryEpochMs,
        'status': status,
      });
    } on MissingPluginException {
      // Non-Android / widget tests.
    } on PlatformException {
      // Ignore.
    }
  }

  @override
  Future<IntegritySignal> requestIntegrityToken({
    required String? nonce,
    required int cloudProjectNumber,
  }) async {
    try {
      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'requestIntegrityToken',
        {
          'nonce': nonce,
          'cloudProjectNumber': cloudProjectNumber,
        },
      );
      if (raw == null) return const IntegritySignal(status: 'unavailable');
      return IntegritySignal(
        status: raw['status'] as String? ?? 'unavailable',
        token: raw['token'] as String?,
        detail: raw['detail'] as String?,
      );
    } on MissingPluginException {
      return const IntegritySignal(status: 'unavailable');
    } on PlatformException {
      return const IntegritySignal(status: 'unavailable');
    }
  }
}

/// Accountless, privacy-friendly device registration & offline sync service.
///
/// Never blocks gameplay, never requires login, enforces HTTPS in production,
/// and never logs raw App Set IDs or installation UUIDs.
class DeviceIdentityService extends ChangeNotifier {
  DeviceIdentityService({
    DeviceIdentityPlatform? platform,
    String? baseUrl,
    String? apiKey,
    int? playIntegrityCloudProjectNumber,
    bool allowInsecureLocalhost = false,
    Duration requestTimeout = const Duration(seconds: 8),
    Duration minSyncInterval = const Duration(hours: 6),
    HttpClient Function()? httpClientFactory,
    int Function()? clockMs,
  })  : _platform = platform ?? const MethodChannelDeviceIdentityPlatform(),
        _baseUrl = (baseUrl ?? _envBaseUrl).trim().replaceAll(RegExp(r'/$'), ''),
        _apiKey = (apiKey ?? _envApiKey).trim(),
        _cloudProjectNumber =
            playIntegrityCloudProjectNumber ?? int.tryParse(_envCloudProject) ?? 0,
        _allowInsecureLocalhost = allowInsecureLocalhost,
        _requestTimeout = requestTimeout,
        _minSyncInterval = minSyncInterval,
        _httpClientFactory = httpClientFactory ?? HttpClient.new,
        _clockMs = clockMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  static const String _envBaseUrl = String.fromEnvironment('ANALYTICS_API_BASE_URL');
  static const String _envApiKey = String.fromEnvironment('ANALYTICS_API_KEY');
  static const String _envCloudProject =
      String.fromEnvironment('PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER');

  static final DeviceIdentityService instance = DeviceIdentityService();

  final DeviceIdentityPlatform _platform;
  final String _baseUrl;
  final String _apiKey;
  final int _cloudProjectNumber;
  final bool _allowInsecureLocalhost;
  final Duration _requestTimeout;
  final Duration _minSyncInterval;
  final HttpClient Function() _httpClientFactory;
  final int Function() _clockMs;

  bool _syncInFlight = false;
  DeviceIdentitySnapshot? _lastSnapshot;
  IdentitySyncResult? _lastResult;

  DeviceIdentitySnapshot? get lastSnapshot => _lastSnapshot;
  IdentitySyncResult? get lastResult => _lastResult;
  bool get isConfigured => _baseUrl.isNotEmpty && _apiKey.isNotEmpty;

  /// Human-readable privacy status for Settings (never contains raw IDs).
  String get privacyStatusLabel {
    if (!isConfigured) return 'Local-only (no server configured)';
    final outcome = _lastResult?.outcome;
    switch (outcome) {
      case IdentitySyncOutcome.synced:
      case IdentitySyncOutcome.skippedRecent:
        return 'Anonymous ID synced';
      case IdentitySyncOutcome.failedRetryQueued:
      case IdentitySyncOutcome.deferredBackoff:
        return 'Offline — queued to sync';
      default:
        return 'Anonymous ID active';
    }
  }

  /// Calculates bounded exponential backoff (30s → 1m → 2m → ... capped at 6h).
  static Duration computeBackoff(int failedAttempts, {int? retryAfterSeconds}) {
    if (retryAfterSeconds != null && retryAfterSeconds > 0) {
      return Duration(seconds: min(retryAfterSeconds, 6 * 3600));
    }
    final clamped = failedAttempts.clamp(1, 11);
    final seconds = min(30 * (1 << (clamped - 1)), 6 * 3600);
    return Duration(seconds: seconds);
  }

  bool _isAllowedEndpoint(Uri uri) {
    if (uri.scheme == 'https' && uri.host.isNotEmpty) return true;
    if (_allowInsecureLocalhost &&
        uri.scheme == 'http' &&
        (uri.host == 'localhost' || uri.host == '127.0.0.1')) {
      return true;
    }
    return false;
  }

  Future<IdentitySyncResult> sync({bool force = false}) async {
    if (_syncInFlight) {
      return _lastResult ??
          const IdentitySyncResult(outcome: IdentitySyncOutcome.deferredBackoff);
    }
    _syncInFlight = true;
    try {
      final result = await _performSync(force: force);
      _lastResult = result;
      notifyListeners();
      return result;
    } finally {
      _syncInFlight = false;
    }
  }

  Future<IdentitySyncResult> _performSync({required bool force}) async {
    final snapshot = await _platform.getSnapshot();
    if (snapshot == null || snapshot.installationUuid.isEmpty) {
      return const IdentitySyncResult(
        outcome: IdentitySyncOutcome.skippedUnavailable,
        statusDetail: 'Identity store unavailable on this platform.',
      );
    }
    _lastSnapshot = snapshot;

    if (!isConfigured) {
      return const IdentitySyncResult(
        outcome: IdentitySyncOutcome.skippedUnconfigured,
        statusDetail: 'No analytics backend configured.',
      );
    }

    final uri = Uri.tryParse('$_baseUrl/v1/devices/register');
    if (uri == null || !_isAllowedEndpoint(uri)) {
      return const IdentitySyncResult(
        outcome: IdentitySyncOutcome.skippedUnconfigured,
        statusDetail: 'Analytics endpoint must use HTTPS.',
      );
    }

    final now = _clockMs();
    final versionChanged = snapshot.lastSyncedAppVersion != snapshot.appVersion;
    final needsSync = force ||
        snapshot.pendingSync ||
        snapshot.deviceRecordId == null ||
        snapshot.appSetIdResetDetected ||
        versionChanged ||
        (now - snapshot.lastSyncEpochMs) >= _minSyncInterval.inMilliseconds;

    if (!needsSync) {
      return IdentitySyncResult(
        outcome: IdentitySyncOutcome.skippedRecent,
        deviceRecordId: snapshot.deviceRecordId,
      );
    }

    if (!force && snapshot.nextRetryEpochMs > now) {
      return IdentitySyncResult(
        outcome: IdentitySyncOutcome.deferredBackoff,
        deviceRecordId: snapshot.deviceRecordId,
        statusDetail: 'Waiting for retry window.',
      );
    }

    // Optional Play Integrity token (non-blocking; skipped on direct APKs).
    String? nonce;
    var integrity = const IntegritySignal(status: 'not_configured');
    if (_cloudProjectNumber > 0 && snapshot.distributionChannel == 'google_play') {
      nonce = await _fetchIntegrityNonce();
      integrity = await _platform.requestIntegrityToken(
        nonce: nonce,
        cloudProjectNumber: _cloudProjectNumber,
      );
    } else if (snapshot.distributionChannel != 'google_play') {
      integrity = const IntegritySignal(status: 'unavailable_direct_apk');
    }

    final body = jsonEncode(snapshot.toRegistrationPayload(
      integrityStatus: integrity.status,
      integrityToken: integrity.token,
      integrityNonce: nonce,
    ));

    HttpClient? client;
    try {
      client = _httpClientFactory();
      client.connectionTimeout = _requestTimeout;
      final req = await client.postUrl(uri).timeout(_requestTimeout);
      req.headers.set(HttpHeaders.contentTypeHeader, 'application/json; charset=utf-8');
      req.headers.set('X-API-Key', _apiKey);
      req.add(utf8.encode(body));

      final res = await req.close().timeout(_requestTimeout);
      final rawText = await res.transform(utf8.decoder).join().timeout(_requestTimeout);

      if (res.statusCode >= 200 && res.statusCode < 300) {
        final decoded = jsonDecode(rawText) as Map<String, dynamic>;
        final parsed = RegistrationResponse.fromJson(decoded);
        await _platform.saveSyncSuccess(
          deviceRecordId: parsed.deviceRecordId,
          appSetIdDigest: snapshot.appSetIdDigest,
          appVersion: snapshot.appVersion,
          syncedAtMs: now,
          status: parsed.status,
        );
        return IdentitySyncResult(
          outcome: IdentitySyncOutcome.synced,
          deviceRecordId: parsed.deviceRecordId,
          httpStatus: res.statusCode,
        );
      }

      final retryAfter = int.tryParse(res.headers.value('retry-after') ?? '');
      final nextAttempts = snapshot.failedAttempts + 1;
      final backoff = computeBackoff(nextAttempts, retryAfterSeconds: retryAfter);
      await _platform.markSyncPending(
        appSetIdDigest: snapshot.appSetIdDigest,
        failedAttempts: nextAttempts,
        nextRetryEpochMs: now + backoff.inMilliseconds,
        status: 'http_${res.statusCode}',
      );
      return IdentitySyncResult(
        outcome: IdentitySyncOutcome.failedRetryQueued,
        deviceRecordId: snapshot.deviceRecordId,
        httpStatus: res.statusCode,
        statusDetail: 'Server returned HTTP ${res.statusCode}; queued for retry.',
      );
    } catch (_) {
      final nextAttempts = snapshot.failedAttempts + 1;
      final backoff = computeBackoff(nextAttempts);
      await _platform.markSyncPending(
        appSetIdDigest: snapshot.appSetIdDigest,
        failedAttempts: nextAttempts,
        nextRetryEpochMs: now + backoff.inMilliseconds,
        status: 'offline',
      );
      return IdentitySyncResult(
        outcome: IdentitySyncOutcome.failedRetryQueued,
        deviceRecordId: snapshot.deviceRecordId,
        statusDetail: 'Offline or network timeout; queued for retry.',
      );
    } finally {
      client?.close(force: true);
    }
  }

  Future<String?> _fetchIntegrityNonce() async {
    final uri = Uri.tryParse('$_baseUrl/v1/integrity/nonce');
    if (uri == null || !_isAllowedEndpoint(uri)) return null;
    HttpClient? client;
    try {
      client = _httpClientFactory();
      client.connectionTimeout = _requestTimeout;
      final req = await client.postUrl(uri).timeout(_requestTimeout);
      req.headers.set('X-API-Key', _apiKey);
      final res = await req.close().timeout(_requestTimeout);
      if (res.statusCode != 200) return null;
      final text = await res.transform(utf8.decoder).join().timeout(_requestTimeout);
      final json = jsonDecode(text) as Map<String, dynamic>;
      return json['nonce'] as String?;
    } catch (_) {
      return null;
    } finally {
      client?.close(force: true);
    }
  }
}
