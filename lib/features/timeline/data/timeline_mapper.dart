import '../../reports/domain/models/sync_status.dart';
import '../domain/models/feed_post.dart';
import '../domain/models/followup.dart';
import '../domain/models/followup_validation.dart';
import '../domain/models/road_condition.dart';

String _utc(DateTime value) => value.toUtc().toIso8601String();

String? _optionalUtc(DateTime? value) => value?.toUtc().toIso8601String();

DateTime _parseUtc(Object? value) => DateTime.parse(value as String).toUtc();

DateTime? _parseOptionalUtc(Object? value) =>
    value == null ? null : _parseUtc(value);

String? resolveTimelineMediaUrl(Object? raw, {String? mediaBaseUrl}) {
  if (raw is! String) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final parsed = Uri.tryParse(trimmed);
  if (parsed != null && parsed.hasScheme) return trimmed;
  final base = mediaBaseUrl?.trim();
  if (base == null || base.isEmpty) return trimmed;
  final baseUri = Uri.tryParse(base);
  if (baseUri == null) return trimmed;
  return baseUri.resolve(trimmed).toString();
}

Map<String, Object?> feedPostToRow(FeedPost post) => {
  'server_report_id': post.serverReportId,
  'user_id': post.userId,
  'display_name': post.displayName,
  'category': post.category,
  'severity': post.severity,
  'description': post.description,
  'region_name': post.regionName,
  'latitude': post.latitude,
  'longitude': post.longitude,
  'photo_url': post.photoUrl,
  'thumbnail_path': post.thumbnailPath,
  'road_condition': post.roadCondition.databaseValue,
  'followup_count': post.followupCount,
  'created_at': _utc(post.createdAt),
  'cached_at': _utc(post.cachedAt),
};

FeedPost feedPostFromRow(Map<String, Object?> row) => FeedPost(
  serverReportId: row['server_report_id'] as String,
  userId: row['user_id'] as String,
  displayName: row['display_name'] as String,
  category: row['category'] as String,
  severity: row['severity'] as String,
  description: row['description'] as String?,
  regionName: row['region_name'] as String?,
  latitude: (row['latitude'] as num).toDouble(),
  longitude: (row['longitude'] as num).toDouble(),
  photoUrl: row['photo_url'] as String?,
  thumbnailPath: row['thumbnail_path'] as String?,
  roadCondition: RoadCondition.fromDatabaseOrDefault(
    row['road_condition'] as String?,
  ),
  followupCount: (row['followup_count'] as num?)?.toInt() ?? 0,
  createdAt: _parseUtc(row['created_at']),
  cachedAt: _parseUtc(row['cached_at']),
);

FeedPost feedPostFromApiJson(
  Map<String, Object?> json, {
  DateTime? cachedAt,
  String? mediaBaseUrl,
}) => FeedPost(
  serverReportId: json['server_report_id'] as String,
  userId: json['user_id'] as String,
  displayName: json['display_name'] as String,
  category: json['category'] as String,
  severity: (json['severity'] as String?) ?? '',
  description: json['description'] as String?,
  regionName: json['region_name'] as String?,
  latitude: (json['latitude'] as num).toDouble(),
  longitude: (json['longitude'] as num).toDouble(),
  photoUrl: resolveTimelineMediaUrl(
    json['photo_url'] ?? json['photo_remote_url'] ?? json['thumbnail_url'],
    mediaBaseUrl: mediaBaseUrl,
  ),
  thumbnailUrl: resolveTimelineMediaUrl(
    json['thumbnail_url'],
    mediaBaseUrl: mediaBaseUrl,
  ),
  thumbnailPath: json['thumbnail_path'] as String?,
  roadCondition: RoadCondition.fromDatabaseOrDefault(
    json['road_condition'] as String?,
  ),
  followupCount: (json['followup_count'] as num?)?.toInt() ?? 0,
  createdAt: _parseUtc(json['created_at']),
  cachedAt: (cachedAt ?? DateTime.now()).toUtc(),
);

Map<String, Object?> followupContentToRow(FollowupContent content) => {
  'road_condition': content.roadCondition?.databaseValue,
  'note': content.note,
  'photo_local_path': content.photoLocalPath,
  'thumbnail_path': content.thumbnailPath,
  'photo_size_bytes': content.photoSizeBytes,
};

Map<String, Object?> followupToRow(Followup followup) => {
  ...followupContentToRow(followup.content),
  'followup_id': followup.followupId,
  'server_report_id': followup.serverReportId,
  'server_followup_id': followup.serverFollowupId,
  'user_id': followup.userId,
  'display_name': followup.displayName,
  'photo_remote_url': followup.photoRemoteUrl,
  'sync_status': followup.syncStatus.databaseValue,
  'created_at': _utc(followup.createdAt),
  'updated_at': _utc(followup.updatedAt),
  'synced_at': _optionalUtc(followup.syncedAt),
  'cached_at': _optionalUtc(followup.cachedAt),
  'retry_count': followup.retryCount,
  'last_attempt_at': _optionalUtc(followup.lastAttemptAt),
  'next_retry_at': _optionalUtc(followup.nextRetryAt),
  'last_error_message': followup.lastErrorMessage,
};

Followup followupFromRow(Map<String, Object?> row) => Followup(
  followupId: row['followup_id'] as String,
  serverReportId: row['server_report_id'] as String,
  serverFollowupId: row['server_followup_id'] as String?,
  userId: row['user_id'] as String,
  displayName: row['display_name'] as String?,
  content: FollowupContent(
    roadCondition: row['road_condition'] == null
        ? null
        : RoadCondition.fromDatabase(row['road_condition'] as String),
    note: row['note'] as String?,
    photoLocalPath: row['photo_local_path'] as String?,
    thumbnailPath: row['thumbnail_path'] as String?,
    photoSizeBytes: (row['photo_size_bytes'] as num?)?.toInt(),
  ),
  photoRemoteUrl: row['photo_remote_url'] as String?,
  syncStatus: SyncStatus.fromDatabase(row['sync_status'] as String),
  createdAt: _parseUtc(row['created_at']),
  updatedAt: _parseUtc(row['updated_at']),
  syncedAt: _parseOptionalUtc(row['synced_at']),
  cachedAt: _parseOptionalUtc(row['cached_at']),
  retryCount: (row['retry_count'] as num?)?.toInt() ?? 0,
  lastAttemptAt: _parseOptionalUtc(row['last_attempt_at']),
  nextRetryAt: _parseOptionalUtc(row['next_retry_at']),
  lastErrorMessage: row['last_error_message'] as String?,
);

/// JSON field `data` untuk upload multipart POST /api/v1/reports/{id}/followups.
/// Server mengambil user_id dari Bearer token, jadi sengaja tidak dikirim di body.
Map<String, Object?> followupToUploadJson(Followup followup) {
  validateFollowupSubmission(followup.serverReportId, followup.content);
  return {
    'followup_id': followup.followupId,
    'server_report_id': followup.serverReportId,
    'road_condition': followup.content.roadCondition!.databaseValue,
    if (followup.content.note != null) 'note': followup.content.note,
    'created_at': _utc(followup.createdAt),
  };
}

Followup followupFromApiJson(
  Map<String, Object?> json, {
  required DateTime cachedAt,
  String? mediaBaseUrl,
}) {
  final createdAt = _parseUtc(json['created_at']);
  final syncedAt = _parseOptionalUtc(json['synced_at']);
  final updatedAt =
      _parseOptionalUtc(json['updated_at']) ?? syncedAt ?? createdAt;
  return Followup(
    followupId: json['followup_id'] as String,
    serverReportId: json['server_report_id'] as String,
    serverFollowupId: json['server_followup_id'] as String?,
    userId: json['user_id'] as String,
    displayName: json['display_name'] as String?,
    content: FollowupContent(
      roadCondition: RoadCondition.fromDatabase(
        json['road_condition'] as String,
      ),
      note: json['note'] as String?,
      thumbnailPath: json['thumbnail_path'] as String?,
    ),
    photoRemoteUrl: resolveTimelineMediaUrl(
      json['photo_remote_url'] ?? json['photo_url'] ?? json['thumbnail_url'],
      mediaBaseUrl: mediaBaseUrl,
    ),
    syncStatus: SyncStatus.terkirim,
    createdAt: createdAt,
    updatedAt: updatedAt,
    syncedAt: syncedAt,
    cachedAt: cachedAt.toUtc(),
  );
}
