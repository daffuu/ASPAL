import '../../../core/contracts/contracts.dart';

/// Komposisi non-UI Riwayat Saya gabungan (laporan + tindak lanjut) dan indikator antrean (M4-D).
class CombinedHistoryService {
  const CombinedHistoryService({
    required this._reportHistory,
    required this._followupHistory,
    required this._session,
    required this._sync,
    this._accountDataPorts = const [],
    this._enqueueReportDrafts,
    this._enqueueFollowupDrafts,
  });

  final HistoryPort _reportHistory;
  final HistoryPort _followupHistory;
  final SessionPort _session;
  final SyncPort _sync;
  final List<AccountDataPort> _accountDataPorts;
  final Future<int> Function(String userId)? _enqueueReportDrafts;
  final Future<int> Function(String userId)? _enqueueFollowupDrafts;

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
    bool restoreReports = true,
    bool restoreFollowups = true,
  }) async {
    final userId = await _requireUserId();
    String? nextReport = reportCursor;
    String? nextFollowup = followupCursor;
    Object? firstError;

    if (restoreReports) {
      try {
        nextReport = await _reportHistory.restorePage(
          userId,
          cursor: reportCursor,
        );
      } catch (e) {
        firstError ??= e;
      }
    }
    if (restoreFollowups) {
      try {
        nextFollowup = await _followupHistory.restorePage(
          userId,
          cursor: followupCursor,
        );
      } catch (e) {
        firstError ??= e;
      }
    }
    if (firstError != null) {
      Error.throwWithStackTrace(firstError, StackTrace.current);
    }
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

  /// Mengantrekan ulang beberapa item gagal terpilih sekaligus lalu memicu satu
  /// siklus sinkronisasi batch agar notifikasi batch tidak muncul N kali.
  Future<void> retryItems(List<HistoryItem> items) async {
    final userId = await _requireUserId();
    if (items.isEmpty) return;
    if (items.length == 1) {
      final only = items.single;
      await _sync.retry(only.kind, only.clientUuid);
      return;
    }

    var requeuedAny = false;
    Object? firstError;
    StackTrace? firstStack;

    await _sync.pauseAndDrain(userId);
    try {
      for (final item in items) {
        try {
          await _sync.retry(item.kind, item.clientUuid);
          requeuedAny = true;
        } catch (error, stack) {
          firstError ??= error;
          firstStack ??= stack;
        }
      }
    } finally {
      final current = await _session.currentSession();
      if (current != null &&
          current.isAuthenticated &&
          current.userId == userId) {
        await _sync.resume(userId);
      }
    }

    if (requeuedAny) {
      final current = await _session.currentSession();
      if (current != null &&
          current.isAuthenticated &&
          current.userId == userId) {
        await _sync.trigger(userId);
      }
    }

    if (firstError != null) {
      Error.throwWithStackTrace(firstError, firstStack!);
    }
  }

  /// Mengantrekan semua draf valid (laporan + tindak lanjut) lalu memicu sync.
  /// Mengembalikan jumlah draf yang belum lengkap dan dibiarkan tetap DRAFT.
  Future<int> triggerSyncAll() async {
    final userId = await _requireUserId();
    var skipped = 0;
    if (_enqueueReportDrafts != null) {
      skipped += await _enqueueReportDrafts(userId);
    }
    if (_enqueueFollowupDrafts != null) {
      skipped += await _enqueueFollowupDrafts(userId);
    }
    await _sync.trigger(userId);
    return skipped;
  }

  Stream<QueueState> get queueStateChanges => _sync.queueStateChanges;

  Future<int> countTotalUnsent() async {
    final userId = await _requireUserId();
    if (_accountDataPorts.isEmpty) {
      final all = await listCombined();
      return all.where((item) => item.syncStatus != SyncStatus.terkirim).length;
    }
    var total = 0;
    for (final port in _accountDataPorts) {
      total += await port.countUnsent(userId);
    }
    return total;
  }
}
