import 'dtos.dart';

class ApiResponse {
  const ApiResponse({
    required this.statusCode,
    this.data,
    this.headers = const {},
  });

  final int statusCode;
  final Map<String, dynamic>? data;
  final Map<String, String> headers;
}

abstract interface class SessionPort {
  Future<SessionSnapshot?> currentSession();

  Stream<SessionSnapshot?> get sessionChanges;

  Future<String?> accessToken();

  Future<RefreshOutcome> refreshSession();

  Future<void> signOut();
}

abstract interface class ApiClient {
  Future<ApiResponse> request(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    Map<String, String>? headers,
    bool auth = true,
  });

  Future<ApiResponse> upload(
    String path, {
    required Map<String, String> fields,
    String? fileFieldName,
    String? filePath,
    bool auth = true,
  });
}

abstract interface class ConnectivityPort {
  Future<bool> isServerReachable();

  Stream<bool> get reachabilityChanges;
}

abstract interface class QueueAdapter {
  SyncKind get kind;

  Future<QueueClaim?> claimNextDue(
    String userId,
    DateTime now,
    Duration lease,
    int sessionGeneration,
  );

  Future<void> markSent(QueueClaim claim, SyncReceipt receipt);

  Future<void> markRetry(
    QueueClaim claim,
    ApiFailure error,
    DateTime nextRetryAt,
  );

  Future<void> markFailed(QueueClaim claim, ApiFailure error);

  Future<void> releaseClaim(QueueClaim claim);

  Future<int> recoverExpiredClaims(String userId, DateTime now);

  Future<int> countPending(String userId);
}

abstract interface class ManageableQueueAdapter implements QueueAdapter {
  Future<bool> requeueFailed(String userId, String clientUuid);

  Future<int> countFailed(String userId);
}

abstract interface class SyncPort {
  Future<void> trigger(String userId);

  Future<void> retry(SyncKind kind, String clientUuid);

  Future<void> pauseAndDrain(String userId);

  Future<void> resume(String userId);

  Stream<QueueState> get queueStateChanges;
}

abstract interface class StorageQuotaPort {
  Future<QuotaUsage> usage(String userId);

  Future<String> reserve(String userId, {int items = 1, int bytes = 0});

  Future<void> commitReservation(String reservationId);

  Future<void> releaseReservation(String reservationId);
}

abstract interface class AccountDataPort {
  Future<int> countUnsent(String userId);

  Future<void> clearAccount(String userId);
}

abstract interface class HistoryPort {
  SyncKind get kind;

  Future<List<HistoryItem>> listLocal(String userId, {Object? filter});

  Future<String?> restorePage(String userId, {String? cursor});

  Future<HistoryItem?> getDetail(String clientUuid);
}

abstract interface class NotificationPort {
  Future<bool> notify(String eventId, Map<String, dynamic> payload);
}

abstract interface class UpdateCheckPort {
  Future<int> checkUpdates(String userId);
}
