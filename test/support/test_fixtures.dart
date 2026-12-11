import 'package:aspal/core/contracts/contracts.dart';

/// Fixture standar P0 untuk pengembangan paralel 4 modul.
class TestFixtures {
  TestFixtures._();

  static const String userAId = 'usr-001-hasyfi';
  static const String userBId = 'usr-002-daffa';

  static const String reportDraftUuid = '11111111-1111-4111-8111-111111111111';
  static const String reportPendingUuid =
      '22222222-2222-4222-8222-222222222222';
  static const String reportSentUuid = '33333333-3333-4333-8333-333333333333';
  static const String reportFailedUuid = '44444444-4444-4444-8444-444444444444';
  static const String followupUuid = '55555555-5555-4555-8555-555555555555';

  static final DateTime baseTime = DateTime.utc(2026, 12, 11, 10, 0, 0);

  static SessionSnapshot sessionUserA({int generation = 1}) => SessionSnapshot(
    userId: userAId,
    accessTokenExpiresAt: baseTime.add(const Duration(minutes: 15)),
    offlineSessionExpiresAt: baseTime.add(const Duration(days: 30)),
    sessionGeneration: generation,
  );

  static SessionSnapshot sessionUserB({int generation = 1}) => SessionSnapshot(
    userId: userBId,
    accessTokenExpiresAt: baseTime.add(const Duration(minutes: 15)),
    offlineSessionExpiresAt: baseTime.add(const Duration(days: 30)),
    sessionGeneration: generation,
  );

  static QueueItem validReportQueueItem({String userId = userAId}) => QueueItem(
    kind: SyncKind.report,
    clientUuid: reportPendingUuid,
    userId: userId,
    syncStatus: SyncStatus.menungguSinyal,
    payload: const {
      'category': 'Lubang',
      'severity': 'Parah',
      'description': 'Lubang dalam di lajur kiri',
      'latitude': -0.9471,
      'longitude': 100.3543,
      'gps_source': 'camera',
    },
    photoPath: '/tmp/report_pending.photo',
    createdAt: baseTime,
  );

  static QueueItem validFollowupQueueItem({String userId = userBId}) =>
      QueueItem(
        kind: SyncKind.followup,
        clientUuid: followupUuid,
        userId: userId,
        syncStatus: SyncStatus.menungguSinyal,
        payload: const {
          'server_report_id': 'srv-rpt-001',
          'road_condition': 'SEDANG_DIPERBAIKI',
          'note': 'Alat berat sudah di lokasi',
        },
        createdAt: baseTime.add(const Duration(minutes: 5)),
      );

  static SyncReceipt reportReceipt({String uuid = reportPendingUuid}) =>
      SyncReceipt(
        clientUuid: uuid,
        serverId: 'srv-rpt-001',
        syncedAt: baseTime.add(const Duration(minutes: 1)),
        photoRemoteUrl: 'https://api.example.test/media/srv-rpt-001.jpg',
        thumbnailUrl: 'https://api.example.test/media/srv-rpt-001-thumb.jpg',
        roadCondition: 'MASIH_RUSAK',
      );

  static const ApiFailure unauthorized401 = ApiFailure(
    code: 'AUTH_EXPIRED',
    message: 'Sesi berakhir',
    kind: ApiFailureKind.sessionExpired,
    httpStatus: 401,
  );

  static const ApiFailure forbidden403 = ApiFailure(
    code: 'FORBIDDEN',
    message: 'Akses ditolak',
    kind: ApiFailureKind.permanent,
    httpStatus: 403,
  );

  static const ApiFailure conflict409 = ApiFailure(
    code: 'DUPLICATE_CONFLICT',
    message: 'Konflik payload UUID',
    kind: ApiFailureKind.permanent,
    httpStatus: 409,
  );

  static const ApiFailure validation422 = ApiFailure(
    code: 'VALIDATION_ERROR',
    message: 'Data tidak valid',
    kind: ApiFailureKind.permanent,
    httpStatus: 422,
  );

  static const ApiFailure rateLimit429 = ApiFailure(
    code: 'RATE_LIMITED',
    message: 'Terlalu banyak permintaan',
    kind: ApiFailureKind.transient,
    httpStatus: 429,
  );

  static const ApiFailure serverUnavailable503 = ApiFailure(
    code: 'SERVER_UNAVAILABLE',
    message: 'Server sedang sibuk',
    kind: ApiFailureKind.transient,
    httpStatus: 503,
  );

  static const ApiFailure networkTimeout = ApiFailure(
    code: 'TIMEOUT',
    message: 'Waktu tunggu jaringan habis',
    kind: ApiFailureKind.transient,
  );

  static const ApiFailure offlineError = ApiFailure(
    code: 'NO_NETWORK',
    message: 'Perangkat sedang offline',
    kind: ApiFailureKind.transient,
  );
}
