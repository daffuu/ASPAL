import '../../../core/contracts/ports.dart';
import '../../auth/domain/repositories/account_local_data_gateway.dart';
import 'report_local_data_source.dart';

class ReportLocalDataGateway
    implements AccountLocalDataGateway, AccountDataPort {
  const ReportLocalDataGateway(this._local);
  final ReportLocalDataSource _local;

  @override
  Future<int> getUnsentItemCount(String userId) => _local.countUnsent(userId);
  @override
  Future<void> clearUserData(String userId) => _local.clearUserData(userId);

  @override
  Future<int> countUnsent(String userId) => _local.countUnsent(userId);
  @override
  Future<void> clearAccount(String userId) => _local.clearUserData(userId);
}
