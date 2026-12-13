import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart' show TileProvider;

import '../../../core/contracts/contracts.dart';
import '../../../screens/my_report_detail.dart';
import '../../../theme/app_theme.dart';
import '../../../widgets/state_views.dart';
import '../../reports/domain/repositories/report_repository.dart';
import '../../reports/presentation/report_presentation.dart';
import '../data/combined_history_service.dart';
import '../domain/repositories/followup_repository.dart';
import '../domain/repositories/timeline_repository.dart';
import 'followup_form_screen.dart';
import 'public_report_detail_screen.dart';
import 'timeline_widgets.dart';

/// Layar Riwayat Saya gabungan (laporan + tindak lanjut) dan indikator antrean (M4-D: FR-17, FR-18, FR-20).
class CombinedHistoryScreen extends StatefulWidget {
  const CombinedHistoryScreen({
    super.key,
    required this.service,
    this.reportRepository,
    this.followupRepository,
    this.timelineRepository,
    this.currentUserId,
    this.mediaBaseUrl,
    this.getAccessToken,
    this.tileProvider,
    this.onOpenItem,
    this.active = true,
  });

  final CombinedHistoryService service;
  final ReportRepository? reportRepository;
  final FollowupRepository? followupRepository;
  final TimelineRepository? timelineRepository;
  final String? currentUserId;
  final String? mediaBaseUrl;
  final Future<String?> Function()? getAccessToken;
  final TileProvider? tileProvider;
  final void Function(HistoryItem item)? onOpenItem;
  final bool active;

  @override
  State<CombinedHistoryScreen> createState() => _CombinedHistoryScreenState();
}

class _CombinedHistoryScreenState extends State<CombinedHistoryScreen> {
  List<HistoryItem> _items = [];
  SyncStatus? _statusFilter;
  SyncKind? _kindFilter;
  bool _loading = true;
  bool _syncing = false;
  bool _restoringMore = false;
  String? _error;
  String? _bannerNotice;
  String? _reportCursor;
  String? _followupCursor;

  int _unsentFallback = 0;
  int _draftCount = 0;
  int _lastSendingCount = 0;
  int _loadSeq = 0;
  bool _openingItem = false;
  QueueState? _queueState;
  StreamSubscription<QueueState>? _queueSub;
  final Map<String, HistoryItem> _selectedFailed = {};

  @override
  void initState() {
    super.initState();
    _subscribeQueue();
    if (widget.active) {
      _loadLocal();
    }
  }

  @override
  void didUpdateWidget(CombinedHistoryScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.service != oldWidget.service) {
      _queueSub?.cancel();
      _queueState = null;
      _lastSendingCount = 0;
      _subscribeQueue();
    }
    if (widget.active &&
        (!oldWidget.active || widget.service != oldWidget.service)) {
      _loadLocal();
    }
  }

  @override
  void dispose() {
    _queueSub?.cancel();
    super.dispose();
  }

  void _subscribeQueue() {
    _queueSub = widget.service.queueStateChanges.listen((state) {
      if (!mounted) return;
      final prevSending = _lastSendingCount;
      _lastSendingCount = state.sendingCount;
      setState(() => _queueState = state);
      final sendingTransitioned =
          (prevSending == 0 && state.sendingCount > 0) ||
          (prevSending > 0 && state.sendingCount == 0);
      if (widget.active &&
          (sendingTransitioned || state.sendingCount == 0) &&
          !_loading) {
        unawaited(_loadLocal(reconcileQueueState: false));
      }
    });
  }

  Future<void> _loadLocal({bool reconcileQueueState = true}) async {
    final seq = ++_loadSeq;
    if (_items.isEmpty) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final results = await Future.wait([
        widget.service.listCombined(),
        widget.service.countTotalUnsent(),
      ]);
      if (!mounted || seq != _loadSeq) return;
      final allItems = results[0] as List<HistoryItem>;
      final unsent = results[1] as int;
      final items = (_statusFilter == null && _kindFilter == null)
          ? allItems
          : allItems
                .where(
                  (i) =>
                      (_kindFilter == null || i.kind == _kindFilter) &&
                      (_statusFilter == null || i.syncStatus == _statusFilter),
                )
                .toList();

      var draftCount = 0;
      var pendingCount = 0;
      var sendingCount = 0;
      var failedCount = 0;
      for (final item in allItems) {
        switch (item.syncStatus) {
          case SyncStatus.draft:
            draftCount++;
          case SyncStatus.menungguSinyal:
            pendingCount++;
          case SyncStatus.mengirim:
            sendingCount++;
          case SyncStatus.gagalTerkirim:
            failedCount++;
          case SyncStatus.terkirim:
            break;
        }
      }

      final visibleFailedIds = items
          .where((i) => i.syncStatus == SyncStatus.gagalTerkirim)
          .map((i) => i.clientUuid)
          .toSet();
      _selectedFailed.removeWhere((key, _) => !visibleFailedIds.contains(key));
      setState(() {
        _items = items;
        _unsentFallback = unsent;
        _draftCount = draftCount;
        if (reconcileQueueState &&
            _queueState != null &&
            _queueState!.sendingCount == 0) {
          _queueState = QueueState(
            pendingCount: pendingCount,
            sendingCount: sendingCount,
            failedCount: failedCount,
          );
        }
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _loading = false;
        _error = formatErrorMessage(
          e,
          fallback: 'Riwayat belum dapat dibaca dari perangkat.',
        );
      });
    }
  }

  Future<void> _refreshFromServer() async {
    try {
      final cursors = await widget.service.restoreAll();
      if (!mounted) return;
      setState(() {
        _reportCursor = cursors.reportCursor;
        _followupCursor = cursors.followupCursor;
        _bannerNotice = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _bannerNotice = formatErrorMessage(
          e,
          fallback: 'Pemulihan dari server gagal. Menampilkan data lokal.',
        );
      });
    }
    await _loadLocal();
  }

  Future<void> _restoreNextPage() async {
    if (_restoringMore || (_reportCursor == null && _followupCursor == null)) {
      return;
    }
    setState(() => _restoringMore = true);
    try {
      final cursors = await widget.service.restoreAll(
        reportCursor: _reportCursor,
        followupCursor: _followupCursor,
        restoreReports: _reportCursor != null,
        restoreFollowups: _followupCursor != null,
      );
      if (!mounted) return;
      setState(() {
        _reportCursor = cursors.reportCursor;
        _followupCursor = cursors.followupCursor;
        _restoringMore = false;
      });
      await _loadLocal();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _restoringMore = false;
        _bannerNotice = formatErrorMessage(
          e,
          fallback: 'Gagal memuat riwayat lebih lama.',
        );
      });
    }
  }

  Future<void> _triggerSyncAll() async {
    if (_syncing) return;
    setState(() {
      _syncing = true;
      _bannerNotice = null;
    });
    try {
      final skipped = await widget.service.triggerSyncAll();
      if (!mounted) return;
      if (skipped > 0) {
        setState(() {
          _bannerNotice =
              '$skipped draf belum lengkap atau lokasinya belum dikonfirmasi dan tetap tersimpan sebagai Draft.';
        });
      }
      await _loadLocal();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _bannerNotice = formatErrorMessage(
          e,
          fallback: 'Gagal memulai sinkronisasi.',
        );
      });
    } finally {
      if (mounted) {
        setState(() => _syncing = false);
      }
    }
  }

  Future<void> _retrySingle(HistoryItem item) async {
    if (_syncing) return;
    setState(() {
      _syncing = true;
      _bannerNotice = null;
    });
    try {
      await widget.service.retryItem(item.kind, item.clientUuid);
      if (!mounted) return;
      _selectedFailed.remove(item.clientUuid);
      await _loadLocal();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _bannerNotice = formatErrorMessage(e, fallback: 'Gagal kirim ulang.');
      });
    } finally {
      if (mounted) {
        setState(() => _syncing = false);
      }
    }
  }

  /// Keputusan Teknis: item gagal hanya dikirim ulang batch jika dipilih lewat checkbox + konfirmasi.
  Future<void> _confirmAndRetrySelectedFailed() async {
    if (_selectedFailed.isEmpty || _syncing) return;
    final selected = _selectedFailed.values.toList();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Kirim Ulang Item Gagal?'),
        content: Text(
          '${selected.length} item gagal terpilih akan dimasukkan kembali ke antrean kirim.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Batal'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            style: FilledButton.styleFrom(backgroundColor: AppColors.primary),
            child: const Text('Ya, Kirim Ulang'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _syncing = true;
      _bannerNotice = null;
    });
    try {
      await widget.service.retryItems(selected);
      if (!mounted) return;
      _selectedFailed.clear();
      await _loadLocal();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _bannerNotice = formatErrorMessage(
          e,
          fallback: 'Sebagian item gagal belum dapat dikirim ulang.',
        );
      });
      await _loadLocal();
    } finally {
      if (mounted) {
        setState(() => _syncing = false);
      }
    }
  }

  Future<Map<String, String>?> _loadAuthHeaders() async {
    final getter = widget.getAccessToken;
    if (getter == null) return null;
    try {
      final token = await getter();
      if (token == null || token.isEmpty) return null;
      return {'Authorization': 'Bearer $token'};
    } catch (_) {
      return null;
    }
  }

  Future<void> _openItem(HistoryItem item) async {
    if (_openingItem) return;
    if (widget.onOpenItem != null) {
      widget.onOpenItem!(item);
      return;
    }
    _openingItem = true;
    try {
      final headers = await _loadAuthHeaders();
      if (!mounted) return;

      if (item.kind == SyncKind.followup && widget.followupRepository != null) {
        final followup = await widget.followupRepository!.getFollowupById(
          item.clientUuid,
        );
        if (!mounted || followup == null) return;
        if (followup.syncStatus.editable && followup.cachedAt == null) {
          final changed = await Navigator.push<bool>(
            context,
            MaterialPageRoute<bool>(
              builder: (_) => FollowupFormScreen(
                serverReportId: followup.serverReportId,
                followupRepository: widget.followupRepository!,
                initialFollowup: followup,
              ),
            ),
          );
          if (changed == true && mounted) await _loadLocal();
          return;
        }
        if (widget.timelineRepository != null) {
          await Navigator.push<void>(
            context,
            MaterialPageRoute<void>(
              builder: (_) => PublicReportDetailScreen(
                serverReportId: followup.serverReportId,
                timelineRepository: widget.timelineRepository!,
                followupRepository: widget.followupRepository!,
                currentUserId: widget.currentUserId,
                authHeaders: headers,
                loadAuthHeaders: widget.getAccessToken == null
                    ? null
                    : _loadAuthHeaders,
                tileProvider: widget.tileProvider,
              ),
            ),
          );
          if (mounted) await _loadLocal();
        }
        return;
      }

      if (item.kind == SyncKind.report) {
        if (item.serverId != null &&
            widget.timelineRepository != null &&
            widget.followupRepository != null) {
          await Navigator.push<void>(
            context,
            MaterialPageRoute<void>(
              builder: (_) => PublicReportDetailScreen(
                serverReportId: item.serverId!,
                timelineRepository: widget.timelineRepository!,
                followupRepository: widget.followupRepository!,
                currentUserId: widget.currentUserId,
                authHeaders: headers,
                loadAuthHeaders: widget.getAccessToken == null
                    ? null
                    : _loadAuthHeaders,
                tileProvider: widget.tileProvider,
              ),
            ),
          );
          if (mounted) await _loadLocal();
          return;
        }
        if (widget.reportRepository != null) {
          await Navigator.push<void>(
            context,
            MaterialPageRoute<void>(
              builder: (_) => MyReportDetail(
                reportId: item.clientUuid,
                repository: widget.reportRepository!,
                tileProvider: widget.tileProvider,
                mediaBaseUrl: widget.mediaBaseUrl,
                onAddFollowup: widget.followupRepository == null
                    ? null
                    : (report) async {
                        final srvId = report.serverReportId;
                        if (srvId == null) return;
                        await Navigator.push<bool>(
                          context,
                          MaterialPageRoute<bool>(
                            builder: (_) => FollowupFormScreen(
                              serverReportId: srvId,
                              followupRepository: widget.followupRepository!,
                            ),
                          ),
                        );
                      },
              ),
            ),
          );
          if (mounted) await _loadLocal();
        }
      }
    } finally {
      _openingItem = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final totalUnsent = _queueState != null
        ? _queueState!.totalUnsent + _draftCount
        : _unsentFallback;

    return Column(
      children: [
        _QueueHeaderCard(
          totalUnsent: totalUnsent,
          draftCount: _draftCount,
          queueState: _queueState,
          selectedFailedCount: _selectedFailed.length,
          syncing: _syncing,
          onSyncAll: _triggerSyncAll,
          onRetrySelectedFailed: _confirmAndRetrySelectedFailed,
        ),
        _HistoryFilterSection(
          kindFilter: _kindFilter,
          statusFilter: _statusFilter,
          onKindChanged: (kind) {
            if (_kindFilter == kind) return;
            setState(() => _kindFilter = kind);
            _loadLocal();
          },
          onStatusChanged: (status) {
            if (_statusFilter == status) return;
            setState(() => _statusFilter = status);
            _loadLocal();
          },
        ),
        if (_bannerNotice != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: ErrorBanner(message: _bannerNotice!),
          ),
        Expanded(child: _buildList()),
      ],
    );
  }

  Widget _buildList() {
    if (_loading && _items.isEmpty) {
      return const LoadingView(message: 'Memuat riwayat...');
    }
    if (_error != null && _items.isEmpty) {
      return ErrorView(message: _error!, onRetry: _loadLocal);
    }
    if (_items.isEmpty) {
      return RefreshIndicator(
        onRefresh: _refreshFromServer,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.all(24),
          children: [
            EmptyView(
              message: _statusFilter == null && _kindFilter == null
                  ? 'Belum ada riwayat laporan maupun tindak lanjut.'
                  : 'Tidak ada item riwayat yang sesuai filter.',
            ),
          ],
        ),
      );
    }

    final hasMoreRestore = _reportCursor != null || _followupCursor != null;
    return RefreshIndicator(
      onRefresh: _refreshFromServer,
      child: ListView.builder(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        itemCount: _items.length + (hasMoreRestore ? 1 : 0),
        itemBuilder: (_, index) {
          if (index == _items.length) {
            return Padding(
              padding: const EdgeInsets.only(top: 8),
              child: OutlinedButton(
                onPressed: _restoringMore ? null : _restoreNextPage,
                child: Text(
                  _restoringMore
                      ? 'Memulihkan...'
                      : 'Pulihkan Riwayat Lebih Lama',
                ),
              ),
            );
          }
          final item = _items[index];
          final isFailed = item.syncStatus == SyncStatus.gagalTerkirim;
          return Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: _HistoryItemCard(
              item: item,
              selected:
                  isFailed && _selectedFailed.containsKey(item.clientUuid),
              syncing: _syncing,
              onToggleSelect: isFailed
                  ? (checked) {
                      setState(() {
                        if (checked == true) {
                          _selectedFailed[item.clientUuid] = item;
                        } else {
                          _selectedFailed.remove(item.clientUuid);
                        }
                      });
                    }
                  : null,
              onRetrySingle: isFailed ? () => _retrySingle(item) : null,
              onTap: () => _openItem(item),
            ),
          );
        },
      ),
    );
  }
}

class _QueueHeaderCard extends StatelessWidget {
  const _QueueHeaderCard({
    required this.totalUnsent,
    required this.draftCount,
    required this.queueState,
    required this.selectedFailedCount,
    required this.syncing,
    required this.onSyncAll,
    required this.onRetrySelectedFailed,
  });

  final int totalUnsent;
  final int draftCount;
  final QueueState? queueState;
  final int selectedFailedCount;
  final bool syncing;
  final VoidCallback onSyncAll;
  final VoidCallback onRetrySelectedFailed;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '$totalUnsent belum terkirim',
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: AppColors.text,
                      ),
                    ),
                    if (queueState != null) ...[
                      const SizedBox(height: 2),
                      Text(
                        draftCount > 0
                            ? 'Draft: $draftCount · Menunggu: ${queueState!.pendingCount} · Mengirim: ${queueState!.sendingCount} · Gagal: ${queueState!.failedCount}'
                            : 'Menunggu: ${queueState!.pendingCount} · Mengirim: ${queueState!.sendingCount} · Gagal: ${queueState!.failedCount}',
                        style: const TextStyle(
                          fontSize: 11,
                          color: AppColors.textMuted,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: syncing ? null : onSyncAll,
                icon: const Icon(Icons.sync, size: 16),
                label: const Text('Kirim Semua'),
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.primary,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
            ],
          ),
          if (selectedFailedCount > 0) ...[
            const SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: syncing ? null : onRetrySelectedFailed,
              icon: const Icon(Icons.replay, size: 16),
              label: Text('Kirim Ulang Terpilih ($selectedFailedCount)'),
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.dangerText,
                backgroundColor: AppColors.dangerBg,
                side: BorderSide(
                  color: AppColors.danger.withValues(alpha: 0.4),
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _HistoryFilterSection extends StatelessWidget {
  const _HistoryFilterSection({
    required this.kindFilter,
    required this.statusFilter,
    required this.onKindChanged,
    required this.onStatusChanged,
  });

  final SyncKind? kindFilter;
  final SyncStatus? statusFilter;
  final ValueChanged<SyncKind?> onKindChanged;
  final ValueChanged<SyncStatus?> onStatusChanged;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 2),
          child: Row(
            children: [
              _kindChip(
                key: const ValueKey('history-kind-all'),
                label: 'Semua',
                selected: kindFilter == null,
                onTap: () => onKindChanged(null),
              ),
              const SizedBox(width: 8),
              _kindChip(
                key: const ValueKey('history-kind-report'),
                label: 'Laporan',
                selected: kindFilter == SyncKind.report,
                onTap: () => onKindChanged(SyncKind.report),
              ),
              const SizedBox(width: 8),
              _kindChip(
                key: const ValueKey('history-kind-followup'),
                label: 'Tindak Lanjut',
                selected: kindFilter == SyncKind.followup,
                onTap: () => onKindChanged(SyncKind.followup),
              ),
            ],
          ),
        ),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(16, 2, 16, 6),
          child: Row(
            children: [
              for (final status in <SyncStatus?>[null, ...SyncStatus.values])
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    key: ValueKey(
                      status == null
                          ? 'history-status-all'
                          : 'history-status-${status.databaseValue}',
                    ),
                    label: Text(status?.label ?? 'Semua Status'),
                    selected: statusFilter == status,
                    onSelected: (_) => onStatusChanged(status),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _kindChip({
    required Key key,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return ChoiceChip(
      key: key,
      label: Text(label),
      selected: selected,
      onSelected: (_) => onTap(),
    );
  }
}

class _HistoryItemCard extends StatelessWidget {
  const _HistoryItemCard({
    required this.item,
    required this.selected,
    required this.syncing,
    this.onToggleSelect,
    this.onRetrySingle,
    required this.onTap,
  });

  final HistoryItem item;
  final bool selected;
  final bool syncing;
  final ValueChanged<bool?>? onToggleSelect;
  final VoidCallback? onRetrySingle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final isReport = item.kind == SyncKind.report;
    final isFailed = item.syncStatus == SyncStatus.gagalTerkirim;
    final title = item.title?.trim().isNotEmpty == true
        ? item.title!.trim()
        : (isReport ? 'Laporan Kerusakan' : 'Tindak Lanjut');

    return Material(
      color: AppColors.surface,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: selected ? AppColors.primary : AppColors.border,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (isFailed && onToggleSelect != null)
                    Checkbox(
                      key: ValueKey('select-failed-${item.clientUuid}'),
                      value: selected,
                      onChanged: syncing ? null : onToggleSelect,
                      visualDensity: VisualDensity.compact,
                    ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            _KindTag(isReport: isReport),
                            SyncStatusBadge(status: item.syncStatus),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          title,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: AppColors.text,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          reportTime(item.timestamp),
                          style: const TextStyle(
                            fontSize: 11,
                            color: AppColors.textMuted,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Icon(
                    Icons.chevron_right,
                    size: 20,
                    color: AppColors.textMuted,
                  ),
                ],
              ),
              if (isFailed) ...[
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.dangerBg,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.error_outline,
                        size: 15,
                        color: AppColors.dangerText,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          sanitizeUserError(
                            item.subtitle,
                            fallback: 'Pengiriman gagal.',
                          ),
                          style: const TextStyle(
                            fontSize: 12,
                            color: AppColors.dangerText,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                if (onRetrySingle != null) ...[
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton.icon(
                      key: ValueKey('retry-failed-${item.clientUuid}'),
                      onPressed: syncing ? null : onRetrySingle,
                      icon: const Icon(Icons.refresh, size: 16),
                      label: const Text('Kirim Ulang'),
                    ),
                  ),
                ],
              ] else if (item.subtitle?.trim().isNotEmpty == true) ...[
                const SizedBox(height: 6),
                Text(
                  item.subtitle!.trim(),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    color: AppColors.textMuted,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _KindTag extends StatelessWidget {
  const _KindTag({required this.isReport});

  final bool isReport;

  @override
  Widget build(BuildContext context) {
    final bg = isReport ? const Color(0xFFEFF6FF) : const Color(0xFFFFF7ED);
    final fg = isReport ? AppColors.primary : const Color(0xFFC2410C);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        isReport ? 'LAPORAN' : 'TINDAK LANJUT',
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w700,
          color: fg,
          letterSpacing: 0.4,
        ),
      ),
    );
  }
}
