import 'dart:async';
import 'dart:convert';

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
    final String endpoint;
    final Map<String, dynamic> uploadPayload;
    final String? photoPath =
        item.photoPath != null && item.photoPath!.trim().isNotEmpty
        ? item.photoPath
        : null;

    if (item.kind == SyncKind.report) {
      if (photoPath == null) {
        await adapter.markFailed(
          claim,
          const ApiFailure(
            code: 'VALIDATION_ERROR',
            message: 'Foto laporan wajib diisi.',
            kind: ApiFailureKind.permanent,
          ),
        );
        return false;
      }
      endpoint = '/reports';
      uploadPayload = <String, dynamic>{
        ...item.payload,
        'report_id': item.payload['report_id'] ?? item.clientUuid,
      };
    } else {
      final serverReportId = item.payload['server_report_id']
          ?.toString()
          .trim();
      if (serverReportId == null || serverReportId.isEmpty) {
        await adapter.markFailed(
          claim,
          const ApiFailure(
            code: 'VALIDATION_ERROR',
            message: 'ID laporan induk tidak tersedia untuk tindak lanjut.',
            kind: ApiFailureKind.permanent,
          ),
        );
        return false;
      }
      endpoint = '/reports/$serverReportId/followups';
      uploadPayload = <String, dynamic>{
        ...item.payload,
        'followup_id': item.payload['followup_id'] ?? item.clientUuid,
        'server_report_id': serverReportId,
      };
    }

    try {
      final response = await _apiClient.upload(
        endpoint,
        fields: {'data': jsonEncode(uploadPayload)},
        fileFieldName: photoPath != null ? 'photo' : null,
        filePath: photoPath,
      );
      final data = response.data ?? const <String, dynamic>{};
      final receipt = _parseReceipt(item, data);
      if (receipt == null) {
        await adapter.markFailed(
          claim,
          const ApiFailure(
            code: 'INVALID_RECEIPT',
            message: 'Receipt server tidak valid atau tidak lengkap.',
            kind: ApiFailureKind.permanent,
          ),
        );
        return false;
      }
      await adapter.markSent(claim, receipt);
      return false;
    } on ApiFailure catch (err) {
      if (err.isSessionExpired) {
        await adapter.releaseClaim(claim);
        return true;
      }
      if (err.code == 'NO_NETWORK') {
        await adapter.releaseClaim(claim);
        unawaited(_connectivityPort.isServerReachable());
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
        final retryAfter = err.retryAfter;
        final delay = retryAfter != null && retryAfter > backoff
            ? retryAfter
            : backoff;
        await adapter.markRetry(claim, err, _clock().add(delay));
      }
      return false;
    }
  }

  SyncReceipt? _parseReceipt(QueueItem item, Map<String, dynamic> data) {
    final rawSyncedAt = data['synced_at']?.toString();
    final DateTime syncedAt;
    if (rawSyncedAt != null && rawSyncedAt.isNotEmpty) {
      final parsed = DateTime.tryParse(rawSyncedAt);
      if (parsed == null) return null;
      syncedAt = parsed.toUtc();
    } else {
      syncedAt = _clock();
    }

    if (item.kind == SyncKind.report) {
      final serverReportId = data['server_report_id']?.toString().trim();
      final clientReportId = data['report_id']?.toString().trim();
      if (serverReportId == null || serverReportId.isEmpty) return null;
      if (clientReportId != null && clientReportId != item.clientUuid) {
        return null;
      }
      return SyncReceipt(
        clientUuid: item.clientUuid,
        serverId: serverReportId,
        syncedAt: syncedAt,
        photoRemoteUrl: data['photo_remote_url']?.toString(),
        thumbnailUrl: data['thumbnail_url']?.toString(),
        roadCondition: data['road_condition']?.toString(),
      );
    }

    final serverFollowupId = data['server_followup_id']?.toString().trim();
    final clientFollowupId = data['followup_id']?.toString().trim();
    final serverReportId = data['server_report_id']?.toString().trim();
    final expectedParent = item.payload['server_report_id']?.toString().trim();
    if (serverFollowupId == null || serverFollowupId.isEmpty) return null;
    if (clientFollowupId != null && clientFollowupId != item.clientUuid) {
      return null;
    }
    if (serverReportId != null &&
        expectedParent != null &&
        serverReportId != expectedParent) {
      return null;
    }
    return SyncReceipt(
      clientUuid: item.clientUuid,
      serverId: serverFollowupId,
      syncedAt: syncedAt,
      photoRemoteUrl: data['photo_remote_url']?.toString(),
      thumbnailUrl: data['thumbnail_url']?.toString(),
      roadCondition: data['road_condition']?.toString(),
    );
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
