export 'data/combined_history_service.dart';
export 'data/feed_local_data_source.dart';
export 'data/followup_account_data_adapter.dart';
export 'data/followup_history_adapter.dart';
export 'data/followup_local_data_source.dart';
export 'data/followup_queue_adapter.dart';
export 'data/followup_repository_impl.dart';
export 'data/followup_update_checker.dart';
export 'data/timeline_mapper.dart';
export 'data/timeline_migration_v3.dart';
export 'data/timeline_repository_impl.dart';
export 'data/timeline_watermark_store.dart';
export 'domain/models/feed_post.dart';
export 'domain/models/followup.dart';
export 'domain/models/followup_validation.dart';
export 'domain/models/road_condition.dart';
export 'domain/models/timeline_models.dart';
export 'domain/repositories/followup_repository.dart';
export 'domain/repositories/timeline_repository.dart';
export 'presentation/combined_history_screen.dart';
export 'presentation/followup_form_screen.dart';
export 'presentation/public_report_detail_screen.dart';
export 'presentation/timeline_tab.dart';
export 'presentation/timeline_widgets.dart';

import '../../core/contracts/contracts.dart';
import '../../core/database/app_database.dart';
import '../reports/data/report_photos.dart';
import 'data/combined_history_service.dart';
import 'data/feed_local_data_source.dart';
import 'data/followup_account_data_adapter.dart';
import 'data/followup_history_adapter.dart';
import 'data/followup_local_data_source.dart';
import 'data/followup_queue_adapter.dart';
import 'data/followup_repository_impl.dart';
import 'data/followup_update_checker.dart';
import 'data/timeline_repository_impl.dart';
import 'data/timeline_watermark_store.dart';
import 'domain/repositories/followup_repository.dart';
import 'domain/repositories/timeline_repository.dart';

/// Titik wiring tunggal Modul 4 (Daffa) untuk integrator:
/// - Daftarkan `migrateV3` pada `AppDatabase` setelah `migrateV2` (Hasyfi).
/// - Pasang `followupQuotaItems` ke `ReportsModule(..., followups: followupQuotaItems)`.
/// - Daftarkan `queueAdapter` ke Sync Engine, `accountDataAdapter` ke Auth/Logout,
///   dan `updateChecker` ke scheduler periodik.
class TimelineModule {
  TimelineModule({
    required AppDatabase database,
    required ApiClient api,
    required SessionPort session,
    required StorageQuotaPort quota,
    required SyncPort sync,
    required NotificationPort notifier,
    HistoryPort? reportHistory,
    List<AccountDataPort> extraAccountDataPorts = const [],
    Future<int> Function(String userId)? enqueueReportDrafts,
    String? mediaBaseUrl,
    ReportPhotos photos = const ReportPhotos(),
    DateTime Function()? now,
  }) : this._(
         feedLocal: FeedLocalDataSource(() => database.database),
         followupLocal: FollowupLocalDataSource(() => database.database),
         watermarks: TimelineWatermarkStore(() => database.database),
         api: api,
         session: session,
         quota: quota,
         sync: sync,
         notifier: notifier,
         reportHistory: reportHistory,
         extraAccountDataPorts: extraAccountDataPorts,
         enqueueReportDrafts: enqueueReportDrafts,
         mediaBaseUrl: mediaBaseUrl,
         photos: photos,
         now: now,
       );

  TimelineModule._({
    required this.feedLocal,
    required this.followupLocal,
    required this.watermarks,
    required ApiClient api,
    required SessionPort session,
    required StorageQuotaPort quota,
    required SyncPort sync,
    required NotificationPort notifier,
    HistoryPort? reportHistory,
    required List<AccountDataPort> extraAccountDataPorts,
    Future<int> Function(String userId)? enqueueReportDrafts,
    String? mediaBaseUrl,
    required ReportPhotos photos,
    DateTime Function()? now,
  }) : timelineRepository = TimelineRepositoryImpl(
         local: feedLocal,
         api: api,
         session: session,
         watermarks: watermarks,
         reportHistory: reportHistory,
         mediaBaseUrl: mediaBaseUrl,
         now: now,
       ),
       followupRepository = FollowupRepositoryImpl(
         local: followupLocal,
         session: session,
         quota: quota,
         sync: sync,
         photos: photos,
         now: now,
       ),
       queueAdapter = FollowupQueueAdapter(
         local: followupLocal,
         feed: feedLocal,
         session: session,
         photos: photos,
         mediaBaseUrl: mediaBaseUrl,
         now: now,
       ),
       historyAdapter = FollowupHistoryAdapter(
         local: followupLocal,
         api: api,
         session: session,
         mediaBaseUrl: mediaBaseUrl,
         now: now,
       ),
       accountDataAdapter = FollowupAccountDataAdapter(
         followups: followupLocal,
         feed: feedLocal,
         watermarks: watermarks,
       ),
       updateChecker = FollowupUpdateChecker(
         api: api,
         feed: feedLocal,
         notifier: notifier,
         watermarks: watermarks,
         mediaBaseUrl: mediaBaseUrl,
         now: now,
       ) {
    combinedHistory = reportHistory == null
        ? null
        : CombinedHistoryService(
            reportHistory: reportHistory,
            followupHistory: historyAdapter,
            session: session,
            sync: sync,
            accountDataPorts: [...extraAccountDataPorts, accountDataAdapter],
            enqueueReportDrafts: enqueueReportDrafts,
            enqueueFollowupDrafts: (userId) =>
                followupLocal.enqueueValidDrafts(userId, now: now?.call()),
          );
  }

  final FeedLocalDataSource feedLocal;
  final FollowupLocalDataSource followupLocal;
  final TimelineWatermarkStore watermarks;
  final TimelineRepository timelineRepository;
  final FollowupRepository followupRepository;
  final QueueAdapter queueAdapter;
  final HistoryPort historyAdapter;
  final FollowupAccountDataAdapter accountDataAdapter;
  final UpdateCheckPort updateChecker;
  late final CombinedHistoryService? combinedHistory;
}
