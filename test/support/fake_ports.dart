import 'dart:async';

import 'package:aspal/core/contracts/contracts.dart';

/// Clock injectable agar pengujian backoff/lease tidak menunggu waktu nyata.
class FakeClock {
  FakeClock([DateTime? initial])
    : _now = (initial ?? DateTime.utc(2026, 12, 11, 12, 0, 0)).toUtc();

  DateTime _now;

  DateTime now() => _now;

  void advance(Duration delta) {
    _now = _now.add(delta);
  }
}

class FakeSessionPort implements SessionPort {
  FakeSessionPort({
    SessionSnapshot? initialSession,
    this.tokenValue = 'fake-access-token',
    this.refreshOutcome = RefreshOutcome.valid,
  }) : _session = initialSession;

  SessionSnapshot? _session;
  String? tokenValue;
  RefreshOutcome refreshOutcome;
  final _controller = StreamController<SessionSnapshot?>.broadcast();

  void emitSession(SessionSnapshot? snapshot) {
    _session = snapshot;
    _controller.add(snapshot);
  }

  @override
  Future<SessionSnapshot?> currentSession() async => _session;

  @override
  Stream<SessionSnapshot?> get sessionChanges => _controller.stream;

  @override
  Future<String?> accessToken() async => _session == null ? null : tokenValue;

  @override
  Future<RefreshOutcome> refreshSession() async {
    if (refreshOutcome == RefreshOutcome.valid && _session != null) {
      _session = SessionSnapshot(
        userId: _session!.userId,
        accessTokenExpiresAt: _session!.accessTokenExpiresAt.add(
          const Duration(minutes: 15),
        ),
        offlineSessionExpiresAt: _session!.offlineSessionExpiresAt,
        sessionGeneration: _session!.sessionGeneration + 1,
      );
      _controller.add(_session);
    } else if (refreshOutcome == RefreshOutcome.expired) {
      _session = null;
      _controller.add(null);
    }
    return refreshOutcome;
  }

  @override
  Future<void> signOut() async {
    _session = null;
    tokenValue = null;
    _controller.add(null);
  }

  Future<void> dispose() => _controller.close();
}

class FakeApiClient implements ApiClient {
  final List<String> calls = [];
  ApiResponse Function(String method, String path)? onRequest;
  ApiResponse Function(String path, Map<String, String> fields)? onUpload;
  ApiFailure? nextError;

  @override
  Future<ApiResponse> request(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    Map<String, String>? headers,
    bool auth = true,
  }) async {
    calls.add('$method $path');
    if (nextError != null) {
      final err = nextError!;
      nextError = null;
      throw err;
    }
    if (onRequest != null) return onRequest!(method, path);
    return const ApiResponse(statusCode: 200, data: {'ok': true});
  }

  @override
  Future<ApiResponse> upload(
    String path, {
    required Map<String, String> fields,
    String? fileFieldName,
    String? filePath,
    bool auth = true,
  }) async {
    calls.add('UPLOAD $path');
    if (nextError != null) {
      final err = nextError!;
      nextError = null;
      throw err;
    }
    if (onUpload != null) return onUpload!(path, fields);
    return const ApiResponse(statusCode: 201, data: {'ok': true});
  }
}

class FakeConnectivityPort implements ConnectivityPort {
  FakeConnectivityPort({bool initialReachable = true})
    : _reachable = initialReachable;

  bool _reachable;
  final _controller = StreamController<bool>.broadcast();

  void setReachable(bool value) {
    _reachable = value;
    _controller.add(value);
  }

  @override
  Future<bool> isServerReachable() async => _reachable;

  @override
  Stream<bool> get reachabilityChanges => _controller.stream;

  Future<void> dispose() => _controller.close();
}

class FakeQueueAdapter implements ManageableQueueAdapter {
  FakeQueueAdapter(this.kind, {List<QueueItem>? initialItems}) {
    if (initialItems != null) {
      for (final item in initialItems) {
        _items[item.clientUuid] = item;
      }
    }
  }

  @override
  final SyncKind kind;

  final Map<String, QueueItem> _items = {};
  final Map<String, QueueClaim> _activeClaims = {};
  final Map<String, SyncReceipt> receipts = {};
  int _leaseSeq = 0;

  void put(QueueItem item) {
    _items[item.clientUuid] = item;
  }

  QueueItem? get(String uuid) => _items[uuid];

  @override
  Future<QueueClaim?> claimNextDue(
    String userId,
    DateTime now,
    Duration lease,
    int sessionGeneration,
  ) async {
    final due = _items.values
        .where(
          (i) =>
              i.userId == userId &&
              i.syncStatus == SyncStatus.menungguSinyal &&
              (i.nextRetryAt == null || !i.nextRetryAt!.isAfter(now)),
        )
        .toList();
    if (due.isEmpty) return null;
    final first = due.first;
    final updated = QueueItem(
      kind: first.kind,
      clientUuid: first.clientUuid,
      userId: first.userId,
      syncStatus: SyncStatus.mengirim,
      payload: first.payload,
      photoPath: first.photoPath,
      retryCount: first.retryCount,
      nextRetryAt: first.nextRetryAt,
      createdAt: first.createdAt,
    );
    _items[first.clientUuid] = updated;
    final claim = QueueClaim(
      item: updated,
      leaseId: 'lease-${++_leaseSeq}',
      leaseExpiresAt: now.add(lease),
      sessionGeneration: sessionGeneration,
    );
    _activeClaims[first.clientUuid] = claim;
    return claim;
  }

  @override
  Future<void> markSent(QueueClaim claim, SyncReceipt receipt) async {
    receipts[claim.item.clientUuid] = receipt;
    _activeClaims.remove(claim.item.clientUuid);
    _items[claim.item.clientUuid] = QueueItem(
      kind: claim.item.kind,
      clientUuid: claim.item.clientUuid,
      userId: claim.item.userId,
      syncStatus: SyncStatus.terkirim,
      payload: claim.item.payload,
      photoPath: claim.item.photoPath,
      retryCount: claim.item.retryCount,
      createdAt: claim.item.createdAt,
    );
  }

  @override
  Future<void> markRetry(
    QueueClaim claim,
    ApiFailure error,
    DateTime nextRetryAt,
  ) async {
    _activeClaims.remove(claim.item.clientUuid);
    _items[claim.item.clientUuid] = QueueItem(
      kind: claim.item.kind,
      clientUuid: claim.item.clientUuid,
      userId: claim.item.userId,
      syncStatus: SyncStatus.menungguSinyal,
      payload: claim.item.payload,
      photoPath: claim.item.photoPath,
      retryCount: claim.item.retryCount + 1,
      nextRetryAt: nextRetryAt,
      createdAt: claim.item.createdAt,
    );
  }

  @override
  Future<void> markFailed(QueueClaim claim, ApiFailure error) async {
    _activeClaims.remove(claim.item.clientUuid);
    _items[claim.item.clientUuid] = QueueItem(
      kind: claim.item.kind,
      clientUuid: claim.item.clientUuid,
      userId: claim.item.userId,
      syncStatus: SyncStatus.gagalTerkirim,
      payload: claim.item.payload,
      photoPath: claim.item.photoPath,
      retryCount: claim.item.retryCount + 1,
      createdAt: claim.item.createdAt,
    );
  }

  @override
  Future<void> releaseClaim(QueueClaim claim) async {
    _activeClaims.remove(claim.item.clientUuid);
    _items[claim.item.clientUuid] = QueueItem(
      kind: claim.item.kind,
      clientUuid: claim.item.clientUuid,
      userId: claim.item.userId,
      syncStatus: SyncStatus.menungguSinyal,
      payload: claim.item.payload,
      photoPath: claim.item.photoPath,
      retryCount: claim.item.retryCount,
      nextRetryAt: claim.item.nextRetryAt,
      createdAt: claim.item.createdAt,
    );
  }

  @override
  Future<int> recoverExpiredClaims(String userId, DateTime now) async {
    var recovered = 0;
    for (final entry in _activeClaims.entries.toList()) {
      if (entry.value.item.userId == userId &&
          !entry.value.leaseExpiresAt.isAfter(now)) {
        await releaseClaim(entry.value);
        recovered++;
      }
    }
    return recovered;
  }

  @override
  Future<int> countPending(String userId) async {
    return _items.values
        .where(
          (i) =>
              i.userId == userId && i.syncStatus == SyncStatus.menungguSinyal,
        )
        .length;
  }

  @override
  Future<int> countFailed(String userId) async {
    return _items.values
        .where(
          (i) => i.userId == userId && i.syncStatus == SyncStatus.gagalTerkirim,
        )
        .length;
  }

  @override
  Future<bool> requeueFailed(String userId, String clientUuid) async {
    final existing = _items[clientUuid];
    if (existing == null ||
        existing.userId != userId ||
        existing.syncStatus != SyncStatus.gagalTerkirim) {
      return false;
    }
    _items[clientUuid] = QueueItem(
      kind: existing.kind,
      clientUuid: existing.clientUuid,
      userId: existing.userId,
      syncStatus: SyncStatus.menungguSinyal,
      payload: existing.payload,
      photoPath: existing.photoPath,
      retryCount: 0,
      createdAt: existing.createdAt,
    );
    return true;
  }
}

class FakeSyncPort implements SyncPort {
  final List<String> triggeredUsers = [];
  final List<(SyncKind, String)> retriedItems = [];
  final Set<String> pausedUsers = {};
  final _controller = StreamController<QueueState>.broadcast();

  void emitState(QueueState state) => _controller.add(state);

  @override
  Future<void> trigger(String userId) async {
    triggeredUsers.add(userId);
  }

  @override
  Future<void> retry(SyncKind kind, String clientUuid) async {
    retriedItems.add((kind, clientUuid));
  }

  @override
  Future<void> pauseAndDrain(String userId) async {
    pausedUsers.add(userId);
  }

  @override
  Future<void> resume(String userId) async {
    pausedUsers.remove(userId);
  }

  @override
  Stream<QueueState> get queueStateChanges => _controller.stream;

  Future<void> dispose() => _controller.close();
}

class FakeStorageQuotaPort implements StorageQuotaPort {
  final Map<String, QuotaUsage> _usage = {};
  final Map<String, (String userId, int items, int bytes)> _reservations = {};
  int _seq = 0;

  void setUsage(String userId, int items, int bytes) {
    _usage[userId] = QuotaUsage(itemCount: items, byteCount: bytes);
  }

  @override
  Future<QuotaUsage> usage(String userId) async =>
      _usage[userId] ?? const QuotaUsage(itemCount: 0, byteCount: 0);

  @override
  Future<String> reserve(String userId, {int items = 1, int bytes = 0}) async {
    final id = 'res-${++_seq}';
    _reservations[id] = (userId, items, bytes);
    return id;
  }

  @override
  Future<void> commitReservation(String reservationId) async {
    final res = _reservations.remove(reservationId);
    if (res == null) return;
    final current = await usage(res.$1);
    _usage[res.$1] = QuotaUsage(
      itemCount: current.itemCount + res.$2,
      byteCount: current.byteCount + res.$3,
    );
  }

  @override
  Future<void> releaseReservation(String reservationId) async {
    _reservations.remove(reservationId);
  }
}

class FakeAccountDataPort implements AccountDataPort {
  final Map<String, int> unsentByUser = {};
  final List<String> clearedUsers = [];

  @override
  Future<int> countUnsent(String userId) async => unsentByUser[userId] ?? 0;

  @override
  Future<void> clearAccount(String userId) async {
    unsentByUser.remove(userId);
    clearedUsers.add(userId);
  }
}

class FakeHistoryPort implements HistoryPort {
  FakeHistoryPort(this.kind, {List<HistoryItem>? items}) : _items = items ?? [];

  @override
  final SyncKind kind;

  final List<HistoryItem> _items;

  @override
  Future<List<HistoryItem>> listLocal(String userId, {Object? filter}) async =>
      List.unmodifiable(_items);

  @override
  Future<String?> restorePage(String userId, {String? cursor}) async => null;

  @override
  Future<HistoryItem?> getDetail(String clientUuid) async {
    for (final item in _items) {
      if (item.clientUuid == clientUuid) return item;
    }
    return null;
  }
}

class FakeNotificationPort implements NotificationPort {
  final Set<String> seenEventIds = {};
  final List<(String, Map<String, dynamic>)> sent = [];

  @override
  Future<bool> notify(String eventId, Map<String, dynamic> payload) async {
    if (!seenEventIds.add(eventId)) return false;
    sent.add((eventId, payload));
    return true;
  }
}

class FakeUpdateCheckPort implements UpdateCheckPort {
  int nextCount = 0;
  final List<String> checkedUsers = [];

  @override
  Future<int> checkUpdates(String userId) async {
    checkedUsers.add(userId);
    return nextCount;
  }
}
