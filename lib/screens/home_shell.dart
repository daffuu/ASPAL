import 'dart:async';

import 'package:flutter/material.dart';

import '../app_modules.dart';
import '../core/contracts/contracts.dart';
import '../features/auth/auth_module.dart';
import '../features/timeline/timeline_module.dart';
import '../theme/app_theme.dart';
import '../widgets/app_header.dart';
import 'offline_geotagging_camera.dart';
import 'settings_tab.dart';

class HomeShell extends StatefulWidget {
  const HomeShell({super.key});

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  int _index = 0;
  bool _isOnline = false;
  int _pendingQueueCount = 0;
  StreamSubscription<bool>? _reachabilitySub;
  StreamSubscription<QueueState>? _queueSub;

  static const _subtitles = [
    'Beranda Timeline',
    'Lapor Kerusakan',
    'Riwayat Saya',
    'Pengaturan Akun',
  ];

  @override
  void initState() {
    super.initState();
    AppModules.ensureInitialized();
    _isOnline = AppModules.connectivity.lastKnownReachable ?? false;

    _reachabilitySub = AppModules.connectivity.reachabilityChanges.listen((
      reachable,
    ) {
      if (mounted && _isOnline != reachable) {
        setState(() => _isOnline = reachable);
      }
    });

    _queueSub = AppModules.syncEngine.queueStateChanges.listen((state) {
      if (mounted) {
        setState(() => _pendingQueueCount = state.totalUnsent);
      }
      unawaited(_refreshUnsentCount());
    });

    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_probeServer());
      unawaited(_refreshUnsentCount());
    });
  }

  @override
  void dispose() {
    _reachabilitySub?.cancel();
    _queueSub?.cancel();
    super.dispose();
  }

  Future<void> _probeServer() async {
    final reachable = await AppModules.connectivity.isServerReachable();
    if (mounted) {
      setState(() => _isOnline = reachable);
    }
    if (reachable) {
      AppModules.syncOrchestrator.scheduleTrigger();
    }
  }

  Future<void> _refreshUnsentCount() async {
    try {
      final count = await AuthModule.controller.getUnsentItemCount();
      if (mounted) {
        setState(() => _pendingQueueCount = count);
      }
    } catch (_) {
      // Abaikan bila sesi belum siap.
    }
  }

  String _getSubtitle() {
    if (_index == 0) {
      final name = context.maybeAuthController?.currentUser?.displayName;
      if (name != null && name.isNotEmpty) return name;
    }
    return _subtitles[_index];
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
            onToggleOnline: () {
              unawaited(_probeServer());
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  duration: const Duration(seconds: 2),
                  content: Text(
                    _isOnline
                        ? 'Memeriksa ulang koneksi ke server...'
                        : 'Mencoba menghubungkan ke server...',
                  ),
                ),
              );
            },
            pendingQueueCount: _pendingQueueCount,
            onQueueTap: () => setState(() => _index = 2),
          ),
          Expanded(
            child: IndexedStack(
              index: _index,
              children: [
                TimelineTab(
                  key: ValueKey('timeline-$userId'),
                  timelineRepository: AppModules.timeline.timelineRepository,
                  followupRepository: AppModules.timeline.followupRepository,
                  currentUserId: userId,
                  getAccessToken: () => AuthModule.sessionPort.accessToken(),
                  active: _index == 0,
                ),
                const OfflineGeotaggingCamera(),
                CombinedHistoryScreen(
                  key: ValueKey('history-$userId'),
                  service: AppModules.timeline.combinedHistory!,
                  reportRepository: AppModules.reports.repository,
                  followupRepository: AppModules.timeline.followupRepository,
                  timelineRepository: AppModules.timeline.timelineRepository,
                  currentUserId: userId,
                  mediaBaseUrl: AppModules.mediaBaseUrl,
                  getAccessToken: () => AuthModule.sessionPort.accessToken(),
                  active: _index == 2,
                ),
                SettingsTab(
                  notificationService: AppModules.notifications,
                  connectivityPort: AppModules.connectivity,
                  storageQuotaPort: AppModules.reports.quota,
                  apiBaseUrl: AppModules.apiBaseUrl,
                  isMockMode: AppModules.useMockMode,
                  deviceIdProvider: AppModules.readDeviceId,
                  onBeforeLogout: AppModules.cancelBackgroundTasks,
                ),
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
        onTap: (i) {
          setState(() => _index = i);
          unawaited(_refreshUnsentCount());
        },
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
