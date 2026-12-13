import 'dart:typed_data';

import '../../../../core/contracts/contracts.dart';
import '../models/followup.dart';

abstract interface class FollowupRepository {
  Future<Followup> createDraft(
    String serverReportId, [
    FollowupContent content = const FollowupContent(),
  ]);

  Future<Followup> submitFollowup(
    String serverReportId,
    FollowupContent content, {
    String? followupId,
  });

  Future<Followup?> getFollowupById(String followupId);

  Future<List<Followup>> getFollowupsByUser();

  Future<List<Followup>> getFollowupsByStatus(SyncStatus status);

  Future<bool> updateFollowup(String followupId, FollowupContent content);

  Future<bool> deleteFollowup(String followupId);

  Future<({String path, int sizeBytes})> prepareAndPersistPhoto(
    Uint8List bytes,
  );

  Future<QuotaUsage> getUnsentUsage(String userId);
}
