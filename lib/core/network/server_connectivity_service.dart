import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';

import '../contracts/contracts.dart';

/// Implementasi [ConnectivityPort] yang memverifikasi keterjangkauan `/health`,
/// bukan sekadar status Wi-Fi/seluler.
class ServerConnectivityService implements ConnectivityPort {
  ServerConnectivityService({
    required this._apiClient,
    Connectivity? connectivity,
    this.probeTimeout = const Duration(seconds: 5),
  }) : _connectivity = connectivity ?? Connectivity();

  final ApiClient _apiClient;
  final Connectivity _connectivity;
  final Duration probeTimeout;

  final StreamController<bool> _manualUpdates =
      StreamController<bool>.broadcast();
  bool? _lastReachable;

  bool? get lastKnownReachable => _lastReachable;

  Future<bool> _probeHealth() async {
    try {
      final resp = await _apiClient
          .request('GET', '/health', auth: false)
          .timeout(probeTimeout);
      final ok = resp.statusCode >= 200 && resp.statusCode < 300;
      _emitKnown(ok);
      return ok;
    } catch (_) {
      _emitKnown(false);
      return false;
    }
  }

  void _emitKnown(bool value) {
    _lastReachable = value;
    if (!_manualUpdates.isClosed) {
      _manualUpdates.add(value);
    }
  }

  @override
  Future<bool> isServerReachable() async {
    try {
      final results = await _connectivity.checkConnectivity();
      if (results.every((r) => r == ConnectivityResult.none)) {
        _emitKnown(false);
        return false;
      }
      return await _probeHealth();
    } catch (_) {
      _emitKnown(false);
      return false;
    }
  }

  @override
  Stream<bool> get reachabilityChanges {
    final controller = StreamController<bool>.broadcast();
    StreamSubscription<List<ConnectivityResult>>? connSub;
    StreamSubscription<bool>? manualSub;
    bool? lastEmitted;

    void forward(bool value) {
      if (lastEmitted != value && !controller.isClosed) {
        lastEmitted = value;
        controller.add(value);
      }
    }

    controller.onListen = () {
      connSub = _connectivity.onConnectivityChanged.listen((results) async {
        if (results.every((r) => r == ConnectivityResult.none)) {
          _lastReachable = false;
          forward(false);
          return;
        }
        final ok = await _probeHealth();
        forward(ok);
      });
      manualSub = _manualUpdates.stream.listen(forward);
    };
    controller.onCancel = () async {
      await connSub?.cancel();
      await manualSub?.cancel();
    };
    return controller.stream;
  }

  Future<void> dispose() => _manualUpdates.close();
}
