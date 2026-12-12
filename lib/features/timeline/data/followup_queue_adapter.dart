import 'package:uuid/uuid.dart';

import '../../../core/contracts/contracts.dart';
import '../domain/models/followup.dart';
import '../domain/models/road_condition.dart';
import 'feed_local_data_source.dart';
import 'followup_local_data_source.dart';
import 'timeline_mapper.dart';

/// Implementasi kontrak QueueAdapter P0 untuk entitas tindak lanjut (Daffa).
class FollowupQueueAdapter implements QueueAdapter {
  FollowupQueueAdapter({
    required this._local,
    this._feed,
    this._session,
    DateTime Function()? now,
    String Function()? newLeaseId,
    this._trigger = 'auto',
  }) : _now = now ?? (() => DateTime.now().toUtc()),
       _newLeaseId = newLeaseId ?? (() => const Uuid().v4());

  final FollowupLocalDataSource _local;
  final FeedLocalDataSource? _feed;
  final SessionPort? _session;
  final DateTime Function() _now;
  final String Function() _newLeaseId;
  final String _trigger;

  Future<bool> _isActiveSession(String userId, int sessionGeneration) async {
    final session = _session;
    if (session == null) return true;
    final current = await session.currentSession();
    return current != null &&
        current.isAuthenticated &&
        current.userId == userId &&
        current.sessionGeneration == sessionGeneration;
  }

  @override
  SyncKind get kind => SyncKind.followup;

  QueueItem _toQueueItem(Followup item) => QueueItem(
    kind: SyncKind.followup,
    clientUuid: item.followupId,
    userId: item.userId,
    syncStatus: item.syncStatus,
    payload: followupToUploadJson(item),
    photoPath: item.content.photoLocalPath,
    retryCount: item.retryCount,
    nextRetryAt: item.nextRetryAt,
    createdAt: item.createdAt,
  );

  @override
  Future<List<QueueItem>> claimDue(
    String userId,
    DateTime now,
    Duration lease,
  ) async {
    final due = await _local.listDue(userId, now);
    return due.map(_toQueueItem).toList();
  }

  @override
  Future<QueueClaim?> claimNextDue(
    String userId,
    DateTime now,
    Duration lease,
    int sessionGeneration,
  ) async {
    if (!await _isActiveSession(userId, sessionGeneration)) return null;
    final leaseId = _newLeaseId();
    final claimed = await _local.claimDue(
      userId,
      now: now,
      leaseId: leaseId,
      leaseDuration: lease,
      sessionGeneration: sessionGeneration,
    );
    if (claimed == null) return null;
    try {
      return QueueClaim(
        item: _toQueueItem(claimed),
        leaseId: leaseId,
        leaseExpiresAt: now.toUtc().add(lease),
        sessionGeneration: sessionGeneration,
      );
    } on FormatException catch (error) {
      // Jangan biarkan item cacat tersangkut di MENGIRIM.
      await _local.markFailed(
        userId: userId,
        followupId: claimed.followupId,
        leaseId: leaseId,
        sessionGeneration: sessionGeneration,
        errorCode: 'VALIDATION_ERROR',
        errorMessage: error.message,
        trigger: _trigger,
        attemptedAt: now,
      );
      return null;
    }
  }

  @override
  Future<void> markSent(QueueClaim claim, SyncReceipt receipt) async {
    if (!await _isActiveSession(claim.item.userId, claim.sessionGeneration)) {
      return;
    }
    final ok = await _local.markSent(
      userId: claim.item.userId,
      followupId: claim.item.clientUuid,
      leaseId: claim.leaseId,
      sessionGeneration: claim.sessionGeneration,
      serverFollowupId: receipt.serverId,
      syncedAt: receipt.syncedAt,
      photoRemoteUrl: receipt.photoRemoteUrl,
      // Pertahankan thumbnail_path lokal untuk riwayat offline; jangan timpa dengan URL remote.
      thumbnailPath: null,
      trigger: _trigger,
      httpStatus: 201,
    );
    if (!ok || _feed == null || receipt.roadCondition == null) return;
    final serverReportId = claim.item.payload['server_report_id'] as String?;
    if (serverReportId == null || serverReportId.isEmpty) return;
    await _feed.updateRoadCondition(
      claim.item.userId,
      serverReportId,
      RoadCondition.fromDatabase(receipt.roadCondition!),
    );
  }

  @override
  Future<void> markRetry(
    QueueClaim claim,
    ApiFailure error,
    DateTime nextRetryAt,
  ) async {
    if (!await _isActiveSession(claim.item.userId, claim.sessionGeneration)) {
      return;
    }
    await _local.markRetry(
      userId: claim.item.userId,
      followupId: claim.item.clientUuid,
      leaseId: claim.leaseId,
      sessionGeneration: claim.sessionGeneration,
      nextRetryAt: nextRetryAt,
      errorCode: error.code,
      errorMessage: error.message,
      trigger: _trigger,
      httpStatus: error.httpStatus,
      attemptedAt: _now(),
    );
  }

  @override
  Future<void> markFailed(QueueClaim claim, ApiFailure error) async {
    if (!await _isActiveSession(claim.item.userId, claim.sessionGeneration)) {
      return;
    }
    await _local.markFailed(
      userId: claim.item.userId,
      followupId: claim.item.clientUuid,
      leaseId: claim.leaseId,
      sessionGeneration: claim.sessionGeneration,
      errorCode: error.code,
      errorMessage: error.message,
      trigger: _trigger,
      httpStatus: error.httpStatus,
      attemptedAt: _now(),
    );
  }

  @override
  Future<void> releaseClaim(QueueClaim claim) async {
    if (!await _isActiveSession(claim.item.userId, claim.sessionGeneration)) {
      return;
    }
    await _local.releaseClaim(
      userId: claim.item.userId,
      followupId: claim.item.clientUuid,
      leaseId: claim.leaseId,
      sessionGeneration: claim.sessionGeneration,
      now: _now(),
    );
  }

  @override
  Future<int> recoverExpiredClaims(String userId, DateTime now) =>
      _local.recoverExpiredClaims(userId, now);

  @override
  Future<int> countPending(String userId) => _local.countPending(userId);
}
