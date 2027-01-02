class DeviceIdentitySnapshot {
  const DeviceIdentitySnapshot({
    required this.installationUuid,
    required this.platform,
    required this.appVersion,
    required this.deviceModel,
    required this.androidVersion,
    required this.distributionChannel,
    this.appSetId,
    this.appSetIdScope = 'unavailable',
    this.appSetIdDigest,
    this.appSetError,
    this.deviceRecordId,
    this.previousDeviceRecordId,
    this.lastSyncedAppVersion,
    this.lastSyncEpochMs = 0,
    this.pendingSync = true,
    this.failedAttempts = 0,
    this.nextRetryEpochMs = 0,
    this.lastSyncStatus = 'pending',
    this.appSetIdResetDetected = false,
    this.firebaseInstallationId,
  });

  final String? appSetId;
  final String appSetIdScope;
  final String? appSetIdDigest;
  final String? appSetError;
  final String installationUuid;
  final String? deviceRecordId;
  final String? previousDeviceRecordId;
  final String? lastSyncedAppVersion;
  final int lastSyncEpochMs;
  final bool pendingSync;
  final int failedAttempts;
  final int nextRetryEpochMs;
  final String lastSyncStatus;
  final bool appSetIdResetDetected;
  final String platform;
  final String appVersion;
  final String deviceModel;
  final String androidVersion;
  final String distributionChannel;
  final String? firebaseInstallationId;

  factory DeviceIdentitySnapshot.fromMap(Map<dynamic, dynamic> map) {
    return DeviceIdentitySnapshot(
      appSetId: map['appSetId'] as String?,
      appSetIdScope: map['appSetIdScope'] as String? ?? 'unavailable',
      appSetIdDigest: map['appSetIdDigest'] as String?,
      appSetError: map['appSetError'] as String?,
      installationUuid: map['installationUuid'] as String? ?? '',
      deviceRecordId: map['deviceRecordId'] as String?,
      previousDeviceRecordId: map['previousDeviceRecordId'] as String?,
      lastSyncedAppVersion: map['lastSyncedAppVersion'] as String?,
      lastSyncEpochMs: (map['lastSyncEpochMs'] as num?)?.toInt() ?? 0,
      pendingSync: map['pendingSync'] != false,
      failedAttempts: (map['failedAttempts'] as num?)?.toInt() ?? 0,
      nextRetryEpochMs: (map['nextRetryEpochMs'] as num?)?.toInt() ?? 0,
      lastSyncStatus: map['lastSyncStatus'] as String? ?? 'pending',
      appSetIdResetDetected: map['appSetIdResetDetected'] == true,
      platform: map['platform'] as String? ?? 'android',
      appVersion: map['appVersion'] as String? ?? 'unknown',
      deviceModel: map['deviceModel'] as String? ?? 'Android Device',
      androidVersion: map['androidVersion'] as String? ?? 'unknown',
      distributionChannel: map['distributionChannel'] as String? ?? 'unknown',
      firebaseInstallationId: map['firebaseInstallationId'] as String?,
    );
  }

  DeviceIdentitySnapshot copyWith({
    String? deviceRecordId,
    String? lastSyncedAppVersion,
    int? lastSyncEpochMs,
    bool? pendingSync,
    int? failedAttempts,
    int? nextRetryEpochMs,
    String? lastSyncStatus,
    bool? appSetIdResetDetected,
  }) =>
      DeviceIdentitySnapshot(
        appSetId: appSetId,
        appSetIdScope: appSetIdScope,
        appSetIdDigest: appSetIdDigest,
        appSetError: appSetError,
        installationUuid: installationUuid,
        deviceRecordId: deviceRecordId ?? this.deviceRecordId,
        previousDeviceRecordId: previousDeviceRecordId,
        lastSyncedAppVersion: lastSyncedAppVersion ?? this.lastSyncedAppVersion,
        lastSyncEpochMs: lastSyncEpochMs ?? this.lastSyncEpochMs,
        pendingSync: pendingSync ?? this.pendingSync,
        failedAttempts: failedAttempts ?? this.failedAttempts,
        nextRetryEpochMs: nextRetryEpochMs ?? this.nextRetryEpochMs,
        lastSyncStatus: lastSyncStatus ?? this.lastSyncStatus,
        appSetIdResetDetected: appSetIdResetDetected ?? this.appSetIdResetDetected,
        platform: platform,
        appVersion: appVersion,
        deviceModel: deviceModel,
        androidVersion: androidVersion,
        distributionChannel: distributionChannel,
        firebaseInstallationId: firebaseInstallationId,
      );

  /// Minimal JSON payload sent to `POST /v1/devices/register` over HTTPS.
  /// Excludes any restricted hardware identifiers (IMEI, IMSI, MAC, serial).
  Map<String, dynamic> toRegistrationPayload({
    String integrityStatus = 'not_configured',
    String? integrityToken,
    String? integrityNonce,
  }) =>
      {
        if (appSetId != null && appSetId!.isNotEmpty) 'app_set_id': appSetId,
        'app_set_id_scope': appSetIdScope,
        'installation_uuid': installationUuid,
        if (firebaseInstallationId != null && firebaseInstallationId!.isNotEmpty)
          'firebase_installation_id': firebaseInstallationId,
        'platform': platform,
        'app_version': appVersion,
        'device_model': deviceModel,
        'android_version': androidVersion,
        'distribution_channel': distributionChannel,
        'integrity_status': integrityStatus,
        if (integrityToken != null && integrityToken.isNotEmpty)
          'integrity_token': integrityToken,
        if (integrityNonce != null && integrityNonce.isNotEmpty)
          'integrity_nonce': integrityNonce,
        'app_set_id_reset_detected': appSetIdResetDetected,
        if (previousDeviceRecordId != null && previousDeviceRecordId!.isNotEmpty)
          'previous_device_record_id': previousDeviceRecordId,
      };
}

class IntegritySignal {
  const IntegritySignal({
    required this.status,
    this.token,
    this.detail,
  });

  final String status;
  final String? token;
  final String? detail;
}

class RegistrationResponse {
  const RegistrationResponse({
    required this.deviceRecordId,
    required this.status,
    required this.isNewDevice,
    required this.isReinstall,
    required this.identitySource,
    required this.integrityStatus,
    this.identityResetRecorded = false,
  });

  final String deviceRecordId;
  final String status;
  final bool isNewDevice;
  final bool isReinstall;
  final String identitySource;
  final String integrityStatus;
  final bool identityResetRecorded;

  factory RegistrationResponse.fromJson(Map<String, dynamic> json) {
    final id = json['device_record_id'] as String? ?? '';
    if (id.isEmpty) {
      throw const FormatException('Backend response missing device_record_id.');
    }
    return RegistrationResponse(
      deviceRecordId: id,
      status: json['status'] as String? ?? 'ok',
      isNewDevice: json['is_new_device'] == true,
      isReinstall: json['is_reinstall'] == true,
      identitySource: json['identity_source'] as String? ?? 'app_set_id',
      integrityStatus: json['integrity_status'] as String? ?? 'unverified',
      identityResetRecorded: json['identity_reset_recorded'] == true,
    );
  }
}

enum IdentitySyncOutcome {
  synced,
  skippedRecent,
  skippedUnconfigured,
  skippedUnavailable,
  deferredBackoff,
  failedRetryQueued,
}

class IdentitySyncResult {
  const IdentitySyncResult({
    required this.outcome,
    this.deviceRecordId,
    this.statusDetail,
    this.httpStatus,
  });

  final IdentitySyncOutcome outcome;
  final String? deviceRecordId;
  final String? statusDetail;
  final int? httpStatus;
}
