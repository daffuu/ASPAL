import '../../../core/contracts/contracts.dart';

/// Komposisi non-UI Riwayat Saya gabungan (laporan + tindak lanjut) dan indikator antrean (M4-D).
class CombinedHistoryService {
  const CombinedHistoryService({
    required this._reportHistory,
    required this._followupHistory,
    required this._session,
    required this._sync,
    this._accountDataPorts = const [],
  });

  final HistoryPort _reportHistory;
  final HistoryPort _followupHistory;
  final SessionPort _session;
  final SyncPort _sync;
  final List<AccountDataPort> _accountDataPorts;

  Future<String> _requireUserId() async {
    final current = await _session.currentSession();
    if (current == null || !current.isAuthenticated || current.userId.isEmpty) {
      throw StateError('Tidak ada sesi aktif');
    }
    return current.userId;
  }

  Future<List<HistoryItem>> listCombined({
    SyncStatus? status,
    SyncKind? kind,
  }) async {
    final userId = await _requireUserId();
    final combined = <HistoryItem>[];

    if (kind == null || kind == SyncKind.report) {
      combined.addAll(await _reportHistory.listLocal(userId, filter: status));
    }
    if (kind == null || kind == SyncKind.followup) {
      combined.addAll(await _followupHistory.listLocal(userId, filter: status));
    }

    final filtered = status == null
        ? combined
        : combined.where((item) => item.syncStatus == status).toList();
    filtered.sort((a, b) {
      final cmp = b.timestamp.compareTo(a.timestamp);
      return cmp != 0 ? cmp : a.clientUuid.compareTo(b.clientUuid);
    });
    return filtered;
  }

  Future<({String? reportCursor, String? followupCursor})> restoreAll({
    String? reportCursor,
    String? followupCursor,
  }) async {
    final userId = await _requireUserId();
    final nextReport = await _reportHistory.restorePage(
      userId,
      cursor: reportCursor,
    );
    final nextFollowup = await _followupHistory.restorePage(
      userId,
      cursor: followupCursor,
    );
    return (reportCursor: nextReport, followupCursor: nextFollowup);
  }

  Future<HistoryItem?> getDetail(SyncKind kind, String clientUuid) async {
    await _requireUserId();
    return switch (kind) {
      SyncKind.report => _reportHistory.getDetail(clientUuid),
      SyncKind.followup => _followupHistory.getDetail(clientUuid),
    };
  }

  Future<void> retryItem(SyncKind kind, String clientUuid) async {
    await _requireUserId();
    await _sync.retry(kind, clientUuid);
  }

  Future<void> triggerSyncAll() async {
    await _sync.trigger(await _requireUserId());
  }

  Stream<QueueState> get queueStateChanges => _sync.queueStateChanges;

  Future<int> countTotalUnsent() async {
    final userId = await _requireUserId();
    var total = 0;
    for (final port in _accountDataPorts) {
      total += await port.countUnsent(userId);
    }
    return total;
  }
}
