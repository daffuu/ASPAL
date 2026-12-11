import '../../core/database/app_database.dart';
import '../../core/contracts/ports.dart';
import 'data/report_history_adapter.dart';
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
  }) : this._(
         ReportLocalDataSource(
           database,
           quota: ReportQuota(database, followups: followups),
         ),
         auth,
         sync,
         api,
       );

  ReportsModule._(
    ReportLocalDataSource local,
    TokenProvider auth,
    SyncPort? sync,
    ApiClient? api,
  ) : this._wired(
        local,
        auth,
        sync,
        ReportHistoryAdapter(local, auth: auth, api: api),
      );

  ReportsModule._wired(
    ReportLocalDataSource local,
    TokenProvider auth,
    SyncPort? sync,
    ReportHistoryAdapter historyAdapter,
  ) : quota = local.quota,
      history = historyAdapter,
      repository = ReportRepositoryImpl(
        local,
        auth,
        sync: sync,
        history: historyAdapter,
      ),
      gateway = ReportLocalDataGateway(local);

  final ReportRepository repository;
  final StorageQuotaPort quota;
  final HistoryPort history;
  final ReportLocalDataGateway gateway;
}
