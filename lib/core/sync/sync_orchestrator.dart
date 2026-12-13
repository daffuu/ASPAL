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
  StreamSubscription<SessionSnapshot?>? _sessionSub;
  Timer? _debounceTimer;
  Future<void>? _lastNotificationFuture;
  bool _hadActiveQueue = false;
  String? _activeUserId;

  void start({bool enableTriggers = true}) {
    if (enableTriggers) {
      _reachabilitySub ??= _connectivityPort.reachabilityChanges.listen((
        reachable,
      ) {
        if (reachable) {
          scheduleTrigger();
        }
      });

      _sessionSub ??= _sessionPort.sessionChanges.listen((session) {
        if (session == null || !session.isAuthenticated) {
          final previous = _activeUserId;
          _activeUserId = null;
          if (previous != null) {
            unawaited(pauseOnLogoutOrExpired(previous).catchError((_) {}));
          }
        } else {
          _activeUserId = session.userId;
          unawaited(_syncPort.resume(session.userId).catchError((_) {}));
        }
      });
    }

    _queueSub ??= _syncPort.queueStateChanges.listen(_handleQueueState);
  }

  void _handleQueueState(QueueState state) {
    if (state.pendingCount > 0 || state.sendingCount > 0) {
      _hadActiveQueue = true;
    } else if (_hadActiveQueue &&
        state.pendingCount == 0 &&
        state.sendingCount == 0) {
      _hadActiveQueue = false;
      final sent = state.batchSentCount;
      final failed = state.batchFailedCount;
      final String body;
      if (failed > 0 && sent > 0) {
        body = '$sent item terkirim, $failed item gagal dikirim.';
      } else if (failed > 0) {
        body = 'Sinkronisasi selesai dengan $failed item gagal.';
      } else if (sent > 0) {
        body = '$sent item berhasil disinkronkan.';
      } else {
        body = 'Seluruh antrean berhasil disinkronkan.';
      }
      final future = _notificationService
          .showSyncBatchNotification(title: 'Sinkronisasi ASPAL', body: body)
          .catchError((_) => false);
      _lastNotificationFuture = future;
      unawaited(future);
    }
  }

  /// Menunggu pengiriman notifikasi batch yang sedang berjalan (dipakai WorkManager).
  Future<void> drainNotifications() async {
    await Future<void>.delayed(Duration.zero);
    final pending = _lastNotificationFuture;
    if (pending != null) {
      await pending;
    }
  }

  void scheduleTrigger() {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(debounceDuration, () async {
      try {
        final session = await _sessionPort.currentSession();
        if (session != null && session.isAuthenticated) {
          _activeUserId = session.userId;
          await _syncPort.trigger(session.userId);
        }
      } catch (_) {
        // Kegagalan pemicu background/foreground tidak boleh crash UI.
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
    await _sessionSub?.cancel();
  }
}
