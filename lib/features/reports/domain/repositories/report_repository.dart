import '../models/report.dart';
import '../models/sync_status.dart';

abstract interface class ReportSending {
  Stream<Object?> get queueChanges;
  Future<String> activeAccount();
  Future<int> sendReports(
    String account,
    Set<String> selectedFailed, {
    required bool includeDrafts,
  });
}

abstract interface class ReportRestoring {
  Future<String?> restoreHistoryPage({String? cursor});
  Future<Map<String, String>?> activeAuthHeaders();
}

abstract interface class ReportRepository {
  Future<Report> createReport([ReportContent content = const ReportContent()]);
  Future<void> submitReport(ReportContent content, {String? reportId});
  Future<Report?> getReportById(String reportId);
  Future<List<Report>> getReportsByUser();
  Future<List<Report>> getReportsByStatus(SyncStatus status);

  Future<bool> updateReport(String reportId, ReportContent content);
  Future<bool> deleteReport(String reportId);
  Future<int> countUnsentReports();
  Future<void> clearUserData();
}
