import 'dart:async';
import 'dart:convert';

import '../contracts/contracts.dart';

/// Engine sinkronisasi tunggal untuk laporan dan tindak lanjut (FR-12 s.d. FR-15, FR-26).
/// Tidak mengimpor repository fitur konkret; semua jenis transaksi masuk melalui [QueueAdapter].
class SyncEngine implements SyncPort {
  SyncEngine({
    required this._sessionPort,
    required this._apiClient,
    required this._connectivityPort,
    required List<QueueAdapter> adapters,
    this.leaseDuration = const Duration(minutes: 2),
    this.maxAttempts = 3,
    this.backoffDurations = const [
      Duration(seconds: 30),
      Duration(seconds: 60),
    ],
    this.scheduleForegroundRetries = true,
    this.foregroundRecoveryInterval = const Duration(seconds: 30),
    DateTime Function()? clock,
  }) : _adapters = {for (final a in adapters) a.kind: a},
       _clock = clock ?? DateTime.now;

  final SessionPort _sessionPort;
  final ApiClient _apiClient;
  final ConnectivityPort _connectivityPort;
  final Map<SyncKind, QueueAdapter> _adapters;
  final Duration leaseDuration;
  final int maxAttempts;
  final List<Duration> backoffDurations;
  final bool scheduleForegroundRetries;
  final Duration foregroundRecoveryInterval;
  final DateTime Function() _clock;

  final _stateController = StreamController<QueueState>.broadcast();
  final Map<String, Future<void>> _inFlightByUser = {};
  final Set<String> _resyncRequestedUsers = {};
  final Map<String, Timer> _retryTimersByUser = {};
  final Set<String> _pausedUsers = {};

  @override
  Stream<QueueState> get queueStateChanges => _stateController.stream;

  @override
  Future<void> trigger(String userId) {
    if (_pausedUsers.contains(userId)) {
      return Future.value();
    }
    final existing = _inFlightByUser[userId];
    if (existing != null) {
      _resyncRequestedUsers.add(userId);
      return existing;
    }

    final future = _runSyncLoop(userId).whenComplete(() {
      _inFlightByUser.remove(userId);
      _resyncRequestedUsers.remove(userId);
    });
    _inFlightByUser[userId] = future;
    return future;
  }

  Future<void> _runSyncLoop(String userId) async {
    do {
      _resyncRequestedUsers.remove(userId);
      await _runSync(userId);
    } while (_resyncRequestedUsers.contains(userId) &&
        !_pausedUsers.contains(userId) &&
        !_stateController.isClosed);
  }

  Future<void> _runSync(String userId) async {
    var session = await _sessionPort.currentSession();
    if (session == null ||
        !session.isAuthenticated ||
        session.userId != userId) {
      return;
    }
    if (!await _connectivityPort.isServerReachable()) {
      await _emitQueueState(userId);
      return;
    }

    // Jika access token sudah lewat waktu kedaluwarsa sebelum klaim, perbarui
    // lebih dulu agar claim memakai sessionGeneration terbaru.
    final nowBeforeClaim = _clock().toUtc();
    if (!session.accessTokenExpiresAt.toUtc().isAfter(nowBeforeClaim)) {
      final outcome = await _sessionPort.refreshSession();
      if (outcome != RefreshOutcome.valid) {
        await _emitQueueState(userId);
        return;
      }
      session = await _sessionPort.currentSession();
      if (session == null ||
          !session.isAuthenticated ||
          session.userId != userId) {
        return;
      }
    }

    var batchSent = 0;
    var batchFailed = 0;
    DateTime? earliestNextRetry;

    // Pulihkan klaim kedaluwarsa di seluruh adapter SEBELUM loop upload agar
    // penghitungan pending tidak turun ke 0 di tengah batch.
    final nowForRecovery = _clock();
    for (final adapter in _adapters.values) {
      if (_pausedUsers.contains(userId)) return;
      await adapter.recoverExpiredClaims(userId, nowForRecovery);
    }

    for (final adapter in _adapters.values) {
      if (_pausedUsers.contains(userId)) return;

      while (!_pausedUsers.contains(userId)) {
        final activeSession = await _sessionPort.currentSession();
        if (activeSession == null ||
            !activeSession.isAuthenticated ||
            activeSession.userId != userId) {
          return;
        }
        final claim = await adapter.claimNextDue(
          userId,
          _clock(),
          leaseDuration,
          activeSession.sessionGeneration,
        );
        if (claim == null) break;

        await _emitQueueState(
          userId,
          sendingCount: 1,
          batchSentCount: batchSent,
          batchFailedCount: batchFailed,
        );
        final outcome = await _processClaim(adapter, claim);
        if (outcome.sent) batchSent++;
        if (outcome.failedPermanently) batchFailed++;
        if (outcome.scheduledRetryAt != null) {
          if (earliestNextRetry == null ||
              outcome.scheduledRetryAt!.isBefore(earliestNextRetry)) {
            earliestNextRetry = outcome.scheduledRetryAt;
          }
        }
        await _emitQueueState(
          userId,
          batchSentCount: batchSent,
          batchFailedCount: batchFailed,
        );
        if (outcome.shouldStop) return;
      }
    }

    final finalState = await _emitQueueState(
      userId,
      batchSentCount: batchSent,
      batchFailedCount: batchFailed,
    );

    if (scheduleForegroundRetries &&
        !_pausedUsers.contains(userId) &&
        !_stateController.isClosed) {
      if (earliestNextRetry != null) {
        _scheduleRetryTimer(userId, earliestNextRetry);
      } else if (finalState.pendingCount > 0 || finalState.sendingCount > 0) {
        _scheduleRetryTimer(userId, _clock().add(foregroundRecoveryInterval));
      }
    }
  }

  void _scheduleRetryTimer(String userId, DateTime targetTime) {
    _retryTimersByUser[userId]?.cancel();
    final delay = targetTime.difference(_clock());
    final effectiveDelay = delay.isNegative ? Duration.zero : delay;
    _retryTimersByUser[userId] = Timer(effectiveDelay, () {
      _retryTimersByUser.remove(userId);
      if (!_pausedUsers.contains(userId) && !_stateController.isClosed) {
        unawaited(trigger(userId).catchError((_) {}));
      }
    });
  }

  String? _resolveUploadEndpoint(QueueItem item) {
    if (item.kind == SyncKind.report) {
      return '/reports';
    }
    final serverReportId = item.payload['server_report_id']?.toString().trim();
    if (serverReportId == null || serverReportId.isEmpty) {
      return null;
    }
    return '/reports/$serverReportId/followups';
  }

  Future<_ClaimOutcome> _processClaim(
    QueueAdapter adapter,
    QueueClaim claim,
  ) async {
    final item = claim.item;
    final endpoint = _resolveUploadEndpoint(item);
    if (endpoint == null) {
      await adapter.markFailed(
        claim,
        const ApiFailure(
          code: 'MISSING_SERVER_REPORT_ID',
          message: 'Tindak lanjut membutuhkan ID laporan server yang valid.',
          kind: ApiFailureKind.permanent,
        ),
      );
      return const _ClaimOutcome(failedPermanently: true);
    }

    final payloadMap = Map<String, dynamic>.from(item.payload);
    if (item.kind == SyncKind.report) {
      payloadMap.putIfAbsent('report_id', () => item.clientUuid);
    } else {
      payloadMap.putIfAbsent('followup_id', () => item.clientUuid);
    }

    final fields = <String, String>{'data': jsonEncode(payloadMap)};

    try {
      final response = await _apiClient.upload(
        endpoint,
        fields: fields,
        fileFieldName: item.photoPath != null ? 'photo' : null,
        filePath: item.photoPath,
      );
      final data = response.data ?? const {};
      final serverId = item.kind == SyncKind.report
          ? data['server_report_id']?.toString().trim()
          : data['server_followup_id']?.toString().trim();
      if (serverId == null || serverId.isEmpty) {
        await adapter.markFailed(
          claim,
          const ApiFailure(
            code: 'INVALID_RECEIPT',
            message: 'Respons server tidak menyertakan ID penerimaan.',
            kind: ApiFailureKind.permanent,
          ),
        );
        return const _ClaimOutcome(failedPermanently: true);
      }

      final parsedSyncedAt = DateTime.tryParse(
        data['synced_at']?.toString() ?? '',
      )?.toUtc();
      final receipt = SyncReceipt(
        clientUuid: item.clientUuid,
        serverId: serverId,
        syncedAt: parsedSyncedAt ?? _clock().toUtc(),
        photoRemoteUrl: data['photo_remote_url']?.toString(),
        thumbnailUrl: data['thumbnail_url']?.toString(),
        roadCondition: data['road_condition']?.toString(),
      );
      await adapter.markSent(claim, receipt);
      return const _ClaimOutcome(sent: true);
    } on ApiFailure catch (err) {
      if (err.isSessionExpired) {
        await adapter.releaseClaim(claim);
        return const _ClaimOutcome(shouldStop: true);
      }
      if (err.code == 'NO_NETWORK') {
        await adapter.releaseClaim(claim);
        return const _ClaimOutcome(shouldStop: true);
      }
      if (err.isPermanent) {
        await adapter.markFailed(claim, err);
        return const _ClaimOutcome(failedPermanently: true);
      }
      final nextAttemptCount = item.retryCount + 1;
      if (nextAttemptCount >= maxAttempts) {
        await adapter.markFailed(claim, err);
        return const _ClaimOutcome(failedPermanently: true);
      } else {
        final defaultBackoff =
            backoffDurations[item.retryCount.clamp(
              0,
              backoffDurations.length - 1,
            )];
        final retryAfter = err.retryAfter;
        final backoff = (retryAfter != null && retryAfter > defaultBackoff)
            ? retryAfter
            : defaultBackoff;
        final nextRetryAt = _clock().add(backoff);
        await adapter.markRetry(claim, err, nextRetryAt);
        return _ClaimOutcome(scheduledRetryAt: nextRetryAt);
      }
    } catch (err) {
      await adapter.markFailed(
        claim,
        ApiFailure(
          code: 'UNEXPECTED_ERROR',
          message: 'Gagal mengunggah data: $err',
          kind: ApiFailureKind.permanent,
        ),
      );
      return const _ClaimOutcome(failedPermanently: true);
    }
  }

  @override
  Future<void> retry(SyncKind kind, String clientUuid) async {
    final session = await _sessionPort.currentSession();
    if (session == null || !session.isAuthenticated) return;
    final adapter = _adapters[kind];
    if (adapter is ManageableQueueAdapter) {
      await adapter.requeueFailed(session.userId, clientUuid);
      await _emitQueueState(session.userId);
    }
    await trigger(session.userId);
  }

  @override
  Future<void> pauseAndDrain(String userId) async {
    _pausedUsers.add(userId);
    _resyncRequestedUsers.remove(userId);
    _retryTimersByUser.remove(userId)?.cancel();
    final pending = _inFlightByUser[userId];
    if (pending != null) {
      await pending;
    }
  }

  @override
  Future<void> resume(String userId) async {
    _pausedUsers.remove(userId);
  }

  Future<QueueState> _aggregateQueueState(
    String userId, {
    int sendingCount = 0,
    int batchSentCount = 0,
    int batchFailedCount = 0,
  }) async {
    var pending = 0;
    var failed = 0;
    for (final adapter in _adapters.values) {
      pending += await adapter.countPending(userId);
      if (adapter is ManageableQueueAdapter) {
        failed += await adapter.countFailed(userId);
      }
    }
    return QueueState(
      pendingCount: pending,
      sendingCount: sendingCount,
      failedCount: failed,
      batchSentCount: batchSentCount,
      batchFailedCount: batchFailedCount,
    );
  }

  Future<QueueState> _emitQueueState(
    String userId, {
    int sendingCount = 0,
    int batchSentCount = 0,
    int batchFailedCount = 0,
  }) async {
    final state = await _aggregateQueueState(
      userId,
      sendingCount: sendingCount,
      batchSentCount: batchSentCount,
      batchFailedCount: batchFailedCount,
    );
    if (!_stateController.isClosed) {
      _stateController.add(state);
    }
    return state;
  }

  Future<void> dispose() async {
    for (final timer in _retryTimersByUser.values) {
      timer.cancel();
    }
    _retryTimersByUser.clear();
    await _stateController.close();
  }
}

class _ClaimOutcome {
  const _ClaimOutcome({
    this.shouldStop = false,
    this.sent = false,
    this.failedPermanently = false,
    this.scheduledRetryAt,
  });

  final bool shouldStop;
  final bool sent;
  final bool failedPermanently;
  final DateTime? scheduledRetryAt;
}
