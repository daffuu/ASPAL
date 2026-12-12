import '../../../core/contracts/contracts.dart';
import '../domain/models/feed_post.dart';
import '../domain/models/followup.dart';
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
    this.mediaBaseUrl,
    DateTime Function()? now,
  }) : _now = now ?? (() => DateTime.now().toUtc());

  final FeedLocalDataSource _local;
  final ApiClient _api;
  final SessionPort _session;
  final TimelineWatermarkStore _watermarks;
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

      final rawFollowups = data['followups'] is List
          ? data['followups'] as List
          : (await _api.request(
                  'GET',
                  '/reports/$serverReportId/followups',
                  auth: true,
                )).data?['items']
                as List?;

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
      await _local.upsertCachedFollowups(userId, serverFollowups);
      final merged = await _local.listPublicFollowups(userId, serverReportId);
      return ReportPublicDetail(
        post: post,
        followups: merged,
        fromCache: false,
        lastSyncedAt: now,
      );
    } on ApiFailure catch (error) {
      if (!error.isTransient) rethrow;
      final cachedPost = await _local.getPostByServerId(userId, serverReportId);
      if (cachedPost == null) return null;
      final cachedFollowups = await _local.listPublicFollowups(
        userId,
        serverReportId,
      );
      return ReportPublicDetail(
        post: cachedPost,
        followups: cachedFollowups,
        fromCache: true,
        lastSyncedAt: cachedPost.cachedAt,
      );
    }
  }

  @override
  Future<DateTime?> getLastFeedSyncAt() async {
    final userId = await _requireUserId();
    return await _watermarks.getLastFeedSyncAt(userId) ??
        await _local.getLatestCachedAt(userId);
  }
}
