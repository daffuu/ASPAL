import 'dart:async';

import '../contracts/contracts.dart';

/// Mengorkestrasi pemicu sinkronisasi foreground (debounce),
/// pause saat logout/sesi habis, dan notifikasi batch selesai (FR-12, FR-16).
class SyncOrchestrator {
  SyncOrchestrator({
    required this._syncPort,
    required this._connectivityPort,
    required this._sessionPort,
    required this._notificationService,
    this.debounceDuration = const Duration(milliseconds: 500),
  });

  final SyncPort _syncPort;
  final ConnectivityPort _connectivityPort;
  final SessionPort _sessionPort;
  final NotificationService _notificationService;
  final Duration debounceDuration;

  StreamSubscription<bool>? _reachabilitySub;
  StreamSubscription<QueueState>? _queueSub;
  Timer? _debounceTimer;
  bool _hadActiveQueue = false;

  void start() {
    _reachabilitySub ??= _connectivityPort.reachabilityChanges.listen((
      reachable,
    ) {
      if (reachable) {
        scheduleTrigger();
      }
    });

    _queueSub ??= _syncPort.queueStateChanges.listen((state) {
      if (state.pendingCount > 0 || state.sendingCount > 0) {
        _hadActiveQueue = true;
      } else if (_hadActiveQueue &&
          state.pendingCount == 0 &&
          state.sendingCount == 0) {
        _hadActiveQueue = false;
        final body = state.failedCount > 0
            ? 'Sinkronisasi selesai dengan ${state.failedCount} item gagal.'
            : 'Seluruh antrean berhasil disinkronkan.';
        _notificationService.showSyncBatchNotification(
          title: 'Sinkronisasi ASPAL',
          body: body,
        );
      }
    });
  }

  void scheduleTrigger() {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(debounceDuration, () async {
      final session = await _sessionPort.currentSession();
      if (session != null && session.isAuthenticated) {
        await _syncPort.trigger(session.userId);
      }
    });
  }

  Future<void> pauseOnLogoutOrExpired(String userId) {
    _debounceTimer?.cancel();
    _hadActiveQueue = false;
    return _syncPort.pauseAndDrain(userId);
  }

  Future<void> dispose() async {
    _debounceTimer?.cancel();
    await _reachabilitySub?.cancel();
    await _queueSub?.cancel();
  }
}
