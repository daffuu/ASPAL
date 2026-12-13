import '../models/timeline_models.dart';

abstract interface class TimelineRepository {
  Future<TimelinePage> fetchTimeline({
    TimelineFilter filter = const TimelineFilter(),
    String? cursor,
    int limit = 10,
  });

  Future<ReportPublicDetail?> fetchReportDetail(String serverReportId);

  Future<DateTime?> getLastFeedSyncAt();
}
