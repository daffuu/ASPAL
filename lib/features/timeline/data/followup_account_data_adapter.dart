import '../../../core/contracts/contracts.dart';
import 'feed_local_data_source.dart';
import 'followup_local_data_source.dart';
import 'timeline_watermark_store.dart';

/// Adapter cleanup dan hitung antrean akun milik Modul 4 (Daffa).
/// Memenuhi kontrak P0 (`AccountDataPort`) sekaligus gateway Auth (`AccountLocalDataGateway`).
class FollowupAccountDataAdapter
    implements AccountDataPort, AccountLocalDataGateway {
  const FollowupAccountDataAdapter({
    required this._followups,
    required this._feed,
    this._watermarks,
  });

  final FollowupLocalDataSource _followups;
  final FeedLocalDataSource _feed;
  final TimelineWatermarkStore? _watermarks;

  @override
  Future<int> countUnsent(String userId) => _followups.countUnsent(userId);

  @override
  Future<int> getUnsentItemCount(String userId) => countUnsent(userId);

  @override
  Future<void> clearAccount(String userId) async {
    await _followups.clearUserData(userId);
    await _feed.clearAccountCache(userId);
    await _watermarks?.clearUser(userId);
  }

  @override
  Future<void> clearUserData(String userId) => clearAccount(userId);
}
