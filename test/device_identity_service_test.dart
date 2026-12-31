import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:imposter_offline/services/identity/device_identity_models.dart';
import 'package:imposter_offline/services/identity/device_identity_service.dart';

class _FakePlatform implements DeviceIdentityPlatform {
  _FakePlatform(this.snapshot);

  DeviceIdentitySnapshot? snapshot;
  String? savedDeviceRecordId;
  String? savedStatus;
  int? markedAttempts;
  int? markedNextRetryMs;
  String? markedStatus;

  @override
  Future<DeviceIdentitySnapshot?> getSnapshot() async => snapshot;

  @override
  Future<void> saveSyncSuccess({
    required String deviceRecordId,
    required String? appSetIdDigest,
    required String appVersion,
    required int syncedAtMs,
    required String status,
  }) async {
    savedDeviceRecordId = deviceRecordId;
    savedStatus = status;
  }

  @override
  Future<void> markSyncPending({
    required String? appSetIdDigest,
    required int failedAttempts,
    required int nextRetryEpochMs,
    required String status,
  }) async {
    markedAttempts = failedAttempts;
    markedNextRetryMs = nextRetryEpochMs;
    markedStatus = status;
  }

  @override
  Future<IntegritySignal> requestIntegrityToken({
    required String? nonce,
    required int cloudProjectNumber,
  }) async =>
      const IntegritySignal(status: 'unavailable_direct_apk');
}

DeviceIdentitySnapshot _snapshot({
  bool pendingSync = true,
  String? deviceRecordId,
  int lastSyncEpochMs = 0,
  int nextRetryEpochMs = 0,
  int failedAttempts = 0,
}) =>
    DeviceIdentitySnapshot(
      appSetId: '11111111-2222-3333-4444-555555555555',
      appSetIdScope: 'app',
      appSetIdDigest: 'deadbeef',
      installationUuid: 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee',
      deviceRecordId: deviceRecordId,
      lastSyncedAppVersion: '1.0.8',
      lastSyncEpochMs: lastSyncEpochMs,
      pendingSync: pendingSync,
      failedAttempts: failedAttempts,
      nextRetryEpochMs: nextRetryEpochMs,
      platform: 'android',
      appVersion: '1.0.8',
      deviceModel: 'Pixel 9',
      androidVersion: '16 (API 36)',
      distributionChannel: 'direct_apk',
    );

void main() {
  test('skips cleanly when backend is not configured', () async {
    final platform = _FakePlatform(_snapshot());
    final service = DeviceIdentityService(
      platform: platform,
      baseUrl: '',
      apiKey: '',
    );

    final result = await service.sync();
    expect(result.outcome, IdentitySyncOutcome.skippedUnconfigured);
    expect(service.privacyStatusLabel, contains('Local-only'));
  });

  test('refuses non-HTTPS endpoints in production mode', () async {
    final platform = _FakePlatform(_snapshot());
    final service = DeviceIdentityService(
      platform: platform,
      baseUrl: 'http://example.com',
      apiKey: 'secret',
      allowInsecureLocalhost: false,
    );

    final result = await service.sync();
    expect(result.outcome, IdentitySyncOutcome.skippedUnconfigured);
    expect(result.statusDetail, contains('HTTPS'));
  });

  test('registers successfully, persists device_record_id, and handles 429 retry-after', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    var statusToReturn = 201;
    Map<String, dynamic>? lastBody;
    String? lastApiKey;

    server.listen((req) async {
      lastApiKey = req.headers.value('x-api-key');
      final text = await utf8.decoder.bind(req).join();
      lastBody = jsonDecode(text) as Map<String, dynamic>;
      req.response.statusCode = statusToReturn;
      req.response.headers.contentType = ContentType.json;
      if (statusToReturn == 429) {
        req.response.headers.set('Retry-After', '120');
        req.response.write(jsonEncode({'error': 'rate limited'}));
      } else {
        req.response.write(jsonEncode({
          'device_record_id': 'dev-record-123',
          'status': 'created',
          'is_new_device': true,
          'is_reinstall': false,
          'identity_source': 'app_set_id',
          'integrity_status': 'unavailable_direct_apk',
        }));
      }
      await req.response.close();
    });

    final platform = _FakePlatform(_snapshot());
    final service = DeviceIdentityService(
      platform: platform,
      baseUrl: 'http://127.0.0.1:${server.port}',
      apiKey: 'client-key-xyz',
      allowInsecureLocalhost: true,
      clockMs: () => 1000000,
    );

    final ok = await service.sync();
    expect(ok.outcome, IdentitySyncOutcome.synced);
    expect(ok.deviceRecordId, 'dev-record-123');
    expect(platform.savedDeviceRecordId, 'dev-record-123');
    expect(lastApiKey, 'client-key-xyz');
    expect(lastBody?['distribution_channel'], 'direct_apk');
    expect(lastBody?['integrity_status'], 'unavailable_direct_apk');
    expect(lastBody?.containsKey('imei'), isFalse);

    // Simulate HTTP 429 rate limit -> queues retry with Retry-After backoff
    statusToReturn = 429;
    final limited = await service.sync(force: true);
    expect(limited.outcome, IdentitySyncOutcome.failedRetryQueued);
    expect(limited.httpStatus, 429);
    expect(platform.markedAttempts, 1);
    expect(platform.markedStatus, 'http_429');
    expect(platform.markedNextRetryMs, 1000000 + 120 * 1000);
  });

  test('skips recent syncs and defers while inside retry backoff window', () async {
    final platform = _FakePlatform(
      _snapshot(
        pendingSync: false,
        deviceRecordId: 'dev-1',
        lastSyncEpochMs: 1000000,
      ),
    );
    final service = DeviceIdentityService(
      platform: platform,
      baseUrl: 'https://analytics.example.com',
      apiKey: 'key',
      clockMs: () => 1005000,
    );
    expect((await service.sync()).outcome, IdentitySyncOutcome.skippedRecent);

    platform.snapshot = _snapshot(
      pendingSync: true,
      nextRetryEpochMs: 2000000,
    );
    expect((await service.sync()).outcome, IdentitySyncOutcome.deferredBackoff);
  });

  test('exponential backoff grows and caps at 6 hours', () {
    expect(DeviceIdentityService.computeBackoff(1).inSeconds, 30);
    expect(DeviceIdentityService.computeBackoff(2).inSeconds, 60);
    expect(DeviceIdentityService.computeBackoff(3).inSeconds, 120);
    expect(DeviceIdentityService.computeBackoff(20).inSeconds, 6 * 3600);
    expect(DeviceIdentityService.computeBackoff(1, retryAfterSeconds: 99999).inSeconds, 6 * 3600);
  });
}
