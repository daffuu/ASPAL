import 'dart:async';

import '../contracts/contracts.dart';

/// Penjadwal pemeriksaan pembaruan tindak lanjut (FR-28).
/// Menginjeksi [UpdateCheckPort] tanpa mengimpor implementasi fitur Daffa.
class FollowupUpdateScheduler {
  FollowupUpdateScheduler({
    required this._updateCheckPort,
    required this._sessionPort,
    required this._connectivityPort,
    this.interval = const Duration(minutes: 15),
  });

  final UpdateCheckPort _updateCheckPort;
  final SessionPort _sessionPort;
  final ConnectivityPort _connectivityPort;
  final Duration interval;

  Future<int>? _inFlight;
  Timer? _periodicTimer;

  /// Menjalankan timer periodik di foreground (tiap 15 menit) dan cek awal.
  void start() {
    _periodicTimer ??= Timer.periodic(interval, (_) {
      unawaited(runCheck());
    });
    unawaited(runCheck());
  }

  void stop() {
    _periodicTimer?.cancel();
    _periodicTimer = null;
  }

  /// Menjalankan pemeriksaan sekali (saat aplikasi dibuka atau dipicu worker),
  /// dengan guard single-flight dan isolasi error agar tidak crash.
  Future<int> runCheck() {
    final existing = _inFlight;
    if (existing != null) return existing;

    final future = _execute().whenComplete(() {
      _inFlight = null;
    });
    _inFlight = future;
    return future;
  }

  Future<int> _execute() async {
    try {
      final session = await _sessionPort.currentSession();
      if (session == null || !session.isAuthenticated) {
        return 0;
      }
      if (!await _connectivityPort.isServerReachable()) {
        return 0;
      }
      return await _updateCheckPort.checkUpdates(session.userId);
    } catch (_) {
      return 0;
    }
  }
}
