import '../../../reports/domain/models/sync_status.dart';
import 'road_condition.dart';

/// Editable fields of a followup draft. A null value clears that field on save.
class FollowupContent {
  const FollowupContent({
    this.roadCondition,
    this.note,
    this.photoLocalPath,
    this.thumbnailPath,
    this.photoSizeBytes,
  });

  final RoadCondition? roadCondition;
  final String? note;
  final String? photoLocalPath;
  final String? thumbnailPath;
  final int? photoSizeBytes;
}

class Followup {
  const Followup({
    required this.followupId,
    required this.serverReportId,
    this.serverFollowupId,
    required this.userId,
    this.displayName,
    this.content = const FollowupContent(),
    this.photoRemoteUrl,
    this.syncStatus = SyncStatus.draft,
    required this.createdAt,
    required this.updatedAt,
    this.syncedAt,
    this.cachedAt,
    this.retryCount = 0,
    this.lastAttemptAt,
    this.nextRetryAt,
    this.lastErrorMessage,
  });

  final String followupId;
  final String serverReportId;
  final String? serverFollowupId;
  final String userId;
  final String? displayName;
  final FollowupContent content;
  final String? photoRemoteUrl;
  final SyncStatus syncStatus;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? syncedAt;
  final DateTime? cachedAt;
  final int retryCount;
  final DateTime? lastAttemptAt;
  final DateTime? nextRetryAt;
  final String? lastErrorMessage;

  bool isOwnedBy(String accountUserId) => userId == accountUserId;

  // Cache publik (cachedAt != null) bersifat read-only meski milik akun aktif.
  bool canModifyBy(String accountUserId) =>
      isOwnedBy(accountUserId) &&
      cachedAt == null &&
      (syncStatus == SyncStatus.draft ||
          syncStatus == SyncStatus.gagalTerkirim);
}
