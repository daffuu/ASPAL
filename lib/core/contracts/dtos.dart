import '../../features/reports/domain/models/sync_status.dart';

/// Jenis transaksi yang dikelola oleh Sync Engine dan Riwayat.
enum SyncKind { report, followup }

/// Hasil pembaruan sesi (refresh token).
enum RefreshOutcome { valid, expired, transientError }

/// Snapshot sesi autentikasi lintas modul (tanpa mengekspos password/secret ke log).
class SessionSnapshot {
  const SessionSnapshot({
    required this.userId,
    required this.accessTokenExpiresAt,
    required this.offlineSessionExpiresAt,
    required this.sessionGeneration,
    this.isAuthenticated = true,
    this.logoutEpoch,
  });

  final String userId;
  final DateTime accessTokenExpiresAt;
  final DateTime offlineSessionExpiresAt;
  final int sessionGeneration;
  final bool isAuthenticated;
  final int? logoutEpoch;
}

/// Representasi item antrean lintas modul untuk Sync Engine.
class QueueItem {
  const QueueItem({
    required this.kind,
    required this.clientUuid,
    required this.userId,
    required this.syncStatus,
    required this.payload,
    this.photoPath,
    this.retryCount = 0,
    this.nextRetryAt,
    this.createdAt,
  });

  final SyncKind kind;
  final String clientUuid;
  final String userId;
  final SyncStatus syncStatus;
  final Map<String, dynamic> payload;
  final String? photoPath;
  final int retryCount;
  final DateTime? nextRetryAt;
  final DateTime? createdAt;
}

/// Klaim atomik item antrean oleh worker/engine.
class QueueClaim {
  const QueueClaim({
    required this.item,
    required this.leaseId,
    required this.leaseExpiresAt,
    required this.sessionGeneration,
  });

  final QueueItem item;
  final String leaseId;
  final DateTime leaseExpiresAt;
  final int sessionGeneration;
}

/// Bukti penerimaan dari server setelah upload/sinkronisasi berhasil.
class SyncReceipt {
  const SyncReceipt({
    required this.clientUuid,
    required this.serverId,
    required this.syncedAt,
    this.photoRemoteUrl,
    this.thumbnailUrl,
    this.roadCondition,
  });

  final String clientUuid;
  final String serverId;
  final DateTime syncedAt;
  final String? photoRemoteUrl;
  final String? thumbnailUrl;
  final String? roadCondition;
}

/// Klasifikasi kegagalan API yang ternormalisasi.
enum ApiFailureKind { transient, permanent, sessionExpired }

/// Error ternormalisasi dari ApiClient.
class ApiFailure implements Exception {
  const ApiFailure({
    required this.code,
    required this.message,
    required this.kind,
    this.httpStatus,
    this.retryAfter,
  });

  final String code;
  final String message;
  final ApiFailureKind kind;
  final int? httpStatus;
  final Duration? retryAfter;

  bool get isTransient => kind == ApiFailureKind.transient;
  bool get isPermanent => kind == ApiFailureKind.permanent;
  bool get isSessionExpired => kind == ApiFailureKind.sessionExpired;

  @override
  String toString() => 'ApiFailure($code, status=$httpStatus): $message';
}

/// Penggunaan kuota penyimpanan lokal gabungan (laporan + tindak lanjut).
class QuotaUsage {
  const QuotaUsage({required this.itemCount, required this.byteCount});

  final int itemCount;
  final int byteCount;
}

/// Ringkasan status antrean untuk indikator UI.
class QueueState {
  const QueueState({
    this.pendingCount = 0,
    this.sendingCount = 0,
    this.failedCount = 0,
    this.batchSentCount = 0,
    this.batchFailedCount = 0,
  });

  final int pendingCount;
  final int sendingCount;
  final int failedCount;
  final int batchSentCount;
  final int batchFailedCount;

  int get totalUnsent => pendingCount + sendingCount + failedCount;
}

/// Item riwayat gabungan (laporan atau tindak lanjut).
class HistoryItem {
  const HistoryItem({
    required this.kind,
    required this.clientUuid,
    required this.syncStatus,
    required this.timestamp,
    this.serverId,
    this.title,
    this.subtitle,
  });

  final SyncKind kind;
  final String clientUuid;
  final SyncStatus syncStatus;
  final DateTime timestamp;
  final String? serverId;
  final String? title;
  final String? subtitle;
}
