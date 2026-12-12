import 'dart:async';

import '../contracts/contracts.dart';

/// Satu Sync Engine bersama untuk laporan dan tindak lanjut (KT-14).
class SyncEngine implements SyncPort {
  SyncEngine({
    required this._sessionPort,
    required this._apiClient,
    required this._connectivityPort,
    required List<QueueAdapter> adapters,
    DateTime Function()? clock,
    this.leaseDuration = const Duration(minutes: 2),
    this.maxAttempts = 3,
    this.backoffDurations = const [
      Duration(seconds: 30),
      Duration(seconds: 60),
    ],
  }) : _adapters = {for (final a in adapters) a.kind: a},
       _clock = clock ?? (() => DateTime.now().toUtc());

  final SessionPort _sessionPort;
  final ApiClient _apiClient;
  final ConnectivityPort _connectivityPort;
  final Map<SyncKind, QueueAdapter> _adapters;
  final DateTime Function() _clock;
  final Duration leaseDuration;
  final int maxAttempts;
  final List<Duration> backoffDurations;

  final Set<String> _pausedUsers = {};
  final Map<String, Future<void>> _inFlightByUser = {};
  final _stateController = StreamController<QueueState>.broadcast();

  @override
  Stream<QueueState> get queueStateChanges => _stateController.stream;

  @override
  Future<void> trigger(String userId) {
    final existing = _inFlightByUser[userId];
    if (existing != null) return existing;

    final future = _runSync(userId).whenComplete(() {
      _inFlightByUser.remove(userId);
    });
    _inFlightByUser[userId] = future;
    return future;
  }

  Future<void> _runSync(String userId) async {
    if (_pausedUsers.contains(userId)) return;

    final session = await _sessionPort.currentSession();
    if (session == null ||
        !session.isAuthenticated ||
        session.userId != userId) {
      return;
    }

    if (!await _connectivityPort.isServerReachable()) {
      await _emitQueueState(userId);
      return;
    }

    for (final adapter in _adapters.values) {
      if (_pausedUsers.contains(userId)) break;
      await adapter.recoverExpiredClaims(userId, _clock());

      while (!_pausedUsers.contains(userId)) {
        final now = _clock();
        final claim = await adapter.claimNextDue(
          userId,
          now,
          leaseDuration,
          session.sessionGeneration,
        );
        if (claim == null) break;

        await _emitQueueState(userId, sendingCount: 1);
        final shouldStop = await _processClaim(adapter, claim);
        await _emitQueueState(userId);
        if (shouldStop) return;
      }
    }
    await _emitQueueState(userId);
  }

  Future<bool> _processClaim(QueueAdapter adapter, QueueClaim claim) async {
    final item = claim.item;
    final endpoint = item.kind == SyncKind.report ? '/reports' : '/followups';
    final uuidField = item.kind == SyncKind.report
        ? 'client_report_id'
        : 'client_followup_id';

    final fields = <String, String>{
      uuidField: item.clientUuid,
      for (final entry in item.payload.entries)
        if (entry.value != null) entry.key: entry.value.toString(),
    };

    try {
      final response = await _apiClient.upload(
        endpoint,
        fields: fields,
        fileFieldName: item.photoPath != null ? 'photo' : null,
        filePath: item.photoPath,
      );
      final data = response.data ?? const {};
      final serverId =
          data['server_report_id']?.toString() ??
          data['server_followup_id']?.toString() ??
          item.clientUuid;
      final receipt = SyncReceipt(
        clientUuid: item.clientUuid,
        serverId: serverId,
        syncedAt: _clock(),
        photoRemoteUrl: data['photo_remote_url']?.toString(),
        thumbnailUrl: data['thumbnail_url']?.toString(),
        roadCondition: data['road_condition']?.toString(),
      );
      await adapter.markSent(claim, receipt);
      return false;
    } on ApiFailure catch (err) {
      if (err.isSessionExpired) {
        await adapter.releaseClaim(claim);
        return true;
      }
      if (err.code == 'NO_NETWORK') {
        await adapter.releaseClaim(claim);
        return true;
      }
      if (err.isPermanent) {
        await adapter.markFailed(claim, err);
        return false;
      }
      final nextAttemptCount = item.retryCount + 1;
      if (nextAttemptCount >= maxAttempts) {
        await adapter.markFailed(claim, err);
      } else {
        final backoff =
            backoffDurations[item.retryCount.clamp(
              0,
              backoffDurations.length - 1,
            )];
        await adapter.markRetry(claim, err, _clock().add(backoff));
      }
      return false;
    }
  }

  @override
  Future<void> retry(SyncKind kind, String clientUuid) async {
    final session = await _sessionPort.currentSession();
    if (session == null) return;
    await trigger(session.userId);
  }

  @override
  Future<void> pauseAndDrain(String userId) async {
    _pausedUsers.add(userId);
    final pending = _inFlightByUser[userId];
    if (pending != null) {
      await pending;
    }
  }

  @override
  Future<void> resume(String userId) async {
    _pausedUsers.remove(userId);
  }

  Future<void> _emitQueueState(String userId, {int sendingCount = 0}) async {
    var pending = 0;
    for (final adapter in _adapters.values) {
      pending += await adapter.countPending(userId);
    }
    if (!_stateController.isClosed) {
      _stateController.add(
        QueueState(pendingCount: pending, sendingCount: sendingCount),
      );
    }
  }

  Future<void> dispose() => _stateController.close();
}
