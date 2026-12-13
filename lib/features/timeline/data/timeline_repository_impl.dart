import '../../../core/contracts/contracts.dart';
import '../domain/models/feed_post.dart';
import '../domain/models/followup.dart';
import '../domain/models/road_condition.dart';
import '../domain/models/timeline_models.dart';
import '../domain/repositories/timeline_repository.dart';
import 'feed_local_data_source.dart';
import 'timeline_mapper.dart';
import 'timeline_watermark_store.dart';

class TimelineRepositoryImpl implements TimelineRepository {
  TimelineRepositoryImpl({
    required this._local,
    required this._api,
    required this._session,
    required this._watermarks,
    this.reportHistory,
    this.mediaBaseUrl,
    DateTime Function()? now,
  }) : _now = now ?? (() => DateTime.now().toUtc());

  final FeedLocalDataSource _local;
  final ApiClient _api;
  final SessionPort _session;
  final TimelineWatermarkStore _watermarks;
  final HistoryPort? reportHistory;
  final String? mediaBaseUrl;
  final DateTime Function() _now;

  static const int _maxPageSize = 10;

  Future<String> _requireUserId() async {
    final current = await _session.currentSession();
    if (current == null || !current.isAuthenticated || current.userId.isEmpty) {
      throw StateError('Tidak ada sesi aktif');
    }
    return current.userId;
  }

  @override
  Future<TimelinePage> fetchTimeline({
    TimelineFilter filter = const TimelineFilter(),
    String? cursor,
    int limit = _maxPageSize,
  }) async {
    final userId = await _requireUserId();
    final pageLimit = limit.clamp(1, _maxPageSize);
    final query = <String, String>{
      'limit': '$pageLimit',
      'cursor': ?cursor,
      ...filter.toQueryParams(),
    };

    try {
      final response = await _api.request(
        'GET',
        '/reports',
        query: query,
        auth: true,
      );
      final now = _now().toUtc();
      final rawItems = response.data?['items'];
      final posts = <FeedPost>[];
      if (rawItems is List) {
        for (final entry in rawItems) {
          if (entry is Map) {
            posts.add(
              feedPostFromApiJson(
                Map<String, Object?>.from(entry),
                cachedAt: now,
                mediaBaseUrl: mediaBaseUrl,
              ),
            );
          }
        }
      }
      await _local.upsertPosts(userId, posts);
      await _watermarks.setLastFeedSyncAt(userId, now);
      return TimelinePage(
        items: posts,
        nextCursor: response.data?['next_cursor'] as String?,
        fromCache: false,
        lastSyncedAt: now,
      );
    } on ApiFailure catch (error) {
      // Hanya halaman pertama yang jatuh kembali ke cache saat offline/gangguan sementara.
      if (!error.isTransient || cursor != null) rethrow;
      final cached = await _local.listPosts(
        userId,
        category: filter.category,
        severity: filter.severity,
        roadCondition: filter.roadCondition,
        limit: pageLimit,
      );
      final lastSync =
          await _watermarks.getLastFeedSyncAt(userId) ??
          await _local.getLatestCachedAt(userId);
      return TimelinePage(
        items: cached,
        nextCursor: null,
        fromCache: true,
        lastSyncedAt: lastSync,
      );
    }
  }

  @override
  Future<ReportPublicDetail?> fetchReportDetail(String serverReportId) async {
    final userId = await _requireUserId();
    try {
      final detailResp = await _api.request(
        'GET',
        '/reports/$serverReportId',
        auth: true,
      );
      final data = detailResp.data;
      if (data == null) return null;
      final now = _now().toUtc();
      final post = feedPostFromApiJson(
        Map<String, Object?>.from(data),
        cachedAt: now,
        mediaBaseUrl: mediaBaseUrl,
      );

      List<dynamic>? rawFollowups;
      var authoritativeFollowups = false;
      if (data['followups'] is List) {
        rawFollowups = data['followups'] as List;
        authoritativeFollowups = true;
      } else {
        final followupsResp = await _api.request(
          'GET',
          '/reports/$serverReportId/followups',
          auth: true,
        );
        final items = followupsResp.data?['items'];
        if (items is List) {
          rawFollowups = items;
          final nextCursor = followupsResp.data?['next_cursor'];
          authoritativeFollowups =
              nextCursor == null ||
              (nextCursor is String && nextCursor.isEmpty);
        }
      }

      final serverFollowups = <Followup>[];
      if (rawFollowups != null) {
        for (final entry in rawFollowups) {
          if (entry is Map) {
            serverFollowups.add(
              followupFromApiJson(
                Map<String, Object?>.from(entry),
                cachedAt: now,
                mediaBaseUrl: mediaBaseUrl,
              ),
            );
          }
        }
      }

      await _local.upsertPosts(userId, [post]);
      if (authoritativeFollowups) {
        await _local.reconcileCachedFollowups(
          userId,
          serverReportId,
          serverFollowups,
        );
      } else {
        await _local.upsertCachedFollowups(userId, serverFollowups);
      }
      final merged = await _local.listPublicFollowups(userId, serverReportId);
      final enrichedPost = await _attachOwnedThumbnailIfMissing(userId, post);
      return ReportPublicDetail(
        post: enrichedPost,
        followups: merged,
        fromCache: false,
        lastSyncedAt: now,
      );
    } on ApiFailure catch (error) {
      if (!error.isTransient) rethrow;
      final cachedFollowups = await _local.listPublicFollowups(
        userId,
        serverReportId,
      );
      var cachedPost = await _local.getPostByServerId(userId, serverReportId);
      if (cachedPost == null) {
        final fallback = await _findLocalReportFallback(userId, serverReportId);
        if (fallback == null) return null;
        cachedPost = fallback.followupCount < cachedFollowups.length
            ? _copyPost(fallback, followupCount: cachedFollowups.length)
            : fallback;
      } else {
        cachedPost = await _attachOwnedThumbnailIfMissing(userId, cachedPost);
      }
      return ReportPublicDetail(
        post: cachedPost,
        followups: cachedFollowups,
        fromCache: true,
        lastSyncedAt: cachedPost.cachedAt,
      );
    }
  }

  Future<FeedPost?> _findLocalReportFallback(
    String userId,
    String serverReportId,
  ) async {
    final fromDb = await _local.getOwnedReportPostByServerId(
      userId,
      serverReportId,
      mediaBaseUrl: mediaBaseUrl,
    );
    if (fromDb != null) return fromDb;

    final history = reportHistory;
    if (history == null) return null;
    final items = await history.listLocal(userId);
    for (final item in items) {
      if (item.serverId == serverReportId) {
        final timestamp = item.timestamp.toUtc();
        final title = item.title?.trim();
        return FeedPost(
          serverReportId: serverReportId,
          userId: userId,
          displayName: 'Anda',
          category: (title != null && title.isNotEmpty)
              ? title
              : 'Laporan Kerusakan',
          severity: '',
          description: item.subtitle,
          latitude: 0,
          longitude: 0,
          roadCondition: RoadCondition.masihRusak,
          createdAt: timestamp,
          cachedAt: timestamp,
        );
      }
    }
    return null;
  }

  Future<FeedPost> _attachOwnedThumbnailIfMissing(
    String userId,
    FeedPost post,
  ) async {
    if (post.userId != userId ||
        (post.thumbnailPath != null && post.thumbnailPath!.trim().isNotEmpty)) {
      return post;
    }
    final owned = await _local.getOwnedReportPostByServerId(
      userId,
      post.serverReportId,
      mediaBaseUrl: mediaBaseUrl,
    );
    final thumb = owned?.thumbnailPath?.trim();
    if (thumb == null || thumb.isEmpty) return post;
    return _copyPost(post, thumbnailPath: thumb);
  }

  FeedPost _copyPost(
    FeedPost post, {
    String? thumbnailPath,
    int? followupCount,
  }) => FeedPost(
    serverReportId: post.serverReportId,
    userId: post.userId,
    displayName: post.displayName,
    category: post.category,
    severity: post.severity,
    description: post.description,
    regionName: post.regionName,
    latitude: post.latitude,
    longitude: post.longitude,
    photoUrl: post.photoUrl,
    thumbnailUrl: post.thumbnailUrl,
    thumbnailPath: thumbnailPath ?? post.thumbnailPath,
    roadCondition: post.roadCondition,
    followupCount: followupCount ?? post.followupCount,
    createdAt: post.createdAt,
    cachedAt: post.cachedAt,
  );

  @override
  Future<DateTime?> getLastFeedSyncAt() async {
    final userId = await _requireUserId();
    return await _watermarks.getLastFeedSyncAt(userId) ??
        await _local.getLatestCachedAt(userId);
  }
}
