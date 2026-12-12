import 'dart:async';

import 'package:flutter/material.dart';

import '../app_modules.dart';
import '../core/contracts/contracts.dart';
import '../features/auth/auth_module.dart';
import '../features/reports/presentation/report_presentation.dart';
import '../features/timeline/presentation/combined_history_screen.dart';
import '../features/timeline/presentation/followup_form_screen.dart';
import '../features/timeline/presentation/timeline_tab.dart';
import '../routes/app_routes.dart';
import '../theme/app_theme.dart';
import '../widgets/app_header.dart';
import 'my_report_detail.dart';
import 'offline_geotagging_camera.dart';
import 'settings_tab.dart';

class HomeShell extends StatefulWidget {
  const HomeShell({super.key, this.modules});

  final AppModules? modules;

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> with WidgetsBindingObserver {
  int _index = 0;
  bool _isOnline = false;
  int _pendingQueueCount = 0;
  bool _isSyncing = false;

  StreamSubscription<bool>? _reachabilitySub;
  StreamSubscription<QueueState>? _queueSub;

  AppModules get _modules => widget.modules ?? AppModules.instance;

  static const _subtitles = [
    'Beranda Timeline',
    'Lapor Kerusakan',
    'Riwayat Laporan',
    'Pengaturan Akun',
  ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _bindRealtimeStatus();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _reachabilitySub?.cancel();
    _queueSub?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _modules.syncOrchestrator.scheduleTrigger();
      unawaited(_modules.updateScheduler.runCheck());
      unawaited(_refreshStatus());
    }
  }

  void _bindRealtimeStatus() {
    _reachabilitySub = _modules.connectivityPort.reachabilityChanges.listen((
      reachable,
    ) {
      if (!mounted) return;
      setState(() => _isOnline = reachable);
    });

    _queueSub = _modules.syncEngine.queueStateChanges.listen((state) {
      if (!mounted) return;
      setState(() {
        _pendingQueueCount = state.totalUnsent;
        _isSyncing = state.sendingCount > 0;
      });
    });

    unawaited(_refreshStatus());
  }

  Future<void> _refreshStatus() async {
    try {
      final reachable = await _modules.connectivityPort.isServerReachable();
      if (mounted) {
        setState(() => _isOnline = reachable);
      }
    } catch (_) {
      // Abaikan error sementara saat membaca keterjangkauan server.
    }

    try {
      final session = await _modules.sessionPort.currentSession();
      final unsent = session == null || !session.isAuthenticated
          ? 0
          : await _modules.combinedHistoryService.countTotalUnsent();
      if (mounted) {
        setState(() => _pendingQueueCount = unsent);
      }
    } catch (_) {
      // Abaikan error sementara saat membaca jumlah antrean awal.
    }
  }

  Future<void> _refreshConnectivityAndSync() async {
    await _refreshStatus();
    if (_isOnline) {
      _modules.syncOrchestrator.scheduleTrigger();
    }
  }

  String _getSubtitle() {
    if (_index == 0) {
      final name = context.maybeAuthController?.currentUser?.displayName;
      if (name != null && name.isNotEmpty) return 'Beranda · $name';
    }
    return _subtitles[_index];
  }

  Future<void> _openHistoryItem(HistoryItem item) async {
    if (item.kind == SyncKind.report && item.serverId == null) {
      await Navigator.push<void>(
        context,
        MaterialPageRoute<void>(
          builder: (_) => MyReportDetail(
            reportId: item.clientUuid,
            repository: _modules.reportsModule.repository,
          ),
        ),
      );
      return;
    }

    if (item.kind == SyncKind.followup) {
      final followup = await _modules.followupRepository.getFollowupById(
        item.clientUuid,
      );
      if (!mounted || followup == null) return;
      if (followup.syncStatus.editable && followup.cachedAt == null) {
        await Navigator.push<bool>(
          context,
          MaterialPageRoute<bool>(
            builder: (_) => FollowupFormScreen(
              serverReportId: followup.serverReportId,
              followupRepository: _modules.followupRepository,
              initialFollowup: followup,
            ),
          ),
        );
        return;
      }
      await Navigator.pushNamed(
        context,
        AppRoutes.publicReportDetail,
        arguments: followup.serverReportId,
      );
      return;
    }

    final serverReportId = item.serverId;
    if (serverReportId != null && serverReportId.isNotEmpty) {
      await Navigator.pushNamed(
        context,
        AppRoutes.publicReportDetail,
        arguments: serverReportId,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final userId = context.maybeAuthController?.currentUser?.userId;

    return Scaffold(
      body: Column(
        children: [
          AppHeader(
            subtitle: _getSubtitle(),
            isOnline: _isOnline,
            pendingQueueCount: _pendingQueueCount,
            isSyncing: _isSyncing,
            onToggleOnline: () => unawaited(_refreshConnectivityAndSync()),
          ),
          Expanded(
            child: IndexedStack(
              index: _index,
              children: [
                TimelineTab(
                  key: ValueKey('timeline_$userId'),
                  timelineRepository: _modules.timelineRepository,
                  followupRepository: _modules.followupRepository,
                  currentUserId: userId,
                  getAccessToken: () => _modules.sessionPort.accessToken(),
                  active: _index == 0,
                ),
                const OfflineGeotaggingCamera(),
                CombinedHistoryScreen(
                  key: ValueKey('history_$userId'),
                  service: _modules.combinedHistoryService,
                  followupRepository: _modules.followupRepository,
                  timelineRepository: _modules.timelineRepository,
                  currentUserId: userId,
                  onOpenItem: _openHistoryItem,
                  active: _index == 2,
                ),
                const SettingsTab(),
              ],
            ),
          ),
        ],
      ),
      floatingActionButton: _index == 0
          ? FloatingActionButton(
              onPressed: () => setState(() => _index = 1),
              backgroundColor: AppColors.accent,
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
              ),
              child: const Icon(Icons.camera_alt_outlined, size: 28),
            )
          : null,
      bottomNavigationBar: BottomNavigationBar(
        currentIndex: _index,
        onTap: (i) => setState(() => _index = i),
        type: BottomNavigationBarType.fixed,
        backgroundColor: AppColors.surface,
        selectedItemColor: AppColors.primary,
        unselectedItemColor: AppColors.textMuted,
        selectedFontSize: 10,
        unselectedFontSize: 10,
        items: const [
          BottomNavigationBarItem(
            icon: Icon(Icons.home_outlined),
            activeIcon: Icon(Icons.home),
            label: 'Dasbor',
          ),
          BottomNavigationBarItem(
            icon: Icon(Icons.camera_alt_outlined),
            activeIcon: Icon(Icons.camera_alt),
            label: 'Lapor',
          ),
          BottomNavigationBarItem(
            icon: Icon(Icons.history_outlined),
            activeIcon: Icon(Icons.history),
            label: 'Riwayat',
          ),
          BottomNavigationBarItem(
            icon: Icon(Icons.settings_outlined),
            activeIcon: Icon(Icons.settings),
            label: 'Pengaturan',
          ),
        ],
      ),
    );
  }
}
