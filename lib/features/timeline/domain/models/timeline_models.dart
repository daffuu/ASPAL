import 'feed_post.dart';
import 'followup.dart';
import 'road_condition.dart';

class TimelineFilter {
  const TimelineFilter({this.category, this.severity, this.roadCondition});

  final String? category;
  final String? severity;
  final RoadCondition? roadCondition;

  Map<String, String> toQueryParams() => {
    'category': ?category,
    'severity': ?severity,
    if (roadCondition != null) 'road_condition': roadCondition!.databaseValue,
  };
}

class TimelinePage {
  const TimelinePage({
    required this.items,
    this.nextCursor,
    required this.fromCache,
    this.lastSyncedAt,
  });

  final List<FeedPost> items;
  final String? nextCursor;
  final bool fromCache;
  final DateTime? lastSyncedAt;
}

class ReportPublicDetail {
  const ReportPublicDetail({
    required this.post,
    required this.followups,
    required this.fromCache,
    this.lastSyncedAt,
  });

  final FeedPost post;
  final List<Followup> followups;
  final bool fromCache;
  final DateTime? lastSyncedAt;
}
