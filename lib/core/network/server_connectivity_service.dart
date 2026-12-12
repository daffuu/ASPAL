import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';

import '../contracts/contracts.dart';

/// Implementasi [ConnectivityPort] yang memverifikasi keterjangkauan `/health`,
/// bukan sekadar status Wi-Fi/seluler.
class ServerConnectivityService implements ConnectivityPort {
  ServerConnectivityService({
    required this._apiClient,
    Connectivity? connectivity,
    this.recheckInterval = const Duration(seconds: 30),
    Duration? offlineRecheckInterval,
  }) : _connectivity = connectivity ?? Connectivity(),
       _offlineRecheckInterval =
           offlineRecheckInterval ??
           (recheckInterval < const Duration(seconds: 5)
               ? recheckInterval
               : const Duration(seconds: 5));

  final ApiClient _apiClient;
  final Connectivity _connectivity;
  final Duration recheckInterval;
  final Duration _offlineRecheckInterval;
  Timer? _timer;
  StreamSubscription<List<ConnectivityResult>>? _networkSubscription;
  Future<bool>? _pending;
  bool? _lastPublished;
  bool _listening = false;
  late final _changes = StreamController<bool>.broadcast(
    onListen: _start,
    onCancel: _stop,
  );

  void _start() {
    _listening = true;
    _networkSubscription = _connectivity.onConnectivityChanged.listen(
      (_) => unawaited(isServerReachable()),
      onError: (Object _) => unawaited(isServerReachable()),
    );
    unawaited(isServerReachable());
  }

  void _stop() {
    _listening = false;
    _timer?.cancel();
    _timer = null;
    unawaited(_networkSubscription?.cancel());
    _networkSubscription = null;
    _lastPublished = null;
  }

  void _scheduleNextProbe() {
    if (!_listening) return;
    _timer?.cancel();
    final delay = _lastPublished == true
        ? recheckInterval
        : _offlineRecheckInterval;
    _timer = Timer(delay, () => unawaited(isServerReachable()));
  }

  @override
  Future<bool> isServerReachable() => _pending ??= _probe().whenComplete(() {
    _pending = null;
    _scheduleNextProbe();
  });

  Future<bool> _probe() async {
    bool reachable;
    try {
      final networks = await _connectivity.checkConnectivity();
      reachable = false;
      if (networks.any((network) => network != ConnectivityResult.none)) {
        final resp = await _apiClient.request('GET', '/health', auth: false);
        reachable = resp.statusCode >= 200 && resp.statusCode < 300;
      }
    } catch (_) {
      reachable = false;
    }
    if (_changes.hasListener && reachable != _lastPublished) {
      _lastPublished = reachable;
      _changes.add(reachable);
    }
    return reachable;
  }

  @override
  Stream<bool> get reachabilityChanges => _changes.stream;
}
