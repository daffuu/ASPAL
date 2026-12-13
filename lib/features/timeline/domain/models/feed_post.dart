import 'road_condition.dart';

class FeedPost {
  const FeedPost({
    required this.serverReportId,
    required this.userId,
    required this.displayName,
    required this.category,
    required this.severity,
    this.description,
    this.regionName,
    required this.latitude,
    required this.longitude,
    this.photoUrl,
    this.thumbnailUrl,
    this.thumbnailPath,
    this.roadCondition = RoadCondition.masihRusak,
    this.followupCount = 0,
    required this.createdAt,
    required this.cachedAt,
  });

  final String serverReportId;
  final String userId;
  final String displayName;
  final String category;
  final String severity;
  final String? description;
  final String? regionName;
  final double latitude;
  final double longitude;
  final String? photoUrl;
  final String? thumbnailUrl;
  final String? thumbnailPath;
  final RoadCondition roadCondition;
  final int followupCount;
  final DateTime createdAt;
  final DateTime cachedAt;
}
