import '../../../core/contracts/contracts.dart';
import '../domain/models/road_condition.dart';
import 'feed_local_data_source.dart';
import 'timeline_mapper.dart';
import 'timeline_watermark_store.dart';

/// Pemeriksa pembaruan tindak lanjut baru untuk laporan milik akun (FR-28 / UpdateCheckPort).
class FollowupUpdateChecker implements UpdateCheckPort {
  FollowupUpdateChecker({
    required this._api,
    required this._feed,
    required this._notifier,
    required this._watermarks,
    this.mediaBaseUrl,
    DateTime Function()? now,
  }) : _now = now ?? (() => DateTime.now().toUtc());

  final ApiClient _api;
  final FeedLocalDataSource _feed;
  final NotificationPort _notifier;
  final TimelineWatermarkStore _watermarks;
  final String? mediaBaseUrl;
  final DateTime Function() _now;

  static const int _pageLimit = 10;
  static const int _maxPagesPerCheck = 50;

  // Guard single-flight per akun agar pemanggilan foreground + WorkManager yang overlap tidak ganda.
  final Map<String, Future<int>> _inFlight = {};

  @override
  Future<int> checkUpdates(String userId) {
    final active = _inFlight[userId];
    if (active != null) return active;

    final task = _runCheck(userId);
    _inFlight[userId] = task;
    return task.whenComplete(() {
      if (identical(_inFlight[userId], task)) {
        _inFlight.remove(userId);
      }
    });
  }

  Future<int> _runCheck(String userId) async {
    final initialized = await _watermarks.isFollowupInitialized(userId);
    var cursor = await _watermarks.getFollowupCursor(userId);
    final now = _now().toUtc();
    final seenIds = <String>{};
    var notifiedCount = 0;

    for (var page = 0; page < _maxPagesPerCheck; page++) {
      final response = await _api.request(
        'GET',
        '/me/followup-updates',
        query: {'limit': '$_pageLimit', 'cursor': ?cursor},
        auth: true,
      );

      final rawItems = response.data?['items'];
      final events = <Map<String, Object?>>[
        if (rawItems is List)
          for (final entry in rawItems)
            if (entry is Map) Map<String, Object?>.from(entry),
      ];

      final latestEventId = events.isEmpty
          ? null
          : _extractEventId(events.last);
      final nextCursor =
          (response.data?['next_cursor'] as String?) ?? latestEventId ?? cursor;

      if (initialized) {
        for (final event in events) {
          final eventId = _extractEventId(event);
          if (eventId == null || !seenIds.add(eventId)) continue;

          final ownerId = event['report_owner_user_id'] as String?;
          if (ownerId != null && ownerId != userId) continue;

          final actorId =
              (event['actor_user_id'] ?? event['user_id']) as String?;
          if (actorId == userId) continue;

          await _refreshLocalCache(userId, event, now);

          final conditionRaw = event['road_condition'] as String?;
          final conditionLabel = conditionRaw == null
              ? null
              : RoadCondition.fromDatabase(conditionRaw).label;
          final actorName =
              (event['display_name'] as String?) ?? 'Pengguna lain';
          final serverReportId = event['server_report_id'] as String?;

          try {
            final sent = await _notifier.notify(eventId, {
              'event_id': eventId,
              'server_report_id': serverReportId,
              'server_followup_id': event['server_followup_id'],
              'target_user_id': userId,
              'actor_user_id': actorId,
              'road_condition': conditionRaw,
              'title': 'Tindak Lanjut Baru',
              'body': conditionLabel == null
                  ? '$actorName menambahkan tindak lanjut baru.'
                  : '$actorName memperbarui kondisi jalan: $conditionLabel.',
            });
            if (sent) notifiedCount++;
          } catch (_) {
            // Izin notifikasi ditolak atau error plugin tidak boleh menggagalkan pembaruan watermark.
          }
        }
      }

      final cursorAdvanced = nextCursor != null && nextCursor != cursor;
      cursor = nextCursor;

      // Simpan watermark setelah halaman selesai diproses.
      await _watermarks.saveFollowupCursor(
        userId,
        cursor: cursor,
        checkedAt: now,
      );

      if (events.length < _pageLimit || !cursorAdvanced) {
        break;
      }
    }

    return initialized ? notifiedCount : 0;
  }

  String? _extractEventId(Map<String, Object?> event) {
    final raw =
        event['event_id'] ??
        event['server_followup_id'] ??
        event['followup_id'];
    final id = raw?.toString().trim();
    return (id == null || id.isEmpty) ? null : id;
  }

  Future<void> _refreshLocalCache(
    String userId,
    Map<String, Object?> event,
    DateTime now,
  ) async {
    final serverReportId = event['server_report_id'] as String?;
    final conditionRaw = event['road_condition'] as String?;
    if (serverReportId != null && conditionRaw != null) {
      await _feed.updateRoadCondition(
        userId,
        serverReportId,
        RoadCondition.fromDatabase(conditionRaw),
        followupCount: (event['followup_count'] as num?)?.toInt(),
      );
    }

    final followupId =
        (event['followup_id'] ?? event['server_followup_id']) as String?;
    final actorId = (event['actor_user_id'] ?? event['user_id']) as String?;
    if (followupId != null &&
        serverReportId != null &&
        actorId != null &&
        conditionRaw != null &&
        event['created_at'] is String) {
      final cachedFollowup = followupFromApiJson(
        {...event, 'followup_id': followupId, 'user_id': actorId},
        cachedAt: now,
        mediaBaseUrl: mediaBaseUrl,
      );
      await _feed.upsertCachedFollowups(userId, [cachedFollowup]);
    }
  }
}
