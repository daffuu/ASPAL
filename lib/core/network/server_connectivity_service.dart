import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';

import '../contracts/contracts.dart';

/// Implementasi [ConnectivityPort] yang memverifikasi keterjangkauan `/health`,
/// bukan sekadar status Wi-Fi/seluler.
class ServerConnectivityService implements ConnectivityPort {
  ServerConnectivityService({
    required this._apiClient,
    Connectivity? connectivity,
  }) : _connectivity = connectivity ?? Connectivity();

  final ApiClient _apiClient;
  final Connectivity _connectivity;

  @override
  Future<bool> isServerReachable() async {
    try {
      final results = await _connectivity.checkConnectivity();
      if (results.every((r) => r == ConnectivityResult.none)) {
        return false;
      }
      final resp = await _apiClient.request('GET', '/health', auth: false);
      return resp.statusCode >= 200 && resp.statusCode < 300;
    } catch (_) {
      return false;
    }
  }

  @override
  Stream<bool> get reachabilityChanges =>
      _connectivity.onConnectivityChanged.asyncMap((results) async {
        if (results.every((r) => r == ConnectivityResult.none)) {
          return false;
        }
        return isServerReachable();
      }).distinct();
}
