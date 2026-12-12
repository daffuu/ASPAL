import '../models/timeline_models.dart';

/// Kontrak domain baca timeline publik, filter, cache offline, dan detail kronologis (FR-21 s.d. FR-24).
abstract interface class TimelineRepository {
  Future<TimelinePage> fetchTimeline({
    TimelineFilter filter = const TimelineFilter(),
    String? cursor,
    int limit = 10,
  });

  Future<ReportPublicDetail?> fetchReportDetail(String serverReportId);

  Future<DateTime?> getLastFeedSyncAt();
}
