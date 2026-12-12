import 'dart:io';

import 'package:uuid/uuid.dart';

import '../../../core/contracts/contracts.dart';
import '../../reports/data/report_photos.dart';
import '../domain/models/followup.dart';
import '../domain/models/road_condition.dart';
import 'feed_local_data_source.dart';
import 'followup_local_data_source.dart';
import 'timeline_mapper.dart';

/// Implementasi kontrak QueueAdapter P0 untuk entitas tindak lanjut (Daffa).
class FollowupQueueAdapter implements ManageableQueueAdapter {
  FollowupQueueAdapter({
    required this._local,
    this._feed,
    this._session,
    this._photos = const ReportPhotos(),
    this.mediaBaseUrl,
    DateTime Function()? now,
    String Function()? newLeaseId,
    this._trigger = 'auto',
  }) : _now = now ?? (() => DateTime.now().toUtc()),
       _newLeaseId = newLeaseId ?? (() => const Uuid().v4());

  final FollowupLocalDataSource _local;
  final FeedLocalDataSource? _feed;
  final SessionPort? _session;
  final ReportPhotos _photos;
  final String? mediaBaseUrl;
  final DateTime Function() _now;
  final String Function() _newLeaseId;
  final String _trigger;
  final Map<String, int?> _claimLogoutEpochs = {};

  Future<bool> _isActiveSession(
    String userId,
    int sessionGeneration, {
    int? claimLogoutEpoch,
    bool allowExpiredRelease = false,
  }) async {
    final session = _session;
    if (session == null) return true;
    final current = await session.currentSession();
    if (current == null) {
      return allowExpiredRelease;
    }
    if (!current.isAuthenticated || current.userId != userId) {
      return false;
    }
    if (claimLogoutEpoch != null && current.logoutEpoch != null) {
      return current.logoutEpoch == claimLogoutEpoch &&
          current.sessionGeneration >= sessionGeneration;
    }
    return current.sessionGeneration == sessionGeneration;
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
  Future<QueueClaim?> claimNextDue(
    String userId,
    DateTime now,
    Duration lease,
    int sessionGeneration,
  ) async {
    final session = _session;
    int? logoutEpoch;
    if (session != null) {
      final current = await session.currentSession();
      if (current == null ||
          !current.isAuthenticated ||
          current.userId != userId ||
          current.sessionGeneration != sessionGeneration) {
        return null;
      }
      logoutEpoch = current.logoutEpoch;
    }

    while (true) {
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
        final item = _toQueueItem(claimed);
        _claimLogoutEpochs[leaseId] = logoutEpoch;
        return QueueClaim(
          item: item,
          leaseId: leaseId,
          leaseExpiresAt: now.toUtc().add(lease),
          sessionGeneration: sessionGeneration,
        );
      } on FormatException catch (error) {
        // Jangan biarkan item cacat tersangkut di MENGIRIM atau memblokir item valid berikutnya.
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
      }
    }
  }

  @override
  Future<void> markSent(QueueClaim claim, SyncReceipt receipt) async {
    if (receipt.clientUuid != claim.item.clientUuid ||
        receipt.serverId.isEmpty) {
      throw ArgumentError('Receipt tindak lanjut tidak cocok');
    }
    final claimLogoutEpoch = _claimLogoutEpochs.remove(claim.leaseId);
    if (!await _isActiveSession(
      claim.item.userId,
      claim.sessionGeneration,
      claimLogoutEpoch: claimLogoutEpoch,
    )) {
      return;
    }

    // Pastikan thumbnail lokal tersedia sebelum foto asli dihapus oleh retensi.
    String? generatedThumbPath;
    final photoPath = claim.item.photoPath;
    if (photoPath != null && photoPath.isNotEmpty) {
      final existing = await _local.getById(
        claim.item.userId,
        claim.item.clientUuid,
      );
      final hasThumb =
          existing?.content.thumbnailPath != null &&
          existing!.content.thumbnailPath!.isNotEmpty;
      if (!hasThumb) {
        try {
          if (await File(photoPath).exists()) {
            generatedThumbPath = await _photos.thumbnail(photoPath);
          }
        } catch (_) {
          // Kegagalan buat thumbnail tidak boleh membatalkan penyimpanan receipt.
        }
      }
    }

    final resolvedPhotoUrl = resolveTimelineMediaUrl(
      receipt.photoRemoteUrl,
      mediaBaseUrl: mediaBaseUrl,
    );
    final ok = await _local.markSent(
      userId: claim.item.userId,
      followupId: claim.item.clientUuid,
      leaseId: claim.leaseId,
      sessionGeneration: claim.sessionGeneration,
      serverFollowupId: receipt.serverId,
      syncedAt: receipt.syncedAt,
      photoRemoteUrl: resolvedPhotoUrl,
      thumbnailPath: generatedThumbPath,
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
    final claimLogoutEpoch = _claimLogoutEpochs.remove(claim.leaseId);
    if (!await _isActiveSession(
      claim.item.userId,
      claim.sessionGeneration,
      claimLogoutEpoch: claimLogoutEpoch,
    )) {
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
    final claimLogoutEpoch = _claimLogoutEpochs.remove(claim.leaseId);
    if (!await _isActiveSession(
      claim.item.userId,
      claim.sessionGeneration,
      claimLogoutEpoch: claimLogoutEpoch,
    )) {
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
    final claimLogoutEpoch = _claimLogoutEpochs.remove(claim.leaseId);
    if (!await _isActiveSession(
      claim.item.userId,
      claim.sessionGeneration,
      claimLogoutEpoch: claimLogoutEpoch,
      allowExpiredRelease: true,
    )) {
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

  @override
  Future<int> countFailed(String userId) => _local.countFailed(userId);

  @override
  Future<bool> requeueFailed(String userId, String clientUuid) =>
      _local.requeueFailed(userId, clientUuid, now: _now());
}
