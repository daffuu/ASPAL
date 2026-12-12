import 'dart:async';

import '../contracts/contracts.dart';

/// Penjadwal pemeriksaan pembaruan tindak lanjut (FR-28).
/// Menginjeksi [UpdateCheckPort] tanpa mengimpor implementasi fitur Daffa.
class FollowupUpdateScheduler {
  FollowupUpdateScheduler({
    required this._updateCheckPort,
    required this._sessionPort,
    required this._connectivityPort,
  });

  final UpdateCheckPort _updateCheckPort;
  final SessionPort _sessionPort;
  final ConnectivityPort _connectivityPort;

  Future<int>? _inFlight;

  /// Menjalankan pemeriksaan sekali (saat aplikasi dibuka atau dipicu worker),
  /// dengan guard single-flight agar tidak tumpang tindih.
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
    final session = await _sessionPort.currentSession();
    if (session == null || !session.isAuthenticated) {
      return 0;
    }
    if (!await _connectivityPort.isServerReachable()) {
      return 0;
    }
    return _updateCheckPort.checkUpdates(session.userId);
  }
}
