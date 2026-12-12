import '../../core/database/app_database.dart';
import '../../core/contracts/ports.dart';
import 'data/report_history_adapter.dart';
import 'data/report_photos.dart';
import 'data/report_queue_adapter.dart';
import 'data/report_quota.dart';
import '../auth/domain/repositories/token_provider.dart';
import 'data/report_local_data_gateway.dart';
import 'data/report_local_data_source.dart';
import 'data/report_repository_impl.dart';
import 'domain/repositories/report_repository.dart';

class ReportsModule {
  ReportsModule(
    AppDatabase database,
    TokenProvider auth, {
    SyncPort? sync,
    FollowupQuotaProvider? followups,
    ApiClient? api,
    SessionPort? sessions,
    String? mediaBaseUrl,
    ReportPhotos photos = const ReportPhotos(),
  }) : this._(
         database,
         ReportLocalDataSource(
           database,
           quota: ReportQuota(database, followups: followups),
           photos: photos,
         ),
         auth,
         sync,
         api,
         sessions,
         mediaBaseUrl,
       );

  ReportsModule._(
    AppDatabase database,
    ReportLocalDataSource local,
    TokenProvider auth,
    SyncPort? sync,
    ApiClient? api,
    SessionPort? sessions,
    String? mediaBaseUrl,
  ) : this._wired(
        database,
        local,
        auth,
        sync,
        sessions,
        mediaBaseUrl,
        ReportHistoryAdapter(
          local,
          auth: auth,
          api: api,
          mediaBaseUrl: mediaBaseUrl,
        ),
      );

  ReportsModule._wired(
    this._database,
    this._local,
    TokenProvider auth,
    SyncPort? sync,
    SessionPort? sessions,
    this._mediaBaseUrl,
    ReportHistoryAdapter historyAdapter,
  ) : quota = _local.quota,
      history = historyAdapter,
      queue = sessions == null
          ? null
          : ReportQueueAdapter(
              _database,
              sessions,
              photos: _local.photos,
              mediaBaseUrl: _mediaBaseUrl,
            ),
      repository = ReportRepositoryImpl(
        _local,
        auth,
        sync: sync,
        history: historyAdapter,
      ),
      gateway = ReportLocalDataGateway(_local);

  final AppDatabase _database;
  final ReportLocalDataSource _local;
  final String? _mediaBaseUrl;
  final ReportRepository repository;
  final StorageQuotaPort quota;
  final HistoryPort history;
  final QueueAdapter? queue;
  final ReportLocalDataGateway gateway;

  /// Mengantrekan semua draft laporan valid milik [userId] ke MENUNGGU_SINYAL.
  /// Mengembalikan jumlah draft yang belum lengkap dan tetap disimpan sebagai DRAFT.
  Future<int> enqueueValidDrafts(String userId) =>
      _local.enqueue(userId, const <String>{}, includeDrafts: true);

  /// Creates a ReportQueueAdapter wired to this module's database and photos.
  QueueAdapter createQueueAdapter(
    SessionPort sessions, {
    DateTime Function() clock = DateTime.now,
  }) => ReportQueueAdapter(
    _database,
    sessions,
    clock: clock,
    photos: _local.photos,
    mediaBaseUrl: _mediaBaseUrl,
  );
}
