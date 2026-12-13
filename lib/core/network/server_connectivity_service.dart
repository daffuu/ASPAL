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
  }) : _connectivity = connectivity ?? Connectivity() {
    _reachabilityController = StreamController<bool>.broadcast(
      onListen: _startListening,
      onCancel: _stopListening,
    );
  }

  final ApiClient _apiClient;
  final Connectivity _connectivity;
  final Duration probeTimeout;

  late final StreamController<bool> _reachabilityController;
  StreamSubscription<List<ConnectivityResult>>? _connSub;
  bool? _lastReachable;
  bool? _lastEmitted;
  int _probeSeq = 0;

  bool? get lastKnownReachable => _lastReachable;

  void _startListening() {
    _connSub ??= _connectivity.onConnectivityChanged.listen((results) async {
      if (results.every((r) => r == ConnectivityResult.none)) {
        _probeSeq++;
        _emitKnown(false);
        return;
      }
      await _probeHealth();
    });
  }

  void _stopListening() {
    _lastEmitted = null;
    final sub = _connSub;
    _connSub = null;
    if (sub != null) {
      unawaited(sub.cancel());
    }
  }

  Future<bool> _probeHealth() async {
    final seq = ++_probeSeq;
    try {
      final resp = await _apiClient
          .request('GET', '/health', auth: false)
          .timeout(probeTimeout);
      final ok =
          resp.statusCode >= 200 &&
          resp.statusCode < 300 &&
          resp.data?['status'] == 'ok';
      if (seq == _probeSeq) {
        _emitKnown(ok);
        return ok;
      }
      return _lastReachable ?? false;
    } catch (_) {
      if (seq == _probeSeq) {
        _emitKnown(false);
        return false;
      }
      return _lastReachable ?? false;
    }
  }

  void _emitKnown(bool value) {
    _lastReachable = value;
    if (!_reachabilityController.hasListener) {
      _lastEmitted = null;
      return;
    }
    if (_lastEmitted != value && !_reachabilityController.isClosed) {
      _lastEmitted = value;
      _reachabilityController.add(value);
    }
  }

  @override
  Future<bool> isServerReachable() async {
    try {
      final results = await _connectivity.checkConnectivity();
      if (results.every((r) => r == ConnectivityResult.none)) {
        _probeSeq++;
        _emitKnown(false);
        return false;
      }
      return await _probeHealth();
    } catch (_) {
      _probeSeq++;
      _emitKnown(false);
      return false;
    }
  }

  @override
  Stream<bool> get reachabilityChanges => _reachabilityController.stream;

  Future<void> dispose() async {
    _probeSeq++;
    await _connSub?.cancel();
    _connSub = null;
    await _reachabilityController.close();
  }
}
